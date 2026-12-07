defmodule SootDeviceProtocol.Telemetry.Clock do
  @moduledoc """
  Whether the wall clock can be trusted for telemetry timestamps.

  A device without a battery-backed clock boots with a wrong time and
  only learns the real one once it has network time. Until then the
  telemetry pipeline uploads nothing (see "Before the clock is set" in
  `SootDeviceProtocol.Telemetry.Pipeline`).

  `synchronized?/0` is the pipeline's default check:

    * If [`NervesTime`](https://hexdocs.pm/nerves_time) is loaded and
      running, its `NervesTime.synchronized?/0` decides. `nerves_time`
      is not a dependency of this library; it is detected at runtime.
    * Otherwise the clock is trusted when it is not earlier than
      `floor/0`, the day before this library was compiled. A clock that
      reads earlier than the firmware's own build is certainly unset.

  Pass the pipeline a `:time_synchronized?` function to use another
  source (a GNSS fix, an RTC status bit, `fn -> true end` for a host
  with a trusted clock).

  This module is also a `Mobius.Clock`: `{Mobius, clock:
  SootDeviceProtocol.Telemetry.Clock, ...}` makes Mobius hold back and
  re-stamp the snapshots it takes before the clock is set.
  """

  @behaviour Mobius.Clock

  @floor System.os_time(:second) - 86_400

  @doc "Unix seconds before which the clock is taken to be unset."
  @spec floor() :: integer()
  def floor, do: @floor

  @doc "See the module documentation."
  @impl true
  @spec synchronized?() :: boolean()
  def synchronized? do
    case nerves_time(NervesTime) do
      nil -> System.os_time(:second) >= @floor
      synchronized? -> synchronized?
    end
  end

  # The module is passed in so that nothing here refers to a function of
  # a library that may not be there.
  defp nerves_time(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :synchronized?, 0) do
      try do
        module.synchronized?() == true
      catch
        # loaded but not started (a host build)
        :exit, _ -> nil
      end
    end
  end
end
