defmodule Mix.Tasks.SootDeviceProtocol.InstallTest do
  use ExUnit.Case, async: false

  import Igniter.Test

  describe "info/2" do
    test "exposes the documented option schema" do
      info = Mix.Tasks.SootDeviceProtocol.Install.info([], nil)
      assert info.group == :soot
      assert info.schema == [yes: :boolean]
      assert info.aliases == [y: :yes]
      assert info.composes == []
    end
  end

  describe "formatter" do
    test "imports :soot_device_protocol in .formatter.exs" do
      test_project(files: %{})
      |> Igniter.compose_task("soot_device_protocol.install", [])
      |> assert_has_patch(".formatter.exs", """
      + |  import_deps: [:soot_device_protocol]
      """)
    end

    test "is idempotent on .formatter.exs" do
      test_project(files: %{})
      |> Igniter.compose_task("soot_device_protocol.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_device_protocol.install", [])
      |> assert_unchanged(".formatter.exs")
    end
  end

  describe "config helper module" do
    test "creates lib/<app>/soot_device_config.ex" do
      test_project(files: %{})
      |> Igniter.compose_task("soot_device_protocol.install", [])
      |> assert_creates("lib/test/soot_device_config.ex")
    end

    test "the generated module exposes protocol_opts/1 with the documented shape" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device_protocol.install", [])

      diff = diff(result, only: "lib/test/soot_device_config.ex")
      assert diff =~ "def protocol_opts"
      assert diff =~ "fetch!(:enroll_url)"
      assert diff =~ "fetch!(:contract_url)"
      refute diff =~ "subject:"
      assert diff =~ "SootDeviceProtocol.Storage.Local"
      assert diff =~ "SootDeviceProtocol.Storage.Memory"
    end
  end

  describe "the generated helper, compiled" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      igniter =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device_protocol.install", [])
        |> apply_igniter!()

      source =
        igniter.rewrite
        |> Rewrite.source!("lib/test/soot_device_config.ex")
        |> Rewrite.Source.get(:content)
        |> String.replace("Test.SootDeviceConfig", "InstallTest.Generated.SootDeviceConfig")
        |> String.replace("@app :test", "@app :sdp_install_test")

      Code.put_compiler_option(:ignore_module_conflict, true)
      [{module, _}] = Code.compile_string(source)
      Code.put_compiler_option(:ignore_module_conflict, false)

      ca = SootDeviceProtocol.Test.PKI.build_ca()
      trust = Path.join(tmp_dir, "trust.pem")
      File.write!(trust, ca.cert_pem)

      env = [
        contract_url: "https://soot.test/.well-known/soot/contract",
        enroll_url: "https://soot.test/enroll",
        ingest_url: "https://soot.test",
        enrollment_token: "tok",
        bootstrap_cert_path: Path.join(tmp_dir, "missing.pem"),
        bootstrap_key_path: Path.join(tmp_dir, "missing.key"),
        trust_pem_path: trust,
        mqtt: false,
        mqtt_host: nil,
        mqtt_port: nil,
        operational_storage: :memory,
        persistence_dir: tmp_dir
      ]

      for {key, value} <- env, do: Application.put_env(:sdp_install_test, key, value)
      on_exit(fn -> for {key, _} <- env, do: Application.delete_env(:sdp_install_test, key) end)

      %{module: module, ca: ca}
    end

    test "builds options the supervisor accepts, with trust wired everywhere", ctx do
      opts = ctx.module.protocol_opts()
      children = SootDeviceProtocol.Supervisor.children(opts)

      assert [SootDeviceProtocol.Enrollment, SootDeviceProtocol.Contract.Refresh] ==
               Enum.map(children, &elem(&1, 0))

      for {_module, child_opts} <- children do
        assert child_opts[:trust_pems] == [ctx.ca.cert_pem]
      end

      assert opts[:enrollment][:enrollment_token] == "tok"
      assert ctx.module.mobius_opts()[:metrics] == []
    end

    test "telemetry is started once streams are configured", ctx do
      streams = [
        {"environment",
         %{mode: :batch, metrics: [%{field: "t", metric: "sensor.t", type: :last_value}]}}
      ]

      Application.put_env(:sdp_install_test, :telemetry_streams, streams)
      on_exit(fn -> Application.delete_env(:sdp_install_test, :telemetry_streams) end)

      children = SootDeviceProtocol.Supervisor.children(ctx.module.protocol_opts())

      assert {_, telemetry} = List.keyfind(children, SootDeviceProtocol.Telemetry.Pipeline, 0)
      assert telemetry[:base_url] == "https://soot.test"
      assert telemetry[:streams] == streams
      assert is_function(telemetry[:on_contract_refresh], 0)

      assert [%Telemetry.Metrics.LastValue{}, %Telemetry.Metrics.Counter{}] =
               ctx.module.mobius_opts()[:metrics]
    end

    test "MQTT, once enabled, takes the broker from the contract bundle", ctx do
      Application.put_env(:sdp_install_test, :mqtt, true)
      children = SootDeviceProtocol.Supervisor.children(ctx.module.protocol_opts())

      assert {SootDeviceProtocol.MQTT.Client, mqtt} =
               List.keyfind(children, SootDeviceProtocol.MQTT.Client, 0)

      assert Enum.sort(Keyword.keys(mqtt[:transport_opts])) == [:storage, :trust_pems]
      assert mqtt[:transport_opts][:trust_pems] == [ctx.ca.cert_pem]
      assert {_, _} = mqtt[:transport_opts][:storage]
    end

    test "a configured broker host and port override the bundle's", ctx do
      Application.put_env(:sdp_install_test, :mqtt_host, "mqtt.soot.test")
      # as it comes from the environment
      Application.put_env(:sdp_install_test, :mqtt_port, "8884")
      children = SootDeviceProtocol.Supervisor.children(ctx.module.protocol_opts())

      assert {SootDeviceProtocol.MQTT.Client, mqtt} =
               List.keyfind(children, SootDeviceProtocol.MQTT.Client, 0)

      assert mqtt[:transport_opts][:host] == "mqtt.soot.test"
      assert mqtt[:transport_opts][:port] == 8884
    end

    test "the commented shadow / commands / actions example is accepted as written", ctx do
      Application.put_env(:sdp_install_test, :mqtt, true)

      opts =
        ctx.module.protocol_opts(
          shadow: [handlers: %{"led" => fn _value, _meta -> :ok end}],
          commands: [handlers: %{"reboot" => fn _payload, _meta -> :ok end}],
          actions: []
        )

      children = SootDeviceProtocol.Supervisor.children(opts)

      for module <- [
            SootDeviceProtocol.Shadow.Sync,
            SootDeviceProtocol.Commands.Dispatcher,
            SootDeviceProtocol.Actions
          ] do
        assert {^module, child} = List.keyfind(children, module, 0)
        assert child[:mqtt_client] == SootDeviceProtocol.MQTT.Client
        assert {_, _} = child[:storage]
      end
    end
  end

  describe "config seed" do
    test "seeds :contract_url, :enroll_url, cert paths, storage, persistence_dir" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device_protocol.install", [])

      diff = diff(result, only: "config/config.exs")
      assert diff =~ "contract_url:"
      assert diff =~ "enroll_url:"
      assert diff =~ "bootstrap_cert_path:"
      assert diff =~ "bootstrap_key_path:"
      assert diff =~ "operational_storage:"
      assert diff =~ "persistence_dir:"
      assert diff =~ "TEST_CONTRACT_URL"
      assert diff =~ "TEST_ENROLL_URL"
      assert diff =~ "trust_pem_path:"
      assert diff =~ "enrollment_token:"
      assert diff =~ "mqtt:"
      assert diff =~ "mqtt_host:"
      assert diff =~ "mqtt_port:"
      assert diff =~ "ingest_url:"
    end

    test "is idempotent on config.exs" do
      test_project(files: %{})
      |> Igniter.compose_task("soot_device_protocol.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_device_protocol.install", [])
      |> assert_unchanged("config/config.exs")
    end
  end

  describe "supervision tree" do
    test "adds {SootDeviceProtocol.Supervisor, ...} to the application" do
      result =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device_protocol.install", [])

      diff = diff(result)
      assert diff =~ "SootDeviceProtocol.Supervisor"
      assert diff =~ "Test.SootDeviceConfig.protocol_opts()"
      assert diff =~ "{Mobius, Test.SootDeviceConfig.mobius_opts()}"
    end

    test "is idempotent on the application module" do
      test_project(files: %{})
      |> Igniter.compose_task("soot_device_protocol.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_device_protocol.install", [])
      |> assert_unchanged("lib/test/application.ex")
    end
  end

  describe "next-steps notice" do
    test "always emits a soot_device_protocol installed notice" do
      igniter =
        test_project(files: %{})
        |> Igniter.compose_task("soot_device_protocol.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "soot_device_protocol installed"))
    end
  end
end
