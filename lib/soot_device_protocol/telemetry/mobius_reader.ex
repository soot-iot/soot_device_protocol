defmodule SootDeviceProtocol.Telemetry.MobiusReader do
  @moduledoc """
  Reads the samples `SootDeviceProtocol.Telemetry.Windows` needs out of
  a running Mobius instance, through `Mobius.Data`.

  Counters, sums and last values are read from the start of the retained
  history: the pipeline needs the snapshot just before its cursor as the
  baseline for the first increase, and the whole history is at most a
  few hundred snapshots. Summaries are read as Mobius's own
  per-snapshot deltas, which already account for the baseline.
  """

  alias SootDeviceProtocol.Telemetry.Windows

  @doc """
  Samples for `binding`, ascending by timestamp, up to and including
  `upto` (Unix seconds). `cursor` is the end of the last uploaded
  window, or `nil`.
  """
  @spec read(Mobius.instance(), Windows.binding(), integer() | nil, integer()) ::
          {:ok, Windows.samples()} | {:error, :unavailable}
  def read(instance, %{metric: metric, type: type} = binding, cursor, upto) do
    tags = Map.get(binding, :tags, %{})

    case type do
      summary when summary == :summary or is_tuple(summary) ->
        Mobius.Data.summary_windows(metric, tags,
          mobius_instance: instance,
          from: (cursor || 0) + 1,
          to: upto
        )

      type when type in [:last_value, :counter, :sum] ->
        with {:ok, rows} <-
               Mobius.Data.metrics(metric, type, tags,
                 mobius_instance: instance,
                 from: 0,
                 to: upto
               ) do
          {:ok, Enum.sort_by(rows, & &1.timestamp)}
        end
    end
  end
end
