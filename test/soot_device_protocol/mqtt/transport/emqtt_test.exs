defmodule SootDeviceProtocol.MQTT.Transport.EMQTTTest do
  @moduledoc """
  The options the emqtt transport connects with. Connecting itself is
  covered against a broker in `test/integration/mqtt_broker_test.exs`.
  """
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.MQTT.Transport.EMQTT
  alias SootDeviceProtocol.{Storage, TLS}
  alias SootDeviceProtocol.Test.PKI

  setup do
    ca = PKI.build_ca()
    identity = PKI.issue(ca, "/CN=DEV-1")
    {:ok, storage} = Storage.Memory.open()
    %{ca: ca, identity: identity, storage: storage}
  end

  defp enroll(ctx) do
    :ok = Storage.put(ctx.storage, :operational_cert_pem, ctx.identity.cert_pem)
    :ok = Storage.put(ctx.storage, :operational_key_pem, ctx.identity.key_pem)
    :ok = Storage.put(ctx.storage, :operational_chain_pem, ctx.ca.cert_pem)
    :ok = Storage.put(ctx.storage, :device_id, "DEV-1")
  end

  test "TLS with the enrolled identity from storage, verifying chain and host name", ctx do
    enroll(ctx)

    assert {:ok, opts, fingerprint} =
             EMQTT.emqtt_options(
               host: "mqtt.example.com",
               trust_pems: [ctx.ca.cert_pem],
               storage: ctx.storage
             )

    assert opts[:host] == ~c"mqtt.example.com"
    assert opts[:port] == 8883
    assert opts[:proto_ver] == :v5
    assert opts[:clientid] == "DEV-1"
    assert opts[:ssl] == true
    # reconnecting is the client's job
    assert opts[:reconnect] == 0

    ssl = opts[:ssl_opts]
    assert ssl[:verify] == :verify_peer
    assert ssl[:server_name_indication] == ~c"mqtt.example.com"
    assert is_function(ssl[:customize_hostname_check][:match_fun], 2)
    assert ssl[:cacerts] == TLS.decode_certs(ctx.ca.cert_pem)

    # the client certificate and key are in memory, as DER; no file paths
    assert ssl[:cert] == TLS.decode_certs(ctx.identity.cert_pem)
    assert {:ECPrivateKey, der} = ssl[:key]
    assert is_binary(der)
    refute Keyword.has_key?(ssl, :certfile)
    refute Keyword.has_key?(ssl, :keyfile)

    assert fingerprint == TLS.fingerprint(ctx.identity.cert_pem)
  end

  test "before enrollment there is nothing to connect with", ctx do
    assert {:error, :not_enrolled} =
             EMQTT.emqtt_options(
               host: "mqtt.example.com",
               trust_pems: [ctx.ca.cert_pem],
               storage: ctx.storage
             )
  end

  test "a broker host is required, and so are trust certificates", ctx do
    enroll(ctx)
    assert {:error, :missing_mqtt_host} = EMQTT.emqtt_options(storage: ctx.storage)

    assert {:error, {:tls_options, message}} =
             EMQTT.emqtt_options(host: "mqtt.example.com", storage: ctx.storage)

    assert message =~ "trust"
  end

  test "a fixed identity and client id override storage", ctx do
    other = PKI.issue(ctx.ca, "/CN=other")

    assert {:ok, opts, fingerprint} =
             EMQTT.emqtt_options(
               host: "mqtt.example.com",
               port: 8884,
               trust_pems: [ctx.ca.cert_pem],
               cert_pem: other.cert_pem,
               key_pem: other.key_pem,
               client_id: "fixed",
               keepalive: 30
             )

    assert opts[:port] == 8884
    assert opts[:clientid] == "fixed"
    assert opts[:keepalive] == 30
    assert fingerprint == TLS.fingerprint(other.cert_pem)
  end

  test "tls: false is plain MQTT without a certificate", ctx do
    assert {:ok, opts, nil} =
             EMQTT.emqtt_options(host: "localhost", tls: false, storage: ctx.storage)

    assert opts[:port] == 1883
    refute Keyword.has_key?(opts, :ssl)
    refute Keyword.has_key?(opts, :ssl_opts)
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

  test "stale?/1 is true once storage holds another certificate", ctx do
    enroll(ctx)

    transport = %EMQTT{
      pid: self(),
      storage: ctx.storage,
      identity: TLS.fingerprint(ctx.identity.cert_pem)
    }

    refute EMQTT.stale?(transport)

    renewed = PKI.issue(ctx.ca, "/CN=DEV-1")
    :ok = Storage.put(ctx.storage, :operational_cert_pem, renewed.cert_pem)
    assert EMQTT.stale?(transport)

    refute EMQTT.stale?(%{transport | storage: nil})
  end
end
