defmodule Mix.Tasks.SootDeviceProtocol.Install.Docs do
  @moduledoc false

  def short_doc do
    "Installs the soot_device_protocol imperative device runtime into a project"
  end

  def example do
    "mix igniter.install soot_device_protocol"
  end

  def long_doc do
    """
    #{short_doc()}

    Wires the imperative device runtime into a project's supervision
    tree: Mobius (the telemetry store) and `SootDeviceProtocol.Supervisor`.
    Generates a small `<App>.SootDeviceConfig` helper that builds both
    children's options from `Application` env, and seeds
    `config/config.exs` with placeholder keys for the URLs,
    bootstrap credentials, trust chain, MQTT broker, operational storage
    strategy, and persistence directory.

    Enrollment and contract refresh run as generated. MQTT starts once
    `:mqtt` is true (or `:mqtt_host` is set) and connects, as the
    enrolled device, to the broker the contract bundle names; shadow,
    commands and actions are added to `protocol_opts/1` next to it and
    take their topics from the bundle. Telemetry starts once the
    `:telemetry_streams` config key lists streams.

    The result is a project that boots a Soot device runtime as soon as
    `:#{:contract_url}` and friends are filled in (typically via
    environment variables on the target).

    Use this installer when you want imperative control over enrollment,
    contract refresh, MQTT, shadow, commands, and telemetry. For a
    higher-level declarative DSL, use `mix igniter.install soot_device`
    instead — the two are alternatives, not layers.

    ## Example

    ```bash
    mix nerves.new my_device --target qemu_aarch64
    cd my_device
    # add {:soot_device_protocol, "~> 0.1"} (or path:) to deps
    mix deps.get
    #{example()}
    ```

    ## Options

      * `--yes` — answer "yes" to dependency-fetching prompts.
    """
  end
