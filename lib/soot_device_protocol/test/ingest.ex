defmodule SootDeviceProtocol.Test.Ingest do
  @moduledoc """
  In-memory `Plug` that mimics the backend's
  `SootTelemetry.Plug.Ingest` closely enough to exercise a device's
  upload path. Reach it without a socket through
  `SootDeviceProtocol.Test.PlugHTTP`.

  Every `POST /ingest/<stream>` is recorded, whatever the response;
  `batches/1` returns them oldest first and `accepted/1` only those
  answered 2xx.

  ## Behavior

  By default a batch is answered `204`, unless its `x-sequence-start` is
  more than 16 below the highest `x-sequence-end` accepted so far for
  the stream, which is answered `409 sequence_regression` as the real
  backend does.

  Per-stream overrides via `set_response/3`:

    * `{:ok, status}` — return `status`.
    * `{:expect_fingerprint, fingerprint}` — accept only batches whose
      `x-schema-fingerprint` matches; others get the backend's
      `409 fingerprint_mismatch`.
    * `{:fingerprint_mismatch, expected}` — always that 409.
    * `{:stream_retired}` — 410.
    * `{:custom, status, body}` — any JSON response.

  ## Recorded shape

      %{
        stream: "vibration",
        body: <bytes>,
        headers: [{"x-stream", "vibration"}, ...],
        status: 204,
        timestamp: ~U[2026-04-26 12:00:00Z]
      }

  `rows/1` decodes a recorded Arrow body back into row maps.
  """

  @behaviour Plug
  import Plug.Conn

  @type t :: pid()

  @sequence_grace_window 16

  @spec start() :: {:ok, t()}
  def start do
    Agent.start_link(fn -> %{batches: [], responses: %{}, high_water: %{}} end)
  end

  @spec start_link() :: {:ok, t()}
  def start_link, do: start()

  @spec batches(t()) :: [map()]
  # Internally we prepend on write to stay O(1); reverse here so
  # callers see batches oldest-first.
  def batches(agent), do: Agent.get(agent, &Enum.reverse(&1.batches))

  @spec reset(t()) :: :ok
  def reset(agent),
    do: Agent.update(agent, fn _ -> %{batches: [], responses: %{}, high_water: %{}} end)

  @doc "Recorded batches that were answered 2xx, oldest first."
  @spec accepted(t()) :: [map()]
  def accepted(agent), do: agent |> batches() |> Enum.filter(&(&1.status in 200..299))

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

    {status, resp_body} = respond(agent, stream, headers)

    Agent.update(agent, fn state ->
      entry = %{
        stream: stream,
        body: body,
        headers: headers,
        status: status,
        timestamp: DateTime.utc_now()
      }

      state
      |> Map.update!(:batches, fn list -> [entry | list] end)
      |> record_high_water(stream, status, headers)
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

  defp respond(agent, stream, headers) do
    {override, high_water} =
      Agent.get(agent, fn state ->
        {Map.get(state.responses, stream), Map.get(state.high_water, stream, 0)}
      end)

    case override do
      nil ->
        sequence_checked(headers, high_water)

      {:ok, status} ->
        {status, ""}

      {:expect_fingerprint, expected} ->
        if header(headers, "x-schema-fingerprint") == expected,
          do: sequence_checked(headers, high_water),
          else: fingerprint_mismatch(expected)

      {:fingerprint_mismatch, expected} ->
        fingerprint_mismatch(expected)

      {:stream_retired} ->
        {410, Jason.encode!(%{error: "stream_retired"})}

      {:custom, status, body} ->
        {status, body}
    end
  end

  defp sequence_checked(headers, high_water) do
    case Integer.parse(header(headers, "x-sequence-start") || "") do
      {start, ""} when start + @sequence_grace_window < high_water ->
        body =
          Jason.encode!(%{
            error: "sequence_regression",
            seen_high_water: high_water,
            batch_start: start
          })

        {409, body}

      _ ->
        {204, ""}
    end
  end

  defp fingerprint_mismatch(expected) do
    body =
      Jason.encode!(%{
        error: "fingerprint_mismatch",
        expected: expected,
        hint: "GET /.well-known/soot/contract for the current schema descriptor"
      })

    {409, body}
  end

  defp record_high_water(state, stream, status, headers) when status in 200..299 do
    case Integer.parse(header(headers, "x-sequence-end") || "") do
      {finish, ""} ->
        update_in(state.high_water, &Map.update(&1, stream, finish, fn hw -> max(hw, finish) end))

      _ ->
        state
    end
  end

  defp record_high_water(state, _stream, _status, _headers), do: state

  defp header(headers, name) do
    case List.keyfind(headers, name, 0) do
      {_, value} -> value
      nil -> nil
    end
  end
end
