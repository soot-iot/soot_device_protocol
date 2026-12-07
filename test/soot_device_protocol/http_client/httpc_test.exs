defmodule SootDeviceProtocol.HTTPClient.HTTPCTest do
  @moduledoc "The default HTTP client against a local TLS server."
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.HTTPClient.HTTPC
  alias SootDeviceProtocol.Test.PKI

  setup do
    ca = PKI.build_ca("/CN=HTTPC Test CA")
    %{ca: ca, server: PKI.issue(ca, "/CN=localhost"), client: PKI.issue(ca, "/CN=device-1")}
  end

  # Accepts one TLS connection, answers one request with 200 and reports
  # the request and the peer certificate (if any) to the test process.
  defp serve(ctx, extra_ssl_opts) do
    [{:Certificate, cert, _}] = :public_key.pem_decode(ctx.server.cert_pem)
    [{key_type, key, _}] = :public_key.pem_decode(ctx.server.key_pem)
    [{:Certificate, ca_cert, _}] = :public_key.pem_decode(ctx.ca.cert_pem)

    {:ok, listen} =
      :ssl.listen(
        0,
        [
          cert: cert,
          key: {key_type, key},
          cacerts: [ca_cert],
          active: false,
          mode: :binary,
          reuseaddr: true
        ] ++ extra_ssl_opts
      )

    {:ok, {_addr, port}} = :ssl.sockname(listen)
    test = self()

    spawn_link(fn -> accept_one(listen, test) end)

    "https://localhost:#{port}"
  end

  defp accept_one(listen, test) do
    with {:ok, transport} <- :ssl.transport_accept(listen, 5_000),
         {:ok, socket} <- :ssl.handshake(transport, 5_000) do
      {:ok, request} = :ssl.recv(socket, 0, 5_000)
      send(test, {:served, request, peer_subject(socket)})
      :ssl.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok")
      :ssl.close(socket)
    else
      error -> send(test, {:handshake_failed, error})
    end
  end

  defp peer_subject(socket) do
    case :ssl.peercert(socket) do
      {:ok, der} ->
        der
        |> X509.Certificate.from_der!()
        |> X509.Certificate.subject()
        |> X509.RDNSequence.to_string()

      {:error, _} ->
        nil
    end
  end

  test "a request without a client identity still verifies the server", ctx do
    url = serve(ctx, [])

    assert {:ok, {200, _headers, "ok"}} =
             HTTPC.request(:get, url <> "/contract", [{"accept", "application/json"}], "",
               trust_pems: [ctx.ca.cert_pem]
             )

    assert_receive {:served, "GET /contract HTTP/1.1" <> _, nil}
  end

  test "the client certificate is presented when given", ctx do
    url = serve(ctx, verify: :verify_peer, fail_if_no_peer_cert: true)

    assert {:ok, {200, _headers, "ok"}} =
             HTTPC.request(
               :post,
               url <> "/ingest/s",
               [{"content-type", "application/vnd.apache.arrow.stream"}],
               "body",
               cert_pem: ctx.client.cert_pem,
               key_pem: ctx.client.key_pem,
               trust_pems: [ctx.ca.cert_pem]
             )

    assert_receive {:served, "POST /ingest/s HTTP/1.1" <> _ = request, "/CN=device-1"}
    assert request =~ "application/vnd.apache.arrow.stream"
  end

  test "a server signed by an unknown CA is refused", ctx do
    url = serve(ctx, [])
    other_ca = PKI.build_ca("/CN=Someone Else")

    assert {:error, _reason} = HTTPC.request(:get, url, [], "", trust_pems: [other_ca.cert_pem])
  end
end
