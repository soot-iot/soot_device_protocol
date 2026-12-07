defmodule SootDeviceProtocol.Telemetry.Outbox do
  @moduledoc """
  Bounded in-memory queue for rows of *immediate* streams that have
  been reported but not yet accepted by the backend.

  It is not a store. Numeric history lives in Mobius; the outbox only
  bridges a failed or pending upload and is lost on restart. When it
  exceeds its row or byte budget the oldest rows are dropped.

  Rows are held in an `:ordered_set` ETS table keyed by
  `{stream, sequence}`. The pipeline owns the sequence numbers.
  """

  defstruct [:table]

  @type t :: %__MODULE__{table: :ets.tid()}
  @type stream :: String.t()
  @type entry :: %{
          seq: non_neg_integer(),
          row: map(),
          bytes: non_neg_integer(),
          at: at()
        }

  @typedoc """
  When a row was reported: microseconds since the epoch, or, for a row
  reported while the wall clock could not be trusted,
  `{:monotonic, System.monotonic_time(:microsecond)}`, which the
  pipeline converts once the clock is set.
  """
  @type at :: integer() | {:monotonic, integer()}

  @spec open() :: t()
  def open do
    %__MODULE__{table: :ets.new(:soot_telemetry_outbox, [:ordered_set, :protected])}
  end

  @doc "Queue `row` for `stream` under `seq`. `at` is when it was reported."
  @spec append(t(), stream(), non_neg_integer(), map(), non_neg_integer(), at()) :: :ok
  def append(%__MODULE__{table: table}, stream, seq, row, bytes, at) do
    # The last element orders rows across streams by arrival.
    order = :erlang.unique_integer([:monotonic])
    true = :ets.insert(table, {{stream, seq}, row, bytes, at, order})
    :ok
  end

  @doc "Sequence of the oldest entry of `stream`, or `nil`."
  @spec first_seq(t(), stream()) :: non_neg_integer() | nil
  def first_seq(%__MODULE__{} = outbox, stream) do
    case take(outbox, stream, 1) do
      [%{seq: seq}] -> seq
      [] -> nil
    end
  end

  @doc "The oldest `max_rows` entries of `stream`, oldest first."
  @spec take(t(), stream(), pos_integer()) :: [entry()]
  def take(%__MODULE__{table: table}, stream, max_rows) do
    spec = [
      {{{stream, :"$1"}, :"$2", :"$3", :"$4", :_}, [],
       [%{seq: :"$1", row: :"$2", bytes: :"$3", at: :"$4"}]}
    ]

    case :ets.select(table, spec, max_rows) do
      {entries, _continuation} -> entries
      :"$end_of_table" -> []
    end
  end

  @doc "Remove every entry of `stream` whose sequence is `<= up_to_seq`."
  @spec drop(t(), stream(), non_neg_integer()) :: :ok
  def drop(%__MODULE__{table: table}, stream, up_to_seq) do
    :ets.select_delete(table, [
      {{{stream, :"$1"}, :_, :_, :_, :_}, [{:"=<", :"$1", up_to_seq}], [true]}
    ])

    :ok
  end

  @doc "Row and byte counts, in total and per stream."
  @spec stats(t()) :: %{
          rows: non_neg_integer(),
          bytes: non_neg_integer(),
          streams: %{stream() => %{rows: non_neg_integer(), bytes: non_neg_integer()}}
        }
  def stats(%__MODULE__{table: table}) do
    :ets.foldl(
      fn {{stream, _seq}, _row, bytes, _at, _order}, acc ->
        per_stream =
          Map.update(acc.streams, stream, %{rows: 1, bytes: bytes}, fn s ->
            %{rows: s.rows + 1, bytes: s.bytes + bytes}
          end)

        %{rows: acc.rows + 1, bytes: acc.bytes + bytes, streams: per_stream}
      end,
      %{rows: 0, bytes: 0, streams: %{}},
      table
    )
  end

  @doc """
  Drop the oldest entries, across all streams, until the outbox holds at
  most `max_rows` rows and `max_bytes` bytes. Returns how many were
  dropped.
  """
  @spec prune(t(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def prune(%__MODULE__{table: table} = outbox, max_rows, max_bytes) do
    %{rows: rows, bytes: bytes} = stats(outbox)

    if rows <= max_rows and bytes <= max_bytes do
      0
    else
      table
      |> :ets.tab2list()
      |> Enum.sort_by(fn {_key, _row, _bytes, _at, order} -> order end)
      |> drop_oldest(table, rows - max_rows, bytes - max_bytes, 0)
    end
  end

  defp drop_oldest(
         [{key, _row, bytes, _at, _order} | rest],
         table,
         excess_rows,
         excess_bytes,
         dropped
       )
       when excess_rows > 0 or excess_bytes > 0 do
    :ets.delete(table, key)
    drop_oldest(rest, table, excess_rows - 1, excess_bytes - bytes, dropped + 1)
  end

  defp drop_oldest(_entries, _table, _excess_rows, _excess_bytes, dropped), do: dropped
end
