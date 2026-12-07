defmodule SootDeviceProtocol.Supervisor do
  @moduledoc """
  `:rest_for_one` supervisor that brings up the device-side runtime:

      ├─ Enrollment
      ├─ MQTT.Client
      ├─ Contract.Refresh
      ├─ Shadow.Sync
      ├─ Commands.Dispatcher
      └─ Telemetry.Pipeline

  Storage is opened by the caller and passed in. Mobius, which the
  telemetry pipeline reads from, is also the caller's to start (before
  this supervisor) and is named through the pipeline's `:mobius` option.

  When both the contract refresher and the telemetry pipeline are
  configured they are wired to each other: a new contract bundle is
  handed to the pipeline (`Telemetry.Pipeline.apply_contract/2`, after
  any `:on_change` the caller supplied), and the pipeline's
  `:on_contract_refresh` defaults to forcing a refresh.

  ## Options

    * `:storage`          — `t:SootDeviceProtocol.Storage.binding/0`
                            (required).
    * `:enrollment`       — keyword passed to
                            `SootDeviceProtocol.Enrollment.start_link/1`.
    * `:mqtt`             — keyword passed to
                            `SootDeviceProtocol.MQTT.Client.start_link/1`.
                            `:storage` is added to its `:transport_opts`
                            so the emqtt transport connects with the
                            enrolled identity.
    * `:contract_refresh` — keyword passed to
                            `SootDeviceProtocol.Contract.Refresh.start_link/1`.
    * `:shadow`           — keyword passed to
                            `SootDeviceProtocol.Shadow.Sync.start_link/1`.
    * `:commands`         — keyword passed to
                            `SootDeviceProtocol.Commands.Dispatcher.start_link/1`.
    * `:telemetry`        — keyword passed to
                            `SootDeviceProtocol.Telemetry.Pipeline.start_link/1`.

  Every component except enrollment is left out when its option is
  absent, `nil` or `:disabled`.
  """

  use Supervisor

  alias SootDeviceProtocol.{Commands, Contract, Enrollment, MQTT, Shadow, Telemetry}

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
    {contract, telemetry} = wire(enabled(opts, :contract_refresh), enabled(opts, :telemetry))

    [
      {Enrollment, Keyword.get(opts, :enrollment, [])},
      {MQTT.Client, enabled(opts, :mqtt)},
      {Contract.Refresh, contract},
      {Shadow.Sync, enabled(opts, :shadow)},
      {Commands.Dispatcher, enabled(opts, :commands)},
      {Telemetry.Pipeline, telemetry}
    ]
    |> Enum.reject(fn {_mod, child_opts} -> is_nil(child_opts) end)
    |> Enum.map(fn
      {MQTT.Client, child_opts} -> {MQTT.Client, with_transport_storage(child_opts, storage)}
      {Commands.Dispatcher, child_opts} -> {Commands.Dispatcher, child_opts}
      {mod, child_opts} -> {mod, Keyword.put_new(child_opts, :storage, storage)}
    end)
  end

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

  defp wire(contract, telemetry) when is_list(contract) and is_list(telemetry) do
    refresher = Keyword.get(contract, :name, Contract.Refresh)
    pipeline = Keyword.get(telemetry, :name, Telemetry.Pipeline)
    on_change = Keyword.get(contract, :on_change)

    contract =
      Keyword.put(contract, :on_change, fn bundle ->
        if on_change, do: on_change.(bundle)
        Telemetry.Pipeline.apply_contract(pipeline, bundle)
      end)

    telemetry =
      Keyword.put_new(telemetry, :on_contract_refresh, fn ->
        Contract.Refresh.force_refresh(refresher)
      end)

    {contract, telemetry}
  end

  defp wire(contract, telemetry), do: {contract, telemetry}
end
