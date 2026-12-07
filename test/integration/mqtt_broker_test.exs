defmodule SootDeviceProtocol.Integration.MQTTBrokerTest do
  @moduledoc """
  The MQTT stack against a real broker that requires client
  certificates: Mosquitto in a throwaway Docker container, configured
  with `require_certificate true` and a test CA generated for the run.

  Excluded by default (needs Docker). To run it:

      mix test --only mqtt_broker

  The test starts the container on a free local port and removes it
  afterwards. `MOSQUITTO_IMAGE` overrides the image.
  """
  use ExUnit.Case, async: false

  alias SootDeviceProtocol.{Commands, Enrollment, MQTT, Shadow, Storage}
  alias SootDeviceProtocol.MQTT.Transport.EMQTT
  alias SootDeviceProtocol.Test.PKI

  @moduletag :mqtt_broker
  @moduletag timeout: 120_000

  @image System.get_env("MOSQUITTO_IMAGE", "eclipse-mosquitto:2.0")
  @serial "ACME-EU-WIDGET-0001-000001"
  @shadow "tenants/acme/devices/#{@serial}/shadow"
  @cmd "tenants/acme/devices/#{@serial}/cmd/ping"

  setup_all do
    ca = PKI.build_ca("/CN=MQTT Test CA")
    # Issued for the name only: connecting by IP must fail the host check.
    server = PKI.issue(ca, "/CN=localhost", san: ["localhost"])

    dir = Path.join(System.tmp_dir!(), "soot-mqtt-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "ca.pem"), ca.cert_pem)
    File.write!(Path.join(dir, "server.pem"), server.cert_pem)
    File.write!(Path.join(dir, "server.key"), server.key_pem)

    File.write!(Path.join(dir, "mosquitto.conf"), """
    listener 8883
    cafile /mosquitto/config/ca.pem
    certfile /mosquitto/config/server.pem
    keyfile /mosquitto/config/server.key
    require_certificate true
    use_identity_as_username true
    allow_anonymous false
    """)

    # The broker runs as an unprivileged user inside the container.
    File.chmod!(dir, 0o755)
    for file <- File.ls!(dir), do: File.chmod!(Path.join(dir, file), 0o644)

    port = free_port()
    name = "soot-mqtt-test-#{port}"

    {_, 0} =
      System.cmd(
        "docker",
        ~w(run -d --name #{name} -p 127.0.0.1:#{port}:8883) ++
          ["-v", "#{dir}:/mosquitto/config:ro", @image],
        stderr_to_stdout: true
      )

    on_exit(fn ->
      System.cmd("docker", ["rm", "-f", name], stderr_to_stdout: true)
      File.rm_rf!(dir)
    end)

    await_port(port)
    %{ca: ca, port: port, container: name}
  end

  setup ctx do
    {:ok, storage} = Storage.Memory.open()
    enroll(storage, ctx.ca, @serial)
    %{storage: storage}
  end

  defp enroll(storage, ca, serial) do
    identity = PKI.issue(ca, "/CN=#{serial}")
    :ok = Storage.put(storage, :operational_cert_pem, identity.cert_pem)
    :ok = Storage.put(storage, :operational_key_pem, identity.key_pem)
    :ok = Storage.put(storage, :operational_chain_pem, ca.cert_pem)
    :ok = Storage.put(storage, :device_id, serial)
    identity
  end

  defp transport_opts(ctx, extra \\ []) do
    Keyword.merge(
      [host: "localhost", port: ctx.port, trust_pems: [ctx.ca.cert_pem], storage: ctx.storage],
      extra
    )
  end

  defp start_client(ctx, extra \\ [], client_opts \\ []) do
    start_supervised!(
      {MQTT.Client,
       [
         transport_opts: transport_opts(ctx, extra),
         initial_backoff_ms: 100,
         max_backoff_ms: 500,
         name: nil
       ] ++ client_opts},
      id: make_ref()
    )
  end

  # A second connection standing in for the backend.
  defp backend(ctx) do
    {:ok, storage} = Storage.Memory.open()
    enroll(storage, ctx.ca, "backend-#{System.unique_integer([:positive])}")
    start_client(%{ctx | storage: storage})
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp await_port(port, attempts \\ 100) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [], 200) do
      {:ok, socket} ->
        :gen_tcp.close(socket)

      {:error, _} when attempts > 0 ->
        Process.sleep(100)
        await_port(port, attempts - 1)
    end
  end

  defp await(fun, attempts \\ 200) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met in time")
      true -> Process.sleep(50) && await(fun, attempts - 1)
    end
  end

  describe "authentication" do
    test "connects with the enrolled certificate read from storage", ctx do
      client = start_client(ctx)
      assert MQTT.Client.connected?(client)

      me = self()
      :ok = MQTT.Client.subscribe(client, "echo/#", 1, &send(me, {:echo, &1.topic, &1.payload}))
      :ok = MQTT.Client.publish(client, "echo/a", "hello", qos: 1)
      assert_receive {:echo, "echo/a", "hello"}, 5_000
    end

    test "the broker refuses a connection without a client certificate", ctx do
      opts = ctx |> transport_opts() |> Keyword.delete(:storage)
      Process.flag(:trap_exit, true)
      assert {:error, _reason} = EMQTT.connect(opts, self())
    end

    test "an unenrolled device does not connect, and does once it is enrolled", ctx do
      {:ok, storage} = Storage.Memory.open()
      client = start_client(%{ctx | storage: storage})
      refute MQTT.Client.connected?(client)

      enroll(storage, ctx.ca, "late-device")
      await(fn -> MQTT.Client.connected?(client) end)
    end

    test "a broker certificate for another host name is refused", ctx do
      Process.flag(:trap_exit, true)

      assert {:error, reason} =
               EMQTT.connect(transport_opts(ctx, host: "127.0.0.1"), self())

      assert inspect(reason) =~ "hostname_check_failed"
    end

    test "a broker signed by an unknown CA is refused", ctx do
      Process.flag(:trap_exit, true)
      other = PKI.build_ca("/CN=Someone Else")

      assert {:error, reason} =
               EMQTT.connect(transport_opts(ctx, trust_pems: [other.cert_pem]), self())

      assert inspect(reason) =~ "unknown_ca" or inspect(reason) =~ "bad_cert"
    end

    test "a renewed certificate in storage is picked up", ctx do
      client = start_client(ctx, [], stale_check_ms: 100)
      before = :sys.get_state(client).transport
      assert :connected = MQTT.Client.watch(client)

      renewed = enroll(ctx.storage, ctx.ca, @serial)

      assert_receive {:soot_mqtt, ^client, :disconnected}, 5_000
      assert_receive {:soot_mqtt, ^client, :connected}, 5_000

      now = :sys.get_state(client).transport
      assert now.pid != before.pid
      assert now.identity != before.identity
      assert now.identity == SootDeviceProtocol.TLS.fingerprint(renewed.cert_pem)
      assert :ok = MQTT.Client.publish(client, "echo/renewed", "x", qos: 1)
    end
  end

  describe "a supervised device" do
    setup ctx do
      me = self()

      start_supervised!(
        {SootDeviceProtocol.Supervisor,
         name: nil,
         storage: ctx.storage,
         enrollment: [enroll_url: "https://unused.invalid/enroll", name: nil],
         mqtt: [
           name: :broker_test_mqtt,
           transport_opts: Keyword.delete(transport_opts(ctx), :storage),
           initial_backoff_ms: 100,
           max_backoff_ms: 500
         ],
         shadow: [
           name: :broker_test_shadow,
           base_topic: @shadow,
           mqtt_client: :broker_test_mqtt,
           retain: true,
           handlers: %{
             "led" => fn value, _meta ->
               send(me, {:led, value})
               :ok
             end
           }
         ],
         commands: [
           name: :broker_test_commands,
           mqtt_client: :broker_test_mqtt,
           commands: [
             %{
               name: "ping",
               topic: @cmd,
               payload_format: :binary,
               qos: 1,
               handler: fn payload, _meta -> {:reply, "pong:" <> payload} end
             }
           ]
         ]}
      )

      :ok
    end

    test "shadow and commands work, and survive the broker going away", ctx do
      assert {:ok, %{device_id: @serial}} = Enrollment.read_identity(ctx.storage)
      assert MQTT.Client.connected?(:broker_test_mqtt)
      me = self()

      # ── before the outage ──
      backend = backend(ctx)

      :ok =
        MQTT.Client.subscribe(backend, @shadow <> "/reported", 1, &send(me, {:reported, &1}))

      :ok = MQTT.Client.subscribe(backend, "replies/#", 1, &send(me, {:reply, &1.payload}))

      :ok = MQTT.Client.publish(backend, @shadow <> "/desired", ~s({"led":"on"}), qos: 1)
      assert_receive {:led, "on"}, 5_000
      assert_receive {:reported, %{payload: payload}}, 5_000
      assert Jason.decode!(payload) == %{"led" => "on"}

      :ok =
        MQTT.Client.publish(backend, @cmd, "1",
          qos: 1,
          response_topic: "replies/1",
          correlation_data: "c1"
        )

      assert_receive {:reply, "pong:1"}, 5_000

      # ── kill every broker connection ──
      assert :connected = MQTT.Client.watch(:broker_test_mqtt)
      device = Process.whereis(:broker_test_mqtt)
      {_, 0} = System.cmd("docker", ["restart", "-t", "1", ctx.container])

      assert_receive {:soot_mqtt, ^device, :disconnected}, 15_000

      # a reported value set around the outage is persisted, not lost
      assert {:ok, _} = Shadow.Sync.report(:broker_test_shadow, "uptime", 42)

      assert_receive {:soot_mqtt, ^device, :connected}, 30_000

      # ── after: the reported state was published again (retained on a
      # broker that started empty), subscriptions were restored ──
      await(fn -> MQTT.Client.connected?(backend) end)
      :ok = MQTT.Client.subscribe(backend, @shadow <> "/reported", 1, &send(me, {:again, &1}))
      assert_receive {:again, %{payload: payload}}, 10_000
      assert Jason.decode!(payload) == %{"led" => "on", "uptime" => 42}

      :ok = MQTT.Client.publish(backend, @shadow <> "/desired", ~s({"led":"off"}), qos: 1)
      assert_receive {:led, "off"}, 5_000

      :ok =
        MQTT.Client.publish(backend, @cmd, "2",
          qos: 1,
          response_topic: "replies/2",
          correlation_data: "c2"
        )

      assert_receive {:reply, "pong:2"}, 5_000
      assert Commands.Dispatcher.list(:broker_test_commands) == ["ping"]
    end
  end
end
