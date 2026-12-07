defmodule SootDeviceProtocol.Supervisor do
  @moduledoc """
  `:rest_for_one` supervisor that brings up the device-side runtime:

      ├─ Enrollment
      ├─ MQTT.Client
      ├─ Contract.Refresh
      ├─ Shadow.Sync
      ├─ Commands.Dispatcher
      ├─ Actions
      ├─ Topics
      └─ Telemetry.Pipeline

  Storage is opened by the caller and passed in. Mobius, which the
  telemetry pipeline reads from, is also the caller's to start (before
  this supervisor) and is named through the pipeline's `:mobius` option.

  ## What a new contract bundle does

  The contract refresher's `:on_change` is wired, after any `:on_change`
  the caller supplied, to every component that takes its configuration
  from the bundle:

    * `Telemetry.Pipeline.apply_contract/2` — stream schemas;
    * `Shadow.Sync.apply_contract/2`, `Commands.Dispatcher.apply_contract/2`,
      `Actions.apply_contract/2` and `Topics.apply_contract/2` — topics,
      formats, QoS; each
      unsubscribes from what is gone and subscribes to what is new;
    * `MQTT.Client.refresh/1` — the bundle may name the broker.

  Those calls are asynchronous. Each component also reads the bundle
  cached in storage when it starts, so the order in which they come up
  does not matter. Enrollment's `:on_enrolled` is wired the same way
  (`MQTT.Client.refresh/1` and each MQTT component's `refresh/1`): the
  topics need the identity enrollment produces. In the other direction the pipeline's
  `:on_contract_refresh` defaults to forcing a refresh.

  ## Before enrollment

  The backend's contract and ingest endpoints only answer a client that
  presents an operational certificate. `Contract.Refresh` and
  `Telemetry.Pipeline` are therefore started with `require_identity:
  true` unless their options say otherwise: until enrollment has stored
  a certificate they make no request (telemetry is queued), and the
  contract is fetched as soon as enrollment succeeds. Pass
  `require_identity: false` to a component whose endpoint is open to
  clients without a certificate.

  ## Options

    * `:storage`          — `t:SootDeviceProtocol.Storage.binding/0`
                            (required).
    * `:enrollment`       — keyword passed to
                            `SootDeviceProtocol.Enrollment.start_link/1`.
    * `:mqtt`             — keyword passed to
                            `SootDeviceProtocol.MQTT.Client.start_link/1`.
                            `:storage` is added to its `:transport_opts`
                            so the emqtt transport connects with the
                            enrolled identity, to the broker the bundle
                            names.
    * `:contract_refresh` — keyword passed to
                            `SootDeviceProtocol.Contract.Refresh.start_link/1`.
    * `:shadow`           — keyword passed to
                            `SootDeviceProtocol.Shadow.Sync.start_link/1`.
    * `:commands`         — keyword passed to
                            `SootDeviceProtocol.Commands.Dispatcher.start_link/1`.
    * `:actions`          — keyword passed to
                            `SootDeviceProtocol.Actions.start_link/1`.
    * `:topics`           — keyword passed to
                            `SootDeviceProtocol.Topics.start_link/1`.
    * `:telemetry`        — keyword passed to
                            `SootDeviceProtocol.Telemetry.Pipeline.start_link/1`.

  Every component except enrollment is left out when its option is
  absent, `nil` or `:disabled`. Shadow, commands, actions and topics need
  `:mqtt`; their `:mqtt_client` defaults to the MQTT client's name.
  """

  use Supervisor

  alias SootDeviceProtocol.{
    Actions,
    Commands,
    Contract,
    Enrollment,
    MQTT,
    Shadow,
    Telemetry,
    Topics
  }

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    Supervisor.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    Supervisor.init(children(opts), strategy: :rest_for_one)
  end

  @doc """
  The `{module, opts}` children `start_link/1` would start for `opts`,
  in start order, with storage and the contract/telemetry wiring filled
  in. For hosts that run the components under a supervisor of their own.
  """
  @spec children(keyword()) :: [{module(), keyword()}]
  def children(opts) do
    storage = Keyword.fetch!(opts, :storage)
    mqtt = enabled(opts, :mqtt)
    mqtt_name = if mqtt, do: Keyword.get(mqtt, :name, MQTT.Client)

    components =
      [
        {Shadow.Sync, enabled(opts, :shadow)},
        {Commands.Dispatcher, enabled(opts, :commands)},
        {Actions, enabled(opts, :actions)},
        {Topics, enabled(opts, :topics)}
      ]
      |> Enum.reject(fn {_mod, child_opts} -> is_nil(child_opts) end)
      |> Enum.map(fn {mod, child_opts} ->
        {mod, child_opts |> Keyword.put_new(:storage, storage) |> put_client(mqtt_name)}
      end)

    telemetry = enabled(opts, :telemetry)

    telemetry =
      telemetry &&
        telemetry
        |> Keyword.put_new(:storage, storage)
        |> Keyword.put_new(:require_identity, true)

    contract = enabled(opts, :contract_refresh)
    contract = contract && Keyword.put_new(contract, :require_identity, true)
    refresher = contract && Keyword.get(contract, :name, Contract.Refresh)

    {contract, telemetry} = wire(contract, telemetry, components, mqtt_name)

    [
      {Enrollment, enrollment(opts, storage, components, mqtt_name, refresher)},
      {MQTT.Client, mqtt && with_transport_storage(mqtt, storage)},
      {Contract.Refresh, contract && Keyword.put_new(contract, :storage, storage)}
    ]
    |> Kernel.++(components)
    |> Kernel.++([{Telemetry.Pipeline, telemetry}])
    |> Enum.reject(fn {_mod, child_opts} -> is_nil(child_opts) or child_opts == false end)
  end

  # Once enrolled there is an identity to connect and fill topics with.
  # The contract is only served to an enrolled device, so it is asked
  # for right away.
  defp enrollment(opts, storage, components, mqtt_name, refresher) do
    enrollment = opts |> Keyword.get(:enrollment, []) |> Keyword.put_new(:storage, storage)
    on_enrolled = Keyword.get(enrollment, :on_enrolled)
    names = for {mod, child_opts} <- components, do: {mod, Keyword.get(child_opts, :name, mod)}

    Keyword.put(enrollment, :on_enrolled, fn ->
      if on_enrolled, do: on_enrolled.()
      if mqtt_name, do: MQTT.Client.refresh(mqtt_name)
      Enum.each(names, fn {mod, name} -> mod.refresh(name) end)
      if refresher, do: Contract.Refresh.force_refresh(refresher)
    end)
  end

  defp put_client(child_opts, nil), do: child_opts
  defp put_client(child_opts, mqtt_name), do: Keyword.put_new(child_opts, :mqtt_client, mqtt_name)

  # The emqtt transport reads the enrolled identity from storage.
  defp with_transport_storage(child_opts, storage) do
    Keyword.update(
      child_opts,
      :transport_opts,
      [storage: storage],
      &Keyword.put_new(&1, :storage, storage)
    )
  end

  defp enabled(opts, key) do
    case Keyword.get(opts, key) do
      :disabled -> nil
      other -> other
    end
  end

  defp wire(nil, telemetry, _components, _mqtt_name), do: {nil, telemetry}

  defp wire(contract, telemetry, components, mqtt_name) do
    refresher = Keyword.get(contract, :name, Contract.Refresh)
    on_change = Keyword.get(contract, :on_change)

    appliers =
      for {mod, child_opts} <-
            components ++ if(telemetry, do: [{Telemetry.Pipeline, telemetry}], else: []) do
        {mod, Keyword.get(child_opts, :name, mod)}
      end

    contract =
      Keyword.put(contract, :on_change, fn bundle ->
        if on_change, do: on_change.(bundle)
        # The bundle may name the broker; connect before the topics are
        # applied.
        if mqtt_name, do: MQTT.Client.refresh(mqtt_name)
        Enum.each(appliers, fn {mod, name} -> mod.apply_contract(name, bundle) end)
      end)

    telemetry =
      telemetry &&
        Keyword.put_new(telemetry, :on_contract_refresh, fn ->
          Contract.Refresh.force_refresh(refresher)
        end)

    {contract, telemetry}
  end
end
