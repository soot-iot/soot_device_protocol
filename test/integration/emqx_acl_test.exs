defmodule SootDeviceProtocol.Integration.EmqxAclTest do
  @moduledoc """
  A whole device against a real EMQX that authenticates and authorizes
  the way a Soot backend's broker does, deny by default.

  What is real:

    * the broker: EMQX in a throwaway Docker container, with a TLS
      listener that requires a client certificate;
    * its authorization rules: `AshMqtt.BrokerConfig.EMQX.render/2`
      (with `identity: :certificate`) for the resources below, pushed
      with `AshMqtt.BrokerConfig.EMQX.Api.push/2`;
    * its authenticator: `AshMqtt.BrokerConfig.EMQX.Auth.authenticator/1`,
      the HTTP authenticator that binds client id and username to the
      client certificate, pushed with `Api.push_authenticator/2`;
    * the backend's MQTT side: `AshMqtt.Runtime` (`send_command/6`,
      `Listener`, `ShadowListener`) connected as a backend user;
    * the device: `SootDeviceProtocol.Supervisor`, which enrolls, fetches
      the contract, takes the broker address, its topics and formats
      from it and connects with the identity enrollment gave it.

  What is stood in for:

    * enrollment and the contract endpoint are
      `SootDeviceProtocol.Test.Backend` (in-process), whose bundle is
      built from the same `ash_mqtt` declarations;
    * the endpoint the authenticator calls is `AuthEndpoint` below, an
      implementation of the request/answer contract of
      `SootCore.Plug.BrokerAuth` (allow only when the certificate's
      common name is the client id of an enrolled device and the
      username is its tenant; ignore when there is no certificate), not
      that plug itself.

  Excluded by default (needs Docker). To run it:

      mix test --only emqx

  The test starts the container on free local ports and removes it
  afterwards. `EMQX_IMAGE` overrides the image. The broker reaches the
  authentication endpoint on the host as `host.docker.internal`
  (`EMQX_AUTH_HOST` overrides that name).
  """
  use ExUnit.Case, async: false

  alias AshMqtt.BrokerConfig
  alias AshMqtt.BrokerConfig.EMQX.{Api, Auth}
  alias AshMqtt.Runtime

  alias SootDeviceProtocol.{
    Actions,
    Commands,
    Contract,
    Enrollment,
    MQTT,
    Shadow,
    Storage,
    Topics
  }

  alias SootDeviceProtocol.MQTT.Transport.EMQTT
  alias SootDeviceProtocol.Test.{Backend, PKI, PlugHTTP}

  @moduletag :emqx
  @moduletag timeout: 180_000

  @image System.get_env("EMQX_IMAGE", "emqx/emqx:6.3.3")
  @auth_host System.get_env("EMQX_AUTH_HOST", "host.docker.internal")
  @api_key "soot_device_test"
  @api_secret "soot_device_test_secret"
  @backend_user "backend"
  @backend_password "backend-secret"
  @auth_secret "broker-auth-secret-0123456789abcdef0123456789abcdef"

  @prefix "tenants/:tenant_id/devices/:device_id"

  # ─── the backend's declarations ─────────────────────────────────────

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered?(true)
    end
  end

  defmodule Device do
    @moduledoc false
    use Ash.Resource,
      domain: SootDeviceProtocol.Integration.EmqxAclTest.Domain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshMqtt.Resource]

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read])

      # Served by the backend; a device calls it.
      action :claim_config, :map do
        argument(:tenant_id, :string, allow_nil?: false)
        argument(:device_id, :string, allow_nil?: false)
        argument(:slot, :integer, allow_nil?: false)

        run(fn input, _context ->
          args = input.arguments
          {:ok, %{device_id: args.device_id, slot: args.slot, config: "cfg-#{args.slot}"}}
        end)
      end

      action :report_fault, :map do
        argument(:device_id, :string, allow_nil?: false)
        argument(:code, :integer, allow_nil?: false)

        run(fn input, _context ->
          if pid = Process.whereis(:emqx_acl_test) do
            send(pid, {:fault, input.arguments.device_id, input.arguments.code})
          end

          {:ok, %{}}
        end)
      end
    end

    mqtt do
      qos(1)
      payload_format(:json)
      acl(:device_owned)

      # Handled by the device; the backend sends them.
      command(:ping,
        topic: "tenants/:tenant_id/devices/:device_id/cmd/ping",
        reply: true,
        timeout: 5_000
      )

      command(:reboot,
        topic: "tenants/:tenant_id/devices/:device_id/cmd/reboot",
        payload_format: :empty
      )

      action(:claim_config,
        topic: "tenants/:tenant_id/devices/:device_id/actions/claim_config",
        reply: true,
        timeout: 5_000
      )

      action(:report_fault,
        topic: "tenants/:tenant_id/devices/:device_id/actions/report_fault"
      )

      # Plain topics, by direction from the device's side.
      topic("tenants/:tenant_id/devices/:device_id/events",
        as: :events,
        direction: :outbound,
        qos: 1
      )

      topic("tenants/:tenant_id/devices/:device_id/notices",
        as: :notices,
        direction: :inbound
      )

      topic("tenants/:tenant_id/announcements",
        as: :announcements,
        direction: :inbound,
        acl: :tenant_isolated,
        payload_format: :opaque
      )
    end
  end

  defmodule DeviceShadow do
    @moduledoc false
    use Ash.Resource,
      domain: SootDeviceProtocol.Integration.EmqxAclTest.Domain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshMqtt.Shadow]

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read])
    end

    mqtt_shadow do
      base("tenants/:tenant_id/devices/:device_id/shadow")
      as(:device_shadow)
      qos(1)
      retain(true)
      payload_format(:json)
      desired_attributes([:led, :sample_rate])
      reported_attributes([:led, :sample_rate, :uptime_s])
    end
  end

  defmodule Store do
    @moduledoc "Shadow state of the backend, in an Agent."
    @behaviour AshMqtt.Shadow.Store

    def start_link(_opts), do: Agent.start_link(fn -> %{} end, name: __MODULE__)
    def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

    def put_desired(device_id, desired),
      do:
        Agent.update(
          __MODULE__,
          &Map.put(&1, device_id, %{state(&1, device_id) | desired: desired})
        )

    def reported(device_id), do: Agent.get(__MODULE__, &state(&1, device_id).reported)

    @impl true
    def fetch(_resource, %{device_id: device_id}),
      do: {:ok, Agent.get(__MODULE__, &state(&1, device_id))}

    @impl true
    def put_reported(_resource, %{device_id: device_id}, reported) do
      Agent.get_and_update(__MODULE__, fn states ->
        state = %{state(states, device_id) | reported: reported}
        {{:ok, state}, Map.put(states, device_id, state)}
      end)
    end

    defp state(states, device_id), do: Map.get(states, device_id, %{desired: %{}, reported: %{}})
  end

  defmodule AuthEndpoint do
    @moduledoc """
    The HTTP endpoint EMQX's authenticator calls, with the contract of
    `SootCore.Plug.BrokerAuth`: `POST` of a JSON object with `clientid`,
    `username`, `cert_common_name`, `cert_subject` and `peerhost`,
    authenticated by `authorization: Bearer <secret>`; the answer is
    `{"result": "allow" | "deny" | "ignore"}`.

    `:devices` is a function returning the enrolled devices
    (`%{device_id:, tenant_id:}`), the stand-in for the backend's
    device table.
    """
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def port(server), do: GenServer.call(server, :port)
    def requests(server), do: GenServer.call(server, :requests)

    @impl true
    def init(opts) do
      # All interfaces: the broker calls from inside its container.
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, backlog: 64])
      {:ok, port} = :inet.port(listen)
      server = self()
      spawn_link(fn -> accept(listen, server) end)

      {:ok,
       %{
         port: port,
         secret: Keyword.fetch!(opts, :secret),
         devices: Keyword.fetch!(opts, :devices),
         requests: []
       }}
    end

    @impl true
    def handle_call(:port, _from, state), do: {:reply, state.port, state}
    def handle_call(:requests, _from, state), do: {:reply, Enum.reverse(state.requests), state}

    def handle_call({:request, headers, body}, _from, state) do
      answer =
        if headers["authorization"] == "Bearer " <> state.secret do
          {200, %{result: decide(body, state.devices.())}}
        else
          {401, %{error: "unauthorized"}}
        end

      {:reply, answer,
       %{state | requests: [Map.put(body || %{}, "answer", answer) | state.requests]}}
    end

    defp decide(%{"cert_common_name" => cn, "cert_subject" => subject}, _devices)
         when cn in ["", nil, "undefined"] and subject in ["", nil, "undefined"],
         do: "ignore"

    defp decide(%{"cert_common_name" => cn, "clientid" => cn, "username" => username}, devices) do
      if Enum.any?(devices, &(&1.device_id == cn and &1.tenant_id == username)),
        do: "allow",
        else: "deny"
    end

    defp decide(_body, _devices), do: "deny"

    # HTTP/1.1, just enough for EMQX's client (keep-alive, pipelining).
    defp accept(listen, server) do
      case :gen_tcp.accept(listen) do
        {:ok, socket} ->
          pid = spawn(fn -> serve(socket, server, "") end)
          _ = :gen_tcp.controlling_process(socket, pid)
          accept(listen, server)

        {:error, _} ->
          :ok
      end
    end

    defp serve(socket, server, buffer) do
      with [head, rest] <- String.split(buffer, "\r\n\r\n", parts: 2),
           headers = headers(head),
           length = String.to_integer(Map.get(headers, "content-length", "0")),
           true <- byte_size(rest) >= length do
        <<body::binary-size(^length), rest::binary>> = rest

        {status, answer} =
          GenServer.call(server, {:request, headers, body |> Jason.decode() |> elem(1)})

        json = Jason.encode!(answer)

        :ok =
          :gen_tcp.send(
            socket,
            "HTTP/1.1 #{status} OK\r\ncontent-type: application/json\r\n" <>
              "content-length: #{byte_size(json)}\r\n\r\n" <> json
          )

        serve(socket, server, rest)
      else
        _incomplete ->
          case :gen_tcp.recv(socket, 0, 60_000) do
            {:ok, data} -> serve(socket, server, buffer <> data)
            {:error, _} -> :gen_tcp.close(socket)
          end
      end
    catch
      :exit, _ -> :gen_tcp.close(socket)
    end

    defp headers(head) do
      [_request_line | lines] = String.split(head, "\r\n")

      Map.new(lines, fn line ->
        [name, value] = String.split(line, ":", parts: 2)
        {String.downcase(name), String.trim(value)}
      end)
    end
  end

  # ─── the broker ─────────────────────────────────────────────────────

  setup_all do
    {:ok, _} = Application.ensure_all_started(:ash)
    {:ok, _} = Application.ensure_all_started(:inets)

    ca = PKI.build_ca("/CN=Soot Test Device CA")
    server = PKI.issue(ca, "/CN=localhost", san: ["localhost"])

    # The in-process backend: enrollment, and the contract bundle built
    # from the ash_mqtt declarations above.
    [tls_port, tcp_port, api_port] = free_ports(3)

    {:ok, backend} =
      Backend.start(ca: ca, bundle: bundle_opts(broker: [host: "localhost", port: tls_port]))

    {:ok, auth} =
      GenServer.start(AuthEndpoint,
        secret: @auth_secret,
        devices: fn -> Backend.devices(backend) end
      )

    dir = Path.join(System.tmp_dir!(), "soot-emqx-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "ca.pem"), ca.cert_pem)
    File.write!(Path.join(dir, "server.pem"), server.cert_pem)
    File.write!(Path.join(dir, "server.key"), server.key_pem)
    File.write!(Path.join(dir, "api_keys"), "#{@api_key}:#{@api_secret}:administrator\n")
    # The broker runs as an unprivileged user inside the container.
    File.chmod!(dir, 0o755)
    for file <- File.ls!(dir), do: File.chmod!(Path.join(dir, file), 0o644)

    name = "soot-emqx-test-#{tls_port}"

    env = [
      "EMQX_LOG__CONSOLE__LEVEL=warning",
      # backend users, by password; the HTTP authenticator is pushed in front
      "EMQX_AUTHENTICATION__1__MECHANISM=password_based",
      "EMQX_AUTHENTICATION__1__BACKEND=built_in_database",
      "EMQX_AUTHENTICATION__1__USER_ID_TYPE=username",
      "EMQX_AUTHORIZATION__NO_MATCH=deny",
      "EMQX_API_KEY__BOOTSTRAP_FILE=/pki/api_keys",
      # the listener for devices: a client certificate is required
      "EMQX_LISTENERS__SSL__DEFAULT__BIND=0.0.0.0:8883",
      "EMQX_LISTENERS__SSL__DEFAULT__SSL_OPTIONS__CACERTFILE=/pki/ca.pem",
      "EMQX_LISTENERS__SSL__DEFAULT__SSL_OPTIONS__CERTFILE=/pki/server.pem",
      "EMQX_LISTENERS__SSL__DEFAULT__SSL_OPTIONS__KEYFILE=/pki/server.key",
      "EMQX_LISTENERS__SSL__DEFAULT__SSL_OPTIONS__VERIFY=verify_peer",
      "EMQX_LISTENERS__SSL__DEFAULT__SSL_OPTIONS__FAIL_IF_NO_PEER_CERT=true"
    ]

    args =
      ~w(run -d --name #{name} --add-host host.docker.internal:host-gateway) ++
        ~w(-p 127.0.0.1:#{tls_port}:8883 -p 127.0.0.1:#{tcp_port}:1883) ++
        ~w(-p 127.0.0.1:#{api_port}:18083) ++
        ["-v", "#{dir}:/pki:ro"] ++ Enum.flat_map(env, &["-e", &1]) ++ [@image]

    {_, 0} = System.cmd("docker", args, stderr_to_stdout: true)

    on_exit(fn ->
      System.cmd("docker", ["rm", "-f", name], stderr_to_stdout: true)
      File.rm_rf!(dir)
      GenServer.stop(auth)
    end)

    api = [url: "http://127.0.0.1:#{api_port}", api_key: @api_key, api_secret: @api_secret]
    await_api(api)

    # A backend user, the rules, and the certificate check: the three
    # things `ash_mqtt` gives an operator to load into the broker.
    {:ok, status, _} =
      Api.httpc_request(
        %{
          method: :post,
          path: "/api/v5/authentication/password_based%3Abuilt_in_database/users",
          body: %{user_id: @backend_user, password: @backend_password}
        },
        api
      )

    true = status in [201, 409]

    acl =
      BrokerConfig.EMQX.render([Device, DeviceShadow],
        backend_users: [@backend_user],
        identity: :certificate
      )

    {:ok, _} = Api.push(acl, api)

    authenticator =
      Auth.authenticator(
        url: "http://#{@auth_host}:#{AuthEndpoint.port(auth)}/broker/auth",
        secret: @auth_secret
      )

    {:ok, _} = Api.push_authenticator(authenticator, api)

    backend_opts = [
      host: ~c"127.0.0.1",
      port: tcp_port,
      username: @backend_user,
      password: @backend_password,
      clean_start: true,
      keepalive: 30
    ]

    await_mqtt(backend_opts)

    %{
      ca: ca,
      backend: backend,
      auth: auth,
      tls_port: tls_port,
      tcp_port: tcp_port,
      backend_opts: backend_opts,
      acl: acl
    }
  end

  # The bundle the device gets, from the same declarations the broker
  # rules come from (as soot_contracts builds it).
  defp bundle_opts(extra) do
    actions =
      for action <- BrokerConfig.actions(Device) do
        %{name: action.name, topic: action.topic, reply: action.reply == true, timeout: 5_000}
      end

    topics =
      for topic <- BrokerConfig.topics(Device) do
        %{
          pattern: topic.pattern,
          as: topic.as,
          direction: topic.direction,
          qos: topic.qos || 1,
          retain: topic.retain == true,
          payload_format: topic.payload_format || :json,
          acl: topic.acl || :device_owned
        }
      end

    [
      topics: %{Device => topics},
      commands: %{Device => BrokerConfig.command_descriptors(Device)},
      actions: %{Device => actions},
      shadows: %{
        DeviceShadow => %{
          base: @prefix <> "/shadow",
          desired_attributes: [:led, :sample_rate],
          reported_attributes: [:led, :sample_rate, :uptime_s]
        }
      }
    ] ++ extra
  end

  defp free_ports(count) do
    sockets =
      for _ <- 1..count do
        {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
        socket
      end

    ports = Enum.map(sockets, &(&1 |> :inet.port() |> elem(1)))
    Enum.each(sockets, &:gen_tcp.close/1)
    ports
  end

  defp await_api(api, attempts \\ 240) do
    case Api.httpc_request(%{method: :get, path: "/api/v5/authorization/sources"}, api) do
      {:ok, 200, _} ->
        :ok

      other when attempts == 0 ->
        flunk("EMQX REST API not ready: #{inspect(other)}")

      _ ->
        Process.sleep(250)
        await_api(api, attempts - 1)
    end
  end

  # EMQX opens its listener before it serves MQTT.
  defp await_mqtt(opts, attempts \\ 120) do
    Process.flag(:trap_exit, true)
    probe = [proto_ver: :v5, connect_timeout: 2, clientid: "probe-#{attempts}"] ++ opts

    result =
      with {:ok, pid} <- :emqtt.start_link(probe),
           {:ok, _} <- :emqtt.connect(pid) do
        :emqtt.disconnect(pid)
      end

    receive do
      {:EXIT, _, _} -> :ok
    after
      0 -> :ok
    end

    cond do
      result == :ok -> Process.flag(:trap_exit, false)
      attempts == 0 -> flunk("EMQX does not accept the backend user: #{inspect(result)}")
      true -> Process.sleep(250) && await_mqtt(opts, attempts - 1)
    end
  catch
    :exit, _ when attempts > 0 ->
      Process.sleep(250)
      await_mqtt(opts, attempts - 1)
  end

  defp await(fun, what, attempts \\ 300) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("timed out waiting for #{what}")
      true -> Process.sleep(50) && await(fun, what, attempts - 1)
    end
  end

  # ─── the two sides ──────────────────────────────────────────────────

  setup ctx do
    Process.register(self(), :emqx_acl_test)
    start_supervised!(Store)

    run = System.unique_integer([:positive])
    opts = fn id -> Keyword.put(ctx.backend_opts, :clientid, "backend-#{id}-#{run}") end

    # The backend's MQTT side, as a Soot backend runs it.
    client =
      start_supervised!(
        {Runtime.Client, transport: Runtime.Transport.EMQTT, transport_opts: opts.("client")},
        id: :backend_client
      )

    start_supervised!(
      {Runtime.Listener,
       resources: [Device], transport: Runtime.Transport.EMQTT, transport_opts: opts.("actions")},
      id: :backend_actions
    )

    start_supervised!(
      {Runtime.ShadowListener,
       resources: [DeviceShadow],
       store: Store,
       transport: Runtime.Transport.EMQTT,
       transport_opts: opts.("shadow")},
      id: :backend_shadow
    )

    %{client: client}
  end

  # Boot a device: enroll, fetch the contract, connect. Nothing about
  # MQTT is configured except the trust anchor.
  defp start_device(ctx, opts \\ []) do
    n = System.unique_integer([:positive])

    names =
      Map.new(
        ~w(enrollment mqtt contract shadow commands actions topics)a,
        &{&1, :"emqx_#{&1}_#{n}"}
      )

    {:ok, storage} = Storage.Memory.open()
    bootstrap = PKI.issue(ctx.ca, "/CN=SERIAL-#{n}")
    http = [http_client: PlugHTTP, http_opts: [plug: {Backend, backend: ctx.backend}]]

    start_supervised!(
      {SootDeviceProtocol.Supervisor,
       name: nil,
       storage: storage,
       enrollment:
         [
           name: names.enrollment,
           enroll_url: "https://backend.test/enroll",
           enrollment_token: "token",
           bootstrap_cert: bootstrap.cert_pem,
           bootstrap_key: bootstrap.key_pem,
           trust_pems: [ctx.ca.cert_pem]
         ] ++ http,
       mqtt: [
         name: names.mqtt,
         transport_opts: [trust_pems: [ctx.ca.cert_pem]],
         initial_backoff_ms: 100,
         max_backoff_ms: 500
       ],
       contract_refresh:
         [
           name: names.contract,
           url: "https://backend.test/.well-known/soot/contract",
           trust_pems: [ctx.ca.cert_pem]
         ] ++ http,
       shadow: [name: names.shadow, handlers: Keyword.get(opts, :shadow, %{})],
       commands: [name: names.commands, handlers: Keyword.get(opts, :commands, %{})],
       actions: [name: names.actions],
       topics: [name: names.topics, handlers: Keyword.get(opts, :topics, %{})]},
      id: {:device, n}
    )

    await(fn -> MQTT.Client.connected?(names.mqtt) end, "the device to connect")
    {:ok, identity} = Enrollment.read_identity(storage)

    names
    |> Map.merge(Map.take(identity, [:device_id, :tenant_id]))
    |> Map.put(:storage, storage)
  end

  defp vars(device), do: Map.take(device, [:tenant_id, :device_id])

  defp topic(device, suffix),
    do: "tenants/#{device.tenant_id}/devices/#{device.device_id}/#{suffix}"

  # ─── tests ──────────────────────────────────────────────────────────

  describe "connecting" do
    test "with what enrollment and the contract gave it, and nothing else", ctx do
      device = start_device(ctx)

      assert device.device_id =~ ~r/\A[0-9a-f-]{36}\z/
      assert device.tenant_id == Backend.tenant_id(ctx.backend)

      # the broker checked client id and username against the certificate
      assert request =
               ctx.auth
               |> AuthEndpoint.requests()
               |> Enum.find(&(&1["clientid"] == device.device_id))

      assert request["username"] == device.tenant_id
      assert request["cert_common_name"] == device.device_id
      assert request["cert_subject"] == "CN=#{device.device_id},O=#{device.tenant_id}"
      assert request["answer"] == {200, %{result: "allow"}}

      # and the address came from broker.json
      assert %{endpoint: %{host: "localhost", port: port, tls: true}} =
               :sys.get_state(device.mqtt).transport

      assert port == ctx.tls_port
    end

    test "is refused for an identity that is not the certificate's", ctx do
      device = start_device(ctx)
      other = start_device(ctx)
      Process.flag(:trap_exit, true)

      {:ok, opts, _} =
        EMQTT.emqtt_options(trust_pems: [ctx.ca.cert_pem], storage: device.storage)

      connect = fn claims ->
        with {:ok, pid} <- :emqtt.start_link(Keyword.merge(opts, claims)),
             {:ok, _} <- :emqtt.connect(pid) do
          :emqtt.disconnect(pid)
          :connected
        end
      end

      # itself, again: fine (and takes the session over, so last)
      # another device's client id, with its own certificate
      assert {:error, reason} = connect.(clientid: other.device_id)
      assert inspect(reason) =~ "not_authorized"
      # another tenant
      assert {:error, reason} = connect.(username: PKI.uuid())
      assert inspect(reason) =~ "not_authorized"
      # the backend user's credentials do not help a certificate holder
      assert {:error, reason} = connect.(username: @backend_user, password: @backend_password)
      assert inspect(reason) =~ "not_authorized"

      # without a certificate there is no TLS session at all
      assert {:error, _} =
               connect.(ssl_opts: Keyword.drop(opts[:ssl_opts], [:cert, :key]))

      # and on the plain listener a device is just an unknown user
      plain = [
        host: ~c"127.0.0.1",
        port: ctx.tcp_port,
        proto_ver: :v5,
        clientid: device.device_id,
        username: device.tenant_id
      ]

      assert {:error, reason} =
               with({:ok, pid} <- :emqtt.start_link(plain), do: :emqtt.connect(pid))

      assert inspect(reason) =~ "not_authorized" or inspect(reason) =~ "bad_username"
    end
  end

  describe "commands" do
    test "the device receives a command and answers it", ctx do
      test = self()

      device =
        start_device(ctx,
          commands: %{
            "ping" => fn %{"n" => n}, _meta -> {:reply, %{"pong" => n}} end,
            "reboot" => fn nil, _meta ->
              send(test, :rebooting)
              :ok
            end
          }
        )

      await(fn -> Commands.Dispatcher.list(device.commands) == ["ping", "reboot"] end, "commands")

      assert {:ok, %{"pong" => 7}} =
               Runtime.send_command(ctx.client, Device, :ping, vars(device), %{"n" => 7})

      assert :ok = Runtime.send_command(ctx.client, Device, :reboot, vars(device))
      assert_receive :rebooting, 5_000
    end

    test "a failing handler is an error reply, not a timeout", ctx do
      device = start_device(ctx, commands: %{"ping" => fn _, _ -> {:error, :sensor_offline} end})
      await(fn -> Commands.Dispatcher.list(device.commands) == ["ping"] end, "commands")

      assert {:ok, %{"ok" => false, "error" => "sensor_offline"}} =
               Runtime.send_command(ctx.client, Device, :ping, vars(device), %{"n" => 1})
    end
  end

  describe "shadow" do
    test "desired state reaches the device, reported state the backend", ctx do
      test = self()

      handlers = %{
        "led" => fn value, _meta ->
          send(test, {:led, value})
          :ok
        end
      }

      device = start_device(ctx, shadow: handlers)
      await(fn -> Shadow.Sync.declaration(device.shadow) != nil end, "the shadow")

      :ok = Store.put_desired(device.device_id, %{"led" => "on", "sample_rate" => 5})

      :ok =
        Runtime.ShadowListener.publish_desired(ctx.client, DeviceShadow, vars(device), %{
          "led" => "on",
          "sample_rate" => 5
        })

      assert_receive {:led, "on"}, 5_000

      await(
        fn -> Store.reported(device.device_id) == %{"led" => "on", "sample_rate" => 5} end,
        "the reported state"
      )

      assert {:ok, _} = Shadow.Sync.report(device.shadow, :uptime_s, 42)

      await(
        fn -> Store.reported(device.device_id)["uptime_s"] == 42 end,
        "the reported uptime"
      )

      assert {:error, {:undeclared_attribute, "serial"}} =
               Shadow.Sync.report(device.shadow, :serial, "x")
    end

    test "on connect the device asks for the desired state with get", ctx do
      device = start_device(ctx)
      await(fn -> Shadow.Sync.declaration(device.shadow) != nil end, "the shadow")

      # Desired state the backend holds but has not published (nothing
      # is retained on the desired topic): only a `get` brings it.
      :ok = Store.put_desired(device.device_id, %{"sample_rate" => 30})
      assert Shadow.Sync.current(device.shadow) == %{}

      :ok = MQTT.Client.reconnect(device.mqtt)

      await(
        fn -> Shadow.Sync.current(device.shadow) == %{"sample_rate" => 30} end,
        "the desired state"
      )

      await(
        fn -> Store.reported(device.device_id) == %{"sample_rate" => 30} end,
        "the reported state"
      )
    end
  end

  describe "actions" do
    test "the device calls a backend action and gets its result", ctx do
      device = start_device(ctx)
      await(fn -> Actions.list(device.actions) != [] end, "actions")

      device_id = device.device_id

      assert {:ok, %{"config" => "cfg-3", "slot" => 3, "device_id" => ^device_id}} =
               Actions.call(device.actions, :claim_config, %{slot: 3})

      # the topic, not the payload, says who is calling
      assert {:ok, %{"device_id" => ^device_id}} =
               Actions.call(device.actions, :claim_config, %{slot: 1, device_id: "someone-else"})

      assert {:error, {:action_failed, %{"class" => "invalid"}}} =
               Actions.call(device.actions, :claim_config, %{})

      assert :ok = Actions.call(device.actions, :report_fault, %{code: 7})
      assert_receive {:fault, ^device_id, 7}, 5_000
    end
  end

  describe "another device's topics" do
    test "cannot be subscribed to", ctx do
      device = start_device(ctx)
      other = start_device(ctx)

      for filter <- [
            topic(other, "cmd/ping"),
            topic(other, "shadow/desired"),
            topic(other, "shadow/delta"),
            topic(other, "actions/claim_config/reply/+"),
            "tenants/#{device.tenant_id}/devices/+/cmd/ping",
            "tenants/#",
            "#"
          ] do
        assert {:error, {:subscribe_refused, 0x87}} =
                 MQTT.Client.subscribe(device.mqtt, filter, 1, fn _ -> :ok end),
               "subscribed to #{filter}"
      end

      # its own, for comparison
      assert :ok =
               MQTT.Client.subscribe(device.mqtt, topic(device, "shadow/delta"), 1, fn _ ->
                 :ok
               end)
    end

    test "cannot be published to", ctx do
      test = self()
      device = start_device(ctx)

      other =
        start_device(ctx,
          commands: %{
            "ping" => fn _, _ ->
              send(test, :other_pinged)
              :ok
            end
          }
        )

      await(fn -> Commands.Dispatcher.list(other.commands) == ["ping"] end, "commands")

      :ok =
        Runtime.Client.dispatch(ctx.client, "tenants/#", fn message ->
          send(test, {:seen, message.topic, message.payload})
          :ok
        end)

      # recognisable, whatever else is going on at the broker
      forged = Jason.encode!(%{"n" => 1, "forged_by" => device.device_id})

      refused = [
        # impersonating the other device towards the backend
        topic(other, "shadow/reported"),
        topic(other, "shadow/get"),
        topic(other, "actions/report_fault"),
        topic(other, "cmd/ping/reply/x"),
        # playing the backend towards the other device, or itself
        topic(other, "cmd/ping"),
        topic(other, "shadow/delta"),
        topic(device, "cmd/ping"),
        topic(device, "shadow/delta"),
        # a topic nobody declared
        topic(device, "anything")
      ]

      for topic <- refused do
        assert {:error, {:publish_refused, 0x87}} =
                 MQTT.Client.publish(device.mqtt, topic, forged, qos: 1),
               "published to #{topic}"
      end

      # the retained desired state
      for desired <- [topic(other, "shadow/desired"), topic(device, "shadow/desired")] do
        assert {:error, {:publish_refused, 0x87}} =
                 MQTT.Client.publish(device.mqtt, desired, forged, qos: 1, retain: true)
      end

      # its own outbound topic goes through, and is all the backend saw
      own = topic(device, "shadow/reported")
      assert :ok = MQTT.Client.publish(device.mqtt, own, ~s({"led":"on"}), qos: 1)
      assert_receive {:seen, ^own, ~s({"led":"on"})}, 5_000

      refute_received :other_pinged
      refute_received {:fault, _, _}
      assert Store.reported(other.device_id) == %{}

      # The backend, which sees every topic, saw none of the forged messages.
      refute_received {:seen, _topic, ^forged}
    end
  end

  describe "plain topics" do
    test "the device publishes and subscribes by name, as the bundle declares", ctx do
      test = self()
      to_test = fn tag -> fn payload, meta -> send(test, {tag, payload, meta.topic}) end end

      device =
        start_device(ctx, topics: %{notices: to_test.(:notice), announcements: to_test.(:all)})

      other = start_device(ctx, topics: %{notices: to_test.(:other_notice)})

      subscribed = fn dev ->
        dev.topics |> Topics.list() |> Enum.filter(& &1.subscribed?) |> Enum.map(& &1.name)
      end

      await(fn -> subscribed.(device) == ["announcements", "notices"] end, "device topics")
      await(fn -> subscribed.(other) == ["notices"] end, "the other device's topics")

      assert %{topic: events, direction: :outbound, qos: 1, retain: false} =
               Enum.find(Topics.list(device.topics), &(&1.name == "events"))

      assert events == topic(device, "events")

      :ok =
        Runtime.Client.dispatch(ctx.client, "tenants/+/devices/+/events", fn message ->
          send(test, {:event, message.topic, message.payload, message.content_type})
          :ok
        end)

      # device to backend
      assert :ok = Topics.publish(device.topics, :events, %{"door" => "open"})
      assert_receive {:event, ^events, body, "application/json"}, 5_000
      assert Jason.decode!(body) == %{"door" => "open"}

      # backend to one device
      notices = topic(device, "notices")
      :ok = Runtime.Client.publish(ctx.client, notices, ~s({"text":"hello"}), qos: 1)
      assert_receive {:notice, %{"text" => "hello"}, ^notices}, 5_000
      refute_received {:other_notice, _, _}

      # backend to the tenant; only the device with a handler hears it
      everyone = "tenants/#{device.tenant_id}/announcements"
      :ok = Runtime.Client.publish(ctx.client, everyone, "maintenance at 02:00", qos: 1)
      assert_receive {:all, "maintenance at 02:00", ^everyone}, 5_000

      # the declared direction is enforced on the device ...
      assert {:error, {:not_publishable, :inbound}} = Topics.publish(device.topics, :notices, %{})

      assert {:error, {:not_subscribable, :outbound}} =
               Topics.subscribe(device.topics, :events, to_test.(:x))

      assert {:error, :unknown_topic} = Topics.publish(device.topics, :anything, %{})
      assert {:error, :unknown_topic} = Topics.subscribe(device.topics, :anything, to_test.(:x))

      # ... and by the broker, for a device that goes around it
      assert {:error, {:publish_refused, 0x87}} =
               MQTT.Client.publish(device.mqtt, notices, ~s({"text":"forged"}), qos: 1)

      assert {:error, {:publish_refused, 0x87}} =
               MQTT.Client.publish(device.mqtt, topic(other, "events"), "{}", qos: 1)

      assert {:error, {:subscribe_refused, _}} =
               MQTT.Client.subscribe(device.mqtt, topic(other, "notices"), 1, fn _ -> :ok end)

      assert {:error, {:subscribe_refused, _}} =
               MQTT.Client.subscribe(device.mqtt, events, 1, fn _ -> :ok end)

      refute_received {:notice, %{"text" => "forged"}, _}
      refute_received {:other_notice, _, _}

      # a handler added while running
      assert :ok = Topics.unsubscribe(device.topics, :notices)
      assert :ok = Topics.subscribe(device.topics, :notices, to_test.(:again))
      :ok = Runtime.Client.publish(ctx.client, notices, ~s({"text":"again"}), qos: 1)
      assert_receive {:again, %{"text" => "again"}, ^notices}, 5_000
    end
  end

  test "the rules in force are the generated ones, deny by default", ctx do
    assert ctx.acl =~ "{deny, all}."
    assert ctx.acl =~ ~s({allow, {username, "#{@backend_user}"}, all, ["#"]}.)
    refute Contract.Bundle.broker(bundle(ctx)) == nil
  end

  defp bundle(ctx) do
    built = Backend.bundle(ctx.backend)
    Contract.Bundle.from_manifest(built.manifest, built.assets)
  end
end
