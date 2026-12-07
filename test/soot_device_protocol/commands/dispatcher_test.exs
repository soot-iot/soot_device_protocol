defmodule SootDeviceProtocol.Commands.DispatcherTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SootDeviceProtocol.Commands.Dispatcher
  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.MQTT.{Client, Message}
  alias SootDeviceProtocol.MQTT.Transport.Test, as: TestTransport
  alias SootDeviceProtocol.Storage
  alias SootDeviceProtocol.Test.PKI

  @tenant "0b1e7c5e-0000-4000-8000-00000000aaaa"
  @device "0b1e7c5e-0000-4000-8000-00000000dddd"
  @prefix "tenants/#{@tenant}/devices/#{@device}"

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

  defp enroll(ctx), do: PKI.enroll(ctx.storage, ctx.ca, @tenant, @device)

  defp bundle(ctx, opts) do
    fixture = PKI.build_bundle(ctx.ca, opts)
    Bundle.from_manifest(fixture.manifest, fixture.assets)
  end

  defp transport(ctx), do: :sys.get_state(ctx.mqtt).transport

  defp start(ctx, handlers, opts) do
    {:ok, pid} =
      Dispatcher.start_link(
        [mqtt_client: ctx.mqtt, storage: ctx.storage, handlers: handlers, name: nil] ++ opts
      )

    pid
  end

  # Everything the dispatcher was sent has been handled once this returns.
  defp settle(dispatcher), do: Dispatcher.list(dispatcher)

  defp deliver(ctx, dispatcher, topic, payload, opts \\ []) do
    TestTransport.deliver(transport(ctx), Message.new(topic, payload, opts))
    # through the client, then through the dispatcher
    Client.connected?(ctx.mqtt)
    settle(dispatcher)
  end

  defp published(ctx), do: TestTransport.published(transport(ctx))

  defp echo(test) do
    fn payload, meta ->
      send(test, {:called, meta.name, payload})
      :ok
    end
  end

  describe "subscriptions come from the bundle" do
    test "the command's topic, with the enrolled identity filled in, at its qos", ctx do
      enroll(ctx)

      bundle =
        bundle(ctx,
          commands: [
            %{name: "reboot", payload_format: "empty", qos: 2},
            %{name: "ping", reply: true}
          ]
        )

      dispatcher = start(ctx, %{"reboot" => echo(self()), ping: echo(self())}, bundle: bundle)

      assert Dispatcher.list(dispatcher) == ["ping", "reboot"]

      assert Dispatcher.topics(dispatcher) == %{
               "reboot" => @prefix <> "/cmd/reboot",
               "ping" => @prefix <> "/cmd/ping"
             }

      assert TestTransport.subscriptions(transport(ctx)) ==
               MapSet.new([@prefix <> "/cmd/reboot", @prefix <> "/cmd/ping"])

      assert {_, 2, _} =
               Enum.find(:sys.get_state(ctx.mqtt).subscriptions, &(elem(&1, 0) =~ "reboot"))
    end

    test "the bundle cached in storage is used at start", ctx do
      enroll(ctx)
      Storage.put(ctx.storage, :contract_bundle, bundle(ctx, commands: [%{name: "reboot"}]))

      dispatcher = start(ctx, %{"reboot" => echo(self())}, [])
      assert Dispatcher.list(dispatcher) == ["reboot"]
    end

    test "without a bundle there is no topic: nothing is subscribed", ctx do
      enroll(ctx)
      dispatcher = start(ctx, %{"reboot" => echo(self())}, [])

      assert Dispatcher.list(dispatcher) == []
      assert TestTransport.subscriptions(transport(ctx)) == MapSet.new()
    end

    test "a handler without a bundle command and a command without a handler are warned about",
         ctx do
      enroll(ctx)
      bundle = bundle(ctx, commands: [%{name: "reboot"}, %{name: "identify"}])

      log =
        capture_log(fn ->
          dispatcher =
            start(ctx, %{"reboot" => echo(self()), "selfdestruct" => echo(self())},
              bundle: bundle
            )

          assert Dispatcher.list(dispatcher) == ["reboot"]
        end)

      assert log =~ ~s(command handler "selfdestruct" has no command in the contract bundle)

      assert log =~
               ~s(declares the command "identify" \(MyApp.Device\) but the device has no handler)

      refute log =~ ~s("reboot")
    end

    test "a new bundle moves the subscriptions", ctx do
      enroll(ctx)
      dispatcher = start(ctx, %{"reboot" => echo(self()), "ping" => echo(self())}, [])

      :ok = Dispatcher.apply_contract(dispatcher, bundle(ctx, commands: [%{name: "reboot"}]))
      assert Dispatcher.topics(dispatcher) == %{"reboot" => @prefix <> "/cmd/reboot"}

      moved =
        bundle(ctx,
          commands: [
            %{name: "reboot", topic: "t/:tenant_id/d/:device_id/restart"},
            %{name: "ping"}
          ]
        )

      :ok = Dispatcher.apply_contract(dispatcher, moved)

      assert Dispatcher.topics(dispatcher) == %{
               "reboot" => "t/#{@tenant}/d/#{@device}/restart",
               "ping" => @prefix <> "/cmd/ping"
             }

      assert TestTransport.subscriptions(transport(ctx)) ==
               MapSet.new(["t/#{@tenant}/d/#{@device}/restart", @prefix <> "/cmd/ping"])

      assert TestTransport.unsubscribed(transport(ctx)) == [@prefix <> "/cmd/reboot"]

      # a message on the old topic is no longer a command
      deliver(ctx, dispatcher, @prefix <> "/cmd/reboot", "{}")
      refute_received {:called, _, _}

      :ok = Dispatcher.apply_contract(dispatcher, bundle(ctx, commands: []))
      assert Dispatcher.list(dispatcher) == []
      assert TestTransport.subscriptions(transport(ctx)) == MapSet.new()
    end

    test "a device that is not enrolled yet subscribes once it is, on the next connect", ctx do
      bundle = bundle(ctx, commands: [%{name: "reboot"}])
      dispatcher = start(ctx, %{"reboot" => echo(self())}, bundle: bundle)
      assert Dispatcher.list(dispatcher) == []

      enroll(ctx)
      :ok = Client.reconnect(ctx.mqtt)

      assert Dispatcher.list(dispatcher) == ["reboot"]
      assert (@prefix <> "/cmd/reboot") in TestTransport.subscriptions(transport(ctx))
    end

    test "a command in a format this build cannot handle is refused, loudly", ctx do
      enroll(ctx)

      bundle =
        bundle(ctx, commands: [%{name: "blob", payload_format: "protobuf"}, %{name: "reboot"}])

      log =
        capture_log(fn ->
          dispatcher =
            start(ctx, %{"blob" => echo(self()), "reboot" => echo(self())}, bundle: bundle)

          assert Dispatcher.list(dispatcher) == ["reboot"]
        end)

      assert log =~ ~s(command "blob" is declared with payload_format {:unknown, "protobuf"})
      assert log =~ "not subscribed"
    end

    test "a topic with a placeholder the device cannot fill is refused", ctx do
      enroll(ctx)
      bundle = bundle(ctx, commands: [%{name: "reboot", topic: "sites/:site_id/cmd/reboot"}])

      log =
        capture_log(fn ->
          dispatcher = start(ctx, %{"reboot" => echo(self())}, bundle: bundle)
          assert Dispatcher.list(dispatcher) == []
        end)

      assert log =~ "unknown_placeholder"
    end

    test "register/3 and unregister/2 change the handlers at runtime", ctx do
      enroll(ctx)
      bundle = bundle(ctx, commands: [%{name: "reboot"}, %{name: "ping"}])
      dispatcher = start(ctx, %{"reboot" => echo(self())}, bundle: bundle)

      :ok = Dispatcher.register(dispatcher, :ping, echo(self()))
      assert Dispatcher.list(dispatcher) == ["ping", "reboot"]

      :ok = Dispatcher.unregister(dispatcher, "reboot")
      assert Dispatcher.list(dispatcher) == ["ping"]
      assert TestTransport.subscriptions(transport(ctx)) == MapSet.new([@prefix <> "/cmd/ping"])
    end
  end

  describe "payload formats" do
    setup ctx do
      enroll(ctx)

      bundle =
        bundle(ctx,
          commands: [
            %{name: "set", payload_format: "json", reply: true},
            %{name: "reboot", payload_format: "empty", reply: true},
            %{name: "blob", payload_format: "opaque"},
            %{name: "tune", payload_format: "cbor"}
          ]
        )

      handlers = Map.new(~w(set reboot blob tune), &{&1, echo(self())})
      %{dispatcher: start(ctx, handlers, bundle: bundle)}
    end

    test "json is decoded", ctx do
      deliver(ctx, ctx.dispatcher, @prefix <> "/cmd/set", ~s({"led":"on"}))
      assert_received {:called, "set", %{"led" => "on"}}
    end

    test "malformed json never reaches the handler and is answered with an error", ctx do
      log =
        capture_log(fn ->
          deliver(ctx, ctx.dispatcher, @prefix <> "/cmd/set", "{not json",
            response_topic: @prefix <> "/cmd/set/reply/r1",
            correlation_data: "c1"
          )
        end)

      refute_received {:called, _, _}
      assert log =~ "command set rejected"

      assert [%Message{} = reply] = published(ctx)
      assert reply.topic == @prefix <> "/cmd/set/reply/r1"
      assert reply.correlation_data == "c1"
      assert %{"ok" => false, "error" => "invalid_payload"} = Jason.decode!(reply.payload)
      assert {"soot-error", "invalid_payload"} in reply.user_properties
    end

    test "empty means no payload: the handler gets nil, a body is an error", ctx do
      deliver(ctx, ctx.dispatcher, @prefix <> "/cmd/reboot", "")
      assert_received {:called, "reboot", nil}

      capture_log(fn -> deliver(ctx, ctx.dispatcher, @prefix <> "/cmd/reboot", "now") end)
      refute_received {:called, _, _}
    end

    test "opaque is the binary as it came", ctx do
      deliver(ctx, ctx.dispatcher, @prefix <> "/cmd/blob", <<0, 255, 1>>)
      assert_received {:called, "blob", <<0, 255, 1>>}
    end

    test "cbor is decoded", ctx do
      deliver(ctx, ctx.dispatcher, @prefix <> "/cmd/tune", CBOR.encode(%{"gain" => 3}))
      assert_received {:called, "tune", %{"gain" => 3}}
    end
  end

  describe "replies" do
    setup ctx do
      enroll(ctx)
      %{reply_to: fn name, id -> "#{@prefix}/cmd/#{name}/reply/#{id}" end}
    end

    defp request(ctx, dispatcher, name, payload, id \\ "r1") do
      deliver(ctx, dispatcher, "#{@prefix}/cmd/#{name}", payload,
        response_topic: ctx.reply_to.(name, id),
        correlation_data: "corr-" <> id
      )
    end

    test "{:reply, term} goes to the response topic in the reply format, with the correlation data",
         ctx do
      bundle = bundle(ctx, commands: [%{name: "read", reply: true, qos: 0, reply_format: "cbor"}])

      dispatcher =
        start(ctx, %{"read" => fn %{"key" => key}, _meta -> {:reply, %{key => 42}} end},
          bundle: bundle
        )

      request(ctx, dispatcher, "read", ~s({"key":"gain"}))

      assert [%Message{} = reply] = published(ctx)
      assert reply.topic == ctx.reply_to.("read", "r1")
      assert reply.correlation_data == "corr-r1"
      assert reply.qos == 0
      assert reply.content_type == "application/cbor"
      assert reply.user_properties == [{"soot-status", "ok"}]
      assert {:ok, %{"gain" => 42}, ""} = CBOR.decode(reply.payload)
    end

    test ":ok is answered too, so the backend does not wait for its timeout", ctx do
      bundle =
        bundle(ctx,
          commands: [
            %{name: "set", reply: true},
            %{name: "reboot", reply: true, payload_format: "empty"}
          ]
        )

      dispatcher =
        start(ctx, %{"set" => fn _, _ -> :ok end, "reboot" => fn _, _ -> :ok end}, bundle: bundle)

      request(ctx, dispatcher, "set", "{}")
      request(ctx, dispatcher, "reboot", "")

      assert [set, reboot] = published(ctx)
      assert Jason.decode!(set.payload) == %{"ok" => true}
      assert set.content_type == "application/json"
      # an :empty command replies in :opaque
      assert reboot.payload == ""
      assert reboot.user_properties == [{"soot-status", "ok"}]
    end

    test "{:error, reason} and a crash become error replies in the reply format", ctx do
      bundle =
        bundle(ctx,
          commands: [
            %{name: "set", reply: true},
            %{name: "blob", reply: true, payload_format: "opaque"},
            %{name: "boom", reply: true}
          ]
        )

      handlers = %{
        "set" => fn _, _ -> {:error, :out_of_range} end,
        "blob" => fn _, _ -> {:error, {:too, "complex"}} end,
        "boom" => fn _, _ -> raise "bang" end
      }

      dispatcher = start(ctx, handlers, bundle: bundle)

      log =
        capture_log(fn ->
          request(ctx, dispatcher, "set", "{}")
          request(ctx, dispatcher, "blob", "x")
          request(ctx, dispatcher, "boom", "{}")
        end)

      assert log =~ "handler raised"
      assert Process.alive?(dispatcher)

      assert [set, blob, boom] = published(ctx)

      assert %{"ok" => false, "error" => "out_of_range", "reason" => ":out_of_range"} =
               Jason.decode!(set.payload)

      assert set.user_properties == [{"soot-status", "error"}, {"soot-error", "out_of_range"}]

      assert blob.payload == "command_error"
      assert {"soot-error", "command_error"} in blob.user_properties

      assert %{"ok" => false, "error" => "handler_crashed"} = Jason.decode!(boom.payload)
    end

    test "a reply that does not fit the reply format is an error reply", ctx do
      bundle = bundle(ctx, commands: [%{name: "blob", reply: true, reply_format: "opaque"}])

      dispatcher =
        start(ctx, %{"blob" => fn _, _ -> {:reply, %{not: "a binary"}} end}, bundle: bundle)

      log = capture_log(fn -> request(ctx, dispatcher, "blob", "{}") end)
      assert log =~ "does not encode as opaque"

      assert [reply] = published(ctx)
      assert reply.payload == "invalid_reply"
    end

    test "a command without reply: true is never answered", ctx do
      bundle = bundle(ctx, commands: [%{name: "set"}])
      dispatcher = start(ctx, %{"set" => fn _, _ -> {:reply, %{"x" => 1}} end}, bundle: bundle)

      request(ctx, dispatcher, "set", "{}")
      assert published(ctx) == []
    end

    test "a response topic outside the command's reply topic is not published to", ctx do
      bundle = bundle(ctx, commands: [%{name: "set", reply: true}])
      test = self()

      dispatcher =
        start(
          ctx,
          %{
            "set" => fn _, _ ->
              send(test, :ran)
              {:reply, %{}}
            end
          },
          bundle: bundle
        )

      log =
        capture_log(fn ->
          for topic <- [
                @prefix <> "/shadow/reported",
                "tenants/#{@tenant}/devices/other/cmd/set/reply/r1",
                @prefix <> "/cmd/set/reply/a/b"
              ] do
            deliver(ctx, dispatcher, @prefix <> "/cmd/set", "{}",
              response_topic: topic,
              correlation_data: "c"
            )
          end
        end)

      assert_received :ran
      assert published(ctx) == []
      assert log =~ "not replying"
    end

    test "a request without a response topic is run and not answered", ctx do
      bundle = bundle(ctx, commands: [%{name: "set", reply: true}])
      dispatcher = start(ctx, %{"set" => echo(self())}, bundle: bundle)

      deliver(ctx, dispatcher, @prefix <> "/cmd/set", "{}")
      assert_received {:called, "set", %{}}
      assert published(ctx) == []
    end
  end
end
