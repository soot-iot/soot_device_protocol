defmodule SootDeviceProtocol.Telemetry.WindowsTest do
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.Telemetry.Windows

  defp binding(field, type), do: %{field: field, metric: "m." <> field, type: type, tags: %{}}
  defp samples(pairs), do: Enum.map(pairs, fn {ts, value} -> %{timestamp: ts, value: value} end)

  defp build(series, opts),
    do: Windows.build(series, Keyword.merge([resolution: 60, upto: 600], opts))

  test "window_end/2 and last_complete/2" do
    assert Windows.window_end(1, 60) == 60
    assert Windows.window_end(60, 60) == 60
    assert Windows.window_end(61, 60) == 120
    assert Windows.last_complete(119, 60) == 60
    assert Windows.last_complete(120, 60) == 120
  end

  test "last_value takes the last snapshot of each window" do
    series = [
      {binding("t", :last_value),
       samples([{10, 1.0}, {59, 2.0}, {60, 3.0}, {61, 4.0}, {200, 5.0}])}
    ]

    assert [
             %{at: 60, values: %{"t" => 3.0}},
             %{at: 120, values: %{"t" => 4.0}},
             %{at: 240, values: %{"t" => 5.0}}
           ] = build(series, [])
  end

  test "only windows in (cursor, upto] are produced" do
    series = [{binding("t", :last_value), samples(for ts <- 60..600//60, do: {ts, ts})}]

    assert [%{at: 180}, %{at: 240}] = build(series, cursor: 120, upto: 240)
  end

  test "counters and sums report the increase per window, from the snapshot before the cursor" do
    series = [
      {binding("n", :counter),
       samples([{50, 5}, {60, 7}, {90, 8}, {120, 12}, {180, 12}, {240, 20}])}
    ]

    assert [
             %{at: 120, values: %{"n" => 5}, totals: %{"n" => 12}},
             %{at: 180, values: %{"n" => 0}, totals: %{"n" => 12}},
             %{at: 240, values: %{"n" => 8}, totals: %{"n" => 20}}
           ] = build(series, cursor: 60)
  end

  test "with no history at all before it, a counter's first value is its increase from zero" do
    series = [{binding("n", :sum), samples([{30, 4}, {90, 10}])}]

    assert [%{at: 60, values: %{"n" => 4}}, %{at: 120, values: %{"n" => 6}}] = build(series, [])
  end

  test "the persisted total is the baseline when the history before the cursor is gone" do
    series = [{binding("n", :counter), samples([{3600, 150}, {7200, 170}])}]

    assert [%{at: 3600, values: %{"n" => 50}}, %{at: 7200, values: %{"n" => 20}}] =
             build(series, cursor: 600, upto: 7200, totals: %{"n" => 100})
  end

  test "a total that went down is taken as restarted from zero" do
    series = [{binding("n", :counter), samples([{60, 100}, {120, 3}, {180, 5}])}]

    assert [%{at: 120, values: %{"n" => 3}}, %{at: 180, values: %{"n" => 2}}] =
             build(series, cursor: 60)
  end

  test "coarser history after a long gap yields fewer rows whose increases still add up" do
    # per-minute snapshots rolled off; hourly ones remain
    series = [
      {binding("n", :counter), samples([{0, 0}, {3600, 600}, {7200, 1300}, {7260, 1310}])},
      {binding("t", :last_value), samples([{0, 20.0}, {3600, 21.0}, {7200, 22.0}, {7260, 22.5}])}
    ]

    rows = build(series, cursor: 0, upto: 7260)

    assert Enum.map(rows, & &1.at) == [3600, 7200, 7260]
    assert rows |> Enum.map(& &1.values["n"]) |> Enum.sum() == 1310
    assert Enum.map(rows, & &1.values["t"]) == [21.0, 22.0, 22.5]
  end

  test "summary deltas are merged into each window" do
    deltas = [
      %{timestamp: 30, average: 10.0, std_dev: 0.0, reports: 1},
      %{timestamp: 60, average: 20.0, std_dev: 0.0, reports: 1},
      %{timestamp: 90, average: 4.0, std_dev: 2.0, reports: 3},
      %{timestamp: 100, average: 0.0, std_dev: 0.0, reports: 0}
    ]

    series = [
      {binding("avg", :summary), deltas},
      {binding("sd", {:summary, :std_dev}), deltas},
      {binding("count", {:summary, :reports}), deltas}
    ]

    assert [first, second] = build(series, [])

    assert %{at: 60, values: %{"avg" => 15.0, "count" => 2}} = first
    assert_in_delta first.values["sd"], 7.0710678, 1.0e-6

    assert %{at: 120, values: %{"avg" => 4.0, "count" => 3}} = second
    assert_in_delta second.values["sd"], 2.0, 1.0e-9
  end

  test "metrics are joined by window; a window missing one metric still has a row" do
    series = [
      {binding("t", :last_value), samples([{60, 20.0}, {120, 21.0}])},
      {binding("h", :last_value), samples([{120, 40.0}])},
      {binding("n", :counter), samples([{60, 1}, {120, 2}])}
    ]

    assert [
             %{at: 60, values: %{"t" => 20.0, "n" => 1} = first},
             %{at: 120, values: %{"t" => 21.0, "h" => 40.0, "n" => 1}}
           ] = build(series, [])

    refute Map.has_key?(first, "h")
  end

  test "totals carry forward over windows without cumulative samples and non-numeric values are ignored" do
    series = [
      {binding("n", :counter), samples([{60, 5}])},
      {binding("t", :last_value), samples([{60, 1.0}, {120, nil}, {180, 2.0}])}
    ]

    assert [%{at: 60, totals: %{"n" => 5}}, %{at: 180, totals: %{"n" => 5}}] =
             build(series, totals: %{"n" => 1, "other" => 9})
  end

  test "no samples, no rows" do
    assert build([{binding("t", :last_value), []}, {binding("n", :counter), []}], []) == []
  end
end
