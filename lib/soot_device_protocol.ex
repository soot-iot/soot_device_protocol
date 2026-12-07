defmodule SootDeviceProtocol do
  @moduledoc """
  Imperative device-side runtime for the Soot framework.

    * `SootDeviceProtocol.Enrollment` — bootstrap cert + token to
      operational mTLS identity.
    * `SootDeviceProtocol.Contract.Refresh` — fetches and verifies the
      contract bundle.
    * `SootDeviceProtocol.MQTT.Client` — MQTT 5 transport.
    * `SootDeviceProtocol.Shadow.Sync` — shadow reconciliation.
    * `SootDeviceProtocol.Commands.Dispatcher` — command handling.
    * `SootDeviceProtocol.Telemetry.Pipeline` — uploads Mobius history
      and immediate rows as Arrow IPC batches.

  Each is a supervised GenServer with its own API;
  `SootDeviceProtocol.Supervisor` starts them in order and wires
  contract refresh to the telemetry pipeline. `SootDeviceProtocol.Storage`
  persists identity, contract and upload progress across reboots.
  """
end
