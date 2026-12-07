defmodule SootDeviceProtocol.Test.Backend do
  @moduledoc """
  A `Plug` standing in for a whole Soot backend, for tests that boot a
  device: it enrolls, serves a signed contract bundle and takes
  telemetry. Reach it without a socket through
  `SootDeviceProtocol.Test.PlugHTTP`.

      ca = PKI.build_ca()
      {:ok, backend} = Backend.start(ca: ca, streams: [%{name: "door", schema: %{...}}])

      http = [http_client: PlugHTTP, http_opts: [plug: {Backend, backend: backend}]]

  ## Routes

    * `POST /enroll` — as `SootCore.Plug.Enroll`: takes
      `{"token", "csr_pem"}`, signs the CSR with the test CA and
      answers with the certificate, the chain and the device id (the
      CSR's common name). With a `:token` option, any other token is
      `403 invalid_token`.
    * `GET /.well-known/soot/contract` and
      `GET /.well-known/soot/contract/<fingerprint>/<asset>` — the
      bundle built from the `:streams` option (see
      `SootDeviceProtocol.Test.PKI.build_bundle/2`; a stream's
      fingerprint defaults to `"fp-<name>"`).
    * `POST /ingest/<stream>` — `SootDeviceProtocol.Test.Ingest`.

  `ingest/1` returns the ingest agent for `Ingest.accepted/1` and
  friends; `enrolled/1` the device ids enrolled so far; `put_streams/2`
  publishes a new bundle.
  """

  @behaviour Plug
  import Plug.Conn

  alias SootDeviceProtocol.Test.{Ingest, PKI}

  @contract_path "/.well-known/soot/contract"

  @type t :: pid()

  @doc "Start the backend. Options: `:ca` (required), `:streams`, `:token`."
  @spec start(keyword()) :: {:ok, t()}
  def start(opts) do
    ca = Keyword.fetch!(opts, :ca)
    {:ok, ingest} = Ingest.start()

    Agent.start_link(fn ->
      %{
        ca: ca,
        token: Keyword.get(opts, :token),
        ingest: ingest,
        enrolled: [],
        bundle: build_bundle(ca, Keyword.get(opts, :streams, []))
      }
    end)
  end

  @doc "The `SootDeviceProtocol.Test.Ingest` agent behind `/ingest`."
  @spec ingest(t()) :: Ingest.t()
  def ingest(backend), do: Agent.get(backend, & &1.ingest)

  @doc "Device ids enrolled so far, oldest first."
  @spec enrolled(t()) :: [String.t()]
  def enrolled(backend), do: Agent.get(backend, &Enum.reverse(&1.enrolled))

  @doc "Replace the contract bundle with one describing `streams`."
  @spec put_streams(t(), [map()]) :: :ok
  def put_streams(backend, streams) do
    Agent.update(backend, fn state -> %{state | bundle: build_bundle(state.ca, streams)} end)
  end

  defp build_bundle(ca, streams) do
    streams = Enum.map(streams, &Map.put_new(&1, :fingerprint, "fp-#{&1.name}"))
    PKI.build_bundle(ca, streams: streams)
  end

  # ─── Plug ───────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    _ = Keyword.fetch!(opts, :backend)
    opts
  end

  @impl true
  def call(conn, opts), do: route(conn, Keyword.fetch!(opts, :backend))

  defp route(%Plug.Conn{method: "POST", request_path: "/enroll"} = conn, backend) do
    {:ok, body, conn} = read_body(conn)
    state = Agent.get(backend, & &1)

    case Jason.decode(body) do
      {:ok, %{"token" => token, "csr_pem" => csr_pem}}
      when is_nil(state.token) or token == state.token ->
        issued = PKI.sign_csr(state.ca, csr_pem)
        Agent.update(backend, &%{&1 | enrolled: [issued.device_id | &1.enrolled]})

        json(conn, 200, %{
          certificate_pem: issued.cert_pem,
          chain_pem: state.ca.cert_pem,
          device_id: issued.device_id,
          state: "operational"
        })

      {:ok, %{"token" => _}} ->
        json(conn, 403, %{error: "invalid_token"})

      _ ->
        json(conn, 400, %{error: "invalid_request"})
    end
  end

  defp route(%Plug.Conn{method: "GET", request_path: @contract_path} = conn, backend) do
    manifest = Agent.get(backend, & &1.bundle.manifest_json)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, manifest)
  end

  defp route(
         %Plug.Conn{method: "GET", request_path: @contract_path <> "/" <> rest} = conn,
         backend
       ) do
    assets = Agent.get(backend, & &1.bundle.assets)

    with [_fingerprint, path] <- String.split(rest, "/", parts: 2),
         {:ok, body} <- Map.fetch(assets, path) do
      conn
      |> put_resp_content_type("application/octet-stream")
      |> send_resp(200, body)
    else
      _ -> send_resp(conn, 404, "")
    end
  end

  defp route(%Plug.Conn{method: "POST", request_path: "/ingest/" <> _} = conn, backend) do
    Ingest.call(conn, Ingest.init(agent: ingest(backend)))
  end

  defp route(conn, _backend), do: send_resp(conn, 404, "")

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
