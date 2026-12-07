defmodule SootDeviceProtocol.Test.PlugHTTP do
  @moduledoc """
  `SootDeviceProtocol.HTTPClient` implementation that hands each request
  to a `Plug` in-process, with no socket. Tests use it to point a device
  component at `SootDeviceProtocol.Test.Ingest` (or any other plug):

      {:ok, ingest} = SootDeviceProtocol.Test.Ingest.start()

      Pipeline.start_link(
        http_client: SootDeviceProtocol.Test.PlugHTTP,
        http_opts: [plug: {SootDeviceProtocol.Test.Ingest, agent: ingest}],
        ...
      )

  TLS options are ignored.
  """

  @behaviour SootDeviceProtocol.HTTPClient

  @impl true
  def request(method, url, headers, body, opts) do
    {plug, plug_opts} = Keyword.fetch!(opts, :plug)
    uri = URI.parse(url)
    path = if uri.query, do: "#{uri.path}?#{uri.query}", else: uri.path || "/"

    conn =
      method
      |> Plug.Test.conn(path, body)
      |> Map.update!(:req_headers, fn existing ->
        Enum.map(headers, fn {k, v} -> {String.downcase(k), v} end) ++ existing
      end)
      |> plug.call(plug.init(plug_opts))

    # Plug.Test delivers the response to the calling process's mailbox;
    # take it out again so a GenServer caller is not left with strays.
    {status, resp_headers, resp_body} = Plug.Test.sent_resp(conn)

    receive do
      {:plug_conn, :sent} -> :ok
    after
      0 -> :ok
    end

    {:ok, {status, resp_headers, resp_body}}
  end
end
