defmodule SootDeviceProtocol.Telemetry.Encoder.Arrow do
  @moduledoc """
  Default `SootDeviceProtocol.Telemetry.Encoder`: one Arrow IPC *stream*
  per batch, which is what the backend hands to ClickHouse as
  `INSERT ... FORMAT ArrowStream`.

  The columns come from the stream's contract descriptor
  (`SootDeviceProtocol.Telemetry.Descriptor`), in declaration order:

    * `server_set` fields are left out; the backend fills them.
    * The `monotonic` field is filled from each row's sequence number
      unless the row carries a value for it.
    * `required` fields are non-nullable columns; a row without a value
      for one is an error.
    * `dictionary: true` on a `string` or `binary` field produces a
      dictionary-encoded column (int32 indices). The flag is ignored on
      other types, where a dictionary saves nothing.

  ## Row values

  Rows are maps keyed by field name (string or atom).

  | field type          | accepted value                                           |
  | ------------------- | -------------------------------------------------------- |
  | `int*`, `uint*`     | integer in range                                         |
  | `float32`/`float64` | float or integer                                         |
  | `bool`              | `true` / `false`                                         |
  | `string`            | valid UTF-8 binary, or an atom other than `nil`/booleans |
  | `binary`            | binary                                                   |
  | `timestamp_*`       | integer count of the unit since the epoch, `DateTime`, or `NaiveDateTime` (taken as UTC) |
  | `date32`            | `Date`, or integer days since 1970-01-01                 |

  Anything else, a key that is not a client field of the descriptor, or
  a missing required value returns `{:error, reason}` naming the row
  index and field; nothing is encoded.
  """

  @behaviour SootDeviceProtocol.Telemetry.Encoder

  alias Arrow.{Array, Type}
  alias Arrow.Ipc.Stream, as: ArrowStream
  alias SootDeviceProtocol.Telemetry.Descriptor

  @content_type "application/vnd.apache.arrow.stream"

  @doc "The content type of an encoded batch."
  @spec content_type() :: String.t()
  def content_type, do: @content_type

  @impl true
  def encode(descriptor, entries) when is_list(entries) do
    with {:ok, fields} <- normalize(descriptor),
         fields = Descriptor.client_fields(fields),
         {:ok, columns} <- columns(fields, entries) do
      build(fields, columns)
    end
  end

  @doc """
  Check one row against the descriptor without encoding it. Used by the
  pipeline to reject a bad row when it is reported instead of when its
  batch is uploaded.
  """
  @spec validate(map() | list(), map()) :: :ok | {:error, term()}
  def validate(descriptor, row) when is_map(row) do
    with {:ok, fields} <- normalize(descriptor),
         {:ok, _columns} <- columns(Descriptor.client_fields(fields), [{0, row}]) do
      :ok
    end
  end

  @doc """
  Decode an encoded batch back into rows: a list of maps keyed by field
  name, holding the raw column values (timestamps and dates as
  integers). For tests and debugging.
  """
  @spec decode(binary()) :: {:ok, [map()]} | {:error, term()}
  def decode(binary) when is_binary(binary) do
    with {:ok, %{schema: schema, batches: batches, dictionaries: dictionaries}} <-
           ArrowStream.decode(binary) do
      names = Enum.map(schema.fields, & &1.name)

      rows =
        Enum.flat_map(batches, fn batch ->
          batch.columns
          |> Enum.map(&Array.to_list(&1, dictionaries))
          |> Enum.zip_with(&Map.new(Enum.zip(names, &1)))
        end)

      {:ok, rows}
    end
  end

  # ─── columns ─────────────────────────────────────────────────────────

  defp normalize(descriptor), do: Descriptor.normalize(descriptor)

  defp columns([], _entries), do: {:error, :no_client_fields}

  defp columns(fields, entries) do
    known = MapSet.new(fields, & &1.name)

    entries
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {{seq, row}, index}, {:ok, acc} ->
      case row_values(fields, known, seq, row, index) do
        {:ok, values} -> {:cont, {:ok, [values | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, reversed} ->
        rows = Enum.reverse(reversed)

        {:ok,
         if(rows == [], do: Enum.map(fields, fn _ -> [] end), else: Enum.zip_with(rows, & &1))}

      {:error, _} = err ->
        err
    end
  end

  defp row_values(fields, known, seq, row, index) when is_map(row) do
    row = Map.new(row, fn {k, v} -> {to_string(k), v} end)

    case Enum.reject(Map.keys(row), &MapSet.member?(known, &1)) do
      [] -> known_values(fields, seq, row, index)
      unknown -> {:error, {:unknown_fields, %{row: index, fields: Enum.sort(unknown)}}}
    end
  end

  defp row_values(_fields, _known, _seq, _row, index),
    do: {:error, {:invalid_row, %{row: index}}}

  defp known_values(fields, seq, row, index) do
    fields
    |> Enum.reduce_while({:ok, []}, fn field, {:ok, acc} ->
      case field_value(field, row, seq) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, reason} -> {:halt, {:error, {reason, %{row: index, field: field.name}}}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      err -> err
    end
  end

  defp field_value(field, row, seq) do
    value =
      case Map.get(row, field.name) do
        nil when field.monotonic -> seq
        other -> other
      end

    cond do
      is_nil(value) and field.required -> {:error, :missing_required}
      is_nil(value) -> {:ok, nil}
      true -> cast(field.type, value)
    end
  end

  # ─── value casting ───────────────────────────────────────────────────

  @int_ranges %{
    int8: -0x80..0x7F,
    int16: -0x8000..0x7FFF,
    int32: -0x8000_0000..0x7FFF_FFFF,
    int64: -0x8000_0000_0000_0000..0x7FFF_FFFF_FFFF_FFFF,
    uint8: 0..0xFF,
    uint16: 0..0xFFFF,
    uint32: 0..0xFFFF_FFFF,
    uint64: 0..0xFFFF_FFFF_FFFF_FFFF
  }

  @int_types Map.keys(@int_ranges)

  defp cast(type, value) when type in @int_types and is_integer(value) do
    if value in Map.fetch!(@int_ranges, type), do: {:ok, value}, else: {:error, :out_of_range}
  end

  defp cast(type, value) when type in [:float32, :float64] and is_float(value), do: {:ok, value}

  defp cast(type, value) when type in [:float32, :float64] and is_integer(value) do
    {:ok, value * 1.0}
  rescue
    ArithmeticError -> {:error, :out_of_range}
  end

  defp cast(:bool, value) when is_boolean(value), do: {:ok, value}

  defp cast(:string, value) when is_binary(value) do
    if String.valid?(value), do: {:ok, value}, else: {:error, :invalid_utf8}
  end

  defp cast(:string, value) when is_atom(value) and not is_boolean(value),
    do: {:ok, Atom.to_string(value)}

  defp cast(:binary, value) when is_binary(value), do: {:ok, value}

  defp cast(:timestamp_us, value), do: timestamp(value, :microsecond)
  defp cast(:timestamp_ms, value), do: timestamp(value, :millisecond)
  defp cast(:timestamp_s, value), do: timestamp(value, :second)

  defp cast(:date32, %Date{} = date), do: {:ok, Date.diff(date, ~D[1970-01-01])}
  defp cast(:date32, value) when is_integer(value), do: cast(:int32, value)

  defp cast(_type, _value), do: {:error, :invalid_value}

  defp timestamp(value, _unit) when is_integer(value), do: cast(:int64, value)
  defp timestamp(%DateTime{} = dt, unit), do: {:ok, DateTime.to_unix(dt, unit)}

  defp timestamp(%NaiveDateTime{} = ndt, unit),
    do: {:ok, ndt |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(unit)}

  defp timestamp(_value, _unit), do: {:error, :invalid_value}

  # ─── arrow ───────────────────────────────────────────────────────────

  defp build(fields, columns) do
    {arrow_fields, arrays, dictionaries} =
      fields
      |> Enum.zip(columns)
      |> Enum.with_index()
      |> Enum.reduce({[], [], %{}}, fn {{field, values}, id}, {fs, as, ds} ->
        type = arrow_type(field.type)

        if dictionary?(field) do
          {indices, dictionary} = Array.dictionary_from_list(type, values)

          arrow_field =
            Arrow.field(field.name, type,
              nullable: not field.required,
              dictionary: Arrow.dictionary_encoding(id, Type.int32())
            )

          {[arrow_field | fs], [Array.dictionary(id, indices) | as], Map.put(ds, id, dictionary)}
        else
          arrow_field = Arrow.field(field.name, type, nullable: not field.required)
          {[arrow_field | fs], [Array.from_list(arrow_field, values) | as], ds}
        end
      end)

    schema = Arrow.schema(Enum.reverse(arrow_fields))
    batch = Arrow.record_batch(schema, Enum.reverse(arrays))
    body = schema |> ArrowStream.encode_to_iodata([batch], dictionaries) |> IO.iodata_to_binary()

    {:ok, %{body: body, content_type: @content_type}}
  rescue
    e in ArgumentError -> {:error, {:arrow, Exception.message(e)}}
  end

  defp dictionary?(%{dictionary: true, type: type}) when type in [:string, :binary], do: true
  defp dictionary?(_field), do: false

  defp arrow_type(:int8), do: Type.int8()
  defp arrow_type(:int16), do: Type.int16()
  defp arrow_type(:int32), do: Type.int32()
  defp arrow_type(:int64), do: Type.int64()
  defp arrow_type(:uint8), do: Type.uint8()
  defp arrow_type(:uint16), do: Type.uint16()
  defp arrow_type(:uint32), do: Type.uint32()
  defp arrow_type(:uint64), do: Type.uint64()
  defp arrow_type(:float32), do: Type.float32()
  defp arrow_type(:float64), do: Type.float64()
  defp arrow_type(:bool), do: Type.bool()
  defp arrow_type(:string), do: Type.utf8()
  defp arrow_type(:binary), do: Type.binary()
  defp arrow_type(:timestamp_us), do: Type.timestamp(:microsecond, "UTC")
  defp arrow_type(:timestamp_ms), do: Type.timestamp(:millisecond, "UTC")
  defp arrow_type(:timestamp_s), do: Type.timestamp(:second, "UTC")
  defp arrow_type(:date32), do: Type.date32()
end
