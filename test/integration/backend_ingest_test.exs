defmodule SootDeviceProtocol.Integration.BackendIngestTest do
  @moduledoc """
  The telemetry pipeline against the backend's real ingest endpoint,
  `SootTelemetry.Plug.Ingest` (soot_telemetry `main`, a test-only
  dependency), reached in-process through `Test.PlugHTTP`.

  The plug decodes every body and checks it against the stream's schema
  (column names and types, no nulls in required columns, no server-set
  columns, sequence column equal to the `x-sequence-*` range) and
  applies its replay rules. So this is where it shows whether what the
  device sends, and how it retries, is what the backend accepts.
  `Test.Ingest`, used everywhere else, only imitates the sequence rules.
  """
  use ExUnit.Case, async: false

  alias SootDeviceProtocol.Storage
  alias SootDeviceProtocol.Telemetry.{Encoder, Pipeline}
  alias SootDeviceProtocol.Test.PlugHTTP

  defmodule Environment do
    @moduledoc false
    use SootTelemetry.Stream.Definition

    telemetry_stream do
      name(:sdp_environment)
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

  defmodule Door do
    @moduledoc false
    use SootTelemetry.Stream.Definition

    telemetry_stream do
      name(:sdp_door)
      tenant_scope(:per_tenant)

      fields do
        field(:ts, :timestamp_us, required: true)
        field(:device_id, :string, dictionary: true, server_set: true, required: true)
        field(:tenant_id, :string, dictionary: true, server_set: true, required: true)
        field(:open, :bool, required: true)
        field(:sequence, :uint64, monotonic: true)
      end

      clickhouse do
        engine("MergeTree")
        order_by([:tenant_id, :device_id, :ts])
      end
    end
  end

  defmodule Writer do
    @moduledoc false
    # What the backend would insert into ClickHouse.
    @behaviour SootTelemetry.Writer

    def start, do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def batches, do: Agent.get(__MODULE__, &Enum.reverse/1)

    def rows do
      Enum.flat_map(batches(), fn batch ->
        {:ok, rows} = Encoder.Arrow.decode(batch.body)
        rows
      end)
    end

    @impl true
    def write(batch), do: Agent.update(__MODULE__, &[batch | &1])
  end

  defmodule Endpoint do
    @moduledoc false
    # Stands where the mTLS plugs stand: assigns the authenticated
    # device. `fail_next/1` makes the next response a 503 *after* the
    # real plug has handled the request (a lost acknowledgement).
    @behaviour Plug

    def start,
      do: Agent.start_link(fn -> %{fail_next: false, responses: []} end, name: __MODULE__)

    def fail_next, do: Agent.update(__MODULE__, &%{&1 | fail_next: true})
    def responses, do: Agent.get(__MODULE__, &Enum.reverse(&1.responses))

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%Plug.Conn{path_info: ["ingest", stream]} = conn, opts) do
      conn =
        %{conn | path_info: [stream]}
        |> Plug.Conn.assign(:soot_core_device, Keyword.fetch!(opts, :device))
        |> SootTelemetry.Plug.Ingest.call(SootTelemetry.Plug.Ingest.init([]))

      body = if conn.resp_body in [nil, ""], do: nil, else: Jason.decode!(conn.resp_body)
      Agent.update(__MODULE__, &%{&1 | responses: [{conn.status, body} | &1.responses]})

      if Agent.get_and_update(__MODULE__, &{&1.fail_next, %{&1 | fail_next: false}}) do
        %{conn | status: 503, resp_body: ""}
      else
        conn
      end
    end
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:soot_telemetry)
    previous = Application.get_env(:soot_telemetry, :writer)
    Application.put_env(:soot_telemetry, :writer, Writer)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:soot_telemetry, :writer, previous),
        else: Application.delete_env(:soot_telemetry, :writer)
    end)

    {:ok, %{schema: environment}} = SootTelemetry.Registry.register(Environment)
    {:ok, %{schema: door}} = SootTelemetry.Registry.register(Door)
    %{environment: environment, door: door}
  end

  setup do
    {:ok, _} = start_supervised(%{id: Writer, start: {Writer, :start, []}})
    {:ok, _} = start_supervised(%{id: Endpoint, start: {Endpoint, :start, []}})
    {:ok, storage} = Storage.Memory.open()
    {:ok, history} = Agent.start_link(fn -> %{} end)
    {:ok, clock} = Agent.start_link(fn -> 0 end)

    # A device nobody has seen before: its own sequence history.
    device = %{id: Ash.UUID.generate(), tenant_id: Ash.UUID.generate()}
    %{storage: storage, history: history, clock: clock, device: device}
  end

  defp start_pipeline(ctx, opts \\ []) do
    history = ctx.history
    clock = ctx.clock
    test = self()

    start_supervised!(
      {Pipeline,
       Keyword.merge(
         [
           name: nil,
           base_url: "https://backend.test",
           storage: ctx.storage,
           http_client: PlugHTTP,
           http_opts: [plug: {Endpoint, device: ctx.device}],
           auto_flush?: false,
           initial_backoff_ms: 0,
           settle_s: 0,
           on_contract_refresh: fn -> send(test, :refresh_requested) end,
           clock: fn -> Agent.get(clock, & &1) * 1_000_000 end,
           reader: fn binding, _cursor, upto ->
             key = {binding.metric, binding.type}
             samples = Agent.get(history, &Map.get(&1, key, []))
             {:ok, Enum.filter(samples, &(&1.timestamp <= upto))}
           end,
           streams: [
             {"sdp_environment",
              %{
                mode: :batch,
                resolution_s: 60,
                fingerprint: ctx.environment.fingerprint,
                descriptor: ctx.environment.descriptor,
                # offered, but both are server-set in the schema
                static: %{device_id: "SERIAL-1", tenant_id: "acme", site: "north"},
                metrics: [
                  %{field: "temperature_c", metric: "env.t", type: :last_value},
                  %{field: "humidity", metric: "env.h", type: :last_value},
                  %{field: "events", metric: "env.e", type: :counter}
                ]
              }},
             {"sdp_door",
              %{
                mode: :immediate,
                fingerprint: ctx.door.fingerprint,
                descriptor: ctx.door.descriptor
              }}
           ]
         ],
         opts
       )},
      id: make_ref()
    )
  end

  # A Mobius snapshot at `ts`. `humidity: nil` records no report for it.
  defp snapshot(ctx, ts, temperature, humidity, events) do
    Agent.update(ctx.history, fn series ->
      series
      |> put(ts, {"env.t", :last_value}, temperature)
      |> put(ts, {"env.t", :counter}, count(series, {"env.t", :counter}) + 1)
      |> put(ts, {"env.h", :last_value}, humidity || 40.0)
      |> put(
        ts,
        {"env.h", :counter},
        count(series, {"env.h", :counter}) + if(humidity, do: 1, else: 0)
      )
      |> put(ts, {"env.e", :counter}, events)
    end)

    Agent.update(ctx.clock, fn now -> max(now, ts) end)
  end

  defp put(series, ts, key, value),
    do:
      Map.update(
        series,
        key,
        [%{timestamp: ts, value: value}],
        &(&1 ++ [%{timestamp: ts, value: value}])
      )

  defp count(series, key),
    do: series |> Map.get(key, []) |> List.last() |> then(&((&1 && &1.value) || 0))

  test "a batch passes the backend's body validation and is written with the device's identity",
       ctx do
    snapshot(ctx, 60, 20.5, 41.0, 2)
    # humidity is no longer reported: the nullable column is null
    snapshot(ctx, 120, 21.5, nil, 5)

    pipe = start_pipeline(ctx)
    assert %{"sdp_environment" => {:ok, 2, 2}} = Pipeline.flush(pipe)
    assert Endpoint.responses() == [{204, nil}]

    assert [batch] = Writer.batches()
    assert batch.stream == :sdp_environment
    assert {batch.sequence_start, batch.sequence_end} == {1, 2}
    # from the authenticated device, not from anything the device sent
    assert batch.device_id == ctx.device.id
    assert batch.tenant_id == ctx.device.tenant_id

    assert [
             %{
               "ts" => 60_000_000,
               "temperature_c" => 20.5,
               "humidity" => 41.0,
               "events" => 2,
               "sequence" => 1,
               "site" => "north"
             } = first,
             %{
               "ts" => 120_000_000,
               "temperature_c" => 21.5,
               "humidity" => nil,
               "events" => 3,
               "sequence" => 2
             }
           ] = Writer.rows()

    refute Map.has_key?(first, "device_id")
    refute Map.has_key?(first, "tenant_id")
  end

  test "a batch whose acknowledgement is lost is resent identically and stored once", ctx do
    snapshot(ctx, 60, 20.5, 41.0, 2)
    pipe = start_pipeline(ctx)

    Endpoint.fail_next()
    assert %{"sdp_environment" => {:retry, {:http_error, 503, _}}} = Pipeline.flush(pipe)
    assert [_stored] = Writer.batches()

    # more windows complete before the retry
    snapshot(ctx, 120, 21.5, 42.0, 3)
    snapshot(ctx, 180, 22.5, 43.0, 4)

    assert %{"sdp_environment" => {:ok, 3, 3}} = Pipeline.flush(pipe)

    # the backend answered the identical retry 204 without writing it,
    # then took the next batch
    assert Endpoint.responses() == [{204, nil}, {204, nil}, {204, nil}]
    assert Enum.map(Writer.batches(), &{&1.sequence_start, &1.sequence_end}) == [{1, 1}, {2, 3}]
    assert Enum.map(Writer.rows(), & &1["sequence"]) == [1, 2, 3]
    assert Enum.map(Writer.rows(), & &1["ts"]) == [60_000_000, 120_000_000, 180_000_000]
  end

  test "an unacknowledged batch survives a device restart without duplicates or a 409", ctx do
    snapshot(ctx, 60, 20.5, 41.0, 2)
    pipe = start_pipeline(ctx)
    Endpoint.fail_next()
    assert %{"sdp_environment" => {:retry, _}} = Pipeline.flush(pipe)
    :ok = GenServer.stop(pipe)

    snapshot(ctx, 120, 21.5, 42.0, 3)
    pipe = start_pipeline(ctx)
    assert %{"sdp_environment" => {:ok, 2, 2}} = Pipeline.flush(pipe)

    assert Enum.all?(Endpoint.responses(), &match?({204, _}, &1))
    assert Enum.map(Writer.rows(), & &1["sequence"]) == [1, 2]
  end

  test "a device that lost its storage resends from the start; only the new rows are written",
       ctx do
    snapshot(ctx, 60, 20.5, 41.0, 2)
    snapshot(ctx, 120, 21.5, 42.0, 3)
    pipe = start_pipeline(ctx)
    assert %{"sdp_environment" => {:ok, 2, 2}} = Pipeline.flush(pipe)
    :ok = GenServer.stop(pipe)

    {:ok, wiped} = Storage.Memory.open()
    snapshot(ctx, 180, 22.5, 43.0, 4)
    pipe = start_pipeline(%{ctx | storage: wiped})

    # Without its cursor the device offers every window again, as
    # sequence 1..3. The backend knows a batch starting at 1 and keeps
    # only what lies above its high-water.
    assert %{"sdp_environment" => {:ok, 3, 3}} = Pipeline.flush(pipe)
    assert Enum.map(Writer.batches(), &{&1.sequence_start, &1.sequence_end}) == [{1, 2}, {3, 3}]
    assert Enum.map(Writer.rows(), & &1["ts"]) == [60_000_000, 120_000_000, 180_000_000]
  end

  test "numbering that fell behind the backend's is corrected from its 409", ctx do
    snapshot(ctx, 60, 20.5, 41.0, 2)
    snapshot(ctx, 120, 21.5, 42.0, 3)
    pipe = start_pipeline(ctx)
    assert %{"sdp_environment" => {:ok, 2, 2}} = Pipeline.flush(pipe)
    :ok = GenServer.stop(pipe)

    # Storage and the Mobius history are both gone; one new window.
    {:ok, wiped} = Storage.Memory.open()
    Agent.update(ctx.history, fn _ -> %{} end)
    snapshot(ctx, 180, 22.5, 43.0, 4)
    pipe = start_pipeline(%{ctx | storage: wiped})

    assert %{"sdp_environment" => {:retry, :sequence_regression}} = Pipeline.flush(pipe)

    assert {409, %{"error" => "sequence_regression", "seen_high_water" => 2}} =
             List.last(Endpoint.responses())

    assert %{"sdp_environment" => {:ok, 1, 3}} = Pipeline.flush(pipe)
    assert Enum.map(Writer.rows(), & &1["sequence"]) == [1, 2, 3]
    assert List.last(Writer.rows())["ts"] == 180_000_000
  end

  test "immediate rows: accepted one by one, across a crash with a gap, retried unchanged", ctx do
    pipe = start_pipeline(ctx, sequence_block: 10)
    assert {:ok, 1} = Pipeline.report(pipe, "sdp_door", %{open: true})
    assert {:ok, 2} = Pipeline.report(pipe, "sdp_door", %{open: false})
    assert %{rows: 0} = Pipeline.stats(pipe)

    # a crash: the stream resumes past its reserved block
    Process.exit(pipe, :kill)
    pipe = start_pipeline(ctx, sequence_block: 10, initial_backoff_ms: 60_000)

    # the backend stores row 11 but its answer is lost; row 12 is
    # reported while 11 waits to be retried
    Endpoint.fail_next()
    assert {:ok, 11} = Pipeline.report(pipe, "sdp_door", %{open: true})
    assert {:ok, 12} = Pipeline.report(pipe, "sdp_door", %{open: false})
    assert %{rows: 2, streams: %{"sdp_door" => %{pending: {11, 11}}}} = Pipeline.stats(pipe)

    assert %{"sdp_door" => {:ok, 2, 12}} = Pipeline.flush(pipe)

    # 204 for 1, 2, 11 (stored, answer lost), 11 again (recognised), 12
    assert length(Endpoint.responses()) == 5
    assert Enum.all?(Endpoint.responses(), &match?({204, _}, &1))

    door = Enum.filter(Writer.batches(), &(&1.stream == :sdp_door))

    assert Enum.map(door, &{&1.sequence_start, &1.sequence_end}) ==
             [{1, 1}, {2, 2}, {11, 11}, {12, 12}]
  end

  test "a stale schema fingerprint is refused and triggers a contract refresh", ctx do
    snapshot(ctx, 60, 20.5, 41.0, 2)

    stale = [
      {"sdp_environment",
       %{
         mode: :batch,
         resolution_s: 60,
         fingerprint: String.duplicate("0", 64),
         descriptor: ctx.environment.descriptor,
         metrics: [%{field: "temperature_c", metric: "env.t", type: :last_value}]
       }}
    ]

    pipe = start_pipeline(ctx, streams: stale)
    assert %{"sdp_environment" => {:retry, :fingerprint_mismatch}} = Pipeline.flush(pipe)
    assert_received :refresh_requested
    assert [{409, %{"error" => "fingerprint_mismatch"}}] = Endpoint.responses()
    assert Writer.batches() == []
  end
end
