defmodule SootDeviceProtocol.MQTT.Transport.EMQTTTest do
  @moduledoc """
  The options the emqtt transport connects with. Connecting itself is
  covered against brokers in `test/integration/mqtt_broker_test.exs`
  and `test/integration/emqx_acl_test.exs`.
  """
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.MQTT.Transport.EMQTT
  alias SootDeviceProtocol.{Storage, TLS, Trust}
  alias SootDeviceProtocol.Test.PKI

  @tenant "0b1e7c5e-0000-4000-8000-00000000aaaa"
  @device "0b1e7c5e-0000-4000-8000-00000000dddd"

  setup do
    ca = PKI.build_ca()
    {:ok, storage} = Storage.Memory.open()
    %{ca: ca, storage: storage}
  end

  defp enroll(ctx), do: PKI.enroll(ctx.storage, ctx.ca, @tenant, @device)

  defp put_bundle(ctx, opts) do
    fixture = PKI.build_bundle(Keyword.get(opts, :signing_ca, ctx.ca), opts)
    bundle = Bundle.from_manifest(fixture.manifest, fixture.assets)
    :ok = Storage.put(ctx.storage, :contract_bundle, bundle)
    bundle
  end

  describe "who the device connects as" do
    test "client id is the device id, username the tenant id, with the enrolled certificate",
         ctx do
      identity = enroll(ctx)

      assert {:ok, opts, fingerprint} =
               EMQTT.emqtt_options(
                 host: "mqtt.example.com",
                 trust_pems: [ctx.ca.cert_pem],
                 storage: ctx.storage
               )

      assert opts[:clientid] == @device
      assert opts[:username] == @tenant
      assert opts[:proto_ver] == :v5
      assert opts[:host] == ~c"mqtt.example.com"
      assert opts[:port] == 8883
      assert opts[:ssl] == true
      # reconnecting is the client's job
      assert opts[:reconnect] == 0

      ssl = opts[:ssl_opts]
      assert ssl[:verify] == :verify_peer
      assert ssl[:server_name_indication] == ~c"mqtt.example.com"
      assert is_function(ssl[:customize_hostname_check][:match_fun], 2)
      assert ssl[:cacerts] == TLS.decode_certs(ctx.ca.cert_pem)

      # the client certificate and key are in memory, as DER; no file paths
      assert ssl[:cert] == TLS.decode_certs(identity.cert_pem)
      assert {:ECPrivateKey, der} = ssl[:key]
      assert is_binary(der)
      refute Keyword.has_key?(ssl, :certfile)
      refute Keyword.has_key?(ssl, :keyfile)

      assert fingerprint == TLS.fingerprint(identity.cert_pem)
    end

    test "neither can be set through options", ctx do
      enroll(ctx)

      assert {:ok, opts, _} =
               EMQTT.emqtt_options(
                 host: "mqtt.example.com",
                 trust_pems: [ctx.ca.cert_pem],
                 storage: ctx.storage,
                 client_id: "someone-else",
                 emqtt: [clientid: "someone-else", username: "another-tenant", clean_start: false]
               )

      assert opts[:clientid] == @device
      assert opts[:username] == @tenant
      assert opts[:clean_start] == false
    end

    test "before enrollment there is nothing to connect with", ctx do
      assert {:error, :not_enrolled} =
               EMQTT.emqtt_options(
                 host: "mqtt.example.com",
                 trust_pems: [ctx.ca.cert_pem],
                 storage: ctx.storage
               )
    end

    test "a legacy enrollment whose certificate names no tenant cannot connect", ctx do
      issued = PKI.issue(ctx.ca, "/CN=ACME-0001")
      :ok = Storage.put(ctx.storage, :operational_cert_pem, issued.cert_pem)
      :ok = Storage.put(ctx.storage, :operational_key_pem, issued.key_pem)
      :ok = Storage.put(ctx.storage, :operational_chain_pem, ctx.ca.cert_pem)
      :ok = Storage.put(ctx.storage, :device_id, "legacy")

      assert {:error, :no_tenant_id} =
               EMQTT.emqtt_options(
                 host: "mqtt.example.com",
                 trust_pems: [ctx.ca.cert_pem],
                 storage: ctx.storage
               )
    end

    test "a fixed certificate brings its own identity", ctx do
      other_device = "0b1e7c5e-0000-4000-8000-00000000eeee"
      other = PKI.issue_device(ctx.ca, @tenant, other_device)

      assert {:ok, opts, fingerprint} =
               EMQTT.emqtt_options(
                 host: "mqtt.example.com",
                 port: 8884,
                 trust_pems: [ctx.ca.cert_pem],
                 cert_pem: other.cert_pem,
                 key_pem: other.key_pem,
                 keepalive: 30
               )

      assert opts[:port] == 8884
      assert opts[:clientid] == other_device
      assert opts[:username] == @tenant
      assert opts[:keepalive] == 30
      assert fingerprint == TLS.fingerprint(other.cert_pem)

      anonymous = PKI.issue(ctx.ca, "/CN=other")

      assert {:error, :certificate_without_identity} =
               EMQTT.emqtt_options(
                 host: "mqtt.example.com",
                 trust_pems: [ctx.ca.cert_pem],
                 cert_pem: anonymous.cert_pem,
                 key_pem: anonymous.key_pem
               )
    end

    test "tls: false is plain MQTT without a certificate, still as the device", ctx do
      enroll(ctx)

      assert {:ok, opts, _} =
               EMQTT.emqtt_options(host: "localhost", tls: false, storage: ctx.storage)

      assert opts[:port] == 1883
      assert opts[:clientid] == @device
      assert opts[:username] == @tenant
      refute Keyword.has_key?(opts, :ssl)
      refute Keyword.has_key?(opts, :ssl_opts)
    end

    test "without storage or certificate the connection has no identity of its own" do
      assert {:ok, opts, nil} =
               EMQTT.emqtt_options(
                 host: "localhost",
                 tls: false,
                 emqtt: [clientid: "probe", username: "backend", password: "secret"]
               )

      assert opts[:clientid] == "probe"
      assert opts[:username] == "backend"
    end
  end

  describe "where it connects" do
    test "the broker of the cached bundle", ctx do
      enroll(ctx)
      put_bundle(ctx, broker: [host: "mqtt.bundle.example", port: 8884])

      assert {:ok, %{host: "mqtt.bundle.example", port: 8884, tls: true}} =
               EMQTT.endpoint(storage: ctx.storage)

      assert {:ok, opts, _} =
               EMQTT.emqtt_options(trust_pems: [ctx.ca.cert_pem], storage: ctx.storage)

      assert opts[:host] == ~c"mqtt.bundle.example"
      assert opts[:port] == 8884
      assert opts[:ssl_opts][:server_name_indication] == ~c"mqtt.bundle.example"
    end

    test "options override the bundle key by key", ctx do
      enroll(ctx)
      put_bundle(ctx, broker: [host: "mqtt.bundle.example", port: 8884])

      assert {:ok, %{host: "10.0.0.5", port: 8884, tls: true}} =
               EMQTT.endpoint(storage: ctx.storage, host: "10.0.0.5")

      assert {:ok, %{host: "mqtt.bundle.example", port: 1999, tls: false}} =
               EMQTT.endpoint(storage: ctx.storage, port: 1999, tls: false)
    end

    test "a bundle broker without TLS", ctx do
      put_bundle(ctx, broker: [host: "broker.lan", tls: false])

      assert {:ok, %{host: "broker.lan", port: 1883, tls: false}} =
               EMQTT.endpoint(storage: ctx.storage)

      # tls: true in the options wins
      assert {:ok, %{port: 8883, tls: true}} = EMQTT.endpoint(storage: ctx.storage, tls: true)
    end

    test "with no host from options or bundle there is no broker", ctx do
      enroll(ctx)
      assert {:error, :no_broker} = EMQTT.emqtt_options(storage: ctx.storage)

      put_bundle(ctx, [])
      assert {:error, :no_broker} = EMQTT.emqtt_options(storage: ctx.storage)
    end
  end

  describe "trust" do
    test "trust certificates are required", ctx do
      enroll(ctx)

      assert {:error, {:tls_options, message}} =
               EMQTT.emqtt_options(host: "mqtt.example.com", storage: ctx.storage)

      assert message =~ "trust"
    end

    test "anchors learned from a verified bundle are added to the given ones", ctx do
      enroll(ctx)
      next_ca = PKI.build_ca("/CN=Next CA")
      bundle = put_bundle(ctx, trust_pem: ctx.ca.cert_pem <> next_ca.cert_pem)
      :ok = Trust.learn(ctx.storage, bundle)

      assert {:ok, opts, _} =
               EMQTT.emqtt_options(
                 host: "mqtt.example.com",
                 trust_pems: [ctx.ca.cert_pem],
                 storage: ctx.storage
               )

      assert TLS.decode_certs(next_ca.cert_pem) -- opts[:ssl_opts][:cacerts] == []
      assert TLS.decode_certs(ctx.ca.cert_pem) -- opts[:ssl_opts][:cacerts] == []
    end
  end

  test ":emqtt options are merged last; ssl_opts over the generated ones", ctx do
    enroll(ctx)

    assert {:ok, opts, _} =
             EMQTT.emqtt_options(
               host: "mqtt.example.com",
               trust_pems: [ctx.ca.cert_pem],
               storage: ctx.storage,
               emqtt: [
                 clean_start: false,
                 ssl_opts: [depth: 2, verify: :verify_none, server_name_indication: :disable]
               ]
             )

    assert opts[:clean_start] == false
    assert opts[:ssl_opts][:depth] == 2
    # verification cannot be switched off this way
    assert opts[:ssl_opts][:verify] == :verify_peer
    assert opts[:ssl_opts][:server_name_indication] == ~c"mqtt.example.com"
  end

  describe "stale?/1" do
    setup ctx do
      identity = enroll(ctx)
      opts = [host: "mqtt.example.com", trust_pems: [ctx.ca.cert_pem], storage: ctx.storage]
      {:ok, endpoint} = EMQTT.endpoint(opts)

      transport = %EMQTT{
        pid: self(),
        storage: ctx.storage,
        identity: TLS.fingerprint(identity.cert_pem),
        endpoint: endpoint,
        opts: opts
      }

      %{transport: transport}
    end

    test "is true once storage holds another certificate", ctx do
      refute EMQTT.stale?(ctx.transport)

      enroll(ctx)
      assert EMQTT.stale?(ctx.transport)

      refute EMQTT.stale?(%{ctx.transport | storage: nil})
    end

    test "is true once the bundle names another broker, unless options pin it", ctx do
      opts = Keyword.delete(ctx.transport.opts, :host)
      put_bundle(ctx, broker: [host: "mqtt.one.example"])
      {:ok, endpoint} = EMQTT.endpoint(opts)
      following = %{ctx.transport | opts: opts, endpoint: endpoint}

      refute EMQTT.stale?(following)
      refute EMQTT.stale?(ctx.transport)

      put_bundle(ctx, broker: [host: "mqtt.two.example"])
      assert EMQTT.stale?(following)
      refute EMQTT.stale?(ctx.transport)

      # a bundle that names no broker does not take the connection down
      put_bundle(ctx, [])
      refute EMQTT.stale?(following)
    end
  end
end
