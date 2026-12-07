defmodule SootDeviceProtocol.Telemetry.Pipeline do
  @moduledoc """
  Uploads telemetry to the backend's `POST /ingest/<stream>` endpoint as
  Arrow IPC batches.

  The pipeline does not store measurements. Numeric data lives in
  Mobius, which the host starts and names through the `:mobius` option;
  the pipeline reads it back out when a batch is due. Every stream is in
  one of two modes.

  ## Batch streams

  A batch stream binds schema fields to Mobius metrics. Every
  `:interval_ms` the pipeline reads the Mobius history after the
  stream's cursor, builds one row per `:resolution_s` window
  (`SootDeviceProtocol.Telemetry.Windows`), encodes the rows and POSTs
  them.

  A batch is fixed before its first upload attempt: the rows, the
  windows they cover and their sequence numbers are written to storage
  as the stream's *pending batch*. Until the backend answers for it,
  every attempt, also after a restart, sends exactly that batch, byte
  for byte. Windows that complete in the meantime wait for the next
  batch. Only when the backend accepts the pending batch do the cursor
  (the end of the last uploaded window) and the sequence number advance.
  This is what lets the backend recognise a retry of a batch it already
  stored (the acknowledgement was lost) and not store it twice. Each
  batch costs two storage writes: one to fix it, one to complete it.

  ### Stale last values

  A `:last_value` field is only filled for a window if the metric was
  reported within `:max_age_s` before the window's end (default: the
  resolution, that is, during the window itself). Otherwise the field is
  null, and if it is `required` the window is skipped. A sensor that
  stops reporting therefore stops producing values instead of repeating
  its last one. The pipeline learns this from a Mobius counter on the
  same metric, so Mobius has to be started with the definitions from
  `mobius_metrics/1`. `max_age_s: :infinity` turns the check off for a
  binding. See `SootDeviceProtocol.Telemetry.Windows`.

  Nothing is buffered here, so what survives an outage is what Mobius
  retains: with its default tiers, per-second snapshots for 2 minutes,
  per-minute for 2 hours, hourly for 2 days and daily for 60 days. A
  stream with a one-minute resolution therefore uploads complete
  one-minute rows after an outage of up to two hours; beyond that the
  backlog arrives as one row per hour, then one per day, and anything
  older than the oldest retained snapshot is gone. Counter and sum
  increases and summary statistics in those coarser rows are still exact
  totals for the stretch they cover; last-value columns only carry the
  values at the retained snapshots. Mobius history itself survives a
  restart only as far as it was saved (on clean shutdown, and at its
  `:autosave_interval`).

  ## Immediate streams

  `report/3` assigns the row the next sequence number and uploads it
  straight away. If the upload fails the row waits in a bounded
  in-memory outbox (`SootDeviceProtocol.Telemetry.Outbox`) and is
  retried with backoff; the outbox is lost on restart and drops its
  oldest rows when over `:outbox_rows` / `:outbox_bytes`. A retry sends
  the same rows under the same sequence range as the failed attempt;
  rows reported since go into the following batch. (If the outbox has to
  drop part of a batch that is being retried, it drops all of it.)

  Sequence numbers of an immediate stream are not written to storage per
  row, which would wear flash at the rate rows are reported. The
  pipeline persists a high-water `:sequence_block` (default 100) ahead
  and writes again only when the sequence reaches it: one write per 100
  rows. After a restart the stream continues from the persisted
  high-water, so numbers stay strictly increasing across a crash at the
  price of a gap of at most one block, which the backend allows.

  ## Before the clock is set

  A device without a battery-backed clock boots with a wrong time.
  Uploading then would stamp rows with it, so while
  `:time_synchronized?` returns false (by default
  `SootDeviceProtocol.Telemetry.Clock.synchronized?/0`, which asks
  NervesTime when it is running) nothing is uploaded, no cursor moves,
  and `flush/1` reports `:clock_unsynced`.

  When the clock becomes right:

    * Immediate rows reported in the meantime are uploaded with their
      real time: each remembers the monotonic time of its report, and
      the distance from that to now is taken off the now correct clock.
    * Batch windows recorded before the clock was set are, by default
      (`pre_sync: :drop`), **dropped** (a
      `[:soot_device, :pipeline, :drop]` event with reason
      `:clock_unsynced`). A Mobius instance started without a `:clock`
      stamps those snapshots with the wrong time and they cannot be
      re-dated afterwards; uploading them would put readings at times
      they were not taken. The stretch of wrong-clock readings is
      remembered in storage, so the windows of a boot that never got the
      time are also dropped after the next boot.
    * Mobius can do better: started with a `:clock` (any module with
      `synchronized?/0`, such as
      `SootDeviceProtocol.Telemetry.Clock` or `NervesTime`) it holds
      back the snapshots it takes before the clock is set, up to its
      last 100, and re-stamps them with the real time once it is. Start
      Mobius that way and give the pipeline `pre_sync: :keep`, and
      those windows are uploaded like any other. `soot_device` does
      both by default.

  ## Contract

  A stream can only upload once it knows its schema fingerprint and
  descriptor. Both come from the contract bundle: the pipeline loads the
  bundle cached in storage at start, and `apply_contract/2` (which
  `SootDeviceProtocol.Supervisor` wires to the refresher's `:on_change`)
  feeds it every new one. Until then a stream reports
  `:awaiting_contract` on flush and calls `:on_contract_refresh`. A
  stream may instead pin `:fingerprint` and `:descriptor` in its config,
  in which case bundles are ignored for it.

  ## Stream configuration

      streams: [
        {"environment",
         %{
           mode: :batch,
           interval_ms: 300_000,
           resolution_s: 60,
           metrics: [
             %{field: "temperature_c", metric: "sensor.environment.temperature_c",
               type: :last_value, tags: %{}, max_age_s: 60}
           ],
           static: %{"device_id" => "ACME-0001"}
         }},
        {"door", %{mode: :immediate, static: %{"device_id" => "ACME-0001"}}}
      ]

    * `:mode` — `:batch` or `:immediate` (default `:immediate`).
    * `:interval_ms` — batch cadence (default 5 minutes).
    * `:resolution_s` — batch window width in seconds (default 60).
    * `:metrics` — batch field bindings; `:type` is any
      `t:SootDeviceProtocol.Telemetry.Windows.metric_type/0`. A
      `:last_value` binding takes `:max_age_s` (seconds or `:infinity`,
      default the resolution).
    * `:static` — constant values merged into every row (for example a
      device id column).
    * `:timestamp_field` — the field that receives the row time: the
      window end for batch rows, the report time for immediate rows that
      do not set it. Defaults to the descriptor's first client-side
      `timestamp_*` field.
    * `:ingest_endpoint` — overrides the path from the bundle.
    * `:fingerprint`, `:descriptor` — pin the schema instead of taking
      it from the bundle.

  The descriptor's `monotonic` field is filled with the row's sequence
  number. Bindings and static values for fields the descriptor does not
  have are left out (and logged); a batch row missing a `required` field
  is skipped.

  ## Responses

    * 2xx — accepted (now, or by an earlier attempt whose answer was
      lost).
    * 409 `fingerprint_mismatch` — the schema changed. Calls
      `:on_contract_refresh` and backs off; immediate rows queued under
      the old schema are dropped, a pending batch is discarded and its
      windows are built again from Mobius once the new contract arrives.
    * 409 `sequence_regression` — the backend has seen a higher sequence
      than this device remembers (its storage was lost). The stream's
      sequence jumps past the reported high-water and the same rows are
      sent again under new numbers.
    * any other 409 — `:on_contract_refresh` is called and the same
      batch retried with backoff.
    * 400 `invalid_body`, 413 — the backend will never take this batch.
      It is dropped (a `:drop` event) and the stream moves on.
    * 410, or 423 with status `retired` — the stream is gone. Queued
      immediate rows are dropped, `:on_contract_refresh` is called, the
      stream backs off.
    * 429, and 503 with a `retry-after` header — retried after it.
    * anything else, and transport errors — retried with capped
      exponential backoff with full jitter.

  ## Options

    * `:base_url` (required), `:storage` (required).
    * `:streams` — `[{name, config}]`, see above.
    * `:mobius` — Mobius instance name (default `:mobius`).
    * `:encoder` — default `SootDeviceProtocol.Telemetry.Encoder.Arrow`.
    * `:tick_interval_ms` — how often due streams are checked (default
      5 s). `:auto_flush?` `false` disables the timer.
    * `:max_batch_rows` — rows per POST (default 1000).
    * `:outbox_rows` / `:outbox_bytes` — outbox budget (defaults 1000
      rows, 1 MiB).
    * `:initial_backoff_ms` / `:max_backoff_ms`.
    * `:on_contract_refresh` — zero-arity function.
    * `:cert_pem` / `:key_pem` — client identity; defaults to the
      operational identity enrollment persisted in `:storage`.
    * `:require_identity` — when `true`, nothing is uploaded while
      there is no client identity (not enrolled yet): the attempt is
      `{:retry, :not_enrolled}` and the rows stay queued. Default
      `false`; `SootDeviceProtocol.Supervisor` sets it to `true`.
    * `:trust_pems` — bootstrap trust anchors; the ones learned from
      contract bundles (`SootDeviceProtocol.Trust`) are added.
    * `:http_client`, `:http_opts`.
    * `:settle_s` — how long after a window ends before it is read
      (default 2 s, to let Mobius take the closing snapshot).
    * `:sequence_block` — how many sequence numbers an immediate stream
      reserves per storage write (default 100; 1 writes every row).
    * `:time_synchronized?` — zero-arity function saying whether the
      wall clock is right (default
      `SootDeviceProtocol.Telemetry.Clock.synchronized?/0`).
    * `:pre_sync` — `:drop` (default) or `:keep`: what happens to batch
      windows recorded before the clock was set. `:keep` is only right
      when Mobius was started with a `:clock`.
    * `:reader`, `:clock` — test seams: a `(binding, cursor, upto)`
      function replacing the Mobius read, and a zero-arity function
      returning the time in microseconds since the epoch.
  """

  use GenServer
  require Logger

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.{Enrollment, Events, HTTPClient, Storage, Trust}
  alias SootDeviceProtocol.Telemetry.{Clock, Descriptor, Encoder, MobiusReader, Outbox, Windows}

  @default_tick_interval_ms 5_000
  @default_batch_interval_ms 5 * 60_000
  @default_resolution_s 60
  @default_initial_backoff_ms 1_000
  @default_max_backoff_ms 5 * 60_000
  @default_max_batch_rows 1_000
  @default_outbox_rows 1_000
  @default_outbox_bytes 1024 * 1024
  @default_settle_s 2
  @default_sequence_block 100
  # How stale the persisted end of an unsynchronised stretch may get.
  @unsynced_persist_s 600

  defmodule Stream do
    @moduledoc false
    defstruct [
      :name,
      :mode,
      :interval_ms,
      :resolution_s,
      :timestamp_field,
      :ingest_endpoint,
      :fingerprint,
      :descriptor,
      :cursor,
      :backoff_ms,
      :retry_after,
      :next_due,
      :pending,
      reserved: 0,
      metrics: [],
      static: %{},
      totals: %{},
      pinned?: false,
      endpoint_pinned?: false,
      sequence: 0
    ]
  end

  defmodule State do
    @moduledoc false
    defstruct [
      :outbox,
      :encoder,
      :base_url,
      :storage,
      :http_client,
      :http_opts,
      :cert_pem,
      :key_pem,
      :require_identity,
      :trust_pems,
      :outbox_rows,
      :outbox_bytes,
      :tick_interval_ms,
      :initial_backoff_ms,
      :max_backoff_ms,
      :max_batch_rows,
      :on_contract_refresh,
      :reader,
      :clock,
      :settle_s,
      :tick_timer,
      :time_synchronized?,
      :sequence_block,
      :unsynced,
      pre_sync: :drop,
      synced?: true,
      auto_flush?: true,
      streams: %{}
    ]
  end

  # ─── client API ──────────────────────────────────────────────────────

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  The `Telemetry.Metrics` definitions Mobius needs for the batch streams
  in `streams` (the same `[{name, config}]` list as the `:streams`
  option): one per binding, plus a counter for every `:last_value`
  binding, which is how the pipeline knows when the value was last
  reported. Pass them to Mobius when starting it.
  """
  @spec mobius_metrics([{atom() | String.t(), map()}]) :: [Telemetry.Metrics.t()]
  def mobius_metrics(streams) do
    for {_name, config} <- streams,
        binding <- Map.get(config, :metrics, []),
        metric <- binding_metrics(binding),
        uniq: true do
      metric
    end
  end

  defp binding_metrics(%{metric: name, type: type} = binding) do
    opts = [tags: binding |> Map.get(:tags, %{}) |> Map.keys()]

    case type do
      :last_value ->
        counted? = Map.get(binding, :max_age_s) != :infinity

        [Telemetry.Metrics.last_value(name, opts)] ++
          if(counted?, do: [Telemetry.Metrics.counter(name, opts)], else: [])

      :counter ->
        [Telemetry.Metrics.counter(name, opts)]

      :sum ->
        [Telemetry.Metrics.sum(name, opts)]

      summary when summary == :summary or is_tuple(summary) ->
        [Telemetry.Metrics.summary(name, opts)]
    end
  end

  @doc """
  Register a stream, or replace its configuration, at runtime. The
  persisted sequence and cursor are kept. Returns the stream's current
  sequence high-water.
  """
  @spec configure_stream(GenServer.server(), atom() | String.t(), map()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def configure_stream(server \\ __MODULE__, name, config) when is_map(config) do
    GenServer.call(server, {:configure_stream, name, config})
  end

  @doc """
  Hand the pipeline a verified contract bundle. Every registered stream
  the bundle describes, and that does not pin its own schema, takes its
  fingerprint, descriptor and ingest endpoint from it. Asynchronous, so
  it is safe to call from the contract refresher's `:on_change`.
  """
  @spec apply_contract(GenServer.server(), Bundle.t()) :: :ok
  def apply_contract(server \\ __MODULE__, %Bundle{} = bundle) do
    GenServer.cast(server, {:apply_contract, bundle})
  end

  @doc """
  Report one row on an immediate stream. Returns the sequence number it
  was assigned. The upload is attempted before the next message is
  handled; a failure leaves the row in the outbox.

  When the stream's schema is known, a row that does not fit it is
  rejected here with the encoder's `{:error, reason}`.
  """
  @spec report(GenServer.server(), atom() | String.t(), map()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def report(server \\ __MODULE__, stream, row) when is_map(row) do
    GenServer.call(server, {:report, stream, row})
  end

  @doc """
  Attempt an upload on every stream now, ignoring batch intervals and
  backoff. Returns a result per stream:

    * `{:ok, rows, sequence_end}` — uploaded.
    * `:empty` — nothing to send.
    * `:awaiting_contract` — no fingerprint/descriptor yet.
    * `:clock_unsynced` — nothing is uploaded until the clock is set.
    * `{:retry, reason}` — failed, will be retried.
    * `{:dropped, reason}` — rows were discarded.
  """
  @spec flush(GenServer.server()) :: %{required(String.t()) => term()}
  def flush(server \\ __MODULE__), do: GenServer.call(server, :flush, 60_000)

  @doc """
  Outbox counts, `:clock_synchronized?`, and under `:streams` each
  stream's mode, sequence, cursor, outbox rows, the sequence range of
  its pending batch (`nil` or `{first, last}`) and whether it has a
  contract.
  """
  @spec stats(GenServer.server()) :: map()
  def stats(server \\ __MODULE__), do: GenServer.call(server, :stats)

  # ─── GenServer ──────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    instance = Keyword.get(opts, :mobius, :mobius)

    state = %State{
      outbox: Outbox.open(),
      encoder: Keyword.get(opts, :encoder, Encoder.Arrow),
      base_url: Keyword.fetch!(opts, :base_url),
      storage: Keyword.fetch!(opts, :storage),
      http_client: Keyword.get(opts, :http_client, HTTPClient.HTTPC),
      http_opts: Keyword.get(opts, :http_opts, []),
      cert_pem: Keyword.get(opts, :cert_pem),
      key_pem: Keyword.get(opts, :key_pem),
      require_identity: Keyword.get(opts, :require_identity, false),
      trust_pems: Keyword.get(opts, :trust_pems, []),
      outbox_rows: Keyword.get(opts, :outbox_rows, @default_outbox_rows),
      outbox_bytes: Keyword.get(opts, :outbox_bytes, @default_outbox_bytes),
      tick_interval_ms: Keyword.get(opts, :tick_interval_ms, @default_tick_interval_ms),
      initial_backoff_ms: Keyword.get(opts, :initial_backoff_ms, @default_initial_backoff_ms),
      max_backoff_ms: Keyword.get(opts, :max_backoff_ms, @default_max_backoff_ms),
      max_batch_rows: Keyword.get(opts, :max_batch_rows, @default_max_batch_rows),
      on_contract_refresh: Keyword.get(opts, :on_contract_refresh),
      reader: Keyword.get(opts, :reader, &MobiusReader.read(instance, &1, &2, &3)),
      clock: Keyword.get(opts, :clock, fn -> System.system_time(:microsecond) end),
      settle_s: Keyword.get(opts, :settle_s, @default_settle_s),
      auto_flush?: Keyword.get(opts, :auto_flush?, true),
      time_synchronized?: Keyword.get(opts, :time_synchronized?, &Clock.synchronized?/0),
      sequence_block: max(1, Keyword.get(opts, :sequence_block, @default_sequence_block)),
      pre_sync: Keyword.get(opts, :pre_sync, :drop)
    }

    state.pre_sync in [:drop, :keep] ||
      raise ArgumentError, ":pre_sync must be :drop or :keep, got #{inspect(state.pre_sync)}"

    state = %{state | unsynced: load_unsynced(state.storage)}

    contract = cached_contract(state.storage)

    streams =
      opts
      |> Keyword.get(:streams, [])
      |> Map.new(fn {name, config} ->
        name = normalize_name(name)
        {name, name |> build_stream(config, state.storage) |> apply_stream_contract(contract)}
      end)

    {:ok, %{state | streams: streams} |> observe_clock() |> schedule_tick()}
  end

  @impl true
  def handle_call({:configure_stream, name, config}, _from, state) do
    name = normalize_name(name)

    stream =
      name
      |> build_stream(config, state.storage)
      |> apply_stream_contract(cached_contract(state.storage))

    {:reply, {:ok, stream.sequence}, put_stream(state, stream)}
  end

  def handle_call({:report, name, row}, _from, state) do
    name = normalize_name(name)
    state = observe_clock(state)

    with {:ok, %Stream{} = stream} <- fetch_immediate(state, name),
         at = report_time(state),
         seq = stream.sequence + 1,
         :ok <- validate_row(state, stream, seq, row, at) do
      bytes = :erlang.external_size(row)
      :ok = Outbox.append(state.outbox, name, seq, row, bytes, at)
      Events.emit([:soot_device, :pipeline, :write], %{bytes: bytes}, %{stream: name, seq: seq})

      state =
        state
        |> put_stream(reserve(state, %{stream | sequence: seq}))
        |> prune_outbox(name)

      {:reply, {:ok, seq}, state, {:continue, {:upload, name}}}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call(:flush, _from, state) do
    {results, state} =
      Enum.reduce(state.streams, {%{}, state}, fn {name, _stream}, {results, state} ->
        {result, state} = upload(state, name)
        {Map.put(results, name, result), state}
      end)

    {:reply, results, state}
  end

  def handle_call(:stats, _from, state) do
    outbox = Outbox.stats(state.outbox)

    streams =
      Map.new(state.streams, fn {name, stream} ->
        {name,
         %{
           mode: stream.mode,
           sequence: stream.sequence,
           cursor: stream.cursor,
           rows: get_in(outbox, [:streams, name, :rows]) || 0,
           pending: pending_range(stream),
           contract?: ready?(stream),
           fingerprint: stream.fingerprint
         }}
      end)

    stats = %{
      rows: outbox.rows,
      bytes: outbox.bytes,
      clock_synchronized?: state.synced?,
      streams: streams
    }

    {:reply, stats, state}
  end

  @impl true
  def handle_cast({:apply_contract, %Bundle{} = bundle}, state) do
    contract = Bundle.streams(bundle)

    streams =
      Map.new(state.streams, fn {name, stream} ->
        {name, apply_stream_contract(stream, contract)}
      end)

    {:noreply, %{state | streams: streams}}
  end

  @impl true
  def handle_continue({:upload, name}, state) do
    now = monotonic_ms()

    case Map.fetch!(state.streams, name) do
      %Stream{retry_after: retry_after} when is_integer(retry_after) and retry_after > now ->
        {:noreply, state}

      _stream ->
        {_result, state} = upload(state, name)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:tick, state) do
    now = monotonic_ms()

    state =
      Enum.reduce(state.streams, state, fn {name, stream}, state ->
        if due?(stream, now), do: state |> upload(name) |> elem(1), else: state
      end)

    {:noreply, schedule_tick(state)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp due?(%Stream{retry_after: retry_after}, now) when is_integer(retry_after),
    do: retry_after <= now

  defp due?(%Stream{mode: :batch, next_due: next_due}, now), do: next_due <= now
  defp due?(%Stream{mode: :immediate}, _now), do: true

  # ─── upload ─────────────────────────────────────────────────────────

  defp upload(state, name) do
    state = observe_clock(state)
    stream = Map.fetch!(state.streams, name)

    cond do
      not ready?(stream) ->
        invoke_refresh(state)
        {:awaiting_contract, put_stream(state, back_off(stream, state))}

      not state.synced? ->
        {:clock_unsynced, state}

      stream.mode == :batch ->
        upload_batches(state, %{stream | next_due: monotonic_ms() + stream.interval_ms}, 0)

      true ->
        upload_outbox(state, stream, {0, nil})
    end
  end

  defp ready?(%Stream{fingerprint: fingerprint, descriptor: descriptor}),
    do: is_binary(fingerprint) and is_list(descriptor)

  # ─── batch streams ──────────────────────────────────────────────────
  #
  # A batch is fixed before its first upload attempt: the windows it
  # covers, the rows, and their sequence numbers are stored (in memory
  # and in storage) as the stream's pending batch. Every retry, also
  # after a restart, sends exactly that batch; only when the backend has
  # accepted it does the cursor move and the next batch get built.

  defp upload_batches(state, %Stream{pending: nil} = stream, sent) do
    upto =
      Windows.last_complete(div(state.clock.(), 1_000_000) - state.settle_s, stream.resolution_s)

    case read_rows(state, stream, upto) do
      {:ok, []} ->
        result = if sent > 0, do: {:ok, sent, stream.sequence}, else: :empty
        {result, put_stream(state, clear_backoff(stream))}

      {:ok, rows} ->
        stream = prepare_batch(state, stream, Enum.take(rows, state.max_batch_rows))
        upload_batches(state, stream, sent)

      {:error, reason} ->
        {{:retry, {:mobius, reason}}, put_stream(state, back_off(stream, state))}
    end
  end

  defp upload_batches(state, %Stream{pending: pending} = stream, sent) do
    {seq_end, _row} = List.last(pending.entries)
    rows = length(pending.entries)

    case send_entries(state, stream, pending.entries) do
      :ok ->
        stream =
          persist_progress(state, %{
            clear_backoff(stream)
            | cursor: pending.cursor,
              totals: pending.totals,
              sequence: seq_end,
              pending: nil
          })

        upload_batches(state, stream, sent + rows)

      {:encoder_error, reason} ->
        Logger.warning(
          "soot telemetry: dropping #{rows} window(s) of #{stream.name} " <>
            "that do not fit its schema: #{inspect(reason)}"
        )

        emit_drop(stream.name, rows, :encoder_error)

        stream =
          persist_progress(state, %{
            stream
            | cursor: pending.cursor,
              totals: pending.totals,
              pending: nil
          })

        {{:dropped, {:encoder_error, reason}}, put_stream(state, stream)}

      {:sequence_regression, seen} ->
        # Our numbering is behind the backend's: this is a new batch
        # under new numbers, covering the same windows.
        base = max(stream.sequence, seen)

        entries =
          pending.entries
          |> Enum.with_index(base + 1)
          |> Enum.map(fn {{_old, row}, seq} -> {seq, row} end)

        stream =
          persist_progress(state, %{
            stream
            | sequence: base,
              pending: %{pending | entries: entries}
          })

        {{:retry, :sequence_regression}, put_stream(state, stream)}

      {:refresh, reason} ->
        invoke_refresh(state)

        # A batch refused for its schema was not stored; it is rebuilt
        # from Mobius under the new one. Any other conflict keeps it.
        stream =
          if reason in [:fingerprint_mismatch, :stream_retired],
            do: persist_progress(state, %{stream | pending: nil}),
            else: stream

        {{:retry, reason}, put_stream(state, back_off(stream, state))}

      {:retry_after, ms, reason} ->
        {{:retry, reason}, put_stream(state, %{stream | retry_after: monotonic_ms() + ms})}

      {:retry, reason} ->
        {{:retry, reason}, put_stream(state, back_off(stream, state))}
    end
  end

  # Turn the next windows into the stream's pending batch, or, when none
  # of them yields an uploadable row, move the cursor past them.
  defp prepare_batch(state, %Stream{} = stream, windows) do
    last = List.last(windows)
    {suspect, trusted} = Enum.split_with(windows, &pre_sync?(state, stream, &1))
    rows = Enum.map(trusted, &batch_row(stream, &1))
    {complete, incomplete} = Enum.split_with(rows, &complete?(stream, &1))

    if suspect != [], do: emit_drop(stream.name, length(suspect), :clock_unsynced)
    if incomplete != [], do: emit_drop(stream.name, length(incomplete), :missing_required)

    entries =
      complete
      |> Enum.with_index(stream.sequence + 1)
      |> Enum.map(fn {row, seq} -> {seq, row} end)

    if entries == [] do
      persist_progress(state, %{stream | cursor: last.at, totals: last.totals})
    else
      pending = %{entries: entries, cursor: last.at, totals: last.totals}
      persist_progress(state, %{stream | pending: pending})
    end
  end

  defp read_rows(state, %Stream{} = stream, upto) do
    with {:ok, series} <- read_series(state, stream, stream.metrics, upto),
         {:ok, reports} <- read_series(state, stream, freshness_bindings(stream), upto) do
      freshness =
        Map.new(reports, fn {binding, samples} ->
          {binding.field, %{reports: samples, max_age: binding.max_age_s || stream.resolution_s}}
        end)

      warn_uncounted(stream, series, freshness)

      {:ok,
       Windows.build(series,
         resolution: stream.resolution_s,
         cursor: stream.cursor,
         upto: upto,
         totals: stream.totals,
         freshness: freshness
       )}
    end
  end

  defp read_series(state, %Stream{} = stream, bindings, upto) do
    Enum.reduce_while(bindings, {:ok, []}, fn binding, {:ok, acc} ->
      case state.reader.(binding, stream.cursor, upto) do
        {:ok, samples} -> {:cont, {:ok, [{binding, samples} | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # The report counters that tell whether a last value is fresh.
  defp freshness_bindings(%Stream{metrics: metrics}) do
    for %{type: :last_value, max_age_s: max_age} = binding <- metrics, max_age != :infinity do
      %{binding | type: :counter}
    end
  end

  defp warn_uncounted(%Stream{} = stream, series, freshness) do
    uncounted =
      for {%{type: :last_value, field: field}, [_ | _]} <- series,
          match?(%{reports: []}, freshness[field]) do
        field
      end

    if uncounted != [] do
      Logger.warning(
        "soot telemetry: stream #{stream.name} has last values for #{inspect(uncounted)} but " <>
          "no report counter in Mobius, so they are treated as stale. Register the metrics " <>
          "from SootDeviceProtocol.Telemetry.Pipeline.mobius_metrics/1 with Mobius."
      )
    end
  end

  defp batch_row(%Stream{} = stream, %{at: at, values: values}) do
    types = Map.new(stream.descriptor, &{&1.name, &1.type})

    values =
      Map.new(values, fn {field, value} -> {field, fit(Map.get(types, field), value)} end)

    stream.static
    |> Map.merge(values)
    |> put_timestamp(stream, DateTime.from_unix!(at))
  end

  # Aggregates come out of Mobius as floats; an integer column gets the
  # nearest integer.
  defp fit(type, value) when is_float(value) and type not in [:float32, :float64, nil],
    do: round(value)

  defp fit(_type, value), do: value

  defp complete?(%Stream{descriptor: descriptor}, row) do
    descriptor
    |> Descriptor.client_fields()
    |> Enum.all?(fn f -> not f.required or f.monotonic or is_map_key(row, f.name) end)
  end

  # One write holds everything a batch stream has to remember.
  defp persist_progress(state, %Stream{} = stream) do
    :ok =
      Storage.put(state.storage, cursor_key(stream.name), %{
        cursor: stream.cursor,
        totals: stream.totals,
        sequence: stream.sequence,
        pending: stream.pending
      })

    stream
  end

  defp pending_range(%Stream{pending: nil}), do: nil

  defp pending_range(%Stream{pending: %{entries: [{seq_start, _} | _] = entries}}),
    do: {seq_start, entries |> List.last() |> elem(0)}

  defp pending_range(%Stream{pending: %{seq_start: seq_start, seq_end: seq_end}}),
    do: {seq_start, seq_end}

  # ─── immediate streams ──────────────────────────────────────────────
  #
  # Rows wait in the outbox. A batch is the oldest rows at the time of
  # its first attempt; rows reported while it is being retried go into
  # the next batch, so a retry carries the same sequence range.

  defp upload_outbox(state, %Stream{} = stream, {sent, sent_end}) do
    case pending_rows(state, stream) do
      {stream, []} ->
        result = if sent > 0, do: {:ok, sent, sent_end}, else: :empty
        {result, put_stream(state, clear_backoff(stream))}

      {stream, queued} ->
        entries = Enum.map(queued, &{&1.seq, immediate_row(state, stream, &1)})
        seq_end = List.last(queued).seq

        case send_entries(state, stream, entries) do
          :ok ->
            :ok = Outbox.drop(state.outbox, stream.name, seq_end)
            stream = clear_backoff(%{stream | pending: nil})
            upload_outbox(state, stream, {sent + length(entries), seq_end})

          other ->
            {result, stream} = outbox_failure(state, stream, queued, entries, other)
            {result, put_stream(state, stream)}
        end
    end
  end

  defp outbox_failure(state, stream, queued, entries, failure) do
    seq_end = List.last(queued).seq

    case failure do
      {:encoder_error, reason} ->
        drop_queued(state, stream, entries, seq_end, {:encoder_error, reason})

      {:sequence_regression, seen} ->
        {{:retry, :sequence_regression}, resequence(state, stream, queued, seen)}

      {:refresh, reason} when reason in [:fingerprint_mismatch, :stream_retired] ->
        invoke_refresh(state)
        {dropped, stream} = drop_queued(state, stream, entries, seq_end, reason)
        {dropped, back_off(stream, state)}

      {:refresh, reason} ->
        invoke_refresh(state)
        {{:retry, reason}, back_off(stream, state)}

      {:retry_after, ms, reason} ->
        {{:retry, reason}, %{stream | retry_after: monotonic_ms() + ms}}

      {:retry, reason} ->
        {{:retry, reason}, back_off(stream, state)}
    end
  end

  # The rows of the pending batch, fixing a new one if there is none.
  defp pending_rows(state, %Stream{} = stream) do
    queued = Outbox.take(state.outbox, stream.name, state.max_batch_rows)

    case {stream.pending, queued} do
      {_, []} ->
        {%{stream | pending: nil}, []}

      {nil, [first | _]} ->
        {%{stream | pending: %{seq_start: first.seq, seq_end: List.last(queued).seq}}, queued}

      {%{seq_end: seq_end}, _} ->
        case Enum.take_while(queued, &(&1.seq <= seq_end)) do
          [] -> pending_rows(state, %{stream | pending: nil})
          rows -> {stream, rows}
        end
    end
  end

  # Enforce the outbox budget. A pending batch is dropped whole or not
  # at all, so that what is retried is always the batch first sent.
  defp prune_outbox(state, reporting_stream) do
    case Outbox.prune(state.outbox, state.outbox_rows, state.outbox_bytes) do
      0 ->
        state

      dropped ->
        emit_drop(reporting_stream, dropped, :outbox_full)

        Enum.reduce(Map.values(state.streams), state, &drop_broken_pending(&2, &1))
    end
  end

  defp drop_broken_pending(
         state,
         %Stream{mode: :immediate, pending: %{seq_start: seq_start, seq_end: seq_end}} = stream
       ) do
    if Outbox.first_seq(state.outbox, stream.name) == seq_start do
      state
    else
      :ok = Outbox.drop(state.outbox, stream.name, seq_end)
      put_stream(state, %{stream | pending: nil})
    end
  end

  defp drop_broken_pending(state, _stream), do: state

  defp immediate_row(state, %Stream{} = stream, %{row: row, at: at}) do
    stream.static
    |> Map.merge(stringify(row))
    |> put_timestamp(stream, DateTime.from_unix!(wall_time(state, at), :microsecond))
  end

  # A row reported before the clock was set carries the monotonic time
  # of the report; now that the clock is right, that gives its real time.
  defp wall_time(_state, at) when is_integer(at), do: at

  defp wall_time(state, {:monotonic, reported}),
    do: state.clock.() - (System.monotonic_time(:microsecond) - reported)

  defp report_time(%State{synced?: true} = state), do: state.clock.()
  defp report_time(_state), do: {:monotonic, System.monotonic_time(:microsecond)}

  defp drop_queued(state, stream, entries, seq_end, reason) do
    :ok = Outbox.drop(state.outbox, stream.name, seq_end)
    emit_drop(stream.name, length(entries), reason)
    {{:dropped, reason}, %{stream | pending: nil}}
  end

  # The backend has seen sequences above ours (our persisted high-water
  # was lost). Renumber what is queued to continue after what it saw.
  defp resequence(state, %Stream{} = stream, queued, seen) do
    all = queued ++ rest_of_outbox(state, stream, queued)
    :ok = Outbox.drop(state.outbox, stream.name, stream.sequence)

    sequence =
      Enum.reduce(all, max(stream.sequence, seen), fn entry, seq ->
        :ok = Outbox.append(state.outbox, stream.name, seq + 1, entry.row, entry.bytes, entry.at)
        seq + 1
      end)

    reserve(state, %{stream | sequence: sequence, pending: nil, reserved: 0})
  end

  # Immediate streams do not write the sequence number to storage for
  # every row. They persist a high-water `:sequence_block` ahead and
  # write again only when the sequence passes it; after a restart the
  # stream continues from the persisted high-water, skipping whatever
  # was left of the block.
  defp reserve(_state, %Stream{sequence: sequence, reserved: reserved} = stream)
       when sequence <= reserved,
       do: stream

  defp reserve(state, %Stream{} = stream) do
    reserved = stream.sequence + state.sequence_block - 1
    :ok = Storage.put(state.storage, sequence_key(stream.name), reserved)
    %{stream | reserved: reserved}
  end

  defp rest_of_outbox(state, stream, queued) do
    state.outbox
    |> Outbox.take(stream.name, state.outbox_rows + length(queued))
    |> Enum.drop(length(queued))
  end

  defp put_timestamp(row, %Stream{} = stream, %DateTime{} = at) do
    case timestamp_field(stream) do
      nil -> row
      field -> Map.put_new(row, field, at)
    end
  end

  defp timestamp_field(%Stream{timestamp_field: nil, descriptor: descriptor}),
    do: Descriptor.default_timestamp_field(descriptor)

  defp timestamp_field(%Stream{timestamp_field: field}), do: field

  defp validate_row(_state, %Stream{descriptor: nil}, _seq, _row, _at), do: :ok

  defp validate_row(state, %Stream{} = stream, seq, row, at) do
    row = immediate_row(state, stream, %{row: row, at: at})

    case state.encoder.encode(stream.descriptor, [{seq, row}]) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  # ─── wire ───────────────────────────────────────────────────────────

  defp send_entries(state, %Stream{} = stream, [{seq_start, _} | _] = entries) do
    {seq_end, _} = List.last(entries)

    Events.span(
      [:soot_device, :pipeline, :flush],
      %{stream: stream.name, rows: length(entries)},
      fn ->
        case state.encoder.encode(stream.descriptor, entries) do
          {:ok, %{body: body, content_type: content_type}} ->
            post_batch(state, stream, body, content_type, seq_start, seq_end)

          {:error, reason} ->
            {:encoder_error, reason}
        end
      end
    )
  end

  defp post_batch(state, %Stream{} = stream, body, content_type, seq_start, seq_end) do
    url = state.base_url <> stream.ingest_endpoint

    headers = [
      {"x-stream", stream.name},
      {"x-schema-fingerprint", stream.fingerprint},
      {"x-sequence-start", Integer.to_string(seq_start)},
      {"x-sequence-end", Integer.to_string(seq_end)},
      {"content-type", content_type}
    ]

    identity = Enrollment.client_identity(state.storage, state.cert_pem, state.key_pem)

    opts =
      state.http_opts
      |> Keyword.merge(identity)
      |> Keyword.merge(
        trust_pems: Trust.pems(state.storage, state.trust_pems),
        client: state.http_client
      )

    if identity == [] and state.require_identity do
      # Nothing to present yet; the batch stays queued.
      {:retry, :not_enrolled}
    else
      case HTTPClient.request(:post, url, headers, body, opts) do
        {:ok, {status, resp_headers, resp_body}} ->
          classify(status, resp_headers, decode_error_body(resp_body), seq_start, state)

        {:error, reason} ->
          {:retry, {:transport_error, reason}}
      end
    end
  end

  defp classify(status, _headers, _body, _seq_start, _state) when status in 200..204, do: :ok

  # Only a high-water above what we sent can be fixed by jumping past
  # it; anything else is retried like any other failure.
  defp classify(
         409,
         _,
         %{"error" => "sequence_regression", "seen_high_water" => seen},
         seq_start,
         _
       )
       when is_integer(seen) and seen >= seq_start,
       do: {:sequence_regression, seen}

  defp classify(409, _, %{"error" => "sequence_regression"}, _, _),
    do: {:retry, :sequence_regression}

  defp classify(409, _, %{"error" => "fingerprint_mismatch"}, _, _),
    do: {:refresh, :fingerprint_mismatch}

  defp classify(409, _headers, _body, _seq_start, _state), do: {:refresh, :conflict}
  defp classify(410, _headers, _body, _seq_start, _state), do: {:refresh, :stream_retired}
  defp classify(423, _, %{"status" => "retired"}, _, _), do: {:refresh, :stream_retired}
  defp classify(423, _headers, _body, _seq_start, _state), do: {:retry, :stream_paused}

  defp classify(429, headers, _body, _seq_start, state),
    do: {:retry_after, retry_after_ms(headers, state), :rate_limited}

  # The backend decoded the batch and found it does not fit the schema,
  # or it is larger than the backend accepts. Sending the same bytes
  # again cannot succeed.
  defp classify(400, _, %{"error" => "invalid_body"} = body, _, _),
    do: {:encoder_error, {:rejected, Map.drop(body, ["error"])}}

  defp classify(413, _headers, _body, _seq_start, _state),
    do: {:encoder_error, {:rejected, :body_too_large}}

  defp classify(503, headers, body, _seq_start, state) do
    if Enum.any?(headers, fn {k, _} -> String.downcase(k) == "retry-after" end),
      do: {:retry_after, retry_after_ms(headers, state), {:http_error, 503, body}},
      else: {:retry, {:http_error, 503, body}}
  end

  defp classify(status, _headers, body, _seq_start, _state),
    do: {:retry, {:http_error, status, body}}

  defp retry_after_ms(headers, state) do
    with {_, value} <- Enum.find(headers, fn {k, _} -> String.downcase(k) == "retry-after" end),
         {seconds, ""} when seconds >= 0 <- Integer.parse(String.trim(value)) do
      seconds * 1_000
    else
      _ -> state.max_backoff_ms
    end
  end

  defp decode_error_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      _ -> body
    end
  end

  defp invoke_refresh(%State{on_contract_refresh: nil}), do: :ok

  defp invoke_refresh(%State{on_contract_refresh: fun}) when is_function(fun, 0) do
    fun.()
    :ok
  rescue
    e ->
      Logger.warning("soot telemetry: on_contract_refresh raised: #{inspect(e)}")
      :ok
  end

  defp emit_drop(stream, rows, reason) do
    Events.emit([:soot_device, :pipeline, :drop], %{rows: rows}, %{stream: stream, reason: reason})
  end

  # ─── backoff ────────────────────────────────────────────────────────

  # Full-jitter exponential: uniformly random in `[0, ceiling]` so a
  # synchronized fleet doesn't retry in lockstep.
  defp back_off(%Stream{backoff_ms: previous} = stream, state) do
    ceiling =
      if previous, do: min(previous * 2, state.max_backoff_ms), else: state.initial_backoff_ms

    delay = if ceiling <= 0, do: 0, else: :rand.uniform(ceiling + 1) - 1
    %{stream | backoff_ms: ceiling, retry_after: monotonic_ms() + delay}
  end

  defp clear_backoff(%Stream{} = stream), do: %{stream | backoff_ms: nil, retry_after: nil}

  # ─── stream setup ───────────────────────────────────────────────────

  defp build_stream(name, config, storage) do
    mode = Map.get(config, :mode, :immediate)
    mode in [:batch, :immediate] || raise ArgumentError, "unknown stream mode #{inspect(mode)}"

    saved = load_progress(storage, name)
    reserved = load_sequence(storage, name)

    stream = %Stream{
      name: name,
      mode: mode,
      interval_ms: Map.get(config, :interval_ms, @default_batch_interval_ms),
      resolution_s: Map.get(config, :resolution_s, @default_resolution_s),
      metrics: config |> Map.get(:metrics, []) |> Enum.map(&normalize_binding/1) |> Enum.uniq(),
      static: config |> Map.get(:static, %{}) |> stringify(),
      timestamp_field: config |> Map.get(:timestamp_field) |> normalize_optional_name(),
      ingest_endpoint: Map.get(config, :ingest_endpoint, "/ingest/#{name}"),
      endpoint_pinned?: is_map_key(config, :ingest_endpoint),
      sequence: if(mode == :batch, do: max(saved.sequence, reserved), else: reserved),
      reserved: reserved,
      cursor: saved.cursor,
      totals: saved.totals,
      pending: if(mode == :batch, do: saved.pending),
      next_due: monotonic_ms()
    }

    case config do
      %{fingerprint: fingerprint, descriptor: descriptor} when is_binary(fingerprint) ->
        set_schema(%{stream | pinned?: true}, fingerprint, descriptor)

      _ ->
        stream
    end
  end

  defp normalize_binding(%{field: field, metric: metric, type: type} = binding) do
    %{
      field: normalize_name(field),
      metric: metric,
      type: type,
      tags: Map.get(binding, :tags, %{}),
      max_age_s: Map.get(binding, :max_age_s)
    }
  end

  defp apply_stream_contract(%Stream{pinned?: true} = stream, _contract), do: stream

  defp apply_stream_contract(%Stream{name: name} = stream, contract) do
    case contract do
      %{^name => %{fingerprint: fingerprint, descriptor: descriptor} = entry} ->
        stream =
          if stream.endpoint_pinned?,
            do: stream,
            else: %{stream | ingest_endpoint: entry.ingest_endpoint}

        # A new schema is the answer to a fingerprint mismatch: try again
        # straight away instead of sitting out the backoff.
        stream =
          if fingerprint == stream.fingerprint,
            do: stream,
            else: %{clear_backoff(stream) | next_due: monotonic_ms()}

        set_schema(stream, fingerprint, descriptor)

      _ ->
        stream
    end
  end

  # Store the normalised descriptor and keep only the bindings and
  # static values the schema has a client-side column for.
  defp set_schema(%Stream{} = stream, fingerprint, descriptor) do
    case Descriptor.normalize(descriptor) do
      {:ok, fields} ->
        known = fields |> Descriptor.client_fields() |> MapSet.new(& &1.name)
        {metrics, unbound} = Enum.split_with(stream.metrics, &MapSet.member?(known, &1.field))

        if unbound != [] do
          Logger.warning(
            "soot telemetry: stream #{stream.name} binds metrics to fields its schema " <>
              "does not have: #{inspect(Enum.map(unbound, & &1.field))}"
          )
        end

        %{
          stream
          | fingerprint: fingerprint,
            descriptor: fields,
            metrics: metrics,
            static: Map.filter(stream.static, fn {field, _} -> MapSet.member?(known, field) end)
        }

      {:error, reason} ->
        Logger.warning(
          "soot telemetry: ignoring unusable schema for stream #{stream.name}: #{inspect(reason)}"
        )

        stream
    end
  end

  defp cached_contract(storage) do
    case Storage.get(storage, :contract_bundle) do
      {:ok, %Bundle{} = bundle} -> Bundle.streams(bundle)
      _ -> %{}
    end
  end

  # ─── helpers ────────────────────────────────────────────────────────

  defp fetch_immediate(state, name) do
    case Map.get(state.streams, name) do
      nil -> {:error, :unknown_stream}
      %Stream{mode: :batch} -> {:error, :batch_stream}
      %Stream{} = stream -> {:ok, stream}
    end
  end

  defp put_stream(%State{} = state, %Stream{} = stream),
    do: %{state | streams: Map.put(state.streams, stream.name, stream)}

  defp load_sequence(storage, name) do
    case Storage.get(storage, sequence_key(name)) do
      {:ok, seq} when is_integer(seq) -> seq
      _ -> 0
    end
  end

  defp load_progress(storage, name) do
    case Storage.get(storage, cursor_key(name)) do
      {:ok, %{cursor: cursor, totals: totals} = saved} when is_map(totals) ->
        %{
          cursor: cursor,
          totals: totals,
          sequence: Map.get(saved, :sequence) || 0,
          pending: valid_pending(Map.get(saved, :pending))
        }

      _ ->
        %{cursor: nil, totals: %{}, sequence: 0, pending: nil}
    end
  end

  defp valid_pending(%{entries: [_ | _], cursor: cursor, totals: totals} = pending)
       when is_integer(cursor) and is_map(totals),
       do: Map.take(pending, [:entries, :cursor, :totals])

  defp valid_pending(_other), do: nil

  # ─── clock ──────────────────────────────────────────────────────────
  #
  # `unsynced` describes the stretch of wall-clock readings taken while
  # the clock was not synchronised: `from` (the reading at VM start),
  # `to` (the last one seen), and whether the stretch is over
  # (`resolved?`). Batch windows inside it are never uploaded. It is
  # kept in storage so the windows of a boot that never got the time are
  # still recognised after the next one.

  # Mobius re-stamps pre-sync snapshots itself; there is nothing to track.
  defp observe_clock(%State{pre_sync: :keep} = state),
    do: %{state | synced?: state.time_synchronized?.() == true}

  defp observe_clock(%State{} = state) do
    now = div(state.clock.(), 1_000_000)
    synced? = state.time_synchronized?.() == true

    unsynced =
      case {synced?, state.unsynced} do
        {false, nil} -> save_unsynced(state, %{from: now - uptime_s(), to: now, resolved?: false})
        {false, %{} = range} -> extend_unsynced(state, range, now)
        {true, %{resolved?: false} = range} -> resolve_unsynced(state, range)
        {true, range} -> range
      end

    state = %{state | synced?: synced?, unsynced: unsynced}
    if synced?, do: settle_unsynced(state, now), else: state
  end

  defp extend_unsynced(state, range, now) do
    range = %{range | to: max(range.to, now), resolved?: false}

    if range.to - Map.get(range, :saved_to, range.to) >= @unsynced_persist_s or
         not is_map_key(range, :saved_to),
       do: save_unsynced(state, range),
       else: range
  end

  # Snapshots taken between the last unsynchronised reading and the
  # clock being set are still stamped with the old time.
  defp resolve_unsynced(state, range) do
    slack = div(state.tick_interval_ms, 1_000) + state.settle_s + 1
    save_unsynced(state, %{range | to: range.to + slack, resolved?: true})
  end

  defp save_unsynced(state, range) do
    :ok =
      Storage.put(state.storage, :telemetry_unsynced, Map.take(range, [:from, :to, :resolved?]))

    Map.put(range, :saved_to, range.to)
  end

  # Once the clock is right: a cursor left in the future by a clock that
  # ran ahead comes back to now, and the stretch is forgotten when every
  # batch stream has moved past it.
  defp settle_unsynced(%State{unsynced: nil} = state, _now), do: state

  defp settle_unsynced(%State{unsynced: range} = state, now) do
    streams =
      Map.new(state.streams, fn
        {name, %Stream{mode: :batch, pending: nil, cursor: cursor} = stream}
        when is_integer(cursor) and cursor > now ->
          {name, %{stream | cursor: Windows.last_complete(now, stream.resolution_s)}}

        other ->
          other
      end)

    passed? =
      Enum.all?(streams, fn {_name, stream} ->
        stream.mode != :batch or (is_integer(stream.cursor) and stream.cursor >= range.to)
      end)

    if passed? and now >= range.to do
      :ok = Storage.delete(state.storage, :telemetry_unsynced)
      %{state | streams: streams, unsynced: nil}
    else
      %{state | streams: streams}
    end
  end

  defp load_unsynced(storage) do
    case Storage.get(storage, :telemetry_unsynced) do
      {:ok, %{from: from, to: to, resolved?: resolved?}}
      when is_integer(from) and is_integer(to) ->
        # An unresolved stretch from an earlier boot went on for an
        # unknown time after it was last saved.
        to = if resolved?, do: to, else: to + @unsynced_persist_s
        %{from: from, to: to, resolved?: resolved?, saved_to: to}

      _ ->
        nil
    end
  end

  defp pre_sync?(%State{unsynced: %{from: from, to: to}}, %Stream{} = stream, %{at: at}),
    do: at > from and at - stream.resolution_s < to

  defp pre_sync?(_state, _stream, _window), do: false

  defp uptime_s, do: div(elem(:erlang.statistics(:wall_clock), 0), 1_000)

  defp sequence_key(name), do: {:telemetry_sequence, name}
  defp cursor_key(name), do: {:telemetry_cursor, name}

  defp normalize_name(name) when is_atom(name), do: Atom.to_string(name)
  defp normalize_name(name) when is_binary(name), do: name

  defp normalize_optional_name(nil), do: nil
  defp normalize_optional_name(name), do: normalize_name(name)

  defp stringify(map), do: Map.new(map, fn {k, v} -> {normalize_name(k), v} end)

  defp monotonic_ms, do: System.monotonic_time(:millisecond)

  defp schedule_tick(%State{auto_flush?: false} = state), do: state

  defp schedule_tick(%State{tick_interval_ms: ms} = state) do
    %{state | tick_timer: Process.send_after(self(), :tick, ms)}
  end
end
