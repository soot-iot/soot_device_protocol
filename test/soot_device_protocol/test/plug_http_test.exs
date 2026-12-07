defmodule SootDeviceProtocol.Test.PlugHTTPTest do
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.Test.{Ingest, PlugHTTP}

  defmodule Echo do
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)

      conn
      |> put_resp_header("x-seen", Enum.join(get_req_header(conn, "x-test"), ","))
      |> send_resp(
        opts[:status],
        "#{conn.method} #{conn.request_path}?#{conn.query_string} #{body}"
      )
    end
  end

  test "hands the request to the plug and returns its response" do
    assert {:ok, {201, headers, "POST /a/b?c=d payload"}} =
             PlugHTTP.request(:post, "https://host.test/a/b?c=d", [{"X-Test", "1"}], "payload",
               plug: {Echo, status: 201}
             )

    assert {"x-seen", "1"} in headers
  end

  test "leaves nothing in the caller's mailbox" do
    {:ok, ingest} = Ingest.start()

    assert {:ok, {204, _, ""}} =
             PlugHTTP.request(
               :post,
               "https://host.test/ingest/s",
               [{"x-sequence-start", "1"}, {"x-sequence-end", "1"}],
               "x",
               plug: {Ingest, agent: ingest}
             )

    assert {:ok, {200, _, _}} =
             PlugHTTP.request(:get, "https://host.test/", [], "", plug: {Echo, status: 200})

    assert {:message_queue_len, 0} = Process.info(self(), :message_queue_len)
  end
end