end

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.SootDeviceProtocol.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()}"
    @moduledoc __MODULE__.Docs.long_doc()

    use Igniter.Mix.Task

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :soot,
        example: __MODULE__.Docs.example(),
        only: nil,
        composes: [],
        schema: [yes: :boolean],
        defaults: [yes: false],
        aliases: [y: :yes]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      app_name = Igniter.Project.Application.app_name(igniter)
      config_module = Igniter.Project.Module.module_name(igniter, "SootDeviceConfig")

      igniter
      |> Igniter.Project.Formatter.import_dep(:soot_device_protocol)
      |> create_config_module(config_module, app_name)
      |> seed_application_config(app_name)
      |> add_supervisor_child(config_module)
      |> note_next_steps(app_name)
    end

    defp create_config_module(igniter, config_module, app_name) do
      Igniter.Project.Module.create_module(
        igniter,
        config_module,
        """
        @moduledoc \"\"\"
        Reads the device-side configuration that
        `SootDeviceProtocol.Supervisor` needs.

        Centralising this here keeps `Application.start/2` clean and
        gives test harnesses one place to override values.

        Generated stub — adjust freely as your config grows.
        \"\"\"

        @app :#{app_name}

        @doc \"\"\"
        Builds the keyword list handed to
        `SootDeviceProtocol.Supervisor.start_link/1`.
        \"\"\"
        @spec protocol_opts(keyword()) :: keyword()
        def protocol_opts(overrides \\\\ []) do
          trust = trust_pems()

          [
            storage: storage_binding(),
            enrollment: [
              enroll_url: fetch!(:enroll_url),
              enrollment_token: fetch!(:enrollment_token),
              bootstrap_cert: read_optional_file(fetch!(:bootstrap_cert_path)),
              bootstrap_key: read_optional_file(fetch!(:bootstrap_key_path)),
              trust_pems: trust
            ],
            mqtt: mqtt_opts(trust),
            contract_refresh: [
              url: fetch!(:contract_url),
              trust_pems: trust
            ],
            # With MQTT enabled, add for example:
            #   shadow: [handlers: %{"led" => fn value, _meta -> MyApp.Led.set(value) end}],
            #   commands: [handlers: %{"reboot" => fn _payload, _meta -> :ok end}],
            #   actions: [],
            # Topics, payload formats and QoS come from the contract
            # bundle; the handlers are matched to it by name.
            telemetry: telemetry_opts(trust)
          ]
          |> Keyword.merge(overrides)
        end

        @doc \"\"\"
        The telemetry streams, as
        `SootDeviceProtocol.Telemetry.Pipeline` takes them, read from
        the `:telemetry_streams` config key (or build the list here).
        With none, the pipeline is not started. For example:

            [
              {"environment",
               %{
                 mode: :batch,
                 metrics: [
                   %{field: "temperature_c", metric: "sensor.temperature_c", type: :last_value}
                 ]
               }}
            ]

        fed by `:telemetry.execute([:sensor], %{temperature_c: 21.4})`.
        \"\"\"
        @spec streams() :: [{String.t(), map()}]
        def streams, do: Application.get_env(@app, :telemetry_streams, [])

        @doc \"\"\"
        Options for the Mobius instance the telemetry pipeline reads:
        the metrics the streams bind (and the report counters that tell
        a fresh last value from a stale one). History is saved on clean
        shutdown and every 15 minutes; a shorter `:autosave_interval`
        loses less on a power cut and writes flash more often.
        \"\"\"
        @spec mobius_opts() :: keyword()
        def mobius_opts do
          [
            metrics: SootDeviceProtocol.Telemetry.Pipeline.mobius_metrics(streams()),
            persistence_dir: fetch!(:persistence_dir),
            autosave_interval: 900,
            # holds back and re-stamps snapshots taken before time sync
            clock: SootDeviceProtocol.Telemetry.Clock
          ]
        end

        # The broker's address comes from the contract bundle
        # (`broker.json`); `:mqtt_host` / `:mqtt_port` override it. The
        # device connects with its enrolled certificate, its device id
        # as client id and its tenant id as username.
        defp mqtt_opts(trust) do
          host = fetch!(:mqtt_host)

          if fetch!(:mqtt) or host do
            port = fetch!(:mqtt_port)
            port = if is_binary(port), do: String.to_integer(port), else: port
            overrides = Enum.reject([host: host, port: port], &is_nil(elem(&1, 1)))
            [transport_opts: [trust_pems: trust] ++ overrides]
          end
        end

        defp telemetry_opts(trust) do
          case streams() do
            [] -> nil
            streams ->
              [
                base_url: fetch!(:ingest_url),
                trust_pems: trust,
                pre_sync: :keep,
                streams: streams
              ]
          end
        end

        defp trust_pems do
          case read_optional_file(fetch!(:trust_pem_path)) do
            nil -> []
            pem -> [pem]
          end
        end

        @doc "Fetches a single config key, raising if unset."
        @spec fetch!(atom()) :: term()
        def fetch!(key) do
          case Application.fetch_env(@app, key) do
            {:ok, value} -> value
            :error -> raise "missing " <> inspect(@app) <> " config key " <> inspect(key)
          end
        end

        defp storage_binding do
          dir = fetch!(:persistence_dir)

          case fetch!(:operational_storage) do
            :memory -> SootDeviceProtocol.Storage.Memory.open!()
            :file_system -> SootDeviceProtocol.Storage.Local.open!(dir)
          end
        end

        defp read_optional_file(nil), do: nil

        defp read_optional_file(path) when is_binary(path) do
          case File.read(path) do
            {:ok, contents} -> contents
            {:error, :enoent} -> nil
          end
        end
        """
      )
    end

    defp seed_application_config(igniter, app_name) do
      env_prefix = app_name |> Atom.to_string() |> String.upcase()

      igniter
      |> set_config(app_name, :contract_url, """
      System.get_env("#{env_prefix}_CONTRACT_URL", "https://localhost:4000/.well-known/soot/contract")\
      """)
      |> set_config(app_name, :enroll_url, """
      System.get_env("#{env_prefix}_ENROLL_URL", "https://localhost:4000/enroll")\
      """)
      |> set_config(app_name, :ingest_url, """
      System.get_env("#{env_prefix}_INGEST_URL", "https://localhost:4000")\
      """)
      |> set_config(app_name, :enrollment_token, """
      System.get_env("#{env_prefix}_ENROLLMENT_TOKEN")\
      """)
      |> set_config(app_name, :trust_pem_path, """
      System.get_env("#{env_prefix}_TRUST_PEM", "priv/pki/trust_chain.pem")\
      """)
      |> set_config(app_name, :mqtt, """
      System.get_env("#{env_prefix}_MQTT", "false") == "true"\
      """)
      |> set_config(app_name, :mqtt_host, """
      System.get_env("#{env_prefix}_MQTT_HOST")\
      """)
      |> set_config(app_name, :mqtt_port, """
      System.get_env("#{env_prefix}_MQTT_PORT")\
      """)
      |> set_config(app_name, :bootstrap_cert_path, """
      System.get_env("#{env_prefix}_BOOTSTRAP_CERT", "priv/pki/bootstrap.pem")\
      """)
      |> set_config(app_name, :bootstrap_key_path, """
      System.get_env("#{env_prefix}_BOOTSTRAP_KEY", "priv/pki/bootstrap.key")\
      """)
      |> set_config(app_name, :operational_storage, ":file_system")
      |> set_config(app_name, :persistence_dir, """
      System.get_env("#{env_prefix}_PERSISTENCE_DIR", "/data/soot")\
      """)
    end

    defp set_config(igniter, app_name, key, code_string) do
      Igniter.Project.Config.configure(
        igniter,
        "config.exs",
        app_name,
        [key],
        {:code, Sourceror.parse_string!(code_string)}
      )
    end

    defp add_supervisor_child(igniter, config_module) do
      child_opts_ast =
        quote do
          unquote(config_module).protocol_opts()
        end

      mobius_opts_ast =
        quote do
          unquote(config_module).mobius_opts()
        end

      # Mobius first: the telemetry pipeline reads from it.
      igniter
      |> Igniter.Project.Application.add_new_child({Mobius, {:code, mobius_opts_ast}})
      |> Igniter.Project.Application.add_new_child(
        {SootDeviceProtocol.Supervisor, {:code, child_opts_ast}},
        after: [Mobius]
      )
    end

    defp note_next_steps(igniter, app_name) do
      env_prefix = app_name |> Atom.to_string() |> String.upcase()

      Igniter.add_notice(igniter, """
      soot_device_protocol installed.

      Generated:
        * `lib/#{app_name}/soot_device_config.ex` — builds the supervisor opts.
        * `{Mobius, ...}` and `{SootDeviceProtocol.Supervisor, ...}` are now
          in your application supervision tree.
        * `config/config.exs` seeded with placeholder
          `:#{app_name}, :contract_url` etc., env-overridable via
          `#{env_prefix}_CONTRACT_URL`, `#{env_prefix}_ENROLL_URL`,
          `#{env_prefix}_INGEST_URL`,
          `#{env_prefix}_ENROLLMENT_TOKEN`, `#{env_prefix}_BOOTSTRAP_CERT`,
          `#{env_prefix}_BOOTSTRAP_KEY`, `#{env_prefix}_TRUST_PEM`,
          `#{env_prefix}_MQTT`, `#{env_prefix}_MQTT_HOST`, `#{env_prefix}_MQTT_PORT`,
          `#{env_prefix}_PERSISTENCE_DIR`.

      Next steps:

        1. Put the bootstrap cert + key and the backend's trust chain
           under `priv/pki/` (or point `#{env_prefix}_BOOTSTRAP_CERT`,
           `_BOOTSTRAP_KEY` and `_TRUST_PEM` at them on your target),
           and set `#{env_prefix}_ENROLLMENT_TOKEN`. The backend operator
           hands these out when pre-provisioning the device. Servers
           are verified against the trust chain and by host name;
           nothing connects without it.
        2. Set `#{env_prefix}_CONTRACT_URL` and friends to the URLs
           your Soot backend is serving from.
        3. Boot the app: the supervisor enrolls and fetches the
           contract.
        4. MQTT: add `{:emqtt, "~> 1.16"}` to your deps and set
           `#{env_prefix}_MQTT=true`. The client connects to the broker
           the contract bundle names (`#{env_prefix}_MQTT_HOST` /
           `_MQTT_PORT` override it) with the enrolled certificate, its
           device id as client id and its tenant id as username. Add
           `shadow:` / `commands:` / `actions:` to `protocol_opts/1`
           (there is a commented example); their topics come from the
           bundle.
        5. Telemetry: set `config :#{app_name}, telemetry_streams: [...]`
           (see `streams/0` in the helper). Mobius is started with the
           metrics they bind.

      For the higher-level DSL with declarative `identity`, `shadow`,
      `commands`, and `telemetry` blocks, see `mix igniter.install soot_device`.
      """)
    end
  end
else
  defmodule Mix.Tasks.SootDeviceProtocol.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()} | Install `igniter` to use"
    @moduledoc __MODULE__.Docs.long_doc()

    use Mix.Task

    def run(_argv) do
      Mix.shell().error("""
      The task `soot_device_protocol.install` requires igniter. Add
      `{:igniter, "~> 0.9"}` to your project deps and try again, or
      invoke via:

          mix igniter.install soot_device_protocol

      For more information, see https://hexdocs.pm/igniter
      """)

      exit({:shutdown, 1})
    end
  end
end
