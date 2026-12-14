defmodule SootDeviceProtocol.Telemetry.PipelineTest do
  use ExUnit.Case, async: true

  defmodule CountingStorage do
    @moduledoc false
    @behaviour SootDeviceProtocol.Storage

    @impl true
    def get({module, handle, _counter}, key), do: module.get(handle, key)

    @impl true
    def put({module, handle, counter}, key, value) do
      :counters.add(counter, 1, 1)
      module.put(handle, key, value)
    end

    @impl true
    def delete({module, handle, _counter}, key), do: module.delete(handle, key)

    @impl true
    def list({module, handle, _counter}), do: module.list(handle)
  end

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.Storage
  alias SootDeviceProtocol.Storage.Memory, as: StorageMemory
  alias SootDeviceProtocol.Telemetry.Pipeline
  alias SootDeviceProtocol.Test.{Ingest, PKI, PlugHTTP}

  @env_fp "fp-environment-v1"
  @door_fp "fp-door-v1"

  @env_schema %{
    name: "environment",
    fields: [
      %{name: "ts", type: "timestamp_us", required: true},
      %{name: "ingest_ts", type: "timestamp_us", server_set: true},
      %{name: "device_id", type: "string", dictionary: true},
      %{name: "temperature_c", type: "float32", required: true},
      %{name: "humidity", type: "float32"},
      %{name: "events", type: "uint32"},
      %{name: "sequence", type: "uint64", monotonic: true}
    ]
  }

  @door_schema %{
    name: "door",
    fields: [
      %{name: "ts", type: "timestamp_us", required: true},
      %{name: "device_id", type: "string", dictionary: true},
      %{name: "open", type: "bool", required: true},
      %{name: "sequence", type: "uint64", monotonic: true}
    ]
  }

  @env_config %{
    mode: :batch,
    interval_ms: 60_000,
    resolution_s: 60,
    static: %{device_id: "ACME-1", not_in_schema: "x"},
    metrics: [
      %{field: :temperature_c, metric: "env.temperature", type: :last_value},
      %{field: "humidity", metric: "env.humidity", type: :last_value},
      %{field: "events", metric: "env.events", type: :counter}
    ]
  }

  @door_config %{mode: :immediate, static: %{device_id: "ACME-1"}}

  setup do
    {:ok, ingest} = Ingest.start()
    {:ok, storage} = StorageMemory.open()
    {:ok, history} = Agent.start_link(fn -> %{} end)
    {:ok, clock} = Agent.start_link(fn -> 0 end)

    %{ingest: ingest, storage: storage, history: history, clock: clock}
  end

  # ─── helpers ─────────────────────────────────────────────────────────

  defp pinned(config, fingerprint, schema),
    do: Map.merge(config, %{fingerprint: fingerprint, descriptor: schema})

  defp start_pipeline(ctx, opts \\ []) do
    history = ctx.history
    clock = ctx.clock
    test = self()

    defaults = [
      name: nil,
      base_url: "https://ingest.test",
      storage: ctx.storage,
      http_client: PlugHTTP,
      http_opts: [plug: {Ingest, agent: ctx.ingest}],
      auto_flush?: false,
      initial_backoff_ms: 0,
      settle_s: 0,
      on_contract_refresh: fn -> send(test, :refresh_requested) end,
      clock: fn -> Agent.get(clock, & &1) * 1_000_000 end,
      reader: fn binding, _cursor, upto ->
        Agent.get(history, fn
          :unavailable ->
            {:error, :unavailable}

          series ->
            # the report counter of a last-value metric
            key =
              if binding.type == :counter and binding.metric != "env.events",
                do: binding.metric <> "#reports",
                else: binding.metric

            {:ok, series |> Map.get(key, []) |> Enum.filter(&(&1.timestamp <= upto))}
        end)
      end,
      streams: [
        {"environment", pinned(@env_config, @env_fp, @env_schema)},
        {"door", pinned(@door_config, @door_fp, @door_schema)}
      ]
    ]

    # :temporary: a test that stops its pipeline to start the "next
    # boot" must not have the supervisor start the old one again next
    # to it, on the same storage.
    start_supervised!(
      Supervisor.child_spec({Pipeline, Keyword.merge(defaults, opts)},
        id: make_ref(),
        restart: :temporary
      )
    )
  end

  # Record a Mobius-style snapshot of the environment metrics at `ts`.
  defp snapshot(ctx, ts, temperature, humidity, events, opts \\ []) do
    # A reading counts as reported in this snapshot unless `stale:` names it.
    stale = Keyword.get(opts, :stale, [])

    Agent.update(ctx.history, fn series ->
      series =
        for {metric, value} <- [
              {"env.temperature", temperature},
              {"env.humidity", humidity},
              {"env.events", events}
            ],
            value != nil,
            reduce: series do
          acc -> append(acc, metric, ts, value)
        end

      [{"env.temperature", :temperature}, {"env.humidity", :humidity}]
      |> Enum.reduce(series, &count_report(&2, &1, ts, stale))
    end)
  end

  defp count_report(series, {metric, name}, ts, stale) do
    key = metric <> "#reports"
    previous = series |> Map.get(key, []) |> List.last() |> then(&((&1 && &1.value) || 0))
    reported? = name not in stale and has_sample?(series, metric, ts)
    append(series, key, ts, if(reported?, do: previous + 1, else: previous))
  end

  defp has_sample?(series, metric, ts),
    do: Enum.any?(Map.get(series, metric, []), &(&1.timestamp == ts))

  defp append(series, metric, ts, value) do
    sample = %{timestamp: ts, value: value}
    Map.update(series, metric, [sample], &(&1 ++ [sample]))
  end

  defp set_time(ctx, seconds), do: Agent.update(ctx.clock, fn _ -> seconds end)

  defp header(batch, name), do: batch.headers |> List.keyfind(name, 0) |> elem(1)

  defp accepted_rows(ctx, stream) do
    ctx.ingest
    |> Ingest.accepted()
    |> Enum.filter(&(&1.stream == stream))
    |> Enum.flat_map(&Ingest.rows/1)
  end

  defp contract_bundle(streams) do
    built = PKI.build_bundle(PKI.build_ca(), streams: streams)
    Bundle.from_manifest(built.manifest, built.assets)
  end

  defp us(seconds), do: seconds * 1_000_000

  # ─── batch streams ───────────────────────────────────────────────────

  describe "batch stream" do
    test "uploads one Arrow row per window and advances cursor and sequence", ctx do
      snapshot(ctx, 60, 20.5, 40.0, 3)
      snapshot(ctx, 120, 21.0, 41.0, 5)
      snapshot(ctx, 130, 99.0, 99.0, 9)
      set_time(ctx, 125)

      pipe = start_pipeline(ctx)
      assert %{"environment" => {:ok, 2, 2}} = Pipeline.flush(pipe)

      assert [batch] = Ingest.accepted(ctx.ingest)
      assert batch.stream == "environment"
      assert header(batch, "x-stream") == "environment"
      assert header(batch, "x-schema-fingerprint") == @env_fp
      assert header(batch, "x-sequence-start") == "1"
      assert header(batch, "x-sequence-end") == "2"
      assert header(batch, "content-type") == "application/vnd.apache.arrow.stream"

      assert Ingest.rows(batch) == [
               %{
                 "ts" => us(60),
                 "device_id" => "ACME-1",
                 "temperature_c" => 20.5,
                 "humidity" => 40.0,
                 "events" => 3,
                 "sequence" => 1
               },
               %{
                 "ts" => us(120),
                 "device_id" => "ACME-1",
                 "temperature_c" => 21.0,
                 "humidity" => 41.0,
                 "events" => 2,
                 "sequence" => 2
               }
             ]

      assert %{streams: %{"environment" => %{cursor: 120, sequence: 2, mode: :batch}}} =
               Pipeline.stats(pipe)

      # one storage key holds a batch stream's whole progress
      assert :error = Storage.get(ctx.storage, {:telemetry_sequence, "environment"})

      assert {:ok, %{cursor: 120, sequence: 2, pending: nil, totals: %{"events" => 5}}} =
               Storage.get(ctx.storage, {:telemetry_cursor, "environment"})

      # The window ending at 180 is not complete yet; nothing new to send.
      assert %{"environment" => :empty} = Pipeline.flush(pipe)

      set_time(ctx, 180)
      assert %{"environment" => {:ok, 1, 3}} = Pipeline.flush(pipe)

      assert [_, %{"ts" => ts, "events" => 4, "sequence" => 3}] = [
               nil | tl(tl(accepted_rows(ctx, "environment")))
             ]

      assert ts == us(180)
    end

    test "a failed upload is retried as exactly the same batch, then the next one follows",
         ctx do
      snapshot(ctx, 60, 20.0, 40.0, 1)
      set_time(ctx, 60)
      Ingest.set_response(ctx.ingest, "environment", {:ok, 503})

      pipe = start_pipeline(ctx)
      assert %{"environment" => {:retry, {:http_error, 503, _}}} = Pipeline.flush(pipe)

      assert %{streams: %{"environment" => %{cursor: nil, sequence: 0, pending: {1, 1}}}} =
               Pipeline.stats(pipe)

      # The cursor has not moved; the batch itself is what is persisted.
      assert {:ok, %{cursor: nil, sequence: 0, pending: %{cursor: 60, entries: [{1, _}]}}} =
               Storage.get(ctx.storage, {:telemetry_cursor, "environment"})

      # The outage continues while more windows accumulate in Mobius.
      snapshot(ctx, 120, 21.0, 41.0, 4)
      snapshot(ctx, 180, 22.0, 42.0, 6)
      set_time(ctx, 180)
      assert %{"environment" => {:retry, _}} = Pipeline.flush(pipe)

      Ingest.set_response(ctx.ingest, "environment", {:ok, 204})
      assert %{"environment" => {:ok, 3, 3}} = Pipeline.flush(pipe)

      assert [failed_1, failed_2, retried, rest] = Ingest.batches(ctx.ingest)

      # every attempt at the first batch is byte-identical, range included
      for attempt <- [failed_1, failed_2, retried] do
        assert attempt.body == failed_1.body

        assert {header(attempt, "x-sequence-start"), header(attempt, "x-sequence-end")} ==
                 {"1", "1"}
      end

      assert [%{"ts" => a, "sequence" => 1, "events" => 1}] = Ingest.rows(retried)
      assert a == us(60)

      # only then do the windows that piled up go out, as the next batch
      assert {header(rest, "x-sequence-start"), header(rest, "x-sequence-end")} == {"2", "3"}

      assert [%{"ts" => b, "sequence" => 2, "events" => 3}, %{"sequence" => 3, "events" => 2}] =
               Ingest.rows(rest)

      assert b == us(120)

      assert {:ok, %{cursor: 180, sequence: 3, pending: nil}} =
               Storage.get(ctx.storage, {:telemetry_cursor, "environment"})
    end

    test "a batch the backend stored but never acknowledged is not stored twice", ctx do
      snapshot(ctx, 60, 20.0, 40.0, 1)
      set_time(ctx, 60)
      Ingest.set_response(ctx.ingest, "environment", {:lost_ack, 503})

      pipe = start_pipeline(ctx)
      assert %{"environment" => {:retry, _}} = Pipeline.flush(pipe)

      snapshot(ctx, 120, 21.0, 41.0, 4)
      set_time(ctx, 120)
      assert %{"environment" => {:ok, 2, 2}} = Pipeline.flush(pipe)

      # the identical retry was recognised and acknowledged, then the
      # next batch went in above it
      assert [%{stored?: true, status: 503}, %{duplicate?: true, status: 204}, %{stored?: true}] =
               Ingest.batches(ctx.ingest)

      assert [%{"sequence" => 1, "events" => 1}, %{"sequence" => 2, "events" => 3}] =
               accepted_rows(ctx, "environment")
    end

    test "a batch the backend rejects as invalid is dropped, not retried for ever", ctx do
      snapshot(ctx, 60, 20.0, 40.0, 1)
      set_time(ctx, 60)

      Ingest.set_response(
        ctx.ingest,
        "environment",
        {:custom, 400, Jason.encode!(%{error: "invalid_body", code: "column_type_mismatch"})}
      )

      pipe = start_pipeline(ctx)

      assert %{
               "environment" =>
                 {:dropped, {:encoder_error, {:rejected, %{"code" => "column_type_mismatch"}}}}
             } = Pipeline.flush(pipe)

      assert %{streams: %{"environment" => %{cursor: 60, sequence: 0, pending: nil}}} =
               Pipeline.stats(pipe)
    end

    test "an unacknowledged batch is resent unchanged after a restart", ctx do
      snapshot(ctx, 60, 20.0, 40.0, 1)
      set_time(ctx, 60)
      # The backend stores the batch, but the device never sees the answer.
      Ingest.set_response(ctx.ingest, "environment", {:ok, 503})

      pipe = start_pipeline(ctx)
      assert %{"environment" => {:retry, _}} = Pipeline.flush(pipe)
      :ok = GenServer.stop(pipe)

      # More history exists by the time the device is back.
      snapshot(ctx, 120, 21.0, 41.0, 4)
      set_time(ctx, 120)
      Ingest.set_response(ctx.ingest, "environment", {:ok, 204})

      pipe = start_pipeline(ctx)
      assert %{streams: %{"environment" => %{pending: {1, 1}}}} = Pipeline.stats(pipe)
      assert %{"environment" => {:ok, 2, 2}} = Pipeline.flush(pipe)

      assert [lost, resent, next] = Ingest.batches(ctx.ingest)
      assert resent.body == lost.body
      assert header(resent, "x-sequence-end") == "1"
      assert [%{"sequence" => 2, "events" => 3}] = Ingest.rows(next)
    end

    test "a transport error is a retry too", ctx do
      snapshot(ctx, 60, 20.0, 40.0, 1)
      set_time(ctx, 60)

      defmodule DownHTTP do
        @behaviour SootDeviceProtocol.HTTPClient
        @impl true
        def request(_method, _url, _headers, _body, _opts), do: {:error, :econnrefused}
      end

      pipe = start_pipeline(ctx, http_client: DownHTTP)

      assert %{"environment" => {:retry, {:transport_error, :econnrefused}}} =
               Pipeline.flush(pipe)

      assert %{streams: %{"environment" => %{cursor: nil}}} = Pipeline.stats(pipe)
    end

    test "a restart resumes from the persisted cursor without repeating or skipping windows",
         ctx do
      for {ts, n} <- [{60, 1}, {120, 2}, {180, 3}], do: snapshot(ctx, ts, ts / 1, 40.0, n)
      set_time(ctx, 180)

      pipe = start_pipeline(ctx)
      assert %{"environment" => {:ok, 3, 3}} = Pipeline.flush(pipe)
      :ok = GenServer.stop(pipe)

      # Windows 240 and 300 close while the pipeline is down.
      for {ts, n} <- [{240, 6}, {300, 10}], do: snapshot(ctx, ts, ts / 1, 40.0, n)
      set_time(ctx, 300)

      pipe = start_pipeline(ctx)
      assert %{streams: %{"environment" => %{cursor: 180, sequence: 3}}} = Pipeline.stats(pipe)
      assert %{"environment" => {:ok, 2, 5}} = Pipeline.flush(pipe)

      rows = accepted_rows(ctx, "environment")
      assert Enum.map(rows, & &1["ts"]) == Enum.map([60, 120, 180, 240, 300], &us/1)
      assert Enum.map(rows, & &1["sequence"]) == [1, 2, 3, 4, 5]
      assert Enum.map(rows, & &1["events"]) == [1, 1, 1, 3, 4]
    end

    test "a restart after a failed upload retries the same windows", ctx do
      snapshot(ctx, 60, 20.0, 40.0, 1)
      set_time(ctx, 60)
      Ingest.set_response(ctx.ingest, "environment", {:ok, 500})

      pipe = start_pipeline(ctx)
      assert %{"environment" => {:retry, _}} = Pipeline.flush(pipe)
      :ok = GenServer.stop(pipe)

      Ingest.set_response(ctx.ingest, "environment", {:ok, 204})
      pipe = start_pipeline(ctx)
      assert %{"environment" => {:ok, 1, 1}} = Pipeline.flush(pipe)
      assert [%{"sequence" => 1}] = accepted_rows(ctx, "environment")
    end

    test "large backlogs go up in chunks, each persisted as it is accepted", ctx do
      for n <- 1..5, do: snapshot(ctx, n * 60, 20.0, 40.0, n)
      set_time(ctx, 300)

      pipe = start_pipeline(ctx, max_batch_rows: 2)
      assert %{"environment" => {:ok, 5, 5}} = Pipeline.flush(pipe)

      batches = Ingest.accepted(ctx.ingest)
      assert Enum.map(batches, &length(Ingest.rows(&1))) == [2, 2, 1]
      assert Enum.map(batches, &header(&1, "x-sequence-start")) == ["1", "3", "5"]
    end

    test "when a later chunk fails, the accepted ones stay accepted", ctx do
      for n <- 1..4, do: snapshot(ctx, n * 60, 20.0, 40.0, n)
      set_time(ctx, 240)

      test = self()

      defmodule SecondFails do
        @behaviour SootDeviceProtocol.HTTPClient
        @impl true
        def request(method, url, headers, body, opts) do
          if List.keyfind(headers, "x-sequence-start", 0) == {"x-sequence-start", "3"} and
               not Process.get(:recovered, false) do
            {:ok, {503, [], ""}}
          else
            PlugHTTP.request(method, url, headers, body, opts)
          end
        end
      end

      _ = test
      pipe = start_pipeline(ctx, max_batch_rows: 2, http_client: SecondFails)
      assert %{"environment" => {:retry, {:http_error, 503, _}}} = Pipeline.flush(pipe)

      assert %{streams: %{"environment" => %{cursor: 120, sequence: 2}}} = Pipeline.stats(pipe)
      assert length(accepted_rows(ctx, "environment")) == 2
    end

    test "a window missing a required field is skipped, not sent", ctx do
      snapshot(ctx, 60, nil, 40.0, 1)
      snapshot(ctx, 120, 21.0, nil, 2)
      set_time(ctx, 120)

      pipe = start_pipeline(ctx)
      assert %{"environment" => {:ok, 1, 1}} = Pipeline.flush(pipe)

      assert [%{"ts" => ts, "temperature_c" => 21.0, "humidity" => nil, "sequence" => 1}] =
               accepted_rows(ctx, "environment")

      assert ts == us(120)
      assert %{streams: %{"environment" => %{cursor: 120}}} = Pipeline.stats(pipe)
    end

    test "windows that cannot be encoded are dropped so they do not block the stream", ctx do
      snapshot(ctx, 60, 20.0, 40.0, -5)
      set_time(ctx, 60)

      pipe = start_pipeline(ctx)

      assert %{"environment" => {:dropped, {:encoder_error, {:out_of_range, %{field: "events"}}}}} =
               Pipeline.flush(pipe)

      assert Ingest.batches(ctx.ingest) == []
      assert %{streams: %{"environment" => %{cursor: 60, sequence: 0}}} = Pipeline.stats(pipe)
    end

    test "float aggregates are rounded into integer columns", ctx do
      snapshot(ctx, 60, 20.0, 40.0, 2.6)
      set_time(ctx, 60)

      pipe = start_pipeline(ctx)
      assert %{"environment" => {:ok, 1, 1}} = Pipeline.flush(pipe)
      assert [%{"events" => 3}] = accepted_rows(ctx, "environment")
    end

    test "Mobius being unavailable is a retry", ctx do
      Agent.update(ctx.history, fn _ -> :unavailable end)
      set_time(ctx, 60)

      pipe = start_pipeline(ctx)
      assert %{"environment" => {:retry, {:mobius, :unavailable}}} = Pipeline.flush(pipe)
    end

    test "409 fingerprint mismatch requests a refresh, keeps the cursor, and the new contract unblocks it",
         ctx do
      snapshot(ctx, 60, 20.0, 40.0, 1)
      set_time(ctx, 60)
      Ingest.set_response(ctx.ingest, "environment", {:expect_fingerprint, "fp-environment-v2"})

      pipe = start_pipeline(ctx, streams: [{"environment", @env_config}])

      :ok =
        Pipeline.apply_contract(
          pipe,
          contract_bundle([%{name: "environment", fingerprint: @env_fp, schema: @env_schema}])
        )

      assert %{"environment" => {:retry, :fingerprint_mismatch}} = Pipeline.flush(pipe)
      assert_received :refresh_requested
      assert %{streams: %{"environment" => %{cursor: nil, sequence: 0}}} = Pipeline.stats(pipe)

      v2 = update_in(@env_schema.fields, &(&1 ++ [%{name: "pressure", type: "float32"}]))

      :ok =
        Pipeline.apply_contract(
          pipe,
          contract_bundle([%{name: "environment", fingerprint: "fp-environment-v2", schema: v2}])
        )

      assert %{"environment" => {:ok, 1, 1}} = Pipeline.flush(pipe)
      assert [%{"temperature_c" => 20.0, "pressure" => nil}] = accepted_rows(ctx, "environment")
    end

    test "409 sequence regression jumps past the backend's high-water and retries", ctx do
      snapshot(ctx, 60, 20.0, 40.0, 1)
      set_time(ctx, 60)

      Ingest.set_response(
        ctx.ingest,
        "environment",
        {:custom, 409,
         Jason.encode!(%{error: "sequence_regression", seen_high_water: 500, batch_start: 1})}
      )

      pipe = start_pipeline(ctx)
      assert %{"environment" => {:retry, :sequence_regression}} = Pipeline.flush(pipe)
      refute_received :refresh_requested

      assert {:ok, %{sequence: 500, pending: %{entries: [{501, _}]}}} =
               Storage.get(ctx.storage, {:telemetry_cursor, "environment"})

      Ingest.set_response(ctx.ingest, "environment", nil)
      assert %{"environment" => {:ok, 1, 501}} = Pipeline.flush(pipe)
      assert [%{"sequence" => 501}] = accepted_rows(ctx, "environment")
    end

    test "410 keeps the data in Mobius, requests a refresh and backs off", ctx do
      snapshot(ctx, 60, 20.0, 40.0, 1)
      set_time(ctx, 60)
      Ingest.set_response(ctx.ingest, "environment", {:stream_retired})

      pipe = start_pipeline(ctx)
      assert %{"environment" => {:retry, :stream_retired}} = Pipeline.flush(pipe)
      assert_received :refresh_requested
      assert %{streams: %{"environment" => %{cursor: nil}}} = Pipeline.stats(pipe)
    end

    test "the timer uploads a batch stream once per interval", ctx do
      snapshot(ctx, 60, 20.0, 40.0, 1)
      set_time(ctx, 60)

      pipe = start_pipeline(ctx, auto_flush?: true, tick_interval_ms: 10)

      # first tick: due immediately
      wait_until(fn -> length(Ingest.accepted(ctx.ingest)) == 1 end)

      snapshot(ctx, 120, 21.0, 40.0, 2)
      set_time(ctx, 120)
      Process.sleep(100)

      # interval_ms is a minute: many ticks later, still nothing new sent
      assert length(Ingest.accepted(ctx.ingest)) == 1
      assert %{streams: %{"environment" => %{cursor: 60}}} = Pipeline.stats(pipe)
    end
  end

  # ─── contract ────────────────────────────────────────────────────────

  describe "contract" do
    test "a stream without a contract does not upload, and asks for a refresh", ctx do
      snapshot(ctx, 60, 20.0, 40.0, 1)
      set_time(ctx, 60)

      pipe = start_pipeline(ctx, streams: [{"environment", @env_config}, {"door", @door_config}])

      assert {:ok, 1} = Pipeline.report(pipe, "door", %{open: true})

      assert %{"environment" => :awaiting_contract, "door" => :awaiting_contract} =
               Pipeline.flush(pipe)

      assert_received :refresh_requested
      assert Ingest.batches(ctx.ingest) == []

      assert %{
               rows: 1,
               streams: %{
                 "door" => %{contract?: false, rows: 1},
                 "environment" => %{contract?: false}
               }
             } =
               Pipeline.stats(pipe)

      :ok =
        Pipeline.apply_contract(
          pipe,
          contract_bundle([
            %{name: "environment", fingerprint: @env_fp, schema: @env_schema},
            %{
              name: "door",
              fingerprint: @door_fp,
              schema: @door_schema,
              ingest_endpoint: "/ingest/door"
            },
            %{name: "unrelated", fingerprint: "x", schema: @door_schema}
          ])
        )

      assert %{"environment" => {:ok, 1, 1}, "door" => {:ok, 1, 1}} = Pipeline.flush(pipe)

      assert [env, door] = Enum.sort_by(Ingest.accepted(ctx.ingest), & &1.stream, :desc)
      assert header(env, "x-schema-fingerprint") == @env_fp
      assert header(door, "x-schema-fingerprint") == @door_fp

      assert %{streams: %{"door" => %{contract?: true, fingerprint: @door_fp}}} =
               Pipeline.stats(pipe)
    end

    test "the bundle cached in storage configures streams at start", ctx do
      bundle = contract_bundle([%{name: "door", fingerprint: @door_fp, schema: @door_schema}])
      :ok = Storage.put(ctx.storage, :contract_bundle, bundle)

      pipe = start_pipeline(ctx, streams: [{"door", @door_config}])
      assert %{streams: %{"door" => %{contract?: true}}} = Pipeline.stats(pipe)

      assert {:ok, 1} = Pipeline.report(pipe, "door", %{open: false})
      assert %{rows: 0} = Pipeline.stats(pipe)
      assert [%{"open" => false}] = accepted_rows(ctx, "door")
    end

    test "a pinned stream ignores bundles; an unusable schema is not applied", ctx do
      pipe =
        start_pipeline(ctx,
          streams: [
            {"door", pinned(@door_config, @door_fp, @door_schema)},
            {"environment", @env_config}
          ]
        )

      :ok =
        Pipeline.apply_contract(
          pipe,
          contract_bundle([
            %{name: "door", fingerprint: "other", schema: @door_schema},
            %{
              name: "environment",
              fingerprint: @env_fp,
              schema: %{fields: [%{name: "x", type: "decimal"}]}
            }
          ])
        )

      assert %{
               streams: %{
                 "door" => %{fingerprint: @door_fp},
                 "environment" => %{contract?: false}
               }
             } =
               Pipeline.stats(pipe)
    end

    test "configure_stream/3 registers a stream at runtime, keeping persisted progress", ctx do
      :ok = Storage.put(ctx.storage, {:telemetry_sequence, "late"}, 41)
      pipe = start_pipeline(ctx, streams: [])

      assert {:error, :unknown_stream} = Pipeline.report(pipe, "late", %{open: true})

      assert {:ok, 41} =
               Pipeline.configure_stream(
                 pipe,
                 :late,
                 pinned(@door_config, @door_fp, @door_schema)
               )

      assert {:ok, 42} = Pipeline.report(pipe, :late, %{open: true})
    end
  end

  # ─── immediate streams ───────────────────────────────────────────────

  describe "immediate stream" do
    test "report/3 uploads the row straight away", ctx do
      set_time(ctx, 1_000)
      pipe = start_pipeline(ctx)

      assert {:ok, 1} = Pipeline.report(pipe, :door, %{open: true})

      assert {:ok, 2} =
               Pipeline.report(pipe, "door", %{"open" => false, "ts" => ~U[2026-01-01 00:00:00Z]})

      # report/3 replies before uploading; stats/1 is handled after it.
      assert %{rows: 0} = Pipeline.stats(pipe)

      assert [first, second] = Ingest.accepted(ctx.ingest)
      assert header(first, "x-sequence-start") == "1"
      assert header(first, "x-sequence-end") == "1"
      assert header(second, "x-sequence-start") == "2"

      assert Ingest.rows(first) == [
               %{"ts" => us(1_000), "device_id" => "ACME-1", "open" => true, "sequence" => 1}
             ]

      assert [%{"ts" => 1_767_225_600_000_000, "open" => false, "sequence" => 2}] =
               Ingest.rows(second)

      # the persisted number is a reservation ahead of the rows, not a
      # write per row
      assert {:ok, 100} = Storage.get(ctx.storage, {:telemetry_sequence, "door"})
    end

    test "sequence numbers are reserved in blocks: few writes, monotonic across a crash", ctx do
      {module, table} = ctx.storage
      counter = :counters.new(1, [])
      storage = {CountingStorage, {module, table, counter}}

      pipe = start_pipeline(ctx, storage: storage, sequence_block: 50)
      for n <- 1..120, do: assert({:ok, ^n} = Pipeline.report(pipe, "door", %{open: true}))
      _ = Pipeline.stats(pipe)

      # 120 rows cost three writes (reservations up to 50, 100, 150)
      assert :counters.get(counter, 1) == 3
      assert {:ok, 150} = Storage.get(ctx.storage, {:telemetry_sequence, "door"})

      # a crash loses the in-memory position; the stream resumes past
      # everything it could have handed out
      Process.exit(pipe, :kill)
      pipe = start_pipeline(ctx, storage: storage, sequence_block: 50)
      assert {:ok, 151} = Pipeline.report(pipe, "door", %{open: false})
      _ = Pipeline.stats(pipe)

      sequences = ctx |> accepted_rows("door") |> Enum.map(& &1["sequence"])
      assert sequences == Enum.to_list(1..120) ++ [151]
    end

    test "a row that does not fit the schema is rejected when reported", ctx do
      pipe = start_pipeline(ctx)

      assert {:error, {:missing_required, %{field: "open"}}} = Pipeline.report(pipe, "door", %{})

      assert {:error, {:invalid_value, %{field: "open"}}} =
               Pipeline.report(pipe, "door", %{open: 1})

      assert {:error, {:unknown_fields, %{fields: ["colour"]}}} =
               Pipeline.report(pipe, "door", %{open: true, colour: "red"})

      assert {:error, :batch_stream} = Pipeline.report(pipe, "environment", %{temperature_c: 1.0})
      assert {:error, :unknown_stream} = Pipeline.report(pipe, "nope", %{})

      assert %{rows: 0, streams: %{"door" => %{sequence: 0}}} = Pipeline.stats(pipe)
    end

    test "a failed upload keeps the row in the outbox; the retry is the same batch", ctx do
      Ingest.set_response(ctx.ingest, "door", {:ok, 503})
      pipe = start_pipeline(ctx, initial_backoff_ms: 60_000)

      assert {:ok, 1} = Pipeline.report(pipe, "door", %{open: true})
      assert {:ok, 2} = Pipeline.report(pipe, "door", %{open: false})
      assert %{rows: 2, streams: %{"door" => %{pending: {1, 1}}}} = Pipeline.stats(pipe)

      # Only the first report hit the wire; the second waits out the backoff.
      assert [failed] = Ingest.batches(ctx.ingest)

      Ingest.set_response(ctx.ingest, "door", {:ok, 204})
      assert %{"door" => {:ok, 2, 2}} = Pipeline.flush(pipe)
      assert %{rows: 0, streams: %{"door" => %{pending: nil}}} = Pipeline.stats(pipe)

      # The row reported during the outage did not join the batch being
      # retried: that one goes again unchanged, the new row follows.
      assert [retried, next] = Ingest.accepted(ctx.ingest)
      assert retried.body == failed.body

      assert {header(retried, "x-sequence-start"), header(retried, "x-sequence-end")} ==
               {"1", "1"}

      assert {header(next, "x-sequence-start"), header(next, "x-sequence-end")} == {"2", "2"}
      assert Enum.map(Ingest.rows(next), & &1["open"]) == [false]
    end

    test "the timer retries the outbox", ctx do
      Ingest.set_response(ctx.ingest, "door", {:ok, 503})
      pipe = start_pipeline(ctx, auto_flush?: true, tick_interval_ms: 10)

      assert {:ok, 1} = Pipeline.report(pipe, "door", %{open: true})
      Ingest.set_response(ctx.ingest, "door", {:ok, 204})

      wait_until(fn -> Pipeline.stats(pipe).rows == 0 end)
      assert [%{"open" => true}] = accepted_rows(ctx, "door")
    end

    test "the outbox is bounded; the oldest rows go first", ctx do
      Ingest.set_response(ctx.ingest, "door", {:ok, 503})
      pipe = start_pipeline(ctx, outbox_rows: 3, initial_backoff_ms: 60_000)

      for n <- 1..10, do: {:ok, ^n} = Pipeline.report(pipe, "door", %{open: rem(n, 2) == 0})
      assert %{rows: 3} = Pipeline.stats(pipe)

      Ingest.set_response(ctx.ingest, "door", {:ok, 204})
      assert %{"door" => {:ok, 3, 10}} = Pipeline.flush(pipe)
      assert Enum.map(accepted_rows(ctx, "door"), & &1["sequence"]) == [8, 9, 10]
    end

    test "409 fingerprint mismatch drops the queued rows and requests a refresh", ctx do
      Ingest.set_response(ctx.ingest, "door", {:fingerprint_mismatch, "other"})
      pipe = start_pipeline(ctx)

      assert {:ok, 1} = Pipeline.report(pipe, "door", %{open: true})
      assert %{rows: 0} = Pipeline.stats(pipe)
      assert_received :refresh_requested

      assert {:ok, 2} = Pipeline.report(pipe, "door", %{open: true})
      assert %{rows: 0} = Pipeline.stats(pipe)
      assert [%{status: 409}, %{status: 409}] = Ingest.batches(ctx.ingest)
    end

    test "410, and 423 retired, drop the queued rows; 423 paused keeps them", ctx do
      pipe = start_pipeline(ctx, initial_backoff_ms: 60_000)

      Ingest.set_response(
        ctx.ingest,
        "door",
        {:custom, 423, ~s({"error":"stream_unavailable","status":"paused"})}
      )

      assert {:ok, 1} = Pipeline.report(pipe, "door", %{open: true})
      assert %{rows: 1} = Pipeline.stats(pipe)
      assert %{"door" => {:retry, :stream_paused}} = Pipeline.flush(pipe)
      refute_received :refresh_requested

      Ingest.set_response(
        ctx.ingest,
        "door",
        {:custom, 423, ~s({"error":"stream_unavailable","status":"retired"})}
      )

      assert %{"door" => {:dropped, :stream_retired}} = Pipeline.flush(pipe)
      assert_received :refresh_requested

      Ingest.set_response(ctx.ingest, "door", {:stream_retired})
      assert {:ok, 2} = Pipeline.report(pipe, "door", %{open: true})
      assert %{"door" => {:dropped, :stream_retired}} = Pipeline.flush(pipe)
      assert %{rows: 0} = Pipeline.stats(pipe)
    end

    test "409 sequence regression renumbers the outbox past the backend's high-water", ctx do
      Ingest.set_response(
        ctx.ingest,
        "door",
        {:custom, 409, Jason.encode!(%{error: "sequence_regression", seen_high_water: 100})}
      )

      pipe = start_pipeline(ctx)
      assert {:ok, 1} = Pipeline.report(pipe, "door", %{open: true})
      assert {:ok, n} = Pipeline.report(pipe, "door", %{open: false})
      assert n > 100
      assert %{rows: 2} = Pipeline.stats(pipe)

      Ingest.set_response(ctx.ingest, "door", nil)
      assert %{"door" => {:ok, 2, ^n}} = Pipeline.flush(pipe)

      assert [%{"open" => true, "sequence" => a}, %{"open" => false, "sequence" => ^n}] =
               accepted_rows(ctx, "door")

      assert a > 100 and a < n
    end

    test "429 waits for retry-after", ctx do
      defmodule Limited do
        @behaviour SootDeviceProtocol.HTTPClient
        @impl true
        def request(_method, _url, _headers, _body, _opts),
          do: {:ok, {429, [{"retry-after", "120"}], ~s({"error":"rate_limited"})}}
      end

      pipe = start_pipeline(ctx, http_client: Limited, auto_flush?: true, tick_interval_ms: 5)

      assert {:ok, 1} = Pipeline.report(pipe, "door", %{open: true})
      Process.sleep(50)
      # No retry storm: the row is still queued, waiting out the two minutes.
      assert %{rows: 1} = Pipeline.stats(pipe)
      assert %{"door" => {:retry, :rate_limited}} = Pipeline.flush(pipe)
    end

    test "the sequence survives a restart; queued rows do not", ctx do
      Ingest.set_response(ctx.ingest, "door", {:ok, 503})
      pipe = start_pipeline(ctx)
      assert {:ok, 1} = Pipeline.report(pipe, "door", %{open: true})
      :ok = GenServer.stop(pipe)

      Ingest.set_response(ctx.ingest, "door", {:ok, 204})
      pipe = start_pipeline(ctx)
      assert %{rows: 0} = Pipeline.stats(pipe)
      assert {:ok, 101} = Pipeline.report(pipe, "door", %{open: true})
    end
  end

  # ─── stale last values ───────────────────────────────────────────────

  describe "a last value that is no longer being reported" do
    test "becomes null in a nullable field", ctx do
      snapshot(ctx, 60, 20.0, 40.0, 1)
      # Mobius still holds 40.0 for humidity, but nothing reported it.
      snapshot(ctx, 120, 21.0, 40.0, 2, stale: [:humidity])
      set_time(ctx, 120)

      pipe = start_pipeline(ctx)
      assert %{"environment" => {:ok, 2, 2}} = Pipeline.flush(pipe)

      assert [%{"humidity" => 40.0}, %{"temperature_c" => 21.0, "humidity" => nil}] =
               accepted_rows(ctx, "environment")
    end

    test "makes the window be skipped when the field is required", ctx do
      handler = attach_drops()
      snapshot(ctx, 60, 20.0, 40.0, 1)
      snapshot(ctx, 120, 20.0, 41.0, 2, stale: [:temperature])
      snapshot(ctx, 180, 22.0, 42.0, 3)
      set_time(ctx, 180)

      pipe = start_pipeline(ctx)
      assert %{"environment" => {:ok, 2, 2}} = Pipeline.flush(pipe)
      :telemetry.detach(handler)

      # no row for 120 rather than a repeated 20.0; sequence has no gap
      assert [%{"ts" => a, "sequence" => 1}, %{"ts" => b, "sequence" => 2, "events" => 1}] =
               accepted_rows(ctx, "environment")

      assert {a, b} == {us(60), us(180)}
      assert_received {:drop, %{rows: 1}, %{stream: "environment", reason: :missing_required}}
      assert %{streams: %{"environment" => %{cursor: 180}}} = Pipeline.stats(pipe)
    end

    test "nothing at all is sent for a sensor that has gone quiet", ctx do
      snapshot(ctx, 60, 20.0, 40.0, nil)
      snapshot(ctx, 120, 20.0, 40.0, nil, stale: [:temperature, :humidity])
      snapshot(ctx, 180, 20.0, 40.0, nil, stale: [:temperature, :humidity])
      set_time(ctx, 180)

      pipe = start_pipeline(ctx)
      assert %{"environment" => {:ok, 1, 1}} = Pipeline.flush(pipe)
      assert [%{"temperature_c" => 20.0}] = accepted_rows(ctx, "environment")
    end

    test "max_age_s lets a slow sensor's value stand for a while; :infinity for ever", ctx do
      config =
        Map.put(@env_config, :metrics, [
          %{field: :temperature_c, metric: "env.temperature", type: :last_value, max_age_s: 120},
          %{
            field: "humidity",
            metric: "env.humidity",
            type: :last_value,
            max_age_s: :infinity
          }
        ])

      snapshot(ctx, 60, 20.0, 40.0, nil)

      for ts <- [120, 180, 240] do
        snapshot(ctx, ts, 20.0, 40.0, nil, stale: [:temperature, :humidity])
      end

      set_time(ctx, 240)

      pipe = start_pipeline(ctx, streams: [{"environment", pinned(config, @env_fp, @env_schema)}])
      assert %{"environment" => {:ok, 2, 2}} = Pipeline.flush(pipe)

      # temperature (required) is fresh for 120 s after its last report:
      # windows 60 and 120. Humidity would have gone on for ever.
      assert [%{"ts" => a, "humidity" => 40.0}, %{"ts" => b, "humidity" => 40.0}] =
               accepted_rows(ctx, "environment")

      assert {a, b} == {us(60), us(120)}
    end

    test "mobius_metrics/1 lists the report counter next to each last value" do
      metrics = Pipeline.mobius_metrics([{"environment", @env_config}])

      assert Enum.map(metrics, &{&1.__struct__, Enum.join(&1.name, ".")}) == [
               {Telemetry.Metrics.LastValue, "env.temperature"},
               {Telemetry.Metrics.Counter, "env.temperature"},
               {Telemetry.Metrics.LastValue, "env.humidity"},
               {Telemetry.Metrics.Counter, "env.humidity"},
               {Telemetry.Metrics.Counter, "env.events"}
             ]
    end
  end

  # ─── unset clock ─────────────────────────────────────────────────────

  describe "before the clock is set" do
    setup do
      {:ok, synced} = Agent.start_link(fn -> false end)
      %{synced: synced, sync: fn -> Agent.get(synced, & &1) end}
    end

    test "a batch stream uploads nothing and keeps its cursor; pre-sync windows are dropped",
         ctx do
      handler = attach_drops()
      # A window uploaded on an earlier boot, when the time was known.
      Storage.put(ctx.storage, {:telemetry_cursor, "environment"}, %{cursor: 60, totals: %{}})

      # This boot: the clock starts at some stale value and counts up.
      set_time(ctx, 5_000)
      pipe = start_pipeline(ctx, time_synchronized?: ctx.sync, tick_interval_ms: 1_000)
      snapshot(ctx, 5_060, 20.0, 40.0, 1)
      snapshot(ctx, 5_120, 21.0, 41.0, 2)
      set_time(ctx, 5_120)

      assert %{"environment" => :clock_unsynced, "door" => :clock_unsynced} = Pipeline.flush(pipe)
      assert Ingest.batches(ctx.ingest) == []

      assert %{clock_synchronized?: false, streams: %{"environment" => %{cursor: 60}}} =
               Pipeline.stats(pipe)

      # NTP arrives: the clock jumps to the real time.
      Agent.update(ctx.synced, fn _ -> true end)
      snapshot(ctx, 900_060, 22.0, 42.0, 5)
      set_time(ctx, 900_060)

      assert %{"environment" => {:ok, 1, 1}} = Pipeline.flush(pipe)
      :telemetry.detach(handler)

      assert [%{"ts" => ts, "temperature_c" => 22.0, "sequence" => 1}] =
               accepted_rows(ctx, "environment")

      assert ts == us(900_060)
      assert_received {:drop, %{rows: 2}, %{stream: "environment", reason: :clock_unsynced}}

      assert %{clock_synchronized?: true, streams: %{"environment" => %{cursor: 900_060}}} =
               Pipeline.stats(pipe)
    end

    test "with pre_sync: :keep (Mobius re-stamps), no window is dropped", ctx do
      set_time(ctx, 5_000)
      pipe = start_pipeline(ctx, time_synchronized?: ctx.sync, pre_sync: :keep)
      assert %{"environment" => :clock_unsynced} = Pipeline.flush(pipe)

      # Mobius releases its parked snapshots with corrected times.
      Agent.update(ctx.synced, fn _ -> true end)
      snapshot(ctx, 900_000, 20.0, 40.0, 1)
      snapshot(ctx, 900_060, 22.0, 42.0, 5)
      set_time(ctx, 900_060)

      assert %{"environment" => {:ok, 2, 2}} = Pipeline.flush(pipe)
      assert :error = Storage.get(ctx.storage, :telemetry_unsynced)
    end

    test "windows of a boot that never got the time are still dropped after the next boot",
         ctx do
      set_time(ctx, 5_000)
      pipe = start_pipeline(ctx, time_synchronized?: ctx.sync)
      snapshot(ctx, 5_060, 21.0, 41.0, 2)
      set_time(ctx, 5_060)
      assert %{"environment" => :clock_unsynced} = Pipeline.flush(pipe)
      :ok = GenServer.stop(pipe)

      # Next boot: time is known from the start.
      snapshot(ctx, 900_060, 22.0, 42.0, 5)
      set_time(ctx, 900_060)
      pipe = start_pipeline(ctx, time_synchronized?: fn -> true end)
      assert %{"environment" => {:ok, 1, 1}} = Pipeline.flush(pipe)
      assert [%{"temperature_c" => 22.0}] = accepted_rows(ctx, "environment")

      # once every batch stream is past the stretch, it is forgotten
      assert {:ok, %{resolved?: true}} = Storage.get(ctx.storage, :telemetry_unsynced)
      assert %{"environment" => :empty} = Pipeline.flush(pipe)
      assert :error = Storage.get(ctx.storage, :telemetry_unsynced)
    end

    test "an immediate row is held and uploaded with its real time once the clock is set",
         ctx do
      set_time(ctx, 5_000)
      pipe = start_pipeline(ctx, time_synchronized?: ctx.sync)

      assert {:ok, 1} = Pipeline.report(pipe, "door", %{open: true})
      assert %{rows: 1} = Pipeline.stats(pipe)
      assert Ingest.batches(ctx.ingest) == []

      Agent.update(ctx.synced, fn _ -> true end)
      set_time(ctx, 900_000)
      assert %{"door" => {:ok, 1, 1}} = Pipeline.flush(pipe)

      # reported a moment before the flush, by the corrected clock
      assert [%{"ts" => ts, "open" => true}] = accepted_rows(ctx, "door")
      assert ts <= us(900_000) and ts > us(900_000) - 5_000_000
    end
  end

  test "a field the schema marks server_set is not sent, whatever the stream sets", ctx do
    schema = %{
      name: "door",
      fields: [
        %{name: "ts", type: "timestamp_us", required: true},
        %{name: "device_id", type: "string", required: true, server_set: true},
        %{name: "tenant_id", type: "string", server_set: true},
        %{name: "open", type: "bool", required: true},
        %{name: "sequence", type: "uint64", monotonic: true}
      ]
    }

    config = %{mode: :immediate, static: %{device_id: "ACME-1", tenant_id: "acme"}}
    pipe = start_pipeline(ctx, streams: [{"door", pinned(config, @door_fp, schema)}])

    assert {:ok, 1} = Pipeline.report(pipe, "door", %{open: true})
    assert %{rows: 0} = Pipeline.stats(pipe)
    assert [row] = accepted_rows(ctx, "door")
    assert Map.keys(row) == ["open", "sequence", "ts"]
  end

  defp attach_drops do
    id = make_ref()
    test = self()

    :telemetry.attach(
      id,
      [:soot_device, :pipeline, :drop],
      fn _event, measurements, metadata, _ -> send(test, {:drop, measurements, metadata}) end,
      nil
    )

    id
  end

  test "uploads present the operational identity persisted by enrollment", ctx do
    defmodule Capture do
      @behaviour SootDeviceProtocol.HTTPClient
      @impl true
      def request(_method, _url, _headers, _body, opts) do
        send(opts[:test], {:tls, Keyword.take(opts, [:cert_pem, :key_pem, :trust_pems])})
        {:ok, {204, [], ""}}
      end
    end

    pipe =
      start_pipeline(ctx, http_client: Capture, http_opts: [test: self()], trust_pems: ["TRUST"])

    assert {:ok, 1} = Pipeline.report(pipe, "door", %{open: true})
    assert_receive {:tls, [trust_pems: ["TRUST"]]}

    for {key, value} <- [
          operational_cert_pem: "CERT",
          operational_key_pem: "KEY",
          operational_chain_pem: "CHAIN",
          device_id: "d"
        ],
        do: Storage.put(ctx.storage, key, value)

    assert {:ok, 2} = Pipeline.report(pipe, "door", %{open: true})
    assert_receive {:tls, opts}
    assert Keyword.take(opts, [:cert_pem, :key_pem]) == [cert_pem: "CERT", key_pem: "KEY"]
  end

  test "emits write, flush and drop telemetry events", ctx do
    handler = make_ref()
    test = self()

    :telemetry.attach_many(
      handler,
      [
        [:soot_device, :pipeline, :write],
        [:soot_device, :pipeline, :flush, :stop],
        [:soot_device, :pipeline, :drop]
      ],
      fn event, measurements, metadata, _ ->
        send(test, {:event, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    pipe = start_pipeline(ctx)
    assert {:ok, 1} = Pipeline.report(pipe, "door", %{open: true})
    Pipeline.stats(pipe)

    assert_received {:event, [:soot_device, :pipeline, :write], %{bytes: _},
                     %{stream: "door", seq: 1}}

    assert_received {:event, [:soot_device, :pipeline, :flush, :stop], %{duration_ms: _},
                     %{stream: "door", rows: 1, result: :ok}}

    Ingest.set_response(ctx.ingest, "door", {:stream_retired})
    assert {:ok, 2} = Pipeline.report(pipe, "door", %{open: true})
    Pipeline.stats(pipe)

    assert_received {:event, [:soot_device, :pipeline, :drop], %{rows: 1},
                     %{stream: "door", reason: :stream_retired}}
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met in time")
      true -> Process.sleep(10) && wait_until(fun, attempts - 1)
    end
  end
end
