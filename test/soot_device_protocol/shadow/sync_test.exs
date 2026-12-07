defmodule SootDeviceProtocol.Shadow.SyncTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.MQTT.{Client, Message}
  alias SootDeviceProtocol.MQTT.Transport.Test, as: TestTransport
  alias SootDeviceProtocol.Shadow.Sync
  alias SootDeviceProtocol.Storage
  alias SootDeviceProtocol.Test.PKI

  @tenant "0b1e7c5e-0000-4000-8000-00000000aaaa"
  @device "0b1e7c5e-0000-4000-8000-00000000dddd"
  @base "tenants/#{@tenant}/devices/#{@device}/shadow"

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

  defp bundle(ctx, opts \\ [shadow: true]) do
    fixture = PKI.build_bundle(ctx.ca, opts)
    Bundle.from_manifest(fixture.manifest, fixture.assets)
  end

  defp transport(ctx), do: :sys.get_state(ctx.mqtt).transport

  defp start(ctx, opts \\ []) do
    {:ok, pid} =
      Sync.start_link([mqtt_client: ctx.mqtt, storage: ctx.storage, name: nil] ++ opts)

    pid
  end

  defp deliver(ctx, sync, suffix, document) do
    payload = if is_binary(document), do: document, else: Jason.encode!(document)
    TestTransport.deliver(transport(ctx), Message.new(@base <> "/" <> suffix, payload))
    Client.connected?(ctx.mqtt)
    Sync.current(sync)
  end

  defp published(ctx), do: TestTransport.published(transport(ctx))

  defp published(ctx, suffix),
    do: Enum.filter(published(ctx), &(&1.topic == @base <> "/" <> suffix))

  defp last_reported(ctx),
    do: ctx |> published("reported") |> List.last() |> Map.fetch!(:payload) |> Jason.decode!()

  describe "topics come from the bundle" do
    test "subscribes to desired and delta, publishes reported and then get", ctx do
      enroll(ctx)
      Storage.put(ctx.storage, :shadow_reported, %{"led" => "off"})
      sync = start(ctx, bundle: bundle(ctx))

      assert TestTransport.subscriptions(transport(ctx)) ==
               MapSet.new([@base <> "/desired", @base <> "/delta"])

      assert [reported, get] = published(ctx)
      assert reported.topic == @base <> "/reported"
      assert Jason.decode!(reported.payload) == %{"led" => "off"}
      assert reported.qos == 1
      assert reported.retain == true
      assert reported.content_type == "application/json"

      assert get.topic == @base <> "/get"
      assert get.payload == "{}"
      assert get.retain == false

      assert %{base: "tenants/:tenant_id/devices/:device_id/shadow"} = Sync.declaration(sync)
      assert Sync.declaration(sync).topics.desired.topic == @base <> "/desired"
    end

    test "qos and retain are the declared ones", ctx do
      enroll(ctx)
      Storage.put(ctx.storage, :shadow_reported, %{"led" => "off"})
      start(ctx, bundle: bundle(ctx, shadow: [qos: 0, retain: false]))

      assert [%{qos: 0, retain: false}, %{qos: 0, retain: false}] = published(ctx)

      assert Enum.all?(:sys.get_state(ctx.mqtt).subscriptions, &(elem(&1, 1) == 0))
    end

    test "an empty reported state is not published; get still is", ctx do
      enroll(ctx)
      start(ctx, bundle: bundle(ctx))
      assert [%{topic: @base <> "/get"}] = published(ctx)
    end

    test "the bundle cached in storage is used at start", ctx do
      enroll(ctx)
      Storage.put(ctx.storage, :contract_bundle, bundle(ctx))
      sync = start(ctx)
      assert Sync.declaration(sync)
    end

    test "without a shadow in the bundle there is no topic", ctx do
      enroll(ctx)

      log =
        capture_log(fn ->
          sync = start(ctx, bundle: bundle(ctx, []))
          assert Sync.declaration(sync) == nil
          # values are kept for when there is one
          assert {:ok, %{"uptime_s" => 5}} = Sync.report(sync, :uptime_s, 5)
        end)

      assert log =~ "declares no shadow"
      assert TestTransport.subscriptions(transport(ctx)) == MapSet.new()
      assert published(ctx) == []
      assert {:ok, %{"uptime_s" => 5}} = Storage.get(ctx.storage, :shadow_reported)
    end

    test "a new bundle moves the shadow", ctx do
      enroll(ctx)
      sync = start(ctx)
      assert {:ok, _} = Sync.report(sync, "led", "on")
      assert published(ctx) == []

      :ok = Sync.apply_contract(sync, bundle(ctx))
      assert %{} = Sync.declaration(sync)
      assert last_reported(ctx) == %{"led" => "on"}

      moved = "t/:tenant_id/d/:device_id/twin"
      :ok = Sync.apply_contract(sync, bundle(ctx, shadow: [base: moved]))
      new_base = "t/#{@tenant}/d/#{@device}/twin"

      assert Sync.declaration(sync).topics.reported.topic == new_base <> "/reported"

      assert TestTransport.subscriptions(transport(ctx)) ==
               MapSet.new([new_base <> "/desired", new_base <> "/delta"])

      assert Enum.sort(TestTransport.unsubscribed(transport(ctx))) ==
               [@base <> "/delta", @base <> "/desired"]

      assert %{topic: topic} = List.last(published(ctx))
      assert topic == new_base <> "/get"

      # the old topic no longer reaches the handlers
      assert deliver(ctx, sync, "desired", %{"led" => "off"}) == %{"led" => "on"}
    end

    test "a device that is not enrolled yet starts syncing once it is, on the next connect",
         ctx do
      sync = start(ctx, bundle: bundle(ctx))
      assert Sync.declaration(sync) == nil

      enroll(ctx)
      :ok = Client.reconnect(ctx.mqtt)

      assert %{} = Sync.declaration(sync)
      assert [%{topic: @base <> "/get"}] = published(ctx)
    end

    test "several shadows need :resource to say which", ctx do
      enroll(ctx)

      shadows = %{
        "Acme.PumpShadow" => %{base: "pumps/:device_id/shadow"},
        "Acme.ValveShadow" => %{base: "valves/:device_id/shadow"}
      }

      log =
        capture_log(fn ->
          sync = start(ctx, bundle: bundle(ctx, shadows: shadows))
          assert Sync.declaration(sync) == nil
        end)

      assert log =~ "the :resource option does not say which to use"

      sync = start(ctx, bundle: bundle(ctx, shadows: shadows), resource: "Acme.ValveShadow")
      assert Sync.declaration(sync).topics.get.topic == "valves/#{@device}/shadow/get"
    end

    test "cbor shadows are spoken in cbor", ctx do
      enroll(ctx)
      sync = start(ctx, bundle: bundle(ctx, shadow: [payload_format: "cbor"]))

      TestTransport.deliver(
        transport(ctx),
        Message.new(@base <> "/desired", CBOR.encode(%{"led" => "on"}))
      )

      Client.connected?(ctx.mqtt)
      assert Sync.current(sync) == %{"led" => "on"}

      reported = ctx |> published("reported") |> List.last()
      assert reported.content_type == "application/cbor"
      assert {:ok, %{"led" => "on"}, ""} = CBOR.decode(reported.payload)
    end
  end

  describe "desired and delta" do
    setup ctx do
      enroll(ctx)
      %{bundle: bundle(ctx)}
    end

    test "a desired update with no handler is accepted as-is and reported", ctx do
      sync = start(ctx, bundle: ctx.bundle)

      assert deliver(ctx, sync, "desired", %{"led" => "on"}) == %{"led" => "on"}
      assert last_reported(ctx) == %{"led" => "on"}
      assert {:ok, %{"led" => "on"}} = Storage.get(ctx.storage, :shadow_reported)
    end

    test "a registered handler is called with the previous reported value", ctx do
      Storage.put(ctx.storage, :shadow_reported, %{"led" => "off"})
      test = self()

      handler = fn value, meta ->
        send(test, {:handler, value, meta})
        :ok
      end

      sync = start(ctx, bundle: ctx.bundle, handlers: %{led: handler})
      deliver(ctx, sync, "desired", %{"led" => "on"})

      assert_received {:handler, "on", %{key: "led", source: :desired, reported_value: "off"}}
      assert Sync.current(sync) == %{"led" => "on"}
    end

    test "{:ok, accepted} stores the accepted value; {:error, _} leaves the state alone", ctx do
      handlers = %{
        "rate" => fn value, _meta -> {:ok, min(value, 10)} end,
        "led" => fn _value, _meta -> {:error, :stuck} end
      }

      sync = start(ctx, bundle: ctx.bundle, handlers: handlers)

      log =
        capture_log(fn ->
          assert deliver(ctx, sync, "desired", %{"rate" => 50, "led" => "on"}) == %{"rate" => 10}
        end)

      assert log =~ "stuck"
      assert last_reported(ctx) == %{"rate" => 10}
    end

    test "delta only touches the keys it carries", ctx do
      Storage.put(ctx.storage, :shadow_reported, %{"led" => "off", "rate" => 5})
      sync = start(ctx, bundle: ctx.bundle)

      assert deliver(ctx, sync, "delta", %{"led" => "on"}) == %{"led" => "on", "rate" => 5}
      assert last_reported(ctx) == %{"led" => "on", "rate" => 5}
    end

    test "nothing is published when nothing changed", ctx do
      Storage.put(ctx.storage, :shadow_reported, %{"led" => "on"})
      sync = start(ctx, bundle: ctx.bundle)
      before = length(published(ctx))

      deliver(ctx, sync, "desired", %{"led" => "on"})
      assert length(published(ctx)) == before
    end

    test "a payload that is not a map in the declared format is ignored", ctx do
      sync = start(ctx, bundle: ctx.bundle)

      log =
        capture_log(fn ->
          assert deliver(ctx, sync, "desired", "[1,2]") == %{}
          assert deliver(ctx, sync, "desired", "{nope") == %{}
        end)

      assert log =~ "not a map"
      assert log =~ "did not decode"
    end

    test "register_handler/3 attaches a handler at runtime", ctx do
      sync = start(ctx, bundle: ctx.bundle)
      test = self()

      :ok =
        Sync.register_handler(sync, :led, fn value, _meta ->
          send(test, {:led, value})
          :ok
        end)

      deliver(ctx, sync, "delta", %{"led" => "on"})
      assert_received {:led, "on"}
    end
  end

  describe "declared attributes" do
    setup ctx do
      enroll(ctx)

      bundle =
        bundle(ctx,
          shadow: [
            desired_attributes: ["led", "mode"],
            reported_attributes: ["led", "uptime_s"]
          ]
        )

      %{bundle: bundle}
    end

    test "a desired key that is not declared is ignored", ctx do
      test = self()

      handlers = %{
        "debug" => fn value, _meta ->
          send(test, {:debug, value})
          :ok
        end
      }

      sync = start(ctx, bundle: ctx.bundle, handlers: handlers)

      log =
        capture_log(fn ->
          assert deliver(ctx, sync, "desired", %{"led" => "on", "debug" => true}) ==
                   %{"led" => "on"}
        end)

      refute_received {:debug, _}
      assert log =~ ~s(not declared desired attributes: ["debug"])
    end

    test "report/3 refuses a key that is not a declared reported attribute", ctx do
      sync = start(ctx, bundle: ctx.bundle)

      assert {:error, {:undeclared_attribute, "serial"}} = Sync.report(sync, :serial, "x")
      assert {:ok, %{"uptime_s" => 9}} = Sync.report(sync, :uptime_s, 9)
      assert last_reported(ctx) == %{"uptime_s" => 9}
    end

    test "a desired attribute that is not a reported one is applied but not published", ctx do
      test = self()

      handlers = %{
        "mode" => fn value, _meta ->
          send(test, {:mode, value})
          :ok
        end
      }

      sync = start(ctx, bundle: ctx.bundle, handlers: handlers)
      {:ok, _} = Sync.report(sync, :uptime_s, 1)

      assert deliver(ctx, sync, "desired", %{"mode" => "eco"}) ==
               %{"mode" => "eco", "uptime_s" => 1}

      assert_received {:mode, "eco"}
      assert last_reported(ctx) == %{"uptime_s" => 1}
    end

    test "values reported before the contract arrived are filtered when published", ctx do
      sync = start(ctx)
      {:ok, _} = Sync.report(sync, :serial, "x")
      {:ok, _} = Sync.report(sync, :led, "on")

      :ok = Sync.apply_contract(sync, ctx.bundle)
      Sync.current(sync)
      assert last_reported(ctx) == %{"led" => "on"}
    end
  end

  describe "connection" do
    test "after a reconnect reported is published again, then get", ctx do
      enroll(ctx)
      sync = start(ctx, bundle: bundle(ctx))
      {:ok, _} = Sync.report(sync, "led", "on")

      :ok = Client.reconnect(ctx.mqtt)
      Sync.current(sync)

      # a new transport: only what was sent on the new connection
      assert [reported, get] = published(ctx)
      assert reported.topic == @base <> "/reported"
      assert Jason.decode!(reported.payload) == %{"led" => "on"}
      assert get.topic == @base <> "/get"

      assert TestTransport.subscriptions(transport(ctx)) ==
               MapSet.new([@base <> "/desired", @base <> "/delta"])
    end

    test "publish_on_boot?: false leaves reported out of the announcement", ctx do
      enroll(ctx)
      Storage.put(ctx.storage, :shadow_reported, %{"led" => "off"})
      start(ctx, bundle: bundle(ctx), publish_on_boot?: false)

      assert [%{topic: @base <> "/get"}] = published(ctx)
    end
  end
end
