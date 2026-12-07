defmodule SootDeviceProtocol.Test.Ingest do
  @moduledoc """
  In-memory `Plug` that mimics the backend's
  `SootTelemetry.Plug.Ingest` closely enough to exercise a device's
  upload path. Reach it without a socket through
  `SootDeviceProtocol.Test.PlugHTTP`.

  Every `POST /ingest/<stream>` is recorded, whatever the response;
  `batches/1` returns them oldest first and `accepted/1` only those the
  backend would have stored.

  ## Behavior

  By default the sequence headers are handled as
  `SootTelemetry.Ingest.Sequence` does, per stream:

    * nothing stored yet, or `x-sequence-start` above the stored end:
      stored, `204`;
    * same start and same end as the last stored batch: a retry of a
      batch already stored. `204`, not stored again (recorded with
      `duplicate?: true`);
    * same start, later end: `204`, stored (the real backend keeps only
      the rows above its stored end);
    * anything else at or below the stored end:
      `409 sequence_regression` with `seen_high_water`.

  The body is not validated here; `SootTelemetry.Plug.Ingest` decodes it
  and checks it against the schema.

  Per-stream overrides via `set_response/3`:

    * `{:ok, status}` — return `status`.
    * `{:expect_fingerprint, fingerprint}` — accept only batches whose
      `x-schema-fingerprint` matches; others get the backend's
      `409 fingerprint_mismatch`.
    * `{:fingerprint_mismatch, expected}` — always that 409.
    * `{:stream_retired}` — 410.
    * `{:custom, status, body}` — any JSON response.
    * `{:lost_ack, status}` — store the batch, but answer `status` (the
      device never learns it was accepted). Applies once, then the
      override is cleared.

  ## Recorded shape

      %{
        stream: "vibration",
        body: <bytes>,
        headers: [{"x-stream", "vibration"}, ...],
        status: 204,
        stored?: true,
        duplicate?: false,
        timestamp: ~U[2026-04-26 12:00:00Z]
      }

  `rows/1` decodes a recorded Arrow body back into row maps.
  """

  @behaviour Plug
  import Plug.Conn

  @type t :: pid()

  @spec start() :: {:ok, t()}
  def start do
    Agent.start_link(fn -> %{batches: [], responses: %{}, last: %{}} end)
  end

  @spec start_link() :: {:ok, t()}
  def start_link, do: start()

  @spec batches(t()) :: [map()]
  # Internally we prepend on write to stay O(1); reverse here so
  # callers see batches oldest-first.
  def batches(agent), do: Agent.get(agent, &Enum.reverse(&1.batches))

  @spec reset(t()) :: :ok
  def reset(agent),
    do: Agent.update(agent, fn _ -> %{batches: [], responses: %{}, last: %{}} end)

  @doc "Recorded batches that were answered 2xx, oldest first."
  @spec accepted(t()) :: [map()]
  def accepted(agent), do: agent |> batches() |> Enum.filter(& &1.stored?)

  @doc "Decode a recorded batch's Arrow body into rows keyed by field name."
  @spec rows(map()) :: [map()]
  def rows(%{body: body}) do
    {:ok, rows} = SootDeviceProtocol.Telemetry.Encoder.Arrow.decode(body)
    rows
  end

  @spec set_response(t(), String.t(), term()) :: :ok
  def set_response(agent, stream, response) do
    Agent.update(agent, fn state ->
      put_in(state, [:responses, stream], response)
    end)
  end

  # ─── Plug ───────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    _ = Keyword.fetch!(opts, :agent)
    opts
  end

  @impl true
  def call(%Plug.Conn{method: "POST"} = conn, opts) do
    agent = Keyword.fetch!(opts, :agent)
    stream = stream_name(conn)

    {:ok, body, conn} = Plug.Conn.read_body(conn, length: 16 * 1024 * 1024)

    headers =
      conn.req_headers
      |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)

    {status, resp_body, outcome} = respond(agent, stream, headers)

    Agent.update(agent, fn state ->
      entry = %{
        stream: stream,
        body: body,
        headers: headers,
        status: status,
        stored?: outcome == :stored,
        duplicate?: outcome == :duplicate,
        timestamp: DateTime.utc_now()
      }

      state
      |> Map.update!(:batches, fn list -> [entry | list] end)
      |> record_last(stream, outcome, headers)
    end)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, resp_body)
  end

  def call(conn, _opts) do
    send_resp(conn, 405, "")
  end

  defp stream_name(%Plug.Conn{path_params: %{"stream_name" => name}}), do: name

  defp stream_name(%Plug.Conn{path_info: path_info}) do
    case List.last(path_info) do
      nil -> ""
      n -> n
    end
  end

  # Returns {status, body, :stored | :duplicate | :refused}.
  defp respond(agent, stream, headers) do
    {override, last} =
      Agent.get(agent, fn state ->
        {Map.get(state.responses, stream), Map.get(state.last, stream)}
      end)

    override(override, agent, stream, headers, last)
  end

  defp override(nil, _agent, _stream, headers, last), do: sequence_checked(headers, last)

  defp override({:ok, status}, _agent, _stream, _headers, _last), do: {status, "", stored(status)}

  defp override({:expect_fingerprint, expected}, _agent, _stream, headers, last) do
    if header(headers, "x-schema-fingerprint") == expected,
      do: sequence_checked(headers, last),
      else: fingerprint_mismatch(expected)
  end

  defp override({:fingerprint_mismatch, expected}, _agent, _stream, _headers, _last),
    do: fingerprint_mismatch(expected)

  defp override({:stream_retired}, _agent, _stream, _headers, _last),
    do: {410, Jason.encode!(%{error: "stream_retired"}), :refused}

  defp override({:custom, status, body}, _agent, _stream, _headers, _last),
    do: {status, body, stored(status)}

  defp override({:lost_ack, status}, agent, stream, headers, last) do
    set_response(agent, stream, nil)
    {_204, _body, outcome} = sequence_checked(headers, last)
    {status, "", outcome}
  end

  defp stored(status) when status in 200..299, do: :stored
  defp stored(_status), do: :refused

  defp sequence_checked(headers, last) do
    with {start, ""} <- Integer.parse(header(headers, "x-sequence-start") || ""),
         {finish, ""} <- Integer.parse(header(headers, "x-sequence-end") || "") do
      case last do
        nil -> {204, "", :stored}
        %{finish: high_water} when start > high_water -> {204, "", :stored}
        %{start: ^start, finish: ^finish} -> {204, "", :duplicate}
        %{start: ^start, finish: high_water} when finish > high_water -> {204, "", :stored}
        %{finish: high_water} -> sequence_regression(high_water, start)
      end
    else
      _ -> {400, Jason.encode!(%{error: "invalid_header"}), :refused}
    end
  end

  defp sequence_regression(high_water, start) do
    body =
      Jason.encode!(%{
        error: "sequence_regression",
        seen_high_water: high_water,
        batch_start: start
      })

    {409, body, :refused}
  end

  defp fingerprint_mismatch(expected) do
    body =
      Jason.encode!(%{
        error: "fingerprint_mismatch",
        expected: expected,
        hint: "GET /.well-known/soot/contract for the current schema descriptor"
      })

    {409, body, :refused}
  end

  defp record_last(state, stream, :stored, headers) do
    with {start, ""} <- Integer.parse(header(headers, "x-sequence-start") || ""),
         {finish, ""} <- Integer.parse(header(headers, "x-sequence-end") || "") do
      put_in(state, [:last, stream], %{start: start, finish: finish})
    else
      _ -> state
    end
  end

  defp record_last(state, _stream, _outcome, _headers), do: state

  defp header(headers, name) do
    case List.keyfind(headers, name, 0) do
      {_, value} -> value
      nil -> nil
    end
  end
end
