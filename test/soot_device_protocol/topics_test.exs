defmodule SootDeviceProtocol.TopicsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.MQTT.{Client, Message}
  alias SootDeviceProtocol.MQTT.Transport.Test, as: TestTransport
  alias SootDeviceProtocol.Storage
  alias SootDeviceProtocol.Test.PKI
  alias SootDeviceProtocol.Topics

  @tenant "0b1e7c5e-0000-4000-8000-00000000aaaa"
  @device "0b1e7c5e-0000-4000-8000-00000000dddd"
  @prefix "tenants/#{@tenant}/devices/#{@device}"

  @topics [
    %{
      pattern: "tenants/:tenant_id/devices/:device_id/status",
      as: "status",
      direction: "outbound",
      qos: 0,
      retain: true
    },
    %{
      pattern: "tenants/:tenant_id/announcements",
      as: "announcements",
      direction: "inbound",
      qos: 1
    },
    %{
      pattern: "tenants/:tenant_id/devices/:device_id/chat/+",
      as: "chat",
      direction: "bidirectional",
      payload_format: "opaque"
    },
    %{pattern: "sites/:site_id/notes", as: "notes", direction: "inbound"},
    %{pattern: "tenants/:tenant_id/unnamed", direction: "inbound"}
  ]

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

  defp bundle(ctx, topics \\ @topics) do
    fixture = PKI.build_bundle(ctx.ca, topics: topics)
    Bundle.from_manifest(fixture.manifest, fixture.assets)
  end

  defp transport(ctx), do: :sys.get_state(ctx.mqtt).transport

  defp filters(ctx), do: ctx |> transport() |> TestTransport.subscriptions() |> Enum.sort()

  defp start(ctx, opts) do
    {:ok, pid} =
      Topics.start_link([mqtt_client: ctx.mqtt, storage: ctx.storage, name: nil] ++ opts)

    pid
  end

  defp to_test(tag) do
    test = self()
    fn payload, meta -> send(test, {tag, payload, meta}) end
  end

  describe "publish/4" do
    test "uses the declared topic, qos, retain flag and format", ctx do
      enroll(ctx)
      topics = start(ctx, bundle: bundle(ctx))

      assert :ok = Topics.publish(topics, :status, %{"door" => "open"})

      assert [%Message{} = msg] = TestTransport.published(transport(ctx))
      assert msg.topic == "#{@prefix}/status"
      assert msg.qos == 0
      assert msg.retain == true
      assert msg.content_type == "application/json"
      assert Jason.decode!(msg.payload) == %{"door" => "open"}
    end

    test "refuses names the bundle does not list, and inbound topics", ctx do
      enroll(ctx)
      topics = start(ctx, bundle: bundle(ctx))

      assert {:error, :unknown_topic} = Topics.publish(topics, "nope", %{})
      assert {:error, :unknown_topic} = Topics.publish(topics, "unnamed", %{})
      assert {:error, {:not_publishable, :inbound}} = Topics.publish(topics, "announcements", %{})
      assert {:error, {:unknown_placeholder, "site_id"}} = Topics.publish(topics, "notes", %{})

      assert {:error, {:invalid_payload, _}} =
               Topics.publish(topics, "chat", %{}, topic: "#{@prefix}/chat/a")

      assert [] = TestTransport.published(transport(ctx))
    end

    test "a wildcard pattern needs a concrete topic inside the filter", ctx do
      enroll(ctx)
      topics = start(ctx, bundle: bundle(ctx))

      assert {:error, :wildcard_topic} = Topics.publish(topics, "chat", "hi")

      assert {:error, :topic_outside_filter} =
               Topics.publish(topics, "chat", "hi", topic: "tenants/x/devices/y/chat/a")

      assert {:error, :topic_outside_filter} =
               Topics.publish(topics, "chat", "hi", topic: "#{@prefix}/chat/+")

      assert :ok = Topics.publish(topics, "chat", "hi", topic: "#{@prefix}/chat/room1")

      assert [%Message{topic: "#{@prefix}/chat/room1", payload: "hi", qos: 1, retain: false}] =
               TestTransport.published(transport(ctx))
    end

    test "without a bundle or an identity", ctx do
      topics = start(ctx, [])
      assert {:error, :unknown_topic} = Topics.publish(topics, "status", %{})

      Topics.apply_contract(topics, bundle(ctx))
      assert {:error, :not_enrolled} = Topics.publish(topics, "status", %{})
      assert [] = Topics.list(topics)

      enroll(ctx)
      assert :ok = Topics.publish(topics, "status", %{})
    end
  end

  describe "subscribe/3" do
    test "subscribes the rendered filter and hands decoded messages to the handler", ctx do
      enroll(ctx)
      topics = start(ctx, bundle: bundle(ctx))

      assert :ok = Topics.subscribe(topics, :announcements, to_test(:announced))

      assert filters(ctx) == ["tenants/#{@tenant}/announcements"]

      TestTransport.deliver(
        transport(ctx),
        Message.new("tenants/#{@tenant}/announcements", ~s({"v":2}))
      )

      assert_receive {:announced, %{"v" => 2},
                      %{name: "announcements", topic: "tenants/" <> _, message: %Message{}}}

      assert %{subscribed?: true, direction: :inbound} =
               Enum.find(Topics.list(topics), &(&1.name == "announcements"))

      assert :ok = Topics.unsubscribe(topics, "announcements")
      assert filters(ctx) == []
    end

    test "refuses names the bundle does not list, and outbound topics", ctx do
      enroll(ctx)
      topics = start(ctx, bundle: bundle(ctx))

      assert {:error, :unknown_topic} = Topics.subscribe(topics, "nope", to_test(:x))

      assert {:error, {:not_subscribable, :outbound}} =
               Topics.subscribe(topics, "status", to_test(:x))

      assert filters(ctx) == []
    end

    test "a message that does not decode, or a handler that raises, is survived", ctx do
      enroll(ctx)
      topics = start(ctx, bundle: bundle(ctx))
      test = self()

      assert :ok =
               Topics.subscribe(topics, "announcements", fn payload, _meta ->
                 if payload["boom"], do: raise("boom")
                 send(test, {:got, payload})
               end)

      log =
        capture_log(fn ->
          TestTransport.deliver(
            transport(ctx),
            Message.new("tenants/#{@tenant}/announcements", "not json")
          )

          TestTransport.deliver(
            transport(ctx),
            Message.new("tenants/#{@tenant}/announcements", ~s({"boom":true}))
          )

          TestTransport.deliver(
            transport(ctx),
            Message.new("tenants/#{@tenant}/announcements", ~s({"ok":1}))
          )

          assert_receive {:got, %{"ok" => 1}}
        end)

      assert log =~ "dropping a message"
      assert log =~ "the handler raised"
      assert Process.alive?(topics)
    end
  end

  describe "handlers given at start" do
    test "wait for enrollment and the bundle, and follow a new bundle", ctx do
      log =
        capture_log(fn ->
          topics =
            start(ctx,
              handlers: %{
                announcements: to_test(:announced),
                status: to_test(:x),
                gone: to_test(:x)
              }
            )

          assert filters(ctx) == []

          Topics.apply_contract(topics, bundle(ctx))
          assert [] = Topics.list(topics)
          assert filters(ctx) == []

          enroll(ctx)
          Topics.refresh(topics)

          assert ["announcements", "chat", "status"] =
                   topics |> Topics.list() |> Enum.map(& &1.name)

          assert filters(ctx) == ["tenants/#{@tenant}/announcements"]

          moved = [
            %{pattern: "tenants/:tenant_id/news", as: "announcements", direction: "inbound"}
          ]

          Topics.apply_contract(topics, bundle(ctx, moved))
          assert [%{name: "announcements"}] = Topics.list(topics)
          assert filters(ctx) == ["tenants/#{@tenant}/news"]

          TestTransport.deliver(
            transport(ctx),
            Message.new("tenants/#{@tenant}/news", ~s({"n":1}))
          )

          assert_receive {:announced, %{"n" => 1}, %{name: "announcements"}}

          Topics.apply_contract(topics, bundle(ctx, []))
          assert [] = Topics.list(topics)
          assert filters(ctx) == []
        end)

      assert log =~ ~s(topic handler "gone" has no topic in the contract bundle)
      assert log =~ ~s(topic handler "status": the contract bundle declares the topic outbound)
    end
  end
end
