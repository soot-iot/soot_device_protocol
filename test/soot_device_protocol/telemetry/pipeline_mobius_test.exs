defmodule SootDeviceProtocol.Telemetry.PipelineMobiusTest do
  @moduledoc """
  The batch path against a real Mobius instance: telemetry events in,
  Arrow rows out, across a pipeline restart.
  """
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.Storage.Memory, as: StorageMemory
  alias SootDeviceProtocol.Telemetry.Pipeline
  alias SootDeviceProtocol.Test.{Ingest, PlugHTTP}

  @schema %{
    fields: [
      %{name: "ts", type: "timestamp_s", required: true},
      %{name: "temperature_c", type: "float32"},
      %{name: "rain_mm", type: "float64"},
      %{name: "latency_ms", type: "float64"},
      %{name: "readings", type: "uint32"},
      %{name: "sequence", type: "uint64", monotonic: true}
    ]
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    instance = :"sdp_mobius_#{System.unique_integer([:positive])}"

    metrics = [
      Telemetry.Metrics.last_value("sdp_mobius_test.env.temperature"),
      Telemetry.Metrics.sum("sdp_mobius_test.env.rain"),
      Telemetry.Metrics.summary("sdp_mobius_test.env.latency"),
      Telemetry.Metrics.counter("sdp_mobius_test.env.count")
    ]

    start_supervised!(
      {Mobius, mobius_instance: instance, metrics: metrics, persistence_dir: tmp_dir}
    )

    {:ok, ingest} = Ingest.start()
    {:ok, storage} = StorageMemory.open()
    %{instance: instance, ingest: ingest, storage: storage}
  end

  defp start_pipeline(ctx) do
    start_supervised!(
      {Pipeline,
       name: nil,
       base_url: "https://ingest.test",
       storage: ctx.storage,
       mobius: ctx.instance,
       http_client: PlugHTTP,
       http_opts: [plug: {Ingest, agent: ctx.ingest}],
       auto_flush?: false,
       settle_s: 1,
       streams: [
         {"environment",
          %{
            mode: :batch,
            resolution_s: 1,
            fingerprint: "fp",
            descriptor: @schema,
            metrics: [
              %{
                field: "temperature_c",
                metric: "sdp_mobius_test.env.temperature",
                type: :last_value
              },
              %{field: "rain_mm", metric: "sdp_mobius_test.env.rain", type: :sum},
              %{field: "latency_ms", metric: "sdp_mobius_test.env.latency", type: :summary},
              %{field: "readings", metric: "sdp_mobius_test.env.count", type: :counter}
            ]
          }}
       ]},
      id: make_ref()
    )
  end

  defp measure(temperature, rain, latency) do
    :telemetry.execute([:sdp_mobius_test, :env], %{
      temperature: temperature,
      rain: rain,
      latency: latency,
      count: 1
    })
  end

  defp rows(ctx), do: ctx.ingest |> Ingest.accepted() |> Enum.flat_map(&Ingest.rows/1)

  test "events recorded by Mobius are uploaded as windows, exactly once across a restart", ctx do
    measure(20.5, 1, 10)
    measure(21.5, 2, 30)
    Process.sleep(1_200)
    measure(22.5, 4, 50)
    Process.sleep(2_200)

    pipe = start_pipeline(ctx)
    assert %{"environment" => {:ok, n, n}} = Pipeline.flush(pipe)
    assert n >= 2

    first = rows(ctx)
    assert first |> Enum.map(& &1["rain_mm"]) |> Enum.sum() == 7.0
    assert first |> Enum.map(& &1["readings"]) |> Enum.sum() == 3
    assert List.last(first)["temperature_c"] == 22.5
    assert Enum.all?(first, &(&1["temperature_c"] in [21.5, 22.5]))

    # Each latency value is the average of the observations in its window.
    latencies = first |> Enum.map(& &1["latency_ms"]) |> Enum.reject(&is_nil/1)
    assert latencies != []
    assert Enum.all?(latencies, &(&1 >= 10.0 and &1 <= 50.0))

    :ok = GenServer.stop(pipe)

    measure(23.5, 8, 70)
    Process.sleep(2_200)

    pipe = start_pipeline(ctx)
    assert %{"environment" => {:ok, m, total}} = Pipeline.flush(pipe)
    assert m >= 1

    all = rows(ctx)
    assert length(all) == total
    assert Enum.map(all, & &1["sequence"]) == Enum.to_list(1..total)

    timestamps = Enum.map(all, & &1["ts"])
    assert timestamps == Enum.sort(Enum.uniq(timestamps))

    assert all |> Enum.map(& &1["rain_mm"]) |> Enum.sum() == 15.0
    assert all |> Enum.map(& &1["readings"]) |> Enum.sum() == 4
    assert List.last(all)["temperature_c"] == 23.5
  end

  test "a Mobius instance that is not running is a retry, not a crash", ctx do
    pipe = start_pipeline(Map.put(ctx, :instance, :sdp_mobius_not_started))
    assert %{"environment" => {:retry, {:mobius, :unavailable}}} = Pipeline.flush(pipe)
  end
end
