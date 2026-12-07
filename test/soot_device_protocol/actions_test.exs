defmodule SootDeviceProtocol.ActionsTest do
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.Actions
  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.MQTT.{Client, Message}
  alias SootDeviceProtocol.MQTT.Transport.Test, as: TestTransport
  alias SootDeviceProtocol.Storage
  alias SootDeviceProtocol.Test.PKI

  @tenant "0b1e7c5e-0000-4000-8000-00000000aaaa"
  @device "0b1e7c5e-0000-4000-8000-00000000dddd"
  @prefix "tenants/#{@tenant}/devices/#{@device}/actions"

  setup do
    {:ok, mqtt} = Client.start_link(transport: TestTransport, transport_opts: [], name: nil)
    {:ok, storage} = Storage.Memory.open()
    ca = PKI.build_ca()

    on_exit(fn ->
      try do
        GenServer.stop(mqtt)
      catch
        :exit, _ -> :ok
      end
    end)

    %{mqtt: mqtt, storage: storage, ca: ca}
  end

  @actions [
    %{name: "report_fault"},
    %{name: "claim_config", reply: true, timeout: 150},
    %{name: "echo", reply: true, payload_format: "cbor", qos: 0}
  ]

  defp enroll(ctx), do: PKI.enroll(ctx.storage, ctx.ca, @tenant, @device)

  defp bundle(ctx, actions \\ @actions) do
    fixture = PKI.build_bundle(ctx.ca, actions: actions)
    Bundle.from_manifest(fixture.manifest, fixture.assets)
  end

  defp transport(ctx), do: :sys.get_state(ctx.mqtt).transport

  defp start(ctx, opts \\ []) do
    {:ok, pid} =
      Actions.start_link([mqtt_client: ctx.mqtt, storage: ctx.storage, name: nil] ++ opts)

    pid
  end

  defp await_request(ctx, count \\ 1, attempts \\ 200) do
    case TestTransport.published(transport(ctx)) do
      list when length(list) >= count -> List.last(list)
      _ when attempts == 0 -> flunk("no request was published")
      _ -> Process.sleep(5) && await_request(ctx, count, attempts - 1)
    end
  end

  # What AshMqtt.Runtime.Listener does with a request.
  defp answer(ctx, %Message{} = request, body) do
    TestTransport.deliver(
      transport(ctx),
      Message.new(request.response_topic, body, correlation_data: request.correlation_data)
    )
  end

  test "an action without a reply is published in its format and returns :ok", ctx do
    enroll(ctx)
    actions = start(ctx, bundle: bundle(ctx))

    assert :ok = Actions.call(actions, :report_fault, %{code: 7})

    assert [%Message{} = request] = TestTransport.published(transport(ctx))
    assert request.topic == @prefix <> "/report_fault"
    assert Jason.decode!(request.payload) == %{"code" => 7}
    assert request.qos == 1
    assert request.content_type == "application/json"
    assert request.response_topic == nil
  end

  test "a reply action subscribes to its reply topic, sends a response topic and returns the result",
       ctx do
    enroll(ctx)
    actions = start(ctx, bundle: bundle(ctx))

    assert TestTransport.subscriptions(transport(ctx)) ==
             MapSet.new([@prefix <> "/claim_config/reply/+", @prefix <> "/echo/reply/+"])

    call = Task.async(fn -> Actions.call(actions, "claim_config", %{"slot" => 1}) end)
    request = await_request(ctx)

    assert request.topic == @prefix <> "/claim_config"
    assert @prefix <> "/claim_config/reply/" <> id = request.response_topic
    assert id =~ ~r/\A[A-Za-z0-9_-]{16}\z/
    assert request.correlation_data == id

    answer(ctx, request, ~s({"ok":true,"result":{"slot":1,"config":"abc"}}))
    assert {:ok, %{"slot" => 1, "config" => "abc"}} = Task.await(call)
  end

  test "a failed action is {:error, {:action_failed, error}}", ctx do
    enroll(ctx)
    actions = start(ctx, bundle: bundle(ctx))

    call = Task.async(fn -> Actions.call(actions, "claim_config", %{}) end)
    request = await_request(ctx)
    answer(ctx, request, ~s({"ok":false,"error":{"class":"invalid","errors":[]}}))

    assert {:error, {:action_failed, %{"class" => "invalid"}}} = Task.await(call)
  end

  test "cbor actions are spoken in cbor, at the declared qos", ctx do
    enroll(ctx)
    actions = start(ctx, bundle: bundle(ctx))

    call = Task.async(fn -> Actions.call(actions, "echo", %{"value" => 3}) end)
    request = await_request(ctx)

    assert request.qos == 0
    assert request.content_type == "application/cbor"
    assert {:ok, %{"value" => 3}, ""} = CBOR.decode(request.payload)

    answer(ctx, request, CBOR.encode(%{"ok" => true, "result" => %{"value" => 3}}))
    assert {:ok, %{"value" => 3}} = Task.await(call)
  end

  test "concurrent calls each get their own reply", ctx do
    enroll(ctx)
    actions = start(ctx, bundle: bundle(ctx))

    first = Task.async(fn -> Actions.call(actions, "claim_config", %{"n" => 1}) end)
    one = await_request(ctx, 1)
    second = Task.async(fn -> Actions.call(actions, "claim_config", %{"n" => 2}) end)
    two = await_request(ctx, 2)

    refute one.response_topic == two.response_topic

    answer(ctx, two, ~s({"ok":true,"result":2}))
    answer(ctx, one, ~s({"ok":true,"result":1}))

    assert {:ok, 1} = Task.await(first)
    assert {:ok, 2} = Task.await(second)
  end

  test "no reply within the declared timeout is {:error, :timeout}; a late reply is dropped",
       ctx do
    enroll(ctx)
    actions = start(ctx, bundle: bundle(ctx))

    started = System.monotonic_time(:millisecond)
    assert {:error, :timeout} = Actions.call(actions, "claim_config", %{})
    assert System.monotonic_time(:millisecond) - started >= 150

    request = await_request(ctx)
    answer(ctx, request, ~s({"ok":true,"result":1}))
    assert Actions.list(actions) == ["claim_config", "echo", "report_fault"]

    assert {:error, :timeout} = Actions.call(actions, "claim_config", %{}, timeout: 10)
  end

  test "a reply that is not what the backend sends is an error", ctx do
    enroll(ctx)
    actions = start(ctx, bundle: bundle(ctx))

    call = Task.async(fn -> Actions.call(actions, "claim_config", %{}) end)
    answer(ctx, await_request(ctx), "not json")
    assert {:error, {:invalid_reply, _}} = Task.await(call)

    call = Task.async(fn -> Actions.call(actions, "claim_config", %{}) end)
    answer(ctx, await_request(ctx, 2), ~s({"something":"else"}))
    assert {:error, {:unexpected_reply, %{"something" => "else"}}} = Task.await(call)
  end

  test "errors before anything is sent", ctx do
    actions = start(ctx)
    assert {:error, :unknown_action} = Actions.call(actions, "claim_config", %{})

    :ok = Actions.apply_contract(actions, bundle(ctx))
    assert {:error, :not_enrolled} = Actions.call(actions, "claim_config", %{})

    enroll(ctx)
    assert {:error, :unknown_action} = Actions.call(actions, "nope", %{})
    assert {:error, {:invalid_payload, _}} = Actions.call(actions, "report_fault", {:not, :json})
    assert TestTransport.published(transport(ctx)) == []

    # enrolled now: found without waiting for a reconnect
    assert :ok = Actions.call(actions, "report_fault", %{})
  end

  test "an action in a format this build cannot handle is refused", ctx do
    enroll(ctx)
    actions = start(ctx, bundle: bundle(ctx, [%{name: "weird", payload_format: "protobuf"}]))

    assert {:error, {:unsupported_format, {:unknown, "protobuf"}}} =
             Actions.call(actions, "weird", %{})
  end

  test "while disconnected nothing is queued", ctx do
    enroll(ctx)
    test = self()

    {:ok, mqtt} =
      Client.start_link(
        transport: TestTransport,
        transport_opts: [connect: fn -> {:error, :down} end],
        initial_backoff_ms: 60_000,
        name: nil
      )

    actions = start(%{ctx | mqtt: mqtt}, bundle: bundle(ctx))
    assert {:error, :not_connected} = Actions.call(actions, "claim_config", %{})
    assert {:error, :not_connected} = Actions.call(actions, "report_fault", %{})
    send(test, :done)
  end

  test "a new bundle moves the reply subscriptions", ctx do
    enroll(ctx)
    actions = start(ctx, bundle: bundle(ctx))

    :ok = Actions.apply_contract(actions, bundle(ctx, [%{name: "claim_config", reply: true}]))
    assert Actions.list(actions) == ["claim_config"]

    assert TestTransport.subscriptions(transport(ctx)) ==
             MapSet.new([@prefix <> "/claim_config/reply/+"])

    assert TestTransport.unsubscribed(transport(ctx)) == [@prefix <> "/echo/reply/+"]
  end
end
