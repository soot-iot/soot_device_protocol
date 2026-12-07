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
  them. Only when the backend accepts a batch are the cursor (the end of
  the last uploaded window) and the sequence high-water advanced and
  persisted to storage, so a failed upload, or a restart, resumes from
  the same window without skipping or repeating one.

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
  oldest rows when over `:outbox_rows` / `:outbox_bytes`.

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
               type: :last_value, tags: %{}}
           ],
           static: %{"device_id" => "ACME-0001"}
         }},
        {"door", %{mode: :immediate, static: %{"device_id" => "ACME-0001"}}}
      ]

    * `:mode` — `:batch` or `:immediate` (default `:immediate`).
    * `:interval_ms` — batch cadence (default 5 minutes).
    * `:resolution_s` — batch window width in seconds (default 60).
    * `:metrics` — batch field bindings; `:type` is any
      `t:SootDeviceProtocol.Telemetry.Windows.metric_type/0`.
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

    * 2xx — accepted.
    * 409 `fingerprint_mismatch` — the schema changed. Calls
      `:on_contract_refresh` and backs off; immediate rows queued under
      the old schema are dropped, batch data stays in Mobius and is
      uploaded once the new contract arrives.
    * 409 `sequence_regression` — the backend has seen a higher sequence
      than this device remembers. The stream's sequence jumps past the
      reported high-water and the upload is retried.
    * 410, or 423 with status `retired` — the stream is gone. Queued
      immediate rows are dropped, `:on_contract_refresh` is called, the
      stream backs off.
    * 429 — retried after the `retry-after` header.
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
    * `:trust_pems`, `:http_client`, `:http_opts`.
    * `:settle_s` — how long after a window ends before it is read
      (default 2 s, to let Mobius take the closing snapshot).
    * `:reader`, `:clock` — test seams: a `(binding, cursor, upto)`
      function replacing the Mobius read, and a zero-arity function
      returning the time in microseconds since the epoch.
  """

  use GenServer
  require Logger

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.{Enrollment, Events, HTTPClient, Storage}
  alias SootDeviceProtocol.Telemetry.{Descriptor, Encoder, MobiusReader, Outbox, Windows}

  @default_tick_interval_ms 5_000
  @default_batch_interval_ms 5 * 60_000
  @default_resolution_s 60
  @default_initial_backoff_ms 1_000
  @default_max_backoff_ms 5 * 60_000
  @default_max_batch_rows 1_000
  @default_outbox_rows 1_000
  @default_outbox_bytes 1024 * 1024
  @default_settle_s 2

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
    * `{:retry, reason}` — failed, will be retried.
    * `{:dropped, reason}` — rows were discarded.
  """
  @spec flush(GenServer.server()) :: %{required(String.t()) => term()}
  def flush(server \\ __MODULE__), do: GenServer.call(server, :flush, 60_000)

  @doc """
  Outbox counts plus, under `:streams`, each stream's mode, sequence,
  cursor, outbox rows and whether it has a contract.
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
      auto_flush?: Keyword.get(opts, :auto_flush?, true)
    }

    contract = cached_contract(state.storage)

    streams =
      opts
      |> Keyword.get(:streams, [])
      |> Map.new(fn {name, config} ->
        name = normalize_name(name)
        {name, name |> build_stream(config, state.storage) |> apply_stream_contract(contract)}
      end)

    {:ok, schedule_tick(%{state | streams: streams})}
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

    with {:ok, %Stream{} = stream} <- fetch_immediate(state, name),
         at = state.clock.(),
         seq = stream.sequence + 1,
         :ok <- validate_row(state, stream, seq, row, at) do
      bytes = :erlang.external_size(row)
      :ok = Outbox.append(state.outbox, name, seq, row, bytes, at)
      dropped = Outbox.prune(state.outbox, state.outbox_rows, state.outbox_bytes)
      :ok = Storage.put(state.storage, sequence_key(name), seq)

      Events.emit([:soot_device, :pipeline, :write], %{bytes: bytes}, %{stream: name, seq: seq})
      if dropped > 0, do: emit_drop(name, dropped, :outbox_full)

      state = put_stream(state, %{stream | sequence: seq})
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
           contract?: ready?(stream),
           fingerprint: stream.fingerprint
         }}
      end)

    {:reply, %{rows: outbox.rows, bytes: outbox.bytes, streams: streams}, state}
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
    stream = Map.fetch!(state.streams, name)

    cond do
      not ready?(stream) ->
        invoke_refresh(state)
        {:awaiting_contract, put_stream(state, back_off(stream, state))}

      stream.mode == :batch ->
        upload_batches(state, %{stream | next_due: monotonic_ms() + stream.interval_ms})

      true ->
        upload_outbox(state, stream)
    end
  end

  defp ready?(%Stream{fingerprint: fingerprint, descriptor: descriptor}),
    do: is_binary(fingerprint) and is_list(descriptor)

  # Batch: read windows from Mobius, upload them in chunks of
  # :max_batch_rows, persisting cursor and sequence after each accepted
  # chunk.
  defp upload_batches(state, %Stream{} = stream) do
    upto =
      Windows.last_complete(div(state.clock.(), 1_000_000) - state.settle_s, stream.resolution_s)

    case read_rows(state, stream, upto) do
      {:ok, []} ->
        {:empty, put_stream(state, clear_backoff(stream))}

      {:ok, rows} ->
        {result, stream} =
          upload_chunks(state, stream, Enum.chunk_every(rows, state.max_batch_rows))

        {result, put_stream(state, stream)}

      {:error, reason} ->
        {{:retry, {:mobius, reason}}, put_stream(state, back_off(stream, state))}
    end
  end

  defp upload_chunks(state, %Stream{} = stream, chunks) do
    Enum.reduce_while(chunks, {{:ok, 0, stream.sequence}, stream}, fn chunk,
                                                                      {{:ok, sent, _}, stream} ->
      case upload_batch_chunk(state, stream, chunk) do
        {{:ok, n, seq}, stream} -> {:cont, {{:ok, sent + n, seq}, stream}}
        {other, stream} -> {:halt, {other, stream}}
      end
    end)
  end

  defp read_rows(state, %Stream{} = stream, upto) do
    stream.metrics
    |> Enum.reduce_while({:ok, []}, fn binding, {:ok, acc} ->
      case state.reader.(binding, stream.cursor, upto) do
        {:ok, samples} -> {:cont, {:ok, [{binding, samples} | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, series} ->
        rows =
          Windows.build(series,
            resolution: stream.resolution_s,
            cursor: stream.cursor,
            upto: upto,
            totals: stream.totals
          )

        {:ok, rows}

      {:error, _} = err ->
        err
    end
  end

  defp upload_batch_chunk(state, %Stream{} = stream, chunk) do
    last = List.last(chunk)
    advanced = %{stream | cursor: last.at, totals: last.totals}

    entries =
      chunk
      |> Enum.map(&batch_row(stream, &1))
      |> Enum.filter(&complete?(stream, &1))
      |> Enum.with_index(stream.sequence + 1)
      |> Enum.map(fn {row, seq} -> {seq, row} end)

    skipped = length(chunk) - length(entries)
    if skipped > 0, do: emit_drop(stream.name, skipped, :missing_required)

    if entries == [] do
      # Nothing uploadable in these windows; move past them.
      {{:ok, 0, stream.sequence}, persist_progress(state, advanced)}
    else
      {seq_end, _row} = List.last(entries)

      case send_entries(state, stream, entries) do
        :ok ->
          advanced = clear_backoff(%{advanced | sequence: seq_end})
          {{:ok, length(entries), seq_end}, persist_progress(state, advanced)}

        {:encoder_error, reason} ->
          Logger.warning(
            "soot telemetry: dropping #{length(entries)} window(s) of #{stream.name} " <>
              "that do not fit its schema: #{inspect(reason)}"
          )

          emit_drop(stream.name, length(entries), :encoder_error)
          {{:dropped, {:encoder_error, reason}}, persist_progress(state, advanced)}

        {:sequence_regression, seen} ->
          stream = %{stream | sequence: max(stream.sequence, seen)}
          :ok = Storage.put(state.storage, sequence_key(stream.name), stream.sequence)
          {{:retry, :sequence_regression}, stream}

        {:refresh, reason} ->
          invoke_refresh(state)
          {{:retry, reason}, back_off(stream, state)}

        {:retry_after, ms, reason} ->
          {{:retry, reason}, %{stream | retry_after: monotonic_ms() + ms}}

        {:retry, reason} ->
          {{:retry, reason}, back_off(stream, state)}
      end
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

  defp persist_progress(state, %Stream{} = stream) do
    :ok = Storage.put(state.storage, sequence_key(stream.name), stream.sequence)

    :ok =
      Storage.put(state.storage, cursor_key(stream.name), %{
        cursor: stream.cursor,
        totals: stream.totals
      })

    stream
  end

  # Immediate: send what is queued, oldest first.
  defp upload_outbox(state, %Stream{} = stream) do
    case Outbox.take(state.outbox, stream.name, state.max_batch_rows) do
      [] ->
        {:empty, put_stream(state, clear_backoff(stream))}

      queued ->
        entries = Enum.map(queued, &{&1.seq, immediate_row(stream, &1)})
        seq_end = List.last(queued).seq

        {result, stream} =
          case send_entries(state, stream, entries) do
            :ok ->
              :ok = Outbox.drop(state.outbox, stream.name, seq_end)
              {{:ok, length(entries), seq_end}, clear_backoff(stream)}

            {:encoder_error, reason} ->
              drop_queued(state, stream, entries, seq_end, {:encoder_error, reason})

            {:sequence_regression, seen} ->
              {{:retry, :sequence_regression}, resequence(state, stream, queued, seen)}

            {:refresh, reason} ->
              invoke_refresh(state)
              {dropped, stream} = drop_queued(state, stream, entries, seq_end, reason)
              {dropped, back_off(stream, state)}

            {:retry_after, ms, reason} ->
              {{:retry, reason}, %{stream | retry_after: monotonic_ms() + ms}}

            {:retry, reason} ->
              {{:retry, reason}, back_off(stream, state)}
          end

        {result, put_stream(state, stream)}
    end
  end

  defp immediate_row(%Stream{} = stream, %{row: row, at: at}) do
    stream.static
    |> Map.merge(stringify(row))
    |> put_timestamp(stream, DateTime.from_unix!(at, :microsecond))
  end

  defp drop_queued(state, stream, entries, seq_end, reason) do
    :ok = Outbox.drop(state.outbox, stream.name, seq_end)
    emit_drop(stream.name, length(entries), reason)
    {{:dropped, reason}, stream}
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

    :ok = Storage.put(state.storage, sequence_key(stream.name), sequence)
    %{stream | sequence: sequence}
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
    row = immediate_row(stream, %{row: row, at: at})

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

    opts =
      state.http_opts
      |> Keyword.merge(Enrollment.client_identity(state.storage, state.cert_pem, state.key_pem))
      |> Keyword.merge(trust_pems: state.trust_pems, client: state.http_client)

    case HTTPClient.request(:post, url, headers, body, opts) do
      {:ok, {status, resp_headers, resp_body}} ->
        classify(status, resp_headers, decode_error_body(resp_body), seq_start, state)

      {:error, reason} ->
        {:retry, {:transport_error, reason}}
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

  defp classify(409, _headers, _body, _seq_start, _state), do: {:refresh, :fingerprint_mismatch}
  defp classify(410, _headers, _body, _seq_start, _state), do: {:refresh, :stream_retired}
  defp classify(423, _, %{"status" => "retired"}, _, _), do: {:refresh, :stream_retired}
  defp classify(423, _headers, _body, _seq_start, _state), do: {:retry, :stream_paused}

  defp classify(429, headers, _body, _seq_start, state),
    do: {:retry_after, retry_after_ms(headers, state), :rate_limited}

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

    {cursor, totals} = load_cursor(storage, name)

    stream = %Stream{
      name: name,
      mode: mode,
      interval_ms: Map.get(config, :interval_ms, @default_batch_interval_ms),
      resolution_s: Map.get(config, :resolution_s, @default_resolution_s),
      metrics: config |> Map.get(:metrics, []) |> Enum.map(&normalize_binding/1),
      static: config |> Map.get(:static, %{}) |> stringify(),
      timestamp_field: config |> Map.get(:timestamp_field) |> normalize_optional_name(),
      ingest_endpoint: Map.get(config, :ingest_endpoint, "/ingest/#{name}"),
      endpoint_pinned?: is_map_key(config, :ingest_endpoint),
      sequence: load_sequence(storage, name),
      cursor: cursor,
      totals: totals,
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
      tags: Map.get(binding, :tags, %{})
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

  defp load_cursor(storage, name) do
    case Storage.get(storage, cursor_key(name)) do
      {:ok, %{cursor: cursor, totals: totals}} when is_integer(cursor) and is_map(totals) ->
        {cursor, totals}

      _ ->
        {nil, %{}}
    end
  end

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
