defmodule SootDeviceProtocol.Telemetry.Windows do
  @moduledoc """
  Turns Mobius history into the rows of a batch stream: one row per
  time window, one column per bound metric.

  This module is pure. `SootDeviceProtocol.Telemetry.MobiusReader`
  fetches the samples; the pipeline encodes and uploads the rows.

  ## Windows

  A window is `resolution` seconds wide, aligned to the Unix epoch, and
  named by its end: the window ending at `e` covers snapshots stamped
  `e - resolution < ts <= e`. A row is produced for every window that
  ends after `cursor` and at or before `upto` and has data for at least
  one metric. Its values, per metric type:

    * `:last_value` — the value in the window's last snapshot, if the
      metric was actually reported recently enough (see "Stale last
      values").
    * `:counter`, `:sum` — the increase over the window. Mobius stores
      these as running totals, so the increase is the difference
      between consecutive snapshots, credited to the window the later
      snapshot falls in. A total that went down (Mobius restarted
      without its saved state) is taken to have restarted from zero.
    * `:summary` (same as `{:summary, :average}`), `{:summary,
      :std_dev}`, `{:summary, :reports}` — statistics over the
      observations Mobius attributes to the window, merged from its
      per-snapshot summary deltas.

  Two Mobius properties show through. A `:sum` metric only accepts
  integer measurements. And Mobius computes a summary delta between two
  snapshots, so observations made before a summary metric's very first
  snapshot (at most one scrape interval), or in the interval in which
  its accumulator was reset, are in no window.

  ## Stale last values

  Mobius holds a last value until it is replaced, and writes it into
  every snapshot. A sensor that stopped reporting would therefore keep
  producing rows with its final reading. To prevent that, a
  `:last_value` binding is paired with a Mobius *counter* on the same
  metric, which counts the reports (`freshness` in `build/2`). A
  window gets the value only if at least one report was counted in the
  last `max_age` seconds up to the window's end; `max_age` defaults to
  the resolution, meaning "reported during this very window". Otherwise
  the field is absent from the row, which the encoder turns into a null,
  or, for a `required` field, the pipeline skips the row.

  A binding with `max_age: :infinity` opts out and holds the last value
  indefinitely, which suits state that is set rarely and stays true (a
  configured setpoint), not a sensor reading.

  ## What survives a gap

  Mobius keeps snapshots in tiers (by default every second for 2
  minutes, every minute for 2 hours, every hour for 2 days, every day
  for 60 days). When the cursor is further back than a tier reaches,
  the only snapshots left for that stretch are the coarser tier's, so
  there are fewer rows: one per retained snapshot. Increases and
  summaries stay exact, because each retained snapshot carries
  everything accumulated since the one before it; `:last_value`
  columns only have the values at those snapshots.
  """

  @type metric_type ::
          :last_value | :counter | :sum | :summary | {:summary, :average | :std_dev | :reports}

  @type binding :: %{
          required(:field) => String.t(),
          required(:metric) => String.t(),
          required(:type) => metric_type(),
          optional(:tags) => map(),
          optional(:max_age_s) => pos_integer() | :infinity
        }

  @typedoc """
  Samples for one binding, ascending by timestamp: Mobius metric rows
  (`%{timestamp:, value:}`) for `:last_value`, `:counter` and `:sum`;
  `Mobius.Data.summary_windows/3` maps for the summary types.
  """
  @type samples :: [map()]

  @type row :: %{
          at: integer(),
          values: %{String.t() => number()},
          totals: %{String.t() => number()}
        }

  @doc """
  Build the rows for windows ending in `(cursor, upto]`.

  Options: `:resolution` (seconds), `:upto`, `:cursor`, `:totals`, and
  `:freshness`, a map from the field of a `:last_value` binding to
  `%{reports: samples, max_age: seconds}` where `samples` are the
  report counter's Mobius rows. A `:last_value` field without an entry
  is not checked for staleness.

  `series` pairs each binding with its samples. `totals` holds, per
  cumulative field, the running total as of `cursor` (from the previous
  upload); it is only consulted when the history no longer holds a
  snapshot at or before the cursor. Each returned row carries the
  totals as of its window, to be persisted with the cursor once the row
  has been uploaded.
  """
  @spec build([{binding(), samples()}], keyword()) :: [row()]
  def build(series, opts) do
    resolution = Keyword.fetch!(opts, :resolution)
    upto = Keyword.fetch!(opts, :upto)
    cursor = Keyword.get(opts, :cursor) || 0
    totals = Keyword.get(opts, :totals, %{})
    freshness = Keyword.get(opts, :freshness, %{})
    range = %{cursor: cursor, upto: upto, resolution: resolution, totals: totals}

    {values, totals_by_window} =
      Enum.reduce(series, {%{}, %{}}, fn {binding, samples}, {values, totals_acc} ->
        {points, running} = points(binding, samples, range, Map.get(freshness, binding.field))

        values =
          Enum.reduce(points, values, fn {window, value}, acc ->
            Map.update(acc, window, %{binding.field => value}, &Map.put(&1, binding.field, value))
          end)

        totals_acc =
          Enum.reduce(running, totals_acc, fn {window, key, total}, acc ->
            Map.update(acc, window, %{key => total}, &Map.put(&1, key, total))
          end)

        {values, totals_acc}
      end)

    # Walk every window that has values or a running total, so a row
    # carries the totals of all windows up to its own.
    (Map.keys(values) ++ Map.keys(totals_by_window))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map_reduce(totals, fn window, carried ->
      carried = Map.merge(carried, Map.get(totals_by_window, window, %{}))

      case values do
        %{^window => row_values} ->
          {[%{at: window, values: row_values, totals: carried}], carried}

        _ ->
          {[], carried}
      end
    end)
    |> elem(0)
  end

  @doc "The key under which a `:last_value` field's report count is kept in a row's totals."
  @spec reports_key(String.t()) :: String.t()
  def reports_key(field), do: field <> "#reports"

  @doc "End of the window `ts` falls in."
  @spec window_end(integer(), pos_integer()) :: integer()
  def window_end(ts, resolution), do: div(ts + resolution - 1, resolution) * resolution

  @doc "End of the last window that is complete at `now`."
  @spec last_complete(integer(), pos_integer()) :: integer()
  def last_complete(now, resolution), do: div(now, resolution) * resolution

  # ─── per metric type ─────────────────────────────────────────────────

  # Returns {[{window, value}], [{window, totals_key, running_total}]}.
  defp points(%{type: :last_value}, samples, range, nil) do
    {last_values(samples, range), []}
  end

  defp points(%{type: :last_value, field: field}, samples, range, %{reports: reports} = fresh) do
    key = reports_key(field)
    {before, increases, running} = increases(reports, key, range)
    max_age = Map.get(fresh, :max_age) || range.resolution

    # Windows in which the metric was reported: after the cursor from
    # the exact increases, before it (only looked at when max_age
    # reaches back that far) from the differences between snapshots.
    reported =
      increases
      |> Enum.filter(fn {_window, increase} -> increase > 0 end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.concat(reported_before(before, range.resolution))

    points =
      samples
      |> last_values(range)
      |> Enum.filter(fn {window, _value} ->
        Enum.any?(reported, &(&1 <= window and &1 > window - max_age))
      end)

    {points, Enum.map(running, fn {window, total} -> {window, key, total} end)}
  end

  defp points(%{type: type, field: field}, samples, range, _fresh)
       when type in [:counter, :sum] do
    {_before, increases, running} = increases(samples, field, range)
    {increases, Enum.map(running, fn {window, total} -> {window, field, total} end)}
  end

  defp points(%{type: :summary} = binding, samples, range, fresh),
    do: points(%{binding | type: {:summary, :average}}, samples, range, fresh)

  defp points(%{type: {:summary, stat}}, samples, range, _fresh) do
    points =
      samples
      |> in_range(range.cursor, range.upto)
      |> Enum.filter(&(is_map_key(&1, :reports) and &1.reports > 0))
      |> Enum.group_by(&window_end(&1.timestamp, range.resolution))
      |> Enum.map(fn {window, deltas} -> {window, summarize(stat, deltas)} end)

    {points, []}
  end

  defp last_values(samples, range) do
    samples
    |> in_range(range.cursor, range.upto)
    |> Enum.reduce(%{}, fn %{timestamp: ts, value: value}, acc ->
      if is_number(value), do: Map.put(acc, window_end(ts, range.resolution), value), else: acc
    end)
    |> Map.to_list()
  end

  # Per-window increases of a running total after the cursor. Returns
  # the samples at or before the cursor, [{window, increase}] and
  # [{window, running_total}].
  defp increases(samples, key, range) do
    samples = Enum.filter(samples, &(is_number(&1.value) and &1.timestamp <= range.upto))
    {before, fresh} = Enum.split_while(samples, &(&1.timestamp <= range.cursor))

    baseline =
      case List.last(before) do
        %{value: value} -> value
        nil -> Map.get(range.totals, key, 0)
      end

    {increases, running, _last} =
      Enum.reduce(fresh, {%{}, %{}, baseline}, fn %{timestamp: ts, value: value},
                                                  {increases, running, previous} ->
        window = window_end(ts, range.resolution)
        increase = if value >= previous, do: value - previous, else: value

        {Map.update(increases, window, increase, &(&1 + increase)),
         Map.put(running, window, value), value}
      end)

    {before, Map.to_list(increases), Map.to_list(running)}
  end

  defp reported_before(before, resolution) do
    before
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.filter(fn [a, b] -> b.value != a.value end)
    |> Enum.map(fn [_a, b] -> window_end(b.timestamp, resolution) end)
  end

  defp in_range(samples, cursor, upto),
    do: Enum.filter(samples, &(&1.timestamp > cursor and &1.timestamp <= upto))

  # Each delta is the statistics of the observations between two
  # snapshots. Rebuild the sums they were computed from, add them up,
  # and compute the statistic over the merged window.
  defp summarize(stat, deltas) do
    {n, sum, sum_sq} =
      Enum.reduce(deltas, {0, 0.0, 0.0}, fn delta, {n, sum, sum_sq} ->
        k = delta.reports
        s = delta.average * k
        variance = Map.get(delta, :std_dev, 0.0) ** 2
        sq = if k > 1, do: (variance * k * (k - 1) + s * s) / k, else: s * s
        {n + k, sum + s, sum_sq + sq}
      end)

    case stat do
      :reports -> n
      :average -> sum / n
      :std_dev when n > 1 -> :math.sqrt(max(0.0, (n * sum_sq - sum * sum) / (n * (n - 1))))
      :std_dev -> 0.0
    end
  end
end
