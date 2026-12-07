defmodule SootDeviceProtocol.Integration.BackendClickHouseTest do
  @moduledoc """
  The whole telemetry path with nothing imitated: the device's pipeline
  uploads to the backend's real ingest plug, whose real ClickHouse
  writer inserts into a real ClickHouse table created from the
  backend's own DDL; the rows are then read back with SQL.

  Excluded by default. It needs a ClickHouse server:

      docker run -d --rm --name soot-ch -p 127.0.0.1:18923:8123 \\
        -e CLICKHOUSE_SKIP_USER_SETUP=1 clickhouse/clickhouse-server
      CLICKHOUSE_URL=http://127.0.0.1:18923 mix test --only clickhouse
      docker rm -f soot-ch
  """
  use ExUnit.Case, async: false

  alias SootDeviceProtocol.Storage
  alias SootDeviceProtocol.Telemetry.Pipeline
  alias SootDeviceProtocol.Test.PlugHTTP
  alias SootTelemetry.ClickHouse.DDL
  alias SootTelemetry.Writer.ClickHouse, as: ClickHouseWriter

  @moduletag :clickhouse

  defmodule Climate do
    @moduledoc false
    use SootTelemetry.Stream.Definition

    telemetry_stream do
      name(:sdp_climate)
      tenant_scope(:per_tenant)

      fields do
        field(:ts, :timestamp_us, required: true)
        field(:ingest_ts, :timestamp_us, server_set: true)
        field(:device_id, :string, dictionary: true, server_set: true, required: true)
        field(:tenant_id, :string, dictionary: true, server_set: true, required: true)
        field(:site, :string, dictionary: true)
        field(:temperature_c, :float32, required: true)
        field(:humidity, :float32)
        field(:events, :uint32)
        field(:sequence, :uint64, monotonic: true)
      end

      clickhouse do
        engine("MergeTree")
        order_by([:tenant_id, :device_id, :ts])
      end
    end
  end

  defmodule Endpoint do
    @moduledoc false
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%Plug.Conn{path_info: ["ingest", stream]} = conn, opts) do
      %{conn | path_info: [stream]}
      |> Plug.Conn.assign(:soot_core_device, Keyword.fetch!(opts, :device))
      |> SootTelemetry.Plug.Ingest.call(SootTelemetry.Plug.Ingest.init([]))
    end
  end

  @admin :sdp_clickhouse_admin
  @pool :sdp_clickhouse_writer

  setup do
    {:ok, _} = Application.ensure_all_started(:soot_telemetry)
    {:ok, _} = Application.ensure_all_started(:ch)

    uri = URI.parse(System.get_env("CLICKHOUSE_URL", "http://127.0.0.1:18923"))
    conn = [scheme: uri.scheme, hostname: uri.host, port: uri.port, database: "default"]

    start_supervised!(
      Supervisor.child_spec({Ch, conn ++ [name: @admin, pool_size: 1]}, id: @admin)
    )

    table = "sdp_climate_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    create = DDL.create_table(Climate, database: "default", table: table)
    {:ok, _} = Ch.query(@admin, String.trim_trailing(create, ";"))

    previous =
      for key <- [:writer, ClickHouseWriter], do: {key, Application.get_env(:soot_telemetry, key)}

    Application.put_env(:soot_telemetry, ClickHouseWriter, conn ++ [name: @pool, pool_size: 1])
    Application.put_env(:soot_telemetry, :writer, ClickHouseWriter)
    start_supervised!(ClickHouseWriter)

    on_exit(fn ->
      for {key, value} <- previous do
        if value,
          do: Application.put_env(:soot_telemetry, key, value),
          else: Application.delete_env(:soot_telemetry, key)
      end
    end)

    {:ok, %{schema: schema}} = SootTelemetry.Registry.register(Climate, clickhouse_table: table)
    device = %{id: Ash.UUID.generate(), tenant_id: Ash.UUID.generate()}
    %{table: table, schema: schema, device: device}
  end

  test "windows from the device arrive as rows in ClickHouse, once, with server-set columns",
       ctx do
    {:ok, storage} = Storage.Memory.open()
    {:ok, history} = Agent.start_link(fn -> %{} end)
    {:ok, clock} = Agent.start_link(fn -> 0 end)

    put = fn ts, temperature, humidity, events ->
      Agent.update(history, fn series ->
        reports = fn key ->
          series |> Map.get(key, []) |> List.last() |> then(&((&1 && &1.value) || 0))
        end

        for {key, value} <- [
              {{"t", :last_value}, temperature},
              {{"t", :counter}, reports.({"t", :counter}) + 1},
              {{"h", :last_value}, humidity || 0.0},
              {{"h", :counter}, reports.({"h", :counter}) + if(humidity, do: 1, else: 0)},
              {{"e", :counter}, events}
            ],
            reduce: series do
          acc ->
            Map.update(
              acc,
              key,
              [%{timestamp: ts, value: value}],
              &(&1 ++ [%{timestamp: ts, value: value}])
            )
        end
      end)

      Agent.update(clock, fn _ -> ts end)
    end

    pipe =
      start_supervised!(
        {Pipeline,
         name: nil,
         base_url: "https://backend.test",
         storage: storage,
         http_client: PlugHTTP,
         http_opts: [plug: {Endpoint, device: ctx.device}],
         auto_flush?: false,
         initial_backoff_ms: 0,
         settle_s: 0,
         clock: fn -> Agent.get(clock, & &1) * 1_000_000 end,
         reader: fn binding, _cursor, upto ->
           samples = Agent.get(history, &Map.get(&1, {binding.metric, binding.type}, []))
           {:ok, Enum.filter(samples, &(&1.timestamp <= upto))}
         end,
         streams: [
           {"sdp_climate",
            %{
              mode: :batch,
              resolution_s: 60,
              fingerprint: ctx.schema.fingerprint,
              descriptor: ctx.schema.descriptor,
              static: %{site: "north", device_id: "ignored"},
              metrics: [
                %{field: "temperature_c", metric: "t", type: :last_value},
                %{field: "humidity", metric: "h", type: :last_value},
                %{field: "events", metric: "e", type: :counter}
              ]
            }}
         ]}
      )

    # 2026-01-01 00:01:00 and the two minutes after it
    t0 = 1_767_225_660
    put.(t0, 20.5, 41.0, 2)
    put.(t0 + 60, 21.5, nil, 5)
    assert %{"sdp_climate" => {:ok, 2, 2}} = Pipeline.flush(pipe)

    # the same windows are not sent again; a later one is appended
    assert %{"sdp_climate" => :empty} = Pipeline.flush(pipe)
    put.(t0 + 120, 22.5, 43.0, 6)
    assert %{"sdp_climate" => {:ok, 1, 3}} = Pipeline.flush(pipe)

    {:ok, %{rows: rows}} =
      Ch.query(
        @admin,
        "SELECT sequence, toUnixTimestamp(ts), temperature_c, humidity, events, site, " <>
          "device_id, tenant_id, ingest_ts IS NOT NULL FROM default.#{ctx.table} ORDER BY sequence"
      )

    device_id = ctx.device.id
    tenant_id = ctx.device.tenant_id

    assert [
             [1, ^t0, 20.5, 41.0, 2, "north", ^device_id, ^tenant_id, 1],
             [2, t1, 21.5, nil, 3, "north", ^device_id, ^tenant_id, 1],
             [3, t2, 22.5, 43.0, 1, "north", ^device_id, ^tenant_id, 1]
           ] = rows

    assert {t1, t2} == {t0 + 60, t0 + 120}

    {:ok, _} = Ch.query(@admin, "DROP TABLE default.#{ctx.table}")
  end
end
