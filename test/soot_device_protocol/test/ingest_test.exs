defmodule SootDeviceProtocol.Test.IngestTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias SootDeviceProtocol.Test.Ingest

  setup do
    {:ok, agent} = Ingest.start()
    %{agent: agent}
  end

  defp post(stream, body, headers, agent) do
    conn(:post, "/ingest/#{stream}", body)
    |> put_path_params(%{"stream_name" => stream})
    |> Map.update!(:req_headers, fn rh ->
      rh ++ Enum.map(headers, fn {k, v} -> {String.downcase(k), v} end)
    end)
    |> Ingest.call(agent: agent)
  end

  defp put_path_params(conn, params), do: %{conn | path_params: params}

  test "default response is 204 and the batch is recorded", %{agent: agent} do
    conn = post("vibration", "row1\n", [{"x-stream", "vibration"} | seq(1, 1)], agent)

    assert conn.status == 204

    [%{stream: "vibration", body: body, headers: headers}] = Ingest.batches(agent)
    assert body == "row1\n"
    assert {"x-sequence-start", "1"} in headers
  end

  defp seq(start, finish),
    do: [{"x-sequence-start", "#{start}"}, {"x-sequence-end", "#{finish}"}]

  test "sequence ranges are judged as the backend judges them", %{agent: agent} do
    assert post("s", "a", seq(1, 3), agent).status == 204
    # identical retry: acknowledged, not stored again
    assert post("s", "a", seq(1, 3), agent).status == 204
    # same start, more rows: stored
    assert post("s", "a+", seq(1, 5), agent).status == 204
    # overlap from a different start, and going backwards: refused
    for {start, finish} <- [{4, 8}, {5, 5}, {1, 3}] do
      conn = post("s", "x", seq(start, finish), agent)
      assert conn.status == 409

      assert %{"error" => "sequence_regression", "seen_high_water" => 5} =
               Jason.decode!(conn.resp_body)
    end

    # a gap is fine
    assert post("s", "b", seq(10, 10), agent).status == 204

    assert [
             %{stored?: true},
             %{stored?: false, duplicate?: true},
             %{stored?: true},
             %{status: 409},
             %{status: 409},
             %{status: 409},
             %{stored?: true}
           ] = Ingest.batches(agent)

    assert length(Ingest.accepted(agent)) == 3
  end

  test "a lost acknowledgement stores the batch and fails the request once", %{agent: agent} do
    Ingest.set_response(agent, "s", {:lost_ack, 503})
    assert post("s", "a", seq(1, 1), agent).status == 503
    assert post("s", "a", seq(1, 1), agent).status == 204
    assert [%{stored?: true}, %{duplicate?: true}] = Ingest.batches(agent)
  end

  test "set_response/3 returns a 409 fingerprint mismatch", %{agent: agent} do
    Ingest.set_response(agent, "vibration", {:fingerprint_mismatch, "deadbeef"})

    conn = post("vibration", "row\n", [], agent)
    assert conn.status == 409
    assert Jason.decode!(conn.resp_body)["expected"] == "deadbeef"
  end

  test "stream_retired returns 410", %{agent: agent} do
    Ingest.set_response(agent, "vibration", {:stream_retired})

    conn = post("vibration", "row\n", [], agent)
    assert conn.status == 410
  end

  test "reset clears the batch list", %{agent: agent} do
    post("v", "x", [], agent)
    refute Ingest.batches(agent) == []
    Ingest.reset(agent)
    assert Ingest.batches(agent) == []
  end
end
