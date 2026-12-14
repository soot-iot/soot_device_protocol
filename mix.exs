# emqtt is built without its QUIC transport, which nothing here uses:
# QUIC is the `quicer` NIF (msquic and an OpenSSL of its own, built with
# cmake), which does not cross-compile for Nerves targets. emqtt's
# build reads this variable; setting it here covers every project that
# has this library among its dependencies, because Mix loads this file
# before it compiles any of them. See the `:quicer` entry in deps/0.
System.put_env("BUILD_WITHOUT_QUIC", "1")

defmodule SootDeviceProtocol.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/soot-iot/soot_device_protocol"

  def project do
    [
      app: :soot_device_protocol,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      consolidate_protocols: Mix.env() == :prod,
      deps: deps(),
      description: description(),
      package: package(),
      source_url: @source_url,
      docs: docs(),
      aliases: aliases(),
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit, :plug, :public_key, :crypto, :ssl, :inets],
        plt_core_path: "priv/plts",
        plt_local_path: "priv/plts",
        ignore_warnings: ".dialyzer_ignore.exs",
        list_unused_filters?: true
      ],
      usage_rules: [
        file: "AGENTS.md",
        usage_rules: [:igniter, :usage_rules]
      ]
    ]
  end

  defp aliases do
    [
      format: "format --migrate",
      credo: "credo --strict",
      sobelow: "sobelow --config",
      # GHSA-w4f7-4cxr-rv3c covers cowboy < 2.16.0 and gun < 2.4.0.
      # mix_audit applies both ranges to either package, so it flags the
      # patched gun 2.8 that emqtt pulls in. Drop the ignore once
      # mix_audit matches the range per package.
      "deps.audit": "deps.audit --ignore-advisory-ids GHSA-w4f7-4cxr-rv3c"
    ]
  end

  def application do
    [
      mod: {SootDeviceProtocol.Application, []},
      extra_applications: [:logger, :ssl, :inets]
    ]
  end

  defp elixirc_paths(_), do: ["lib"]

  defp description do
    "Imperative device-side runtime for the Soot framework: enrollment, contract refresh, MQTT, shadow, commands, and telemetry."
  end

  defp package do
    [
      licenses: ["MIT"],
      files: ~w(lib .formatter.exs mix.exs README* LICENSE* CHANGELOG*),
      links: %{"GitHub" => @source_url}
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: ["README.md"]
    ]
  end

  defp deps do
    [
      {:jason, "~> 1.4"},
      {:x509, "~> 0.9"},
      {:telemetry, "~> 1.4"},
      # On-device store for all numeric data. Tracks main because
      # mobius_smarts (used by soot_device) does.
      {:mobius, github: "mobius-home/mobius", branch: "main"},
      # Pure-Elixir Arrow IPC for the ingest wire format. 0.2.0 is not
      # on Hex yet.
      {:arrow, github: "lawik/arrow", branch: "main"},
      # The MQTT 5 client behind SootDeviceProtocol.MQTT.Transport.EMQTT.
      # Pure Erlang as built here (see the top of this file).
      {:emqtt, "~> 1.16"},
      # emqtt's Hex package always lists quicer, the NIF of its QUIC
      # transport (1.16.2 wants 0.2.15 exactly). Mix therefore fetches
      # it, but it is neither compiled nor shipped: emqtt built with
      # BUILD_WITHOUT_QUIC does not refer to it.
      {:quicer, "0.2.15", override: true, compile: false, app: false, runtime: false},
      # Optional codec for commands, actions and shadows the backend
      # declares with `payload_format: :cbor` (SootDeviceProtocol.Payload).
      {:cbor, "~> 1.0", optional: true},
      # Required by the SootDeviceProtocol.Test.Ingest fixture, which
      # ships in lib/ so downstream tests (soot_device, end-user
      # device tests) can use it through the path/hex dep.
      {:plug, "~> 1.20"},
      # Optional installer tooling — only loaded when the consumer is
      # running `mix igniter.install soot_device_protocol`. The runtime
      # never references Igniter.
      {:igniter, "~> 0.9", optional: true},
      # The real backend ingest endpoint, for
      # test/integration/backend_ingest_test.exs: what the pipeline
      # uploads must pass SootTelemetry.Plug.Ingest's validation and
      # replay rules. Test-only; it never reaches a device.
      {:soot_telemetry,
       github: "soot-iot/soot_telemetry", branch: "main", only: :test, runtime: false},
      # The backend's MQTT side, for test/integration/emqx_acl_test.exs:
      # the broker ACL rules come from an ash_mqtt resource, and the
      # test plays the backend with its runtime. Test-only.
      {:ash_mqtt, github: "soot-iot/ash_mqtt", branch: "main", only: :test, runtime: false},
      # Ash policies (in soot_telemetry's resources) need a SAT solver;
      # this one is pure Elixir.
      {:simple_sat, "~> 0.1", only: :test, runtime: false},
      # Dev / test
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: [:dev], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.19", only: [:dev, :test], runtime: false},
      {:usage_rules, "~> 1.3", only: [:dev], runtime: false}
    ]
  end
end
