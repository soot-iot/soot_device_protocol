defmodule SootDeviceProtocol.MQTT.Transport.EMQTT do
  @moduledoc """
  Production MQTT 5 transport over the `:emqtt` Erlang client, connecting
  over TLS as the enrolled device.

  `:emqtt` is a dependency of this library, built without its QUIC
  transport and so without a NIF (see `mix.exs`); MQTT runs over TLS on
  TCP.

  `:emqtt` logs every packet it sends and receives at `:debug`, which on
  a device fills the log buffer within minutes. Its log level is
  therefore raised to `:info` before the first connect. To see the
  packets, set `config :soot_device_protocol, emqtt_log_level: :debug`
  (any `:logger` level, or `false` to leave `:emqtt`'s level alone).

  ## Who the device connects as

  The MQTT client id is the device id and the username the tenant id,
  the lower-case UUIDs enrollment stored
  (`SootDeviceProtocol.Identity`). They are not options: the broker
  accepts the pair only when it matches the operational certificate
  the connection presents, and the backend's ACLs are written in terms
  of them. A device without a tenant id (see
  `SootDeviceProtocol.Enrollment`) gets `{:error, :no_tenant_id}`.

  ## Where it connects

  `:host`, `:port` and `:tls` are taken, each on its own, from the
  options when given and otherwise from `broker.json` of the contract
  bundle cached in `:storage`
  (`SootDeviceProtocol.Contract.Bundle.broker/1`). With no host from
  either, `connect/2` returns `{:error, :no_broker}`; the client keeps
  retrying and connects once a bundle that names the broker has been
  fetched.

  ## Options

      [
        trust_pems: [File.read!("/etc/soot/trust.pem")],
        storage: storage
      ]

    * `:storage` — the `SootDeviceProtocol.Storage` binding enrollment
      writes the operational identity to, and the contract refresher
      the bundle. The certificate and key are read from it on every
      connect and handed to `:ssl` in memory (as DER); nothing is
      written to disk. Before the device is enrolled `connect/2`
      returns `{:error, :not_enrolled}`.
      `SootDeviceProtocol.Supervisor` fills this in.
    * `:host` — broker host name or IP address, instead of the
      bundle's.
    * `:port` — instead of the bundle's. Default `8883` (`1883`
      without TLS).
    * `:tls` — `false` connects without TLS and without a client
      certificate (client id and username are still sent). Only for a
      broker on a trusted local link. Default: the bundle's value, or
      `true`.
    * `:trust_pems` — CA certificates the broker's chain must lead to.
      The anchors learned from verified contract bundles
      (`SootDeviceProtocol.Trust`) are added. Required for TLS unless
      there are learned ones.
    * `:cert_pem` / `:key_pem` — a fixed client identity, instead of the
      one in `:storage`. Device id and tenant id are read from the
      certificate.
    * `:keepalive` — seconds, default 60.
    * `:connect_timeout` — seconds, default 10.
    * `:emqtt` — keyword of further `:emqtt.start_link/1` options,
      merged last, except `:clientid` and `:username` when the device
      has an identity. `ssl_opts` given here are merged over the
      generated ones, except those that decide what is verified
      (`:verify`, `:verify_fun`, `:server_name_indication`,
      `:customize_hostname_check`), which are ignored.

  The broker is verified as described in `SootDeviceProtocol.TLS`: chain
  and host name, with no way to switch it off short of `tls: false`.

  ## Renewed certificates, moved brokers

  Identity and broker address are read at connect time, so a reconnect
  always presents the certificate currently in storage and goes to the
  broker the current bundle names. `stale?/1` reports whether either
  differs from what the live connection was made with;
  `SootDeviceProtocol.MQTT.Client` polls it (and checks when told a new
  bundle has arrived) and reconnects when it does.

  ## What the broker refuses

  A broker answers a subscription its ACL denies with a failure reason
  code in the SUBACK. `subscribe/3` returns that as
  `{:error, {:subscribe_refused, code}}`. A QoS 1 or 2 publish it does
  not take (`0x87`, not authorized, for a topic the ACL denies) is
  `{:error, {:publish_refused, code}}`. A refused QoS 0 publish is
  dropped by the broker without a word.
  """

  @behaviour SootDeviceProtocol.MQTT.Transport

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.{Enrollment, Identity, Storage, TLS, Trust}
  alias SootDeviceProtocol.MQTT.Message

  defstruct [:pid, :storage, :identity, :endpoint, :opts]

  @type t :: %__MODULE__{
          pid: pid(),
          storage: term(),
          identity: binary() | nil,
          endpoint: map() | nil,
          opts: keyword()
        }

  @impl true
  def connect(opts, owner) when is_pid(owner) do
    with {:ok, emqtt_opts, identity} <- emqtt_options(opts) do
      quiet_emqtt()
      do_connect(emqtt_opts, owner, opts, identity)
    end
  end

  # See the moduledoc. Setting the level again is cheap, and doing it on
  # every connect means a level changed in the application environment
  # at runtime applies from the next reconnect.
  defp quiet_emqtt do
    case Application.get_env(:soot_device_protocol, :emqtt_log_level, :info) do
      false ->
        :ok

      level ->
        _ = Application.load(:emqtt)
        _ = :logger.set_application_level(:emqtt, level)
        :ok
    end
  end

  @doc """
  The `:emqtt.start_link/1` options for `opts`, and the fingerprint of
  the client certificate they present (`nil` without one).
  """
  @spec emqtt_options(keyword()) :: {:ok, keyword(), binary() | nil} | {:error, term()}
  def emqtt_options(opts) do
    with {:ok, identity} <- identity(opts),
         {:ok, endpoint} <- endpoint(opts),
         {:ok, tls} <- tls_options(endpoint, identity, opts) do
      {extra, opts} = Keyword.pop(opts, :emqtt, [])
      {extra_ssl, extra} = Keyword.pop(extra, :ssl_opts, [])
      ids = ids(identity)

      base =
        [
          host: to_charlist(endpoint.host),
          port: endpoint.port,
          proto_ver: :v5,
          keepalive: Keyword.get(opts, :keepalive, 60),
          connect_timeout: Keyword.get(opts, :connect_timeout, 10),
          # Reconnecting is the client's job: it has to re-read the
          # identity and restore subscriptions.
          reconnect: 0
        ] ++
          ids ++
          if(endpoint.tls,
            do: [ssl: true, ssl_opts: Keyword.merge(tls, tunable(extra_ssl))],
            else: []
          )

      # Who the device is comes from enrollment, never from options.
      extra = if ids == [], do: extra, else: Keyword.drop(extra, [:clientid, :username])

      {:ok, Keyword.merge(base, extra), fingerprint(identity)}
    end
  end

  @doc """
  Where `opts` connect to: `:host`, `:port` and `:tls`, each from the
  options or else from the cached bundle's `broker.json`.
  """
  @spec endpoint(keyword()) ::
          {:ok, %{host: String.t(), port: pos_integer(), tls: boolean()}} | {:error, :no_broker}
  def endpoint(opts) do
    broker = bundle_broker(Keyword.get(opts, :storage)) || %{}

    case host(Keyword.get(opts, :host)) || broker[:host] do
      nil ->
        {:error, :no_broker}

      host ->
        tls = tls?(Keyword.get(opts, :tls), broker)
        {:ok, %{host: host, port: port(Keyword.get(opts, :port), broker, tls), tls: tls}}
    end
  end

  defp tls?(nil, broker), do: Map.get(broker, :tls, true)
  defp tls?(tls, _broker), do: tls != false

  defp port(port, _broker, _tls) when is_integer(port), do: port

  # The bundle's port belongs to the bundle's choice of TLS.
  defp port(_port, %{port: port, tls: tls}, tls) when is_integer(port), do: port
  defp port(_port, _broker, true), do: 8883
  defp port(_port, _broker, false), do: 1883

  defp host(host) when is_binary(host) and host != "", do: host
  defp host(host) when is_list(host) and host != [], do: List.to_string(host)
  defp host(_other), do: nil

  defp bundle_broker(nil), do: nil

  defp bundle_broker(storage) do
    case Storage.get(storage, :contract_bundle) do
      {:ok, %Bundle{} = bundle} -> Bundle.broker(bundle)
      _ -> nil
    end
  end

  # Extra ssl options may tune the connection (ciphers, versions,
  # depth), not what is verified.
  @verification [:verify, :verify_fun, :server_name_indication, :customize_hostname_check]

  defp tunable(ssl_opts), do: Keyword.drop(ssl_opts, @verification)

  defp identity(opts) do
    cert_pem = Keyword.get(opts, :cert_pem)
    key_pem = Keyword.get(opts, :key_pem)

    if is_binary(cert_pem) and is_binary(key_pem),
      do: fixed_identity(cert_pem, key_pem),
      else: stored_identity(Keyword.get(opts, :storage))
  end

  defp fixed_identity(cert_pem, key_pem) do
    case Identity.from_certificate(cert_pem) do
      {:ok, ids} -> {:ok, Map.merge(ids, %{cert_pem: cert_pem, key_pem: key_pem})}
      :error -> {:error, :certificate_without_identity}
    end
  end

  defp stored_identity(nil), do: {:ok, %{}}

  defp stored_identity(storage) do
    case Enrollment.read_identity(storage) do
      {:ok, %{tenant_id: nil}} -> {:error, :no_tenant_id}
      {:ok, identity} -> {:ok, identity}
      :error -> {:error, :not_enrolled}
    end
  end

  defp ids(%{device_id: device_id, tenant_id: tenant_id}),
    do: [clientid: device_id, username: tenant_id]

  defp ids(_anonymous), do: []

  defp fingerprint(%{cert_pem: cert_pem}), do: TLS.fingerprint(cert_pem)
  defp fingerprint(_anonymous), do: nil

  defp tls_options(%{tls: false}, _identity, _opts), do: {:ok, []}

  defp tls_options(%{host: host}, identity, opts) do
    {:ok,
     TLS.client_opts(host,
       cert_pem: identity[:cert_pem],
       key_pem: identity[:key_pem],
       trust_pems: Trust.pems(Keyword.get(opts, :storage), Keyword.get(opts, :trust_pems, []))
     )}
  rescue
    error in ArgumentError -> {:error, {:tls_options, Exception.message(error)}}
  end

  defp do_connect(emqtt_opts, owner, opts, identity) do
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
      {:ok,
       %__MODULE__{
         pid: pid,
         storage: Keyword.get(opts, :storage),
         identity: identity,
         endpoint: endpoint!(opts),
         opts: opts
       }}
    end
  end

  defp endpoint!(opts) do
    {:ok, endpoint} = endpoint(opts)
    endpoint
  end

  @impl true
  def stale?(%__MODULE__{storage: nil}), do: false

  def stale?(%__MODULE__{} = transport),
    do: identity_changed?(transport) or endpoint_changed?(transport)

  defp identity_changed?(%__MODULE__{identity: nil}), do: false

  defp identity_changed?(%__MODULE__{storage: storage, identity: identity}) do
    case Enrollment.read_identity(storage) do
      {:ok, %{cert_pem: cert_pem}} -> TLS.fingerprint(cert_pem) != identity
      :error -> false
    end
  end

  # A new bundle may name another broker. One that names none leaves
  # the connection alone.
  defp endpoint_changed?(%__MODULE__{endpoint: endpoint, opts: opts}) do
    case endpoint(opts) do
      {:ok, current} -> current != endpoint
      {:error, _} -> false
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
      {:ok, _props, reasons} ->
        case Enum.find(List.wrap(reasons), &(is_integer(&1) and &1 >= 0x80)) do
          nil -> :ok
          code -> {:error, {:subscribe_refused, code}}
        end

      {:error, _} = err ->
        err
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

  # The broker's answer to a QoS 1/2 publish. 0x80 and above mean it
  # did not take the message (0x87: its ACL denies the topic).
  defp normalise({:ok, %{reason_code: code}}) when is_integer(code) and code >= 0x80,
    do: {:error, {:publish_refused, code}}

  defp normalise({:ok, _}), do: :ok
  defp normalise({:error, _} = err), do: err
end
