defmodule SootDeviceProtocol.MQTT.Transport.EMQTT do
  @moduledoc """
  Production MQTT 5 transport over the `:emqtt` Erlang client, connecting
  over TLS as the enrolled device.

  `:emqtt` is an optional dependency: add `{:emqtt, "~> 1.16"}` to the
  application's deps. Without it `connect/2` returns
  `{:error, :emqtt_not_available}`.

  ## Options

      [
        host: "broker.example.com",
        port: 8883,
        trust_pems: [File.read!("/etc/soot/trust.pem")],
        storage: storage
      ]

    * `:host` (required) — broker host name or IP address.
    * `:port` — default `8883` (`1883` with `tls: false`).
    * `:trust_pems` — CA certificates the broker's chain must lead to.
      Required for TLS.
    * `:storage` — the `SootDeviceProtocol.Storage` binding enrollment
      writes the operational identity to. The certificate and key are
      read from it on every connect and handed to `:ssl` in memory (as
      DER); nothing is written to disk. Before the device is enrolled
      `connect/2` returns `{:error, :not_enrolled}`.
      `SootDeviceProtocol.Supervisor` fills this in.
    * `:cert_pem` / `:key_pem` — a fixed client identity, instead of the
      one in `:storage`.
    * `:client_id` — MQTT client id. Defaults to the enrolled device id.
    * `:tls` — `false` connects without TLS (and without a client
      certificate). Only for a broker on a trusted local link.
    * `:keepalive` — seconds, default 60.
    * `:connect_timeout` — seconds, default 10.
    * `:emqtt` — keyword of further `:emqtt.start_link/1` options,
      merged last. `ssl_opts` given here are merged over the generated
      ones, except those that decide what is verified (`:verify`,
      `:verify_fun`, `:server_name_indication`,
      `:customize_hostname_check`), which are ignored.

  The broker is verified as described in `SootDeviceProtocol.TLS`: chain
  and host name, with no way to switch it off short of `tls: false`.

  ## Renewed certificates

  The identity is read at connect time, so a reconnect always presents
  the certificate currently in storage. `stale?/1` reports whether the
  stored certificate differs from the one the live connection was made
  with; `SootDeviceProtocol.MQTT.Client` polls it and reconnects when it
  does.
  """

  @behaviour SootDeviceProtocol.MQTT.Transport

  # :emqtt is optional; without it this module still compiles (and
  # `connect/2` returns `{:error, :emqtt_not_available}`).
  @compile {:no_warn_undefined, :emqtt}

  alias SootDeviceProtocol.{Enrollment, TLS}
  alias SootDeviceProtocol.MQTT.Message

  defstruct [:pid, :storage, :identity]

  @type t :: %__MODULE__{pid: pid(), storage: term(), identity: binary() | nil}

  @impl true
  def connect(opts, owner) when is_pid(owner) do
    if Code.ensure_loaded?(:emqtt) do
      with {:ok, emqtt_opts, identity} <- emqtt_options(opts) do
        do_connect(emqtt_opts, owner, Keyword.get(opts, :storage), identity)
      end
    else
      {:error, :emqtt_not_available}
    end
  end

  @doc """
  The `:emqtt.start_link/1` options for `opts`, and the fingerprint of
  the client certificate they present (`nil` without one).
  """
  @spec emqtt_options(keyword()) :: {:ok, keyword(), binary() | nil} | {:error, term()}
  def emqtt_options(opts) do
    with {:ok, host} <- fetch_host(opts),
         {:ok, identity} <- identity(opts),
         {:ok, tls} <- tls_options(host, identity, opts) do
      {extra, opts} = Keyword.pop(opts, :emqtt, [])
      {extra_ssl, extra} = Keyword.pop(extra, :ssl_opts, [])
      tls? = Keyword.get(opts, :tls, true)

      base =
        [
          host: to_charlist(host),
          port: Keyword.get(opts, :port, if(tls?, do: 8883, else: 1883)),
          proto_ver: :v5,
          keepalive: Keyword.get(opts, :keepalive, 60),
          connect_timeout: Keyword.get(opts, :connect_timeout, 10),
          # Reconnecting is the client's job: it has to re-read the
          # identity and restore subscriptions.
          reconnect: 0
        ] ++
          client_id(opts, identity) ++
          if(tls?, do: [ssl: true, ssl_opts: Keyword.merge(tls, tunable(extra_ssl))], else: [])

      {:ok, Keyword.merge(base, extra), identity[:cert_pem] && TLS.fingerprint(identity.cert_pem)}
    end
  end

  # Extra ssl options may tune the connection (ciphers, versions,
  # depth), not what is verified.
  @verification [:verify, :verify_fun, :server_name_indication, :customize_hostname_check]

  defp tunable(ssl_opts), do: Keyword.drop(ssl_opts, @verification)

  defp fetch_host(opts) do
    case Keyword.get(opts, :host) do
      host when is_binary(host) and host != "" -> {:ok, host}
      host when is_list(host) and host != [] -> {:ok, List.to_string(host)}
      _ -> {:error, :missing_mqtt_host}
    end
  end

  defp identity(opts) do
    cert_pem = Keyword.get(opts, :cert_pem)
    key_pem = Keyword.get(opts, :key_pem)
    storage = Keyword.get(opts, :storage)

    cond do
      is_binary(cert_pem) and is_binary(key_pem) ->
        {:ok, %{cert_pem: cert_pem, key_pem: key_pem, device_id: nil}}

      Keyword.get(opts, :tls, true) == false or is_nil(storage) ->
        {:ok, %{}}

      true ->
        case Enrollment.read_identity(storage) do
          {:ok, identity} -> {:ok, identity}
          :error -> {:error, :not_enrolled}
        end
    end
  end

  defp tls_options(host, identity, opts) do
    if Keyword.get(opts, :tls, true) do
      {:ok,
       TLS.client_opts(host,
         cert_pem: identity[:cert_pem],
         key_pem: identity[:key_pem],
         trust_pems: Keyword.get(opts, :trust_pems, [])
       )}
    else
      {:ok, []}
    end
  rescue
    error in ArgumentError -> {:error, {:tls_options, Exception.message(error)}}
  end

  defp client_id(opts, identity) do
    case Keyword.get(opts, :client_id) || identity[:device_id] do
      nil -> []
      id -> [clientid: id]
    end
  end

  defp do_connect(emqtt_opts, owner, storage, identity) do
    handler = %{
      publish: fn props -> send(owner, {:soot_mqtt_msg, from_emqtt(props)}) end,
      # Runs in the emqtt process, whenever it terminates (including
      # after our own disconnect/1); the pid lets the owner tell a
      # replaced connection from the live one.
      disconnected: fn reason -> send(owner, {:soot_mqtt_disconnect, self(), reason}) end
    }

    # emqtt links to the caller and exits when the connect fails or the
    # connection is lost; the owner (which traps exits) sees that as
    # `{:EXIT, pid, reason}`.
    with {:ok, pid} <- :emqtt.start_link(Keyword.put(emqtt_opts, :msg_handler, handler)),
         {:ok, _props} <- safe(fn -> :emqtt.connect(pid) end) do
      {:ok, %__MODULE__{pid: pid, storage: storage, identity: identity}}
    end
  end

  @impl true
  def stale?(%__MODULE__{storage: nil}), do: false
  def stale?(%__MODULE__{identity: nil}), do: false

  def stale?(%__MODULE__{storage: storage, identity: identity}) do
    case Enrollment.read_identity(storage) do
      {:ok, %{cert_pem: cert_pem}} -> TLS.fingerprint(cert_pem) != identity
      :error -> false
    end
  end

  @impl true
  def publish(%__MODULE__{pid: pid}, %Message{} = msg) do
    props = build_props(msg)
    qos = msg.qos || 0
    retain = msg.retain || false

    safe(fn ->
      :emqtt.publish(pid, msg.topic, props, msg.payload, [{:qos, qos}, {:retain, retain}])
    end)
    |> normalise()
  end

  @impl true
  def subscribe(%__MODULE__{pid: pid}, filter, qos) do
    case safe(fn -> :emqtt.subscribe(pid, %{}, [{filter, [{:qos, qos}]}]) end) do
      {:ok, _props, _reasons} -> :ok
      {:error, _} = err -> err
    end
  end

  @impl true
  def unsubscribe(%__MODULE__{pid: pid}, filter) do
    case safe(fn -> :emqtt.unsubscribe(pid, %{}, [filter]) end) do
      {:ok, _props, _reasons} -> :ok
      {:error, _} = err -> err
    end
  end

  @impl true
  def disconnect(%__MODULE__{pid: pid}) do
    _ = safe(fn -> :emqtt.disconnect(pid) end)
    :ok
  end

  # ─── helpers ──────────────────────────────────────────────────────────

  # The emqtt process is gone as soon as the connection is; a call into
  # it then exits.
  defp safe(fun) do
    fun.()
  catch
    :exit, reason -> {:error, {:not_connected, reason}}
  end

  defp build_props(%Message{} = msg) do
    %{}
    |> maybe_put(:"Content-Type", msg.content_type)
    |> maybe_put(:"Response-Topic", msg.response_topic)
    |> maybe_put(:"Correlation-Data", msg.correlation_data)
    |> maybe_put(:"User-Property", flatten_user_props(msg.user_properties))
  end

  defp maybe_put(map, _, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp flatten_user_props(nil), do: nil
  defp flatten_user_props([]), do: nil
  defp flatten_user_props(list) when is_list(list), do: list
  defp flatten_user_props(map) when is_map(map), do: Enum.to_list(map)

  defp from_emqtt(%{topic: topic, payload: payload} = msg) do
    properties = Map.get(msg, :properties, %{})

    %Message{
      topic: to_string(topic),
      payload: payload,
      qos: Map.get(msg, :qos),
      retain: Map.get(msg, :retain),
      content_type: Map.get(properties, :"Content-Type"),
      response_topic: Map.get(properties, :"Response-Topic"),
      correlation_data: Map.get(properties, :"Correlation-Data"),
      user_properties: Map.get(properties, :"User-Property", [])
    }
  end

  defp normalise(:ok), do: :ok
  defp normalise({:ok, _}), do: :ok
  defp normalise({:error, _} = err), do: err
end
