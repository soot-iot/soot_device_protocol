defmodule SootDeviceProtocol.Integration.ClickHouseArrowTest do
  @moduledoc """
  Interoperability check: what `Encoder.Arrow` produces must be
  insertable into ClickHouse with `FORMAT ArrowStream`, into a table
  shaped the way `SootTelemetry.ClickHouse.DDL` shapes it.

  Excluded by default. To run it:

      docker run -d --rm --name soot-ch -p 127.0.0.1:18923:8123 \\
        -e CLICKHOUSE_SKIP_USER_SETUP=1 clickhouse/clickhouse-server
      CLICKHOUSE_URL=http://127.0.0.1:18923 mix test --only clickhouse
      docker rm -f soot-ch
  """
  use ExUnit.Case, async: false

  alias SootDeviceProtocol.Telemetry.Encoder.Arrow, as: Encoder

  @moduletag :clickhouse

  @table "soot_arrow_interop"

  # {name, type, flags, ClickHouse column type as the backend's DDL renders it}
  @columns [
    {"ts", :timestamp_us, [required: true], "DateTime64(6, 'UTC')"},
    {"ingest_ts", :timestamp_us, [server_set: true], "Nullable(DateTime64(6, 'UTC'))"},
    {"device_id", :string, [dictionary: true, required: true], "LowCardinality(String)"},
    # The backend DDL renders an optional dictionary column as
    # Nullable(LowCardinality(String)), which ClickHouse rejects (code 43);
    # the legal spelling is used here.
    {"site", :string, [dictionary: true], "LowCardinality(Nullable(String))"},
    {"i8", :int8, [], "Nullable(Int8)"},
    {"i16", :int16, [], "Nullable(Int16)"},
    {"i32", :int32, [], "Nullable(Int32)"},
    {"i64", :int64, [], "Nullable(Int64)"},
    {"u8", :uint8, [], "Nullable(UInt8)"},
    {"u16", :uint16, [], "Nullable(UInt16)"},
    {"u32", :uint32, [], "Nullable(UInt32)"},
    {"u64", :uint64, [], "Nullable(UInt64)"},
    {"f32", :float32, [], "Nullable(Float32)"},
    {"f64", :float64, [required: true], "Float64"},
    {"flag", :bool, [], "Nullable(UInt8)"},
    {"note", :string, [], "Nullable(String)"},
    {"blob", :binary, [], "Nullable(String)"},
    {"ts_ms", :timestamp_ms, [], "Nullable(DateTime64(3, 'UTC'))"},
    {"ts_s", :timestamp_s, [], "Nullable(DateTime)"},
    {"day", :date32, [], "Nullable(Date)"},
    {"sequence", :uint64, [monotonic: true], "Nullable(UInt64)"}
  ]

  setup_all do
    {:ok, _} = Application.ensure_all_started(:inets)
    url = System.get_env("CLICKHOUSE_URL", "http://127.0.0.1:18923")

    ddl =
      Enum.map_join(@columns, ", ", fn {name, _type, _flags, ch_type} -> "#{name} #{ch_type}" end)

    {200, _} = query(url, "DROP TABLE IF EXISTS #{@table}")

    {200, _} =
      query(
        url,
        "CREATE TABLE #{@table} (#{ddl}) ENGINE = MergeTree ORDER BY (device_id, ts) " <>
          "SETTINGS allow_suspicious_low_cardinality_types = 1"
      )

    on_exit(fn -> query(url, "DROP TABLE IF EXISTS #{@table}") end)
    %{url: url}
  end

  test "ClickHouse ingests an encoded batch as ArrowStream and returns the same values", %{
    url: url
  } do
    descriptor = %{
      "fields" =>
        Enum.map(@columns, fn {name, type, flags, _} ->
          Map.merge(
            %{"name" => name, "type" => Atom.to_string(type)},
            Map.new(flags, fn {k, v} -> {Atom.to_string(k), v} end)
          )
        end)
    }

    full = %{
      ts: ~U[2026-12-07 10:00:00.123456Z],
      device_id: "ACME-0001",
      site: "north",
      i8: -128,
      i16: -32_768,
      i32: -2_147_483_648,
      i64: -9_223_372_036_854_775_808,
      u8: 255,
      u16: 65_535,
      u32: 4_294_967_295,
      u64: 18_446_744_073_709_551_615,
      f32: 1.5,
      f64: 0.1,
      flag: true,
      note: "héllo",
      blob: <<1, 2, 3>>,
      ts_ms: ~U[2026-12-07 10:00:00.123Z],
      ts_s: ~U[2026-12-07 10:00:00Z],
      day: ~D[2026-12-07]
    }

    sparse = %{ts: ~U[2026-12-07 10:01:00Z], device_id: "ACME-0001", f64: 2.5}

    assert {:ok, %{body: body}} = Encoder.encode(descriptor, [{41, full}, {42, sparse}])

    assert {200, ""} = query(url, "INSERT INTO #{@table} FORMAT ArrowStream", body)

    {200, json} =
      query(
        url,
        "SELECT *, hex(blob) AS blob_hex FROM #{@table} ORDER BY ts FORMAT JSONEachRow " <>
          "SETTINGS output_format_json_quote_64bit_integers = 0"
      )

    [first, second] = json |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    assert %{
             "ts" => "2026-12-07 10:00:00.123456",
             "ingest_ts" => nil,
             "device_id" => "ACME-0001",
             "site" => "north",
             "i8" => -128,
             "i16" => -32_768,
             "i32" => -2_147_483_648,
             "i64" => -9_223_372_036_854_775_808,
             "u8" => 255,
             "u16" => 65_535,
             "u32" => 4_294_967_295,
             "u64" => 18_446_744_073_709_551_615,
             "f32" => 1.5,
             "f64" => 0.1,
             "flag" => 1,
             "note" => "héllo",
             "blob_hex" => "010203",
             "ts_ms" => "2026-12-07 10:00:00.123",
             "ts_s" => "2026-12-07 10:00:00",
             "day" => "2026-12-07",
             "sequence" => 41
           } = first

    assert %{
             "ts" => "2026-12-07 10:01:00.000000",
             "device_id" => "ACME-0001",
             "site" => nil,
             "i8" => nil,
             "f64" => 2.5,
             "flag" => nil,
             "note" => nil,
             "ts_ms" => nil,
             "day" => nil,
             "sequence" => 42
           } = second
  end

  defp query(url, sql, body \\ "") do
    request =
      {String.to_charlist(url <> "/?" <> URI.encode_query(%{"query" => sql})), [],
       ~c"application/octet-stream", body}

    {:ok, {{_, status, _}, _headers, resp}} =
      :httpc.request(:post, request, [], body_format: :binary)

    {status, resp}
  end
end
