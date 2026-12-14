defmodule SootDeviceProtocol.Enrollment do
  @moduledoc """
  Bootstrap enrollment: turn a bootstrap cert + an enrollment token
  into an operational cert chain and persist the result.

  The flow mirrors `SootCore.Plug.Enroll`:

    1. The supervisor starts this GenServer with `:bootstrap_cert`,
       `:bootstrap_key`, `:enroll_url`, `:enrollment_token` and a
       storage binding.
    2. If the storage already holds an operational cert + key pair the
       process boots into the `:enrolled` state and is a no-op.
    3. Otherwise it generates a fresh EC keypair, builds a CSR, and
       POSTs it to `:enroll_url` while presenting the bootstrap
       cert/key at the TLS layer. The backend decides what the
       certificate says: it ignores the CSR's subject and issues
       `/O=<tenant_id>/CN=<device_id>` with the identity URI
       `urn:soot:tenant:<tenant_id>:device:<device_id>`, so the CSR
       carries only the public key (its subject is a fixed
       `/CN=soot-device`).
    4. On a 200 response it persists `operational_cert_pem`,
       `operational_chain_pem`, `operational_key_pem`, `device_id`,
       `tenant_id` and (when the response has one) `serial` to storage.

  ## Identity

  `device_id` and `tenant_id` are the backend's UUIDs for this device
  and its tenant, stored in lower case. They fill the topic patterns of
  the contract bundle and are the MQTT client id and username
  (`SootDeviceProtocol.Identity`). `read_identity/1` returns them with
  the certificate.

  A device enrolled by an earlier version of this library has no
  `tenant_id` in storage. It is then read from the operational
  certificate (`SootDeviceProtocol.Identity.from_certificate/1`), and
  this process writes it to storage when it starts. If the certificate
  does not name the tenant either, `tenant_id` is `nil` and the device
  cannot use MQTT until it is enrolled again (delete the operational
  keys from storage and give it a new enrollment token).

  A failed attempt (backend unreachable, token refused, bootstrap
  credentials missing) is logged and retried with capped exponential
  backoff with full jitter (`:initial_backoff_ms`, `:max_backoff_ms`);
  the process stays up, and so do the components started after it.
  They read the operational identity from storage when they need it,
  so they start working once enrollment has succeeded. `auto_enroll:
  false` leaves the first attempt to `ensure_enrolled/1`.

  `:on_enrolled`, a zero-arity function, is called once enrollment has
  succeeded (not when the device was already enrolled at start).
  `SootDeviceProtocol.Supervisor` uses it to tell the MQTT components
  that there is an identity now.

  The enrollment request is made over TLS with the bootstrap
  certificate; the server is verified against `:trust_pems` and by host
  name (`SootDeviceProtocol.TLS`).
  """

  use GenServer
  require Logger

  alias SootDeviceProtocol.{Backoff, Events, HTTPClient, Identity, Storage}

  @type state :: :unenrolled | :enrolled

  defmodule State do
    @moduledoc false
    defstruct [
      :storage,
      :enroll_url,
      :enrollment_token,
      :bootstrap_cert,
      :bootstrap_key,
      :trust_pems,
      :http_client,
      :http_opts,
      :on_enrolled,
      :status,
      :device_id,
      :backoff,
      :retry_timer
    ]
  end

  # ─── client API ──────────────────────────────────────────────────────

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Has this device been issued an operational identity?"
  @spec enrolled?(GenServer.server()) :: boolean()
  def enrolled?(server \\ __MODULE__), do: GenServer.call(server, :enrolled?)

  @doc "Run enrollment now if the device isn't already enrolled. Returns the new state."
  @spec ensure_enrolled(GenServer.server()) :: {:ok, state()} | {:error, term()}
  def ensure_enrolled(server \\ __MODULE__), do: GenServer.call(server, :ensure_enrolled, 30_000)

  @typedoc "What enrollment left in storage. `tenant_id` is `nil` only for a legacy enrollment whose certificate does not name the tenant."
  @type identity :: %{
          cert_pem: String.t(),
          key_pem: String.t(),
          chain_pem: String.t(),
          device_id: String.t(),
          tenant_id: String.t() | nil
        }

  @doc "Read the operational identity for downstream components."
  @spec operational_identity(GenServer.server()) :: {:ok, identity()} | :error
  def operational_identity(server \\ __MODULE__),
    do: GenServer.call(server, :operational_identity)

  @doc """
  Static helper: read the persisted operational identity straight from
  the given storage binding without going through the GenServer. Used
  by other components (e.g. the MQTT client supervisor) when they only
  need read-only access to the identity material.
  """
  @spec read_identity(Storage.binding()) :: {:ok, identity()} | :error
  def read_identity(storage) do
    with {:ok, cert} <- Storage.get(storage, :operational_cert_pem),
         {:ok, key} <- Storage.get(storage, :operational_key_pem),
         {:ok, chain} <- Storage.get(storage, :operational_chain_pem),
         {:ok, ids} <- stored_ids(storage, cert) do
      {:ok, Map.merge(%{cert_pem: cert, key_pem: key, chain_pem: chain}, ids)}
    end
  end

  # What enrollment stored, completed from the certificate for a device
  # enrolled before the tenant id was stored.
  defp stored_ids(storage, cert_pem) do
    case {stored(storage, :device_id), stored(storage, :tenant_id)} do
      {device_id, tenant_id} when is_binary(device_id) and is_binary(tenant_id) ->
        {:ok,
         %{device_id: Identity.normalize(device_id), tenant_id: Identity.normalize(tenant_id)}}

      {device_id, _missing} ->
        case Identity.from_certificate(cert_pem) do
          {:ok, ids} -> {:ok, ids}
          :error when is_binary(device_id) -> {:ok, %{device_id: device_id, tenant_id: nil}}
          :error -> :error
        end
    end
  end

  defp stored(storage, key) do
    case Storage.get(storage, key) do
      {:ok, value} when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  @doc """
  TLS client options for a request made as this device: the given
  `:cert_pem` / `:key_pem` when both are set, otherwise the operational
  identity persisted in `storage` by enrollment, read at call time so a
  component started before enrollment finished picks the identity up on
  its next request. Returns `[]` when there is neither.
  """
  @spec client_identity(Storage.binding(), String.t() | nil, String.t() | nil) :: keyword()
  def client_identity(_storage, cert_pem, key_pem)
      when is_binary(cert_pem) and is_binary(key_pem),
      do: [cert_pem: cert_pem, key_pem: key_pem]

  def client_identity(storage, _cert_pem, _key_pem) do
    case read_identity(storage) do
      {:ok, %{cert_pem: cert_pem, key_pem: key_pem}} -> [cert_pem: cert_pem, key_pem: key_pem]
      _ -> []
    end
  end

  # ─── GenServer ────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    storage = Keyword.fetch!(opts, :storage)
    enroll_url = Keyword.fetch!(opts, :enroll_url)

    backoff =
      Backoff.new(
        initial: Keyword.get(opts, :initial_backoff_ms, 1_000),
        max: Keyword.get(opts, :max_backoff_ms, 5 * 60_000)
      )

    state = %State{
      storage: storage,
      enroll_url: enroll_url,
      enrollment_token: Keyword.get(opts, :enrollment_token),
      bootstrap_cert: Keyword.get(opts, :bootstrap_cert),
      bootstrap_key: Keyword.get(opts, :bootstrap_key),
      trust_pems: Keyword.get(opts, :trust_pems, []),
      http_client: Keyword.get(opts, :http_client, HTTPClient.HTTPC),
      http_opts: Keyword.get(opts, :http_opts, []),
      on_enrolled: Keyword.get(opts, :on_enrolled),
      status: detect_status(storage),
      device_id: migrate_identity(storage),
      backoff: backoff
    }

    if Keyword.get(opts, :auto_enroll, true) and state.status == :unenrolled do
      send(self(), :try_enroll)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:enrolled?, _from, state) do
    {:reply, state.status == :enrolled, state}
  end

  def handle_call(:ensure_enrolled, _from, %State{status: :enrolled} = state) do
    {:reply, {:ok, :enrolled}, state}
  end

  def handle_call(:ensure_enrolled, _from, state) do
    case do_enroll(state) do
      {:ok, state} -> {:reply, {:ok, state.status}, state}
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call(:operational_identity, _from, state) do
    {:reply, read_identity(state.storage), state}
  end

  @impl true
  def handle_info(:try_enroll, %State{status: :enrolled} = state) do
    {:noreply, state}
  end

  def handle_info(:try_enroll, state) do
    case do_enroll(state) do
      {:ok, state} ->
        {:noreply, %{state | backoff: Backoff.reset(state.backoff), retry_timer: nil}}

      {:error, _reason} ->
        {delay, backoff} = Backoff.next(state.backoff)
        timer = Process.send_after(self(), :try_enroll, delay)
        {:noreply, %{state | backoff: backoff, retry_timer: timer}}
    end
  end

  # ─── enrollment flow ─────────────────────────────────────────────────

  defp do_enroll(%State{} = state) do
    Events.span([:soot_device, :enrollment], %{enroll_url: state.enroll_url}, fn ->
      run_enroll(state)
    end)
  end

  defp run_enroll(%State{} = state) do
    with :ok <- ensure_inputs(state),
         {private, csr_pem} <- generate_csr(),
         {:ok, response} <- post_enroll(state, csr_pem),
         {:ok, decoded} <- decode_response(response),
         :ok <- persist_identity(state.storage, private, decoded) do
      Logger.info(
        "soot_device_protocol enrolled: device #{decoded.device_id}, tenant #{decoded.tenant_id}"
      )

      notify_enrolled(state.on_enrolled)

      {:ok,
       %{
         state
         | status: :enrolled,
           device_id: decoded.device_id
       }}
    else
      {:error, reason} ->
        Logger.warning("soot_device_protocol enrollment attempt failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp notify_enrolled(nil), do: :ok

  defp notify_enrolled(fun) when is_function(fun, 0) do
    fun.()
    :ok
  rescue
    error ->
      Logger.error("soot_device_protocol on_enrolled callback raised: #{inspect(error)}")
      :ok
  end

  defp ensure_inputs(%State{enrollment_token: nil}), do: {:error, :missing_enrollment_token}
  defp ensure_inputs(%State{bootstrap_cert: nil}), do: {:error, :missing_bootstrap_cert}
  defp ensure_inputs(%State{bootstrap_key: nil}), do: {:error, :missing_bootstrap_key}
  defp ensure_inputs(_state), do: :ok

  # The backend takes only the public key from the CSR.
  @csr_subject "/CN=soot-device"

  defp generate_csr do
    private = X509.PrivateKey.new_ec(:secp256r1)
    csr = X509.CSR.new(private, @csr_subject)
    csr_pem = X509.CSR.to_pem(csr)
    {private, csr_pem}
  end

  defp post_enroll(%State{} = state, csr_pem) do
    body = Jason.encode!(%{token: state.enrollment_token, csr_pem: csr_pem})

    headers = [
      {"content-type", "application/json"},
      {"accept", "application/json"}
    ]

    opts =
      Keyword.merge(state.http_opts,
        cert_pem: state.bootstrap_cert,
        key_pem: state.bootstrap_key,
        trust_pems: state.trust_pems,
        client: state.http_client
      )

    case HTTPClient.request(:post, state.enroll_url, headers, body, opts) do
      {:ok, {200, _headers, body}} ->
        {:ok, body}

      {:ok, {status, _headers, body}} ->
        {:error, {:enroll_http_error, status, decode_error_body(body)}}

      {:error, _} = err ->
        err
    end
  end

  defp decode_response(json) do
    case Jason.decode(json) do
      {:ok,
       %{
         "certificate_pem" => cert,
         "chain_pem" => chain,
         "device_id" => device_id
       } = body}
      when is_binary(cert) and is_binary(chain) and is_binary(device_id) and device_id != "" ->
        case response_tenant(body, cert) do
          {:ok, tenant_id} ->
            {:ok,
             %{
               cert_pem: cert,
               chain_pem: chain,
               device_id: Identity.normalize(device_id),
               tenant_id: tenant_id,
               serial: body["serial"],
               server_state: body["state"]
             }}

          :error ->
            {:error, :enroll_response_without_tenant}
        end

      {:ok, _} ->
        {:error, :invalid_enroll_response_shape}

      {:error, reason} ->
        {:error, {:invalid_enroll_response_json, reason}}
    end
  end

  # A backend that does not send `tenant_id` (soot_core before the
  # field was added) still names the tenant in the certificate.
  defp response_tenant(%{"tenant_id" => tenant_id}, _cert)
       when is_binary(tenant_id) and tenant_id != "",
       do: {:ok, Identity.normalize(tenant_id)}

  defp response_tenant(_body, cert) do
    with {:ok, %{tenant_id: tenant_id}} <- Identity.from_certificate(cert), do: {:ok, tenant_id}
  end

  defp decode_error_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      _ -> body
    end
  end

  defp persist_identity(storage, private_key, decoded) do
    key_pem = X509.PrivateKey.to_pem(private_key)

    with :ok <- Storage.put(storage, :operational_cert_pem, decoded.cert_pem),
         :ok <- Storage.put(storage, :operational_chain_pem, decoded.chain_pem),
         :ok <- Storage.put(storage, :operational_key_pem, key_pem),
         :ok <- Storage.put(storage, :tenant_id, decoded.tenant_id),
         :ok <- put_present(storage, :serial, decoded.serial) do
      # Last: `read_identity/1` needs it, so a half-written identity
      # does not count as enrolled.
      Storage.put(storage, :device_id, decoded.device_id)
    end
  end

  defp put_present(storage, key, value) when is_binary(value),
    do: Storage.put(storage, key, value)

  defp put_present(_storage, _key, _value), do: :ok

  defp detect_status(storage) do
    case read_identity(storage) do
      {:ok, _} -> :enrolled
      _ -> :unenrolled
    end
  end

  # Writes the ids of a legacy enrollment (no tenant id in storage) back
  # once they have been read from the certificate. Returns the device id.
  defp migrate_identity(storage) do
    case read_identity(storage) do
      {:ok, %{device_id: device_id, tenant_id: tenant_id}} ->
        if is_binary(tenant_id) and stored(storage, :tenant_id) != tenant_id do
          _ = Storage.put(storage, :tenant_id, tenant_id)
          _ = Storage.put(storage, :device_id, device_id)
        end

        if is_nil(tenant_id) do
          Logger.error(
            "soot_device_protocol: the stored enrollment names no tenant and the operational " <>
              "certificate has no identity URI; MQTT will not connect until the device is " <>
              "enrolled again"
          )
        end

        device_id

      :error ->
        nil
    end
  end
end
