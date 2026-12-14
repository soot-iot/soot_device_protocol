defmodule SootDeviceProtocol.HTTPClient.IdentityChangeTest do
  @moduledoc """
  A TLS connection carries the client certificate it was opened with.
  These tests run against a real keep-alive TLS server that records the
  peer certificate of every request, and check that a request is never
  sent on a connection opened as somebody else.
  """
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.{Contract, Enrollment}
  alias SootDeviceProtocol.HTTPClient.HTTPC
  alias SootDeviceProtocol.Storage.Memory
  alias SootDeviceProtocol.Test.{Backend, PKI}

  defmodule Server do
    @moduledoc false
    # Keep-alive HTTP/1.1 over :ssl. It asks for a client certificate
    # without requiring one, hands each request to a plug and tells the
    # test `{:request, method, path, peer_subject, connection}`.

    def start(ca, identity, plug) do
      [{:Certificate, cert, _}] = :public_key.pem_decode(identity.cert_pem)
      [{key_type, key, _}] = :public_key.pem_decode(identity.key_pem)
      [{:Certificate, ca_cert, _}] = :public_key.pem_decode(ca.cert_pem)

      {:ok, listen} =
        :ssl.listen(0,
          cert: cert,
          key: {key_type, key},
          cacerts: [ca_cert],
          verify: :verify_peer,
          fail_if_no_peer_cert: false,
          active: false,
          mode: :binary,
          reuseaddr: true
        )

      {:ok, {_addr, port}} = :ssl.sockname(listen)
      test = self()
      spawn_link(fn -> accept(listen, test, plug) end)
      "https://localhost:#{port}"
    end

    defp accept(listen, test, plug) do
      case :ssl.transport_accept(listen) do
        {:ok, transport} ->
          spawn(fn -> handshake(transport, test, plug) end)
          accept(listen, test, plug)

        {:error, _} ->
          :ok
      end
    end

    defp handshake(transport, test, plug) do
      with {:ok, socket} <- :ssl.handshake(transport, 5_000) do
        serve(socket, test, plug, make_ref(), "")
      end
    end

    defp serve(socket, test, plug, connection, buffer) do
      with {:ok, head, rest} <- read_head(socket, buffer),
           [request_line | header_lines] = String.split(head, "\r\n"),
           [method, path, _version] = String.split(request_line, " "),
           headers = Enum.map(header_lines, &parse_header/1),
           length = headers |> List.keyfind("content-length", 0, {nil, "0"}) |> elem(1),
           {:ok, body, rest} <- read_body(socket, rest, String.to_integer(length)) do
        peer = peer_subject(socket)
        send(test, {:request, method, path, peer, connection})

        conn =
          method
          |> Plug.Test.conn(path, body)
          |> Map.put(:req_headers, headers)
          |> Plug.Conn.put_private(:peer_subject, peer)
          |> plug.()

        :ssl.send(socket, [
          "HTTP/1.1 #{conn.status} OK\r\n",
          "content-length: #{byte_size(conn.resp_body)}\r\n",
          "connection: keep-alive\r\n\r\n",
          conn.resp_body
        ])

        serve(socket, test, plug, connection, rest)
      else
        _closed -> :ssl.close(socket)
      end
    end

    defp read_head(socket, buffer) do
      case String.split(buffer, "\r\n\r\n", parts: 2) do
        [head, rest] ->
          {:ok, head, rest}

        [_incomplete] ->
          with {:ok, data} <- :ssl.recv(socket, 0, 30_000), do: read_head(socket, buffer <> data)
      end
    end

    defp read_body(_socket, buffer, length) when byte_size(buffer) >= length do
      <<body::binary-size(^length), rest::binary>> = buffer
      {:ok, body, rest}
    end

    defp read_body(socket, buffer, length) do
      with {:ok, data} <- :ssl.recv(socket, 0, 30_000),
           do: read_body(socket, buffer <> data, length)
    end

    defp parse_header(line) do
      [name, value] = String.split(line, ":", parts: 2)
      {String.downcase(name), String.trim(value)}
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
  end

  setup do
    ca = PKI.build_ca("/CN=Identity Change CA")
    %{ca: ca, server: PKI.issue(ca, "/CN=localhost")}
  end

  defp ok_plug, do: &Plug.Conn.send_resp(&1, 200, "ok")

  describe "HTTPC" do
    test "a connection opened without a certificate is not reused with one", ctx do
      url = Server.start(ctx.ca, ctx.server, ok_plug())
      client = PKI.issue(ctx.ca, "/CN=device-1")
      trust = [trust_pems: [ctx.ca.cert_pem]]
      as_client = [cert_pem: client.cert_pem, key_pem: client.key_pem] ++ trust

      assert {:ok, {200, _, "ok"}} = HTTPC.request(:get, url <> "/a", [], "", trust)
      assert_receive {:request, "GET", "/a", nil, anonymous}

      assert {:ok, {200, _, "ok"}} = HTTPC.request(:get, url <> "/b", [], "", as_client)
      assert_receive {:request, "GET", "/b", "/CN=device-1", as_device}
      assert as_device != anonymous

      # Same identity again: the connection is kept.
      assert {:ok, {200, _, "ok"}} = HTTPC.request(:get, url <> "/c", [], "", as_client)
      assert_receive {:request, "GET", "/c", "/CN=device-1", ^as_device}

      # And the anonymous one is still only used anonymously.
      assert {:ok, {200, _, "ok"}} = HTTPC.request(:get, url <> "/d", [], "", trust)
      assert_receive {:request, "GET", "/d", nil, ^anonymous}
    end

    test "a new certificate for the same device gets a new connection", ctx do
      url = Server.start(ctx.ca, ctx.server, ok_plug())
      trust = [trust_pems: [ctx.ca.cert_pem]]
      first = PKI.issue(ctx.ca, "/CN=first")
      renewed = PKI.issue(ctx.ca, "/CN=renewed")

      for {identity, subject} <- [{first, "/CN=first"}, {renewed, "/CN=renewed"}] do
        opts = [cert_pem: identity.cert_pem, key_pem: identity.key_pem] ++ trust
        assert {:ok, {200, _, "ok"}} = HTTPC.request(:get, url, [], "", opts)
        assert_receive {:request, "GET", "/", ^subject, _connection}
      end
    end

    test "profiles of identities no longer in use are stopped", ctx do
      url = Server.start(ctx.ca, ctx.server, ok_plug())
      base = :"identity_change_#{System.unique_integer([:positive])}"
      opts = [trust_pems: [ctx.ca.cert_pem], profile: base]

      assert {:ok, {200, _, "ok"}} = HTTPC.request(:get, url, [], "", opts)
      assert [profile] = HTTPC.Profiles.profiles(base)
      assert is_pid(Process.whereis(:"httpc_#{profile}"))

      assert :ok = HTTPC.Profiles.sweep(0, base)
      assert [] = HTTPC.Profiles.profiles(base)
      refute Process.whereis(:"httpc_#{profile}")

      assert {:ok, {200, _, "ok"}} = HTTPC.request(:get, url, [], "", opts)
    end
  end

  describe "a device that polls its contract before it is enrolled" do
    setup ctx do
      {:ok, backend} = Backend.start(ca: ctx.ca)
      {:ok, storage} = Memory.open()
      bootstrap = PKI.issue(ctx.ca, "/CN=SERIAL-1")

      # As the real backend: the device routes want a client certificate.
      plug = fn
        %Plug.Conn{private: %{peer_subject: nil}} = conn -> Plug.Conn.send_resp(conn, 403, "")
        conn -> Backend.call(conn, backend: backend)
      end

      url = Server.start(ctx.ca, ctx.server, plug)
      profile = :"identity_change_#{System.unique_integer([:positive])}"

      {:ok, enrollment} =
        Enrollment.start_link(
          name: nil,
          storage: storage,
          auto_enroll: false,
          enroll_url: url <> "/enroll",
          enrollment_token: "TOKEN",
          bootstrap_cert: bootstrap.cert_pem,
          bootstrap_key: bootstrap.key_pem,
          trust_pems: [ctx.ca.cert_pem],
          http_opts: [profile: profile]
        )

      refresh = [
        name: nil,
        storage: storage,
        url: url <> "/.well-known/soot/contract",
        trust_pems: [ctx.ca.cert_pem],
        auto_refresh: false,
        # A failed refresh is retried after a jittered backoff, which
        # can be a few milliseconds: keep that retry out of the test,
        # which counts the requests it makes itself.
        initial_backoff_ms: :timer.hours(1),
        max_backoff_ms: :timer.hours(1),
        http_opts: [profile: profile]
      ]

      %{enrollment: enrollment, refresh: refresh, storage: storage}
    end

    test "presents the operational certificate once it has one", ctx do
      {:ok, refresh} = Contract.Refresh.start_link(ctx.refresh)

      assert {:error, {:manifest_http_error, 403}} = Contract.Refresh.refresh(refresh)
      assert_receive {:request, "GET", "/.well-known/soot/contract", nil, _}

      assert {:ok, :enrolled} = Enrollment.ensure_enrolled(ctx.enrollment)
      assert_receive {:request, "POST", "/enroll", "/CN=SERIAL-1", _}
      {:ok, identity} = Enrollment.read_identity(ctx.storage)
      subject = "/O=#{identity.tenant_id}/CN=#{identity.device_id}"

      assert {:ok, :updated} = Contract.Refresh.refresh(refresh)
      assert_receive {:request, "GET", "/.well-known/soot/contract", ^subject, _}
      refute_received {:request, _, _, nil, _}
    end

    test "with require_identity it waits for enrollment instead of asking", ctx do
      {:ok, refresh} =
        Contract.Refresh.start_link([require_identity: true] ++ ctx.refresh)

      assert {:error, :not_enrolled} = Contract.Refresh.refresh(refresh)
      refute_received {:request, _, _, _, _}

      assert {:ok, :enrolled} = Enrollment.ensure_enrolled(ctx.enrollment)
      assert {:ok, :updated} = Contract.Refresh.refresh(refresh)
      refute_received {:request, _, _, nil, _}
    end
  end
end
