defmodule SootDeviceProtocol.SupervisorTest do
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.{Actions, Commands, Contract, Enrollment, MQTT, Shadow, Telemetry}
  alias SootDeviceProtocol.MQTT.Transport.Test, as: TestTransport
  alias SootDeviceProtocol.Storage.Memory
  alias SootDeviceProtocol.Test.{FakeHTTP, PKI}

  @enroll_url "https://example.test/enroll"
  @tenant "0b1e7c5e-0000-4000-8000-00000000aaaa"
  @device "0b1e7c5e-0000-4000-8000-00000000dddd"

  setup do
    {:ok, http} = FakeHTTP.start_link()
    {:ok, storage} = Memory.open()

    ca = PKI.build_ca("/CN=Sup CA")
    bootstrap = PKI.issue(ca, "/CN=bootstrap")
    issued = PKI.issue_device(ca, @tenant, @device)

    enroll_response =
      Jason.encode!(%{
        "certificate_pem" => issued.cert_pem,
        "chain_pem" => issued.cert_pem <> ca.cert_pem,
        "device_id" => @device,
        "tenant_id" => @tenant,
        "state" => "operational"
      })

    FakeHTTP.stub(http, :post, @enroll_url, {200, [], enroll_response})

    %{
      http: http,
      storage: storage,
      ca: ca,
      bootstrap: bootstrap
    }
  end

  test "boots Enrollment, MQTT, Shadow, Commands, Telemetry in :rest_for_one order", ctx do
    {:ok, sup} =
      SootDeviceProtocol.Supervisor.start_link(
        name: nil,
        storage: ctx.storage,
        enrollment: [
          enroll_url: @enroll_url,
          enrollment_token: "TOKEN",
          bootstrap_cert: ctx.bootstrap.cert_pem,
          bootstrap_key: ctx.bootstrap.key_pem,
          trust_pems: [ctx.ca.cert_pem],
          http_client: FakeHTTP,
          http_opts: [agent: ctx.http],
          auto_enroll: true,
          name: nil
        ],
        mqtt: [
          transport: TestTransport,
          transport_opts: [],
          name: nil
        ]
      )

    # which_children returns children in reverse start order, so the
    # last entry is the first one started. Reversing gives us :rest_for_one order.
    started_modules =
      sup
      |> Supervisor.which_children()
      |> Enum.map(fn {_id, _pid, _type, [mod]} -> mod end)
      |> Enum.reverse()

    assert started_modules == [Enrollment, MQTT.Client]

    refute Contract.Refresh in started_modules
    refute Shadow.Sync in started_modules
    refute Commands.Dispatcher in started_modules
    refute Telemetry.Pipeline in started_modules

    Supervisor.stop(sup)
  end

  test "skips disabled / nil child specs", ctx do
    {:ok, sup} =
      SootDeviceProtocol.Supervisor.start_link(
        name: nil,
        storage: ctx.storage,
        enrollment: [
          enroll_url: @enroll_url,
          enrollment_token: "TOKEN",
          bootstrap_cert: ctx.bootstrap.cert_pem,
          bootstrap_key: ctx.bootstrap.key_pem,
          trust_pems: [ctx.ca.cert_pem],
          http_client: FakeHTTP,
          http_opts: [agent: ctx.http],
          auto_enroll: false,
          name: nil
        ],
        mqtt: :disabled,
        contract_refresh: :disabled,
        shadow: :disabled,
        commands: :disabled,
        telemetry: :disabled
      )

    started_modules =
      sup
      |> Supervisor.which_children()
      |> Enum.map(fn {_id, _pid, _type, [mod]} -> mod end)

    assert started_modules == [Enrollment]

    Supervisor.stop(sup)
  end

  test "wires contract refresh and the telemetry pipeline to each other", ctx do
    schema = %{fields: [%{name: "ts", type: "timestamp_us"}, %{name: "open", type: "bool"}]}

    bundle =
      PKI.build_bundle(ctx.ca, streams: [%{name: "door", fingerprint: "fp-door", schema: schema}])

    url = "https://example.test/.well-known/soot/contract"

    FakeHTTP.stub(ctx.http, :get, url, {200, [], bundle.manifest_json})

    for {path, body} <- bundle.assets do
      FakeHTTP.stub(ctx.http, :get, "#{url}/#{bundle.fingerprint}/#{path}", {200, [], body})
    end

    FakeHTTP.stub(ctx.http, :post, "https://example.test/ingest/door", {204, [], ""})

    test = self()
    refresher = :"refresh_#{System.unique_integer([:positive])}"
    pipeline = :"pipeline_#{System.unique_integer([:positive])}"
    http = [http_client: FakeHTTP, http_opts: [agent: ctx.http]]

    {:ok, sup} =
      SootDeviceProtocol.Supervisor.start_link(
        name: nil,
        storage: ctx.storage,
        enrollment: [enroll_url: @enroll_url, auto_enroll: false, name: nil] ++ http,
        contract_refresh:
          [
            url: url,
            trust_pems: [ctx.ca.cert_pem],
            auto_refresh: false,
            require_identity: false,
            on_change: fn bundle -> send(test, {:on_change, bundle.fingerprint}) end,
            name: refresher
          ] ++ http,
        telemetry:
          [
            base_url: "https://example.test",
            auto_flush?: false,
            require_identity: false,
            streams: [{"door", %{mode: :immediate}}],
            name: pipeline
          ] ++ http
      )

    # No contract yet: flushing asks the refresher, which fetches the
    # bundle and hands it to the pipeline.
    assert {:ok, 1} = Telemetry.Pipeline.report(pipeline, "door", %{open: true})
    assert %{"door" => :awaiting_contract} = Telemetry.Pipeline.flush(pipeline)

    fingerprint = bundle.fingerprint
    assert_receive {:on_change, ^fingerprint}, 2_000
    assert {:ok, _} = Contract.Refresh.current(refresher)

    assert %{"door" => {:ok, 1, 1}} = Telemetry.Pipeline.flush(pipeline)

    post =
      Enum.find(FakeHTTP.requests(ctx.http), &(&1.method == :post and &1.url =~ "/ingest/door"))

    assert {"x-schema-fingerprint", "fp-door"} in post.headers

    Supervisor.stop(sup)
  end

  test "contract and telemetry wait for enrollment, then the contract is fetched", ctx do
    schema = %{fields: [%{name: "ts", type: "timestamp_us"}, %{name: "open", type: "bool"}]}

    bundle =
      PKI.build_bundle(ctx.ca, streams: [%{name: "door", fingerprint: "fp-door", schema: schema}])

    url = "https://example.test/.well-known/soot/contract"
    FakeHTTP.stub(ctx.http, :get, url, {200, [], bundle.manifest_json})

    for {path, body} <- bundle.assets do
      FakeHTTP.stub(ctx.http, :get, "#{url}/#{bundle.fingerprint}/#{path}", {200, [], body})
    end

    FakeHTTP.stub(ctx.http, :post, "https://example.test/ingest/door", {204, [], ""})

    # The pipeline knows the stream from a bundle cached before a
    # factory reset of the identity, so it has something to upload.
    {:ok, parsed} = Contract.Bundle.parse_manifest(bundle.manifest_json)

    cached =
      Enum.reduce(bundle.assets, parsed, fn {path, body}, acc ->
        Contract.Bundle.attach_asset(acc, path, body)
      end)

    :ok = SootDeviceProtocol.Storage.put(ctx.storage, :contract_bundle, cached)

    test = self()
    n = System.unique_integer([:positive])
    names = Map.new(~w(enrollment refresh pipeline)a, &{&1, :"wait_#{&1}_#{n}"})
    http = [http_client: FakeHTTP, http_opts: [agent: ctx.http]]

    {:ok, sup} =
      SootDeviceProtocol.Supervisor.start_link(
        name: nil,
        storage: ctx.storage,
        enrollment:
          [
            enroll_url: @enroll_url,
            enrollment_token: "TOKEN",
            bootstrap_cert: ctx.bootstrap.cert_pem,
            bootstrap_key: ctx.bootstrap.key_pem,
            auto_enroll: false,
            name: names.enrollment
          ] ++ http,
        contract_refresh:
          [
            url: url,
            trust_pems: [ctx.ca.cert_pem],
            auto_refresh: false,
            on_change: fn bundle -> send(test, {:on_change, bundle.fingerprint}) end,
            name: names.refresh
          ] ++ http,
        telemetry:
          [
            base_url: "https://example.test",
            auto_flush?: false,
            streams: [{"door", %{mode: :immediate}}],
            name: names.pipeline
          ] ++ http
      )

    assert {:error, :not_enrolled} = Contract.Refresh.refresh(names.refresh)
    assert {:ok, 1} = Telemetry.Pipeline.report(names.pipeline, "door", %{open: true})
    assert %{"door" => {:retry, :not_enrolled}} = Telemetry.Pipeline.flush(names.pipeline)
    assert [] = FakeHTTP.requests(ctx.http)

    assert {:ok, :enrolled} = Enrollment.ensure_enrolled(names.enrollment)
    fingerprint = bundle.fingerprint
    assert_receive {:on_change, ^fingerprint}, 2_000

    {:ok, identity} = Enrollment.read_identity(ctx.storage)
    assert [_ | _] = gets = Enum.filter(FakeHTTP.requests(ctx.http), &(&1.method == :get))
    assert Enum.all?(gets, &(&1.opts[:cert_pem] == identity.cert_pem))

    assert %{"door" => {:ok, 1, 1}} = Telemetry.Pipeline.flush(names.pipeline)
    assert [post] = Enum.filter(FakeHTTP.requests(ctx.http), &(&1.url =~ "/ingest/door"))
    assert post.opts[:cert_pem] == identity.cert_pem

    Supervisor.stop(sup)
  end

  test "children/1 lists the components in start order with storage filled in", ctx do
    children =
      SootDeviceProtocol.Supervisor.children(
        storage: ctx.storage,
        enrollment: [enroll_url: @enroll_url],
        mqtt: [transport: TestTransport],
        shadow: :disabled,
        commands: [handlers: %{}],
        actions: [],
        telemetry: [base_url: "https://example.test"]
      )

    assert [
             {Enrollment, enrollment},
             {MQTT.Client, mqtt},
             {Commands.Dispatcher, commands},
             {Actions, actions},
             {Telemetry.Pipeline, telemetry}
           ] =
             children

    assert enrollment[:storage] == ctx.storage
    assert telemetry[:storage] == ctx.storage
    refute Keyword.has_key?(mqtt, :storage)
    assert mqtt[:transport_opts][:storage] == ctx.storage
    refute Keyword.has_key?(telemetry, :on_contract_refresh)

    # the MQTT components find the client and storage without being told
    assert commands[:mqtt_client] == MQTT.Client
    assert commands[:storage] == ctx.storage
    assert actions[:mqtt_client] == MQTT.Client
  end

  test "a new contract bundle reaches shadow, commands and actions, which resubscribe", ctx do
    url = "https://example.test/.well-known/soot/contract"
    http = [http_client: FakeHTTP, http_opts: [agent: ctx.http]]
    n = System.unique_integer([:positive])

    names =
      Map.new(~w(enrollment mqtt refresh shadow commands actions)a, &{&1, :"sup_#{&1}_#{n}"})

    test = self()

    serve = fn opts ->
      bundle = PKI.build_bundle(ctx.ca, opts)
      FakeHTTP.stub(ctx.http, :get, url, {200, [], bundle.manifest_json})

      for {path, body} <- bundle.assets do
        FakeHTTP.stub(ctx.http, :get, "#{url}/#{bundle.fingerprint}/#{path}", {200, [], body})
      end
    end

    serve.(commands: [%{name: "reboot"}], actions: [%{name: "claim", reply: true}], shadow: true)

    {:ok, sup} =
      SootDeviceProtocol.Supervisor.start_link(
        name: nil,
        storage: ctx.storage,
        enrollment:
          [
            enroll_url: @enroll_url,
            enrollment_token: "TOKEN",
            bootstrap_cert: ctx.bootstrap.cert_pem,
            bootstrap_key: ctx.bootstrap.key_pem,
            auto_enroll: false,
            name: names.enrollment
          ] ++ http,
        mqtt: [transport: TestTransport, transport_opts: [], name: names.mqtt],
        contract_refresh:
          [
            url: url,
            trust_pems: [ctx.ca.cert_pem],
            auto_refresh: false,
            # this contract endpoint is open, so a bundle can arrive first
            require_identity: false,
            name: names.refresh
          ] ++ http,
        shadow: [name: names.shadow],
        commands: [
          name: names.commands,
          handlers: %{
            "reboot" => fn _payload, _meta ->
              send(test, :reboot)
              :ok
            end
          }
        ],
        actions: [name: names.actions]
      )

    prefix = "tenants/#{@tenant}/devices/#{@device}"
    subscriptions = fn -> TestTransport.subscriptions(:sys.get_state(names.mqtt).transport) end

    settle = fn ->
      # Enrollment asks the refresher for the contract with a cast; let
      # that run before the test serves another bundle, or it is this
      # refresh that picks the new one up and the test's own finds
      # nothing changed.
      _ = Contract.Refresh.current(names.refresh)
      Commands.Dispatcher.list(names.commands)
      Shadow.Sync.current(names.shadow)
      Actions.list(names.actions)
    end

    # A bundle before the device is enrolled: there is nothing to fill
    # the topics with, and there are no default topics.
    assert {:ok, :updated} = Contract.Refresh.refresh(names.refresh)
    settle.()
    assert subscriptions.() == MapSet.new()

    # Enrollment tells the components.
    assert {:ok, :enrolled} = Enrollment.ensure_enrolled(names.enrollment)
    settle.()

    assert subscriptions.() ==
             MapSet.new([
               prefix <> "/cmd/reboot",
               prefix <> "/actions/claim/reply/+",
               prefix <> "/shadow/desired",
               prefix <> "/shadow/delta"
             ])

    # the bundle changes: the command moves, the action goes, the shadow stays
    serve.(
      commands: [%{name: "reboot", topic: "t/:tenant_id/d/:device_id/restart"}],
      shadow: true
    )

    assert {:ok, :updated} = Contract.Refresh.refresh(names.refresh)
    settle.()

    assert subscriptions.() ==
             MapSet.new([
               "t/#{@tenant}/d/#{@device}/restart",
               prefix <> "/shadow/desired",
               prefix <> "/shadow/delta"
             ])

    assert Actions.list(names.actions) == []

    Supervisor.stop(sup)
  end

  test "fails to start without :storage", _ctx do
    Process.flag(:trap_exit, true)

    assert {:error, {%KeyError{key: :storage}, _stack}} =
             SootDeviceProtocol.Supervisor.start_link(name: nil)
  end
end
