defmodule SootDeviceProtocol.Application do
  @moduledoc false
  # The only process the library runs on its own: the bookkeeping for
  # the default HTTP client's connection pools. Everything else is
  # started by the host (`SootDeviceProtocol.Supervisor`).

  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([SootDeviceProtocol.HTTPClient.HTTPC.Profiles],
      strategy: :one_for_one,
      name: SootDeviceProtocol.ApplicationSupervisor
    )
  end
end
