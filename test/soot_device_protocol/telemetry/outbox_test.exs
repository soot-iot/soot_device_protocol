defmodule SootDeviceProtocol.Telemetry.OutboxTest do
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.Telemetry.Outbox

  setup do
    %{outbox: Outbox.open()}
  end

  defp fill(outbox, stream, seqs, bytes \\ 10) do
    Enum.each(seqs, &Outbox.append(outbox, stream, &1, %{n: &1}, bytes, &1))
  end

  test "take/3 returns the oldest entries of one stream in sequence order", %{outbox: outbox} do
    fill(outbox, "a", [3, 1, 2])
    fill(outbox, "b", [1])

    assert [%{seq: 1, row: %{n: 1}, bytes: 10, at: 1}, %{seq: 2}] = Outbox.take(outbox, "a", 2)
    assert Outbox.take(outbox, "missing", 5) == []
  end

  test "drop/3 removes entries up to a sequence, for that stream only", %{outbox: outbox} do
    fill(outbox, "a", 1..5)
    fill(outbox, "b", 1..2)
    :ok = Outbox.drop(outbox, "a", 3)

    assert Enum.map(Outbox.take(outbox, "a", 10), & &1.seq) == [4, 5]
    assert length(Outbox.take(outbox, "b", 10)) == 2
  end

  test "stats/1 counts rows and bytes in total and per stream", %{outbox: outbox} do
    fill(outbox, "a", 1..2, 10)
    fill(outbox, "b", 1..1, 4)

    assert %{rows: 3, bytes: 24, streams: %{"a" => %{rows: 2, bytes: 20}, "b" => %{rows: 1}}} =
             Outbox.stats(outbox)
  end

  test "prune/3 drops the oldest entries across streams until within the row budget", %{
    outbox: outbox
  } do
    # oldest by arrival, whatever clock the rows were stamped with
    Outbox.append(outbox, "b", 1, %{}, 1, {:monotonic, 5})
    Outbox.append(outbox, "a", 1, %{}, 1, 100)
    Outbox.append(outbox, "a", 2, %{}, 1, 50)

    assert Outbox.first_seq(outbox, "b") == 1
    assert Outbox.prune(outbox, 2, 1_000) == 1
    assert Outbox.take(outbox, "b", 10) == []
    assert Outbox.first_seq(outbox, "b") == nil
    assert length(Outbox.take(outbox, "a", 10)) == 2
  end

  test "prune/3 enforces the byte budget and is a no-op within budget", %{outbox: outbox} do
    fill(outbox, "a", 1..10, 100)

    assert Outbox.prune(outbox, 100, 10_000) == 0
    assert Outbox.prune(outbox, 100, 350) == 7
    assert Enum.map(Outbox.take(outbox, "a", 10), & &1.seq) == [8, 9, 10]
  end
end
