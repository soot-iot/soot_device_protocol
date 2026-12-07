defmodule SootDeviceProtocol.Telemetry.Encoder.ArrowTest do
  use ExUnit.Case, async: true

  alias Arrow.Ipc.Stream, as: ArrowStream
  alias SootDeviceProtocol.Telemetry.Descriptor
  alias SootDeviceProtocol.Telemetry.Encoder.Arrow, as: Encoder

  defp field(name, type, flags \\ []) do
    Map.merge(
      %{
        "name" => name,
        "type" => Atom.to_string(type),
        "required" => false,
        "dictionary" => false,
        "server_set" => false,
        "monotonic" => false
      },
      Map.new(flags, fn {k, v} -> {Atom.to_string(k), v} end)
    )
  end

  defp descriptor(fields), do: %{"name" => "t", "tenant_scope" => "shared", "fields" => fields}

  defp decode!(body) do
    {:ok, %{schema: schema, batches: [batch], dictionaries: dictionaries}} =
      ArrowStream.decode(body)

    columns =
      Map.new(Enum.zip(schema.fields, batch.columns), fn {f, column} ->
        {f.name, Arrow.Array.to_list(column, dictionaries)}
      end)

    {schema, columns}
  end

  # One sample value per allowed type, and what the column decodes to.
  @samples %{
    int8: {[-128, 127], [-128, 127]},
    int16: {[-32_768, 32_767], [-32_768, 32_767]},
    int32: {[-2_147_483_648, 2_147_483_647], [-2_147_483_648, 2_147_483_647]},
    int64:
      {[-9_223_372_036_854_775_808, 9_223_372_036_854_775_807],
       [-9_223_372_036_854_775_808, 9_223_372_036_854_775_807]},
    uint8: {[0, 255], [0, 255]},
    uint16: {[0, 65_535], [0, 65_535]},
    uint32: {[0, 4_294_967_295], [0, 4_294_967_295]},
    uint64: {[0, 18_446_744_073_709_551_615], [0, 18_446_744_073_709_551_615]},
    float32: {[1.5, 3], [1.5, 3.0]},
    float64: {[0.1, -7], [0.1, -7.0]},
    bool: {[true, false], [true, false]},
    string: {["héllo", :open], ["héllo", "open"]},
    binary: {[<<0, 255, 1>>, ""], [<<0, 255, 1>>, ""]},
    timestamp_us:
      {[~U[2026-12-07 10:00:00.123456Z], 1_700_000_000_000_001],
       [1_796_637_600_123_456, 1_700_000_000_000_001]},
    timestamp_ms:
      {[~U[2026-12-07 10:00:00.123Z], ~N[2026-12-07 10:00:00.123]],
       [1_796_637_600_123, 1_796_637_600_123]},
    timestamp_s: {[~U[2026-12-07 10:00:00Z], 5], [1_796_637_600, 5]},
    date32: {[~D[2026-12-07], 3], [20_794, 3]}
  }

  test "the samples cover every type the backend allows" do
    assert Enum.sort(Map.keys(@samples)) == Enum.sort(Descriptor.types())
  end

  for {type, {values, expected}} <- @samples do
    test "#{type} round-trips through Arrow.Ipc.Stream.decode/1" do
      type = unquote(type)
      values = unquote(Macro.escape(values))

      desc =
        descriptor([field("req", type, required: true), field("opt", type)])

      entries =
        values
        |> Enum.map(&%{"req" => &1, "opt" => &1})
        |> Kernel.++([%{"req" => hd(values)}])
        |> Enum.with_index(1)
        |> Enum.map(fn {row, seq} -> {seq, row} end)

      assert {:ok, %{body: body, content_type: "application/vnd.apache.arrow.stream"}} =
               Encoder.encode(desc, entries)

      {schema, columns} = decode!(body)
      expected = unquote(Macro.escape(expected))

      assert columns["req"] == expected ++ [hd(expected)]
      assert columns["opt"] == expected ++ [nil]
      assert [%{name: "req", nullable: false}, %{name: "opt", nullable: true}] = schema.fields
    end
  end

  test "timestamps are UTC-zoned columns of the declared unit" do
    desc =
      descriptor([
        field("us", :timestamp_us),
        field("ms", :timestamp_ms),
        field("s", :timestamp_s)
      ])

    {:ok, %{body: body}} = Encoder.encode(desc, [{1, %{"us" => 1, "ms" => 1, "s" => 1}}])
    {schema, _} = decode!(body)

    assert [
             %{name: :timestamp, unit: :microsecond, timezone: "UTC"},
             %{name: :timestamp, unit: :millisecond, timezone: "UTC"},
             %{name: :timestamp, unit: :second, timezone: "UTC"}
           ] = Enum.map(schema.fields, & &1.type)
  end

  test "server_set fields are not sent and columns keep declaration order" do
    desc =
      descriptor([
        field("ts", :timestamp_us, required: true),
        field("ingest_ts", :timestamp_us, server_set: true),
        field("tenant_id", :string, dictionary: true, server_set: true),
        field("x", :float32)
      ])

    {:ok, %{body: body}} = Encoder.encode(desc, [{1, %{ts: 1, x: 1.0}}])
    {schema, _} = decode!(body)
    assert Enum.map(schema.fields, & &1.name) == ["ts", "x"]

    assert {:error, {:unknown_fields, %{row: 0, fields: ["ingest_ts"]}}} =
             Encoder.encode(desc, [{1, %{ts: 1, ingest_ts: 2}}])
  end

  test "the monotonic field is filled from the sequence unless the row sets it" do
    desc = descriptor([field("sequence", :uint64, monotonic: true), field("x", :int32)])

    {:ok, %{body: body}} =
      Encoder.encode(desc, [
        {7, %{"x" => 1}},
        {8, %{"x" => 2}},
        {9, %{"x" => 3, "sequence" => 100}}
      ])

    {_, columns} = decode!(body)
    assert columns["sequence"] == [7, 8, 100]
  end

  test "dictionary: true dictionary-encodes strings and binaries only" do
    desc =
      descriptor([
        field("device_id", :string, dictionary: true),
        field("blob", :binary, dictionary: true),
        field("n", :int32, dictionary: true)
      ])

    rows =
      for {id, n} <- [{"a", 1}, {"b", 2}, {"a", 3}, {nil, 4}],
          do: %{device_id: id, blob: id, n: n}

    {:ok, %{body: body}} = Encoder.encode(desc, Enum.with_index(rows, &{&2, &1}))

    {:ok, %{schema: schema, batches: [batch], dictionaries: dictionaries}} =
      ArrowStream.decode(body)

    [device_id, blob, n] = schema.fields

    assert %{dictionary: %{id: id}} = device_id
    assert %{dictionary: %{}} = blob
    assert n.dictionary == nil
    assert Arrow.Array.to_list(dictionaries[id]) == ["a", "b"]

    assert Arrow.Array.to_list(hd(batch.columns), dictionaries) == ["a", "b", "a", nil]
  end

  test "an empty batch still carries the schema" do
    desc = descriptor([field("x", :int32)])
    {:ok, %{body: body}} = Encoder.encode(desc, [])
    assert {_, %{"x" => []}} = decode!(body)
  end

  test "accepts an already normalised field list and atom-keyed descriptors" do
    desc = %{fields: [%{name: :x, type: :int32, required: true}]}
    {:ok, fields} = Descriptor.normalize(desc)

    assert {:ok, %{body: a}} = Encoder.encode(desc, [{1, %{x: 1}}])
    assert {:ok, %{body: ^a}} = Encoder.encode(fields, [{1, %{"x" => 1}}])
  end

  describe "rows that do not fit" do
    setup do
      %{
        desc:
          descriptor([
            field("ts", :timestamp_us, required: true),
            field("n", :uint8),
            field("f", :float64),
            field("s", :string),
            field("b", :bool),
            field("d", :date32)
          ])
      }
    end

    test "missing required value", %{desc: desc} do
      assert {:error, {:missing_required, %{row: 1, field: "ts"}}} =
               Encoder.encode(desc, [{1, %{ts: 1}}, {2, %{n: 1}}])
    end

    test "out of range integer", %{desc: desc} do
      assert {:error, {:out_of_range, %{row: 0, field: "n"}}} =
               Encoder.encode(desc, [{1, %{ts: 1, n: 256}}])

      assert {:error, {:out_of_range, %{field: "n"}}} =
               Encoder.encode(desc, [{1, %{ts: 1, n: -1}}])
    end

    test "wrong type", %{desc: desc} do
      for bad <- [
            %{n: 1.5},
            %{f: "1"},
            %{s: 1},
            %{s: true},
            %{b: 1},
            %{d: "2026-01-01"},
            %{ts: "now"}
          ] do
        row = Map.merge(%{ts: 1}, bad)
        [{name, _}] = Map.to_list(bad)

        assert {:error, {:invalid_value, %{row: 0, field: field}}} =
                 Encoder.encode(desc, [{1, row}])

        assert field == Atom.to_string(name)
      end
    end

    test "invalid UTF-8 in a string", %{desc: desc} do
      assert {:error, {:invalid_utf8, %{field: "s"}}} =
               Encoder.encode(desc, [{1, %{ts: 1, s: <<255>>}}])
    end

    test "unknown key", %{desc: desc} do
      assert {:error, {:unknown_fields, %{row: 0, fields: ["nope"]}}} =
               Encoder.encode(desc, [{1, %{ts: 1, nope: 1}}])
    end

    test "not a map", %{desc: desc} do
      assert {:error, {:invalid_row, %{row: 0}}} = Encoder.encode(desc, [{1, [ts: 1]}])
    end

    test "validate/2 gives the same verdict for a single row", %{desc: desc} do
      assert :ok = Encoder.validate(desc, %{ts: 1, n: 1})
      assert {:error, {:out_of_range, _}} = Encoder.validate(desc, %{ts: 1, n: 999})
    end
  end

  test "unusable descriptors are errors" do
    assert {:error, :invalid_descriptor} = Encoder.encode(%{}, [])

    assert {:error, {:unknown_field_type, "x", "decimal"}} =
             Encoder.encode(descriptor([field("x", :decimal)]), [])

    assert {:error, :no_client_fields} =
             Encoder.encode(descriptor([field("x", :int8, server_set: true)]), [])
  end

  test "decode/1 returns rows keyed by field name" do
    desc = descriptor([field("ts", :timestamp_s), field("id", :string, dictionary: true)])
    {:ok, %{body: body}} = Encoder.encode(desc, [{1, %{ts: 5, id: "a"}}, {2, %{ts: 6}}])

    assert {:ok, [%{"ts" => 5, "id" => "a"}, %{"ts" => 6, "id" => nil}]} = Encoder.decode(body)
    assert {:error, %Arrow.DecodeError{}} = Encoder.decode("not arrow")
  end
end
