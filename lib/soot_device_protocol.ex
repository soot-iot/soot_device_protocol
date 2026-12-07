defmodule SootDeviceProtocol do
  @moduledoc """
  Imperative device-side runtime for the Soot framework.

    * `SootDeviceProtocol.Enrollment` — bootstrap cert + token to
      operational mTLS identity: a certificate, a device id and a
      tenant id (`SootDeviceProtocol.Identity`).
    * `SootDeviceProtocol.Contract.Refresh` — fetches and verifies the
      contract bundle (`SootDeviceProtocol.Contract.Bundle`), against
      the trust anchors of `SootDeviceProtocol.Trust`.
    * `SootDeviceProtocol.MQTT.Client` — MQTT 5 connection as the
      enrolled device, to the broker the bundle names.
    * `SootDeviceProtocol.Shadow.Sync` — shadow reconciliation.
    * `SootDeviceProtocol.Commands.Dispatcher` — handles the backend's
      commands.
    * `SootDeviceProtocol.Actions` — calls the backend's actions.
    * `SootDeviceProtocol.Telemetry.Pipeline` — uploads Mobius history
      and immediate rows as Arrow IPC batches.

  Each is a supervised GenServer with its own API;
  `SootDeviceProtocol.Supervisor` starts them in order and hands every
  new contract bundle to the components configured by it: stream
  schemas to the pipeline, topics and payload formats to shadow,
  commands and actions. `SootDeviceProtocol.Storage` persists identity,
  contract and upload progress across reboots.
  """
end
