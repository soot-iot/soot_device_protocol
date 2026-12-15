defmodule SootDeviceProtocol.MQTT.ClientTest do
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.MQTT.{Client, Message}
  alias SootDeviceProtocol.MQTT.Transport.Test, as: TestTransport

  setup do
    pid =
      start_supervised!(
        {Client,
         transport: TestTransport,
         transport_opts: [notify: self()],
         initial_backoff_ms: 1,
         max_backoff_ms: 5,
         name: nil}
      )

    assert_receive {:test_transport_connected, transport}
    %{client: pid, transport: transport}
  end

  describe "reconnect" do
    test "a lost connection is re-established and subscriptions are restored", %{
      client: client,
      transport: transport
    } do
      me = self()
      :ok = Client.subscribe(client, "a/+", 1, fn msg -> send(me, {:got, msg.payload}) end)
      :ok = Client.subscribe(client, "b/#", 0, fn msg -> send(me, {:got_b, msg.payload}) end)
      assert :connected = Client.watch(client)

      TestTransport.drop(transport, :broker_gone)

      assert_receive {:soot_mqtt, ^client, :disconnected}
      assert_receive {:test_transport_connected, new_transport}
      assert_receive {:soot_mqtt, ^client, :connected}
      assert new_transport.agent != transport.agent

      assert TestTransport.subscriptions(new_transport) == MapSet.new(["a/+", "b/#"])

      TestTransport.deliver(new_transport, Message.new("a/x", "after"))
      assert_receive {:got, "after"}
    end

    test "starts without a broker, retries with backoff, and makes the recorded subscriptions" do
      attempts = :counters.new(1, [])

      connect = fn ->
        :counters.add(attempts, 1, 1)
        if :counters.get(attempts, 1) < 4, do: {:error, :econnrefused}, else: :ok
      end

      client =
        start_supervised!(
          {Client,
           transport: TestTransport,
           transport_opts: [notify: self(), connect: connect],
           initial_backoff_ms: 1,
           max_backoff_ms: 5,
           name: nil},
          id: :offline
        )

      refute Client.connected?(client)
      assert {:error, :not_connected} = Client.publish(client, "t", "p")
      assert :ok = Client.subscribe(client, "later/+", 1, fn _ -> :ok end)

      assert_receive {:test_transport_connected, transport}, 1_000
      assert :counters.get(attempts, 1) == 4
      assert Client.connected?(client)
      assert TestTransport.subscriptions(transport) == MapSet.new(["later/+"])
    end

    test "reconnect/1 replaces the connection", %{client: client, transport: transport} do
      assert :ok = Client.reconnect(client)
      assert_receive {:test_transport_connected, new_transport}
      assert new_transport.agent != transport.agent
      refute Process.alive?(transport.agent)
    end

    test "an unsubscribed filter is not restored", %{client: client, transport: transport} do
      :ok = Client.subscribe(client, "keep", 0, fn _ -> :ok end)
      :ok = Client.subscribe(client, "gone", 0, fn _ -> :ok end)
      :ok = Client.unsubscribe(client, "gone")
      TestTransport.drop(transport)
      assert_receive {:test_transport_connected, new_transport}
      assert Client.connected?(client)
      assert TestTransport.subscriptions(new_transport) == MapSet.new(["keep"])
    end
  end

  describe "refresh/1" do
    test "connects now when there is no connection" do
      test = self()
      {:ok, gate} = Agent.start_link(fn -> {:error, :no_broker} end)

      client =
        start_supervised!(
          {
            Client,
            # would not retry on its own within the test
            transport: TestTransport,
            transport_opts: [notify: test, connect: fn -> Agent.get(gate, & &1) end],
            initial_backoff_ms: 60_000,
            max_backoff_ms: 60_000,
            name: nil
          },
          id: :waiting
        )

      refute Client.connected?(client)

      Agent.update(gate, fn _ -> :ok end)
      :ok = Client.refresh(client)
      assert_receive {:test_transport_connected, _}
      assert Client.connected?(client)
    end

    test "waiting for a broker address is said once, not on every attempt" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          client =
            start_supervised!(
              {Client,
               transport: TestTransport,
               transport_opts: [connect: fn -> {:error, :no_broker} end],
               initial_backoff_ms: 1,
               max_backoff_ms: 2,
               name: nil},
              id: :no_broker
            )

          Process.sleep(50)
          refute Client.connected?(client)
        end)

      assert [_, _] = String.split(log, "no broker to connect to")
    end

    test "replaces a connection the transport calls stale, and only then" do
      test = self()
      {:ok, stale} = Agent.start_link(fn -> false end)

      client =
        start_supervised!(
          {Client,
           transport: TestTransport,
           transport_opts: [notify: test, stale?: fn -> Agent.get(stale, & &1) end],
           stale_check_ms: nil,
           name: nil},
          id: :stale
        )

      assert_receive {:test_transport_connected, first}
      :ok = Client.subscribe(client, "kept", 1, fn _ -> :ok end)

      :ok = Client.refresh(client)
      assert Client.connected?(client)
      refute_received {:test_transport_connected, _}

      Agent.update(stale, fn _ -> true end)
      :ok = Client.refresh(client)
      assert_receive {:test_transport_connected, second}
      assert second.agent != first.agent
      # The transport reports the connection before the client has
      # subscribed again; a call to the client returns after that.
      assert Client.connected?(client)
      assert TestTransport.subscriptions(second) == MapSet.new(["kept"])
    end
  end

  describe "a subscription the broker refuses" do
    setup do
      client =
        start_supervised!(
          {Client,
           transport: TestTransport,
           transport_opts: [notify: self(), refuse: ["tenants/other/#"]],
           initial_backoff_ms: 1,
           max_backoff_ms: 5,
           name: nil},
          id: :refusing
        )

      assert_receive {:test_transport_connected, transport}
      %{client: client, transport: transport}
    end

    test "is an error, and is not recorded", %{client: client, transport: transport} do
      assert {:error, {:subscribe_refused, 0x87}} =
               Client.subscribe(client, "tenants/other/#", 1, fn _ -> :ok end)

      assert :sys.get_state(client).subscriptions == []
      assert TestTransport.subscriptions(transport) == MapSet.new()
    end

    test "while restoring subscriptions it does not cost the connection", %{client: client} do
      # recorded while the broker still allowed it
      :sys.replace_state(client, fn state ->
        %{
          state
          | subscriptions: [{"tenants/other/#", 1, fn _ -> :ok end}, {"mine", 1, fn _ -> :ok end}]
        }
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Client.reconnect(client)
        end)

      assert_receive {:test_transport_connected, transport}
      assert Client.connected?(client)
      assert TestTransport.subscriptions(transport) == MapSet.new(["mine"])
      assert log =~ "refused the subscription to tenants/other/#"
    end
  end

  test "publish/4 forwards through the transport", %{client: client, transport: transport} do
    Client.publish(client, "tenants/acme/devices/d1/reported", "hello", qos: 1)

    [%Message{topic: "tenants/acme/devices/d1/reported", payload: "hello", qos: 1}] =
      TestTransport.published(transport)
  end

  test "subscribe/4 records the filter and routes inbound messages", %{
    client: client,
    transport: transport
  } do
    me = self()
    handler = fn msg -> send(me, {:got, msg.topic, msg.payload}) end

    :ok = Client.subscribe(client, "tenants/+/devices/+/cmd/reboot", 1, handler)

    assert MapSet.member?(
             TestTransport.subscriptions(transport),
             "tenants/+/devices/+/cmd/reboot"
           )

    TestTransport.deliver(
      transport,
      Message.new("tenants/acme/devices/d1/cmd/reboot", "now")
    )

    assert_receive {:got, "tenants/acme/devices/d1/cmd/reboot", "now"}, 500
  end

  test "two handlers may match the same incoming topic", %{client: client, transport: transport} do
    me = self()
    Client.subscribe(client, "a/+", 0, fn msg -> send(me, {:a, msg.payload}) end)
    Client.subscribe(client, "+/b", 0, fn msg -> send(me, {:b, msg.payload}) end)

    TestTransport.deliver(transport, Message.new("a/b", "hit"))

    assert_receive {:a, "hit"}, 500
    assert_receive {:b, "hit"}, 500
  end

  test "unsubscribe/2 stops the handler from firing", %{client: client, transport: transport} do
    me = self()
    Client.subscribe(client, "drop/me", 0, fn msg -> send(me, {:got, msg.payload}) end)
    :ok = Client.unsubscribe(client, "drop/me")

    assert "drop/me" in TestTransport.unsubscribed(transport)

    TestTransport.deliver(transport, Message.new("drop/me", "ignored"))
    refute_receive {:got, _}, 100
  end

  test "topic_matches?/2 honors wildcards" do
    assert Client.topic_matches?("a/+/c", "a/b/c")
    assert Client.topic_matches?("a/#", "a/b/c/d")
    refute Client.topic_matches?("a/+", "a/b/c")
    refute Client.topic_matches?("a/b", "a/c")
  end
end
