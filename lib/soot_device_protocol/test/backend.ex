defmodule SootDeviceProtocol.Test.Backend do
  @moduledoc """
  A `Plug` standing in for a whole Soot backend, for tests that boot a
  device: it enrolls, serves a signed contract bundle and takes
  telemetry. Reach it without a socket through
  `SootDeviceProtocol.Test.PlugHTTP`.

      ca = PKI.build_ca()
      {:ok, backend} = Backend.start(ca: ca, streams: [%{name: "door", schema: %{...}}])

      http = [http_client: PlugHTTP, http_opts: [plug: {Backend, backend: backend}]]

  ## Routes

    * `POST /enroll` — as `SootCore.Plug.Enroll`: takes
      `{"token", "csr_pem"}` and answers with what the real endpoint
      answers: `certificate_pem`, `chain_pem` (the certificate, then
      the CA), `device_id` and `tenant_id` (lower-case UUIDs),
      `serial`, `identity_uri` and `state`. The certificate takes only
      the public key from the CSR: its subject is
      `/O=<tenant_id>/CN=<device_id>` and it carries the identity URI.
      Each enrollment gets a new device id; the tenant id is the
      backend's (`tenant_id/1`). With a `:token` option, any other
      token is `403 invalid_token`.
    * `GET /.well-known/soot/contract` and
      `GET /.well-known/soot/contract/<fingerprint>/<asset>` — the
      bundle built by `SootDeviceProtocol.Test.PKI.build_bundle/2` from
      the `:bundle` options (and `:streams`; a stream's fingerprint
      defaults to `"fp-<name>"`).
    * `POST /ingest/<stream>` — `SootDeviceProtocol.Test.Ingest`.

  `ingest/1` returns the ingest agent for `Ingest.accepted/1` and
  friends; `enrolled/1` the device ids enrolled so far and `devices/1`
  their full identities; `put_bundle/2` and `put_streams/2` publish a
  new bundle.
  """

  @behaviour Plug
  import Plug.Conn

  alias SootDeviceProtocol.Identity
  alias SootDeviceProtocol.Test.{Ingest, PKI}

  @contract_path "/.well-known/soot/contract"

  @type t :: pid()

  @doc """
  Start the backend.

    * `:ca` (required) — from `SootDeviceProtocol.Test.PKI.build_ca/1`.
    * `:bundle` — options for `PKI.build_bundle/2`: `:commands`,
      `:actions`, `:shadow`, `:topics`, `:broker`, `:streams`, ...
    * `:streams` — shorthand for `bundle: [streams: ...]`.
    * `:tenant_id` — the tenant every device is enrolled into (default:
      a random UUID).
    * `:token` — the only enrollment token accepted (default: any).
  """
  @spec start(keyword()) :: {:ok, t()}
  def start(opts) do
    ca = Keyword.fetch!(opts, :ca)
    {:ok, ingest} = Ingest.start()

    bundle_opts =
      opts
      |> Keyword.get(:bundle, [])
      |> Keyword.put_new(:streams, Keyword.get(opts, :streams, []))

    Agent.start_link(fn ->
      %{
        ca: ca,
        token: Keyword.get(opts, :token),
        tenant_id: Keyword.get_lazy(opts, :tenant_id, &PKI.uuid/0),
        ingest: ingest,
        enrolled: [],
        bundle_opts: bundle_opts,
        bundle: build_bundle(ca, bundle_opts)
      }
    end)
  end

  @doc "The `SootDeviceProtocol.Test.Ingest` agent behind `/ingest`."
  @spec ingest(t()) :: Ingest.t()
  def ingest(backend), do: Agent.get(backend, & &1.ingest)

  @doc "The tenant id devices are enrolled into."
  @spec tenant_id(t()) :: String.t()
  def tenant_id(backend), do: Agent.get(backend, & &1.tenant_id)

  @doc "Device ids enrolled so far, oldest first."
  @spec enrolled(t()) :: [String.t()]
  def enrolled(backend), do: backend |> devices() |> Enum.map(& &1.device_id)

  @doc "The devices enrolled so far, oldest first: `%{device_id:, tenant_id:, serial:}`."
  @spec devices(t()) :: [%{device_id: String.t(), tenant_id: String.t(), serial: String.t()}]
  def devices(backend), do: Agent.get(backend, &Enum.reverse(&1.enrolled))

  @doc "The bundle being served, as `PKI.build_bundle/2` returned it."
  @spec bundle(t()) :: map()
  def bundle(backend), do: Agent.get(backend, & &1.bundle)

  @doc """
  Publish a new bundle: `opts` are merged over the `PKI.build_bundle/2`
  options the current one was built from.
  """
  @spec put_bundle(t(), keyword()) :: :ok
  def put_bundle(backend, opts) do
    Agent.update(backend, fn state ->
      bundle_opts = Keyword.merge(state.bundle_opts, opts)
      %{state | bundle_opts: bundle_opts, bundle: build_bundle(state.ca, bundle_opts)}
    end)
  end

  @doc "Replace the streams of the contract bundle."
  @spec put_streams(t(), [map()]) :: :ok
  def put_streams(backend, streams), do: put_bundle(backend, streams: streams)

  defp build_bundle(ca, opts) do
    streams =
      opts
      |> Keyword.get(:streams, [])
      |> Enum.map(&Map.put_new(&1, :fingerprint, "fp-#{&1.name}"))

    PKI.build_bundle(Keyword.get(opts, :signing_ca, ca), Keyword.put(opts, :streams, streams))
  end

  # ─── Plug ───────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    _ = Keyword.fetch!(opts, :backend)
    opts
  end

  @impl true
  def call(conn, opts), do: route(conn, Keyword.fetch!(opts, :backend))

  defp route(%Plug.Conn{method: "POST", request_path: "/enroll"} = conn, backend) do
    {:ok, body, conn} = read_body(conn)
    state = Agent.get(backend, & &1)

    case Jason.decode(body) do
      {:ok, %{"token" => token, "csr_pem" => csr_pem}}
      when is_nil(state.token) or token == state.token ->
        ids = %{tenant_id: state.tenant_id, device_id: PKI.uuid()}
        issued = PKI.sign_csr(state.ca, csr_pem, ids)
        serial = serial(conn, length(state.enrolled) + 1)
        device = Map.put(ids, :serial, serial)
        Agent.update(backend, &%{&1 | enrolled: [device | &1.enrolled]})

        json(conn, 200, %{
          certificate_pem: issued.cert_pem,
          chain_pem: issued.cert_pem <> state.ca.cert_pem,
          device_id: ids.device_id,
          tenant_id: ids.tenant_id,
          serial: serial,
          identity_uri: Identity.uri(ids.tenant_id, ids.device_id),
          state: "operational"
        })

      {:ok, %{"token" => _}} ->
        json(conn, 403, %{error: "invalid_token"})

      _ ->
        json(conn, 400, %{error: "invalid_request"})
    end
  end

  defp route(%Plug.Conn{method: "GET", request_path: @contract_path} = conn, backend) do
    manifest = Agent.get(backend, & &1.bundle.manifest_json)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, manifest)
  end

  defp route(
         %Plug.Conn{method: "GET", request_path: @contract_path <> "/" <> rest} = conn,
         backend
       ) do
    assets = Agent.get(backend, & &1.bundle.assets)

    with [_fingerprint, path] <- String.split(rest, "/", parts: 2),
         {:ok, body} <- Map.fetch(assets, path) do
      conn
      |> put_resp_content_type("application/octet-stream")
      |> send_resp(200, body)
    else
      _ -> send_resp(conn, 404, "")
    end
  end

  defp route(%Plug.Conn{method: "POST", request_path: "/ingest/" <> _} = conn, backend) do
    Ingest.call(conn, Ingest.init(agent: ingest(backend)))
  end

  defp route(conn, _backend), do: send_resp(conn, 404, "")

  # The real backend knows the serial from its device row, found through
  # the bootstrap certificate. Here it is that certificate's common name
  # when the HTTP client passed it on (`Test.PlugHTTP` does).
  defp serial(conn, n) do
    with pem when is_binary(pem) <- conn.private[:soot_client_cert_pem],
         {:ok, cert} <- X509.Certificate.from_pem(pem),
         [cn | _] <- X509.RDNSequence.get_attr(X509.Certificate.subject(cert), :commonName) do
      cn
    else
      _ -> "TEST-SERIAL-#{n}"
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
