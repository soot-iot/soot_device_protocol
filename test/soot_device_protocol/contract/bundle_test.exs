defmodule SootDeviceProtocol.Contract.BundleTest do
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.Test.PKI

  setup do
    ca = PKI.build_ca("/CN=Bundle CA")
    fixture = PKI.build_signed_bundle(ca)
    %{ca: ca, fixture: fixture}
  end

  test "parses a manifest into a Bundle", %{fixture: fixture} do
    {:ok, %Bundle{} = bundle} = Bundle.parse_manifest(fixture.manifest_json)
    assert bundle.fingerprint == fixture.fingerprint
    assert bundle.assets == %{}
  end

  test "rejects malformed manifest JSON" do
    assert {:error, {:invalid_manifest_json, _}} = Bundle.parse_manifest("not json")
  end

  test "rejects manifest missing assets/fingerprint" do
    assert {:error, :invalid_manifest_shape} = Bundle.parse_manifest(~s({"version":1}))
  end

  test "verifies a fully-attached bundle", %{ca: ca, fixture: fixture} do
    {:ok, bundle} = Bundle.parse_manifest(fixture.manifest_json)

    bundle =
      Enum.reduce(fixture.assets, bundle, fn {path, body}, acc ->
        Bundle.attach_asset(acc, path, body)
      end)

    assert :ok = Bundle.verify(bundle, [ca.cert_pem])
  end

  test "rejects a bundle whose asset bytes do not match the manifest", %{ca: ca, fixture: fixture} do
    {:ok, bundle} = Bundle.parse_manifest(fixture.manifest_json)
    [{path, _} | _] = Map.to_list(fixture.assets)

    bundle = Bundle.attach_asset(bundle, path, "tampered")

    bundle =
      Enum.reduce(fixture.assets, bundle, fn {p, body}, acc ->
        if p == path, do: acc, else: Bundle.attach_asset(acc, p, body)
      end)

    assert {:error, {:asset_mismatch, ^path}} = Bundle.verify(bundle, [ca.cert_pem])
  end

  test "rejects a bundle missing assets", %{ca: ca, fixture: fixture} do
    {:ok, bundle} = Bundle.parse_manifest(fixture.manifest_json)

    [_skipped | rest] = Enum.to_list(fixture.assets)

    bundle =
      Enum.reduce(rest, bundle, fn {path, body}, acc -> Bundle.attach_asset(acc, path, body) end)

    assert {:error, {:missing_asset, _}} = Bundle.verify(bundle, [ca.cert_pem])
  end

  test "rejects a bundle when no trust pem verifies the signature", %{fixture: fixture} do
    other_ca = PKI.build_ca("/CN=Different CA")
    {:ok, bundle} = Bundle.parse_manifest(fixture.manifest_json)

    bundle =
      Enum.reduce(fixture.assets, bundle, fn {path, body}, acc ->
        Bundle.attach_asset(acc, path, body)
      end)

    assert {:error, :signature_verification_failed} =
             Bundle.verify(bundle, [other_ca.cert_pem])
  end

  test "rejects a bundle whose declared fingerprint does not match its asset index", %{
    ca: ca,
    fixture: fixture
  } do
    tampered =
      fixture.manifest
      |> Map.put("fingerprint", String.duplicate("0", 64))

    bundle = Bundle.from_manifest(tampered, fixture.assets)
    assert {:error, {:fingerprint_mismatch, _}} = Bundle.verify(bundle, [ca.cert_pem])
  end

  describe "streams/1" do
    test "pairs each stream's metadata with its schema descriptor", %{ca: ca} do
      schema = %{name: "vibration", fields: [%{name: "ts", type: "timestamp_us", required: true}]}

      built =
        PKI.build_bundle(ca,
          streams: [
            %{name: "vibration", fingerprint: "fp-v", schema: schema},
            %{
              name: "power",
              fingerprint: "fp-p",
              schema: schema,
              ingest_endpoint: "/v2/ingest/power"
            }
          ]
        )

      bundle = Bundle.from_manifest(built.manifest, built.assets)
      assert :ok = Bundle.verify(bundle, [ca.cert_pem])

      assert %{
               "vibration" => %{
                 fingerprint: "fp-v",
                 ingest_endpoint: "/ingest/vibration",
                 descriptor: %{"fields" => [%{"name" => "ts", "type" => "timestamp_us"}]}
               },
               "power" => %{fingerprint: "fp-p", ingest_endpoint: "/v2/ingest/power"}
             } = Bundle.streams(bundle)
    end

    test "leaves out streams whose assets are missing or malformed", %{fixture: fixture} do
      bundle =
        Bundle.from_manifest(fixture.manifest, %{
          "topics.json" => "{}",
          "streams/no_schema.json" => ~s({"schema_fingerprint":"a"}),
          "streams/bad_json.json" => "{",
          "streams/bad_json.arrow_schema" => ~s({"fields":[]}),
          "streams/no_fingerprint.json" => "{}",
          "streams/no_fingerprint.arrow_schema" => ~s({"fields":[]}),
          "streams/no_fields.json" => ~s({"schema_fingerprint":"a"}),
          "streams/no_fields.arrow_schema" => "{}"
        })

      assert Bundle.streams(bundle) == %{}
    end
  end

  describe "render/2" do
    doctest SootDeviceProtocol.Contract.Bundle, only: [render: 2]

    @identity %{tenant_id: "t1", device_id: "d1"}

    test "fills :tenant_id and :device_id, wherever they are" do
      assert {:ok, "tenants/t1/devices/d1/up"} =
               Bundle.render("tenants/:tenant_id/devices/:device_id/up", @identity)

      assert {:ok, "d1/t1/d1"} = Bundle.render(":device_id/:tenant_id/:device_id", @identity)
      assert {:ok, "plain/topic"} = Bundle.render("plain/topic", @identity)
    end

    test "leaves MQTT wildcards alone" do
      assert {:ok, "tenants/t1/+/#"} = Bundle.render("tenants/:tenant_id/+/#", @identity)
    end

    test "refuses a placeholder the device has nothing for" do
      assert {:error, {:unknown_placeholder, "site"}} =
               Bundle.render("sites/:site/devices/:device_id", @identity)
    end

    test "refuses without an identity" do
      assert {:error, :no_identity} =
               Bundle.render("a/:tenant_id", %{tenant_id: nil, device_id: "d"})

      assert {:error, :no_identity} = Bundle.render("a/:tenant_id", nil)
    end
  end

  describe "asset parsers on real-world input" do
    defp with_assets(assets), do: %Bundle{manifest: %{}, fingerprint: "fp", assets: assets}

    test "missing, empty and malformed assets are empty lists" do
      for assets <- [
            %{},
            %{"commands.json" => "{}\n", "actions.json" => "{}", "shadow.json" => "{}"},
            %{"commands.json" => "not json", "shadow.json" => "[]", "topics.json" => "3"}
          ] do
        bundle = with_assets(assets)
        assert Bundle.commands(bundle) == []
        assert Bundle.actions(bundle) == []
        assert Bundle.shadows(bundle) == []
        assert Bundle.topics(bundle) == []
        assert Bundle.broker(bundle) == nil
        assert Bundle.trust_chain(bundle) == nil
        assert Bundle.crl_urls(bundle) == []
      end
    end

    test "unknown keys are ignored, entries without a name or topic left out" do
      json =
        Jason.encode!(%{
          "B.Res" => [%{"name" => "b", "topic" => "b/:device_id", "added_later" => true}],
          "A.Res" => [
            %{"name" => "a", "topic" => "a/:device_id", "reply" => true, "qos" => 2},
            %{"name" => "no-topic"},
            "junk"
          ]
        })

      assert [a, b] = Bundle.commands(with_assets(%{"commands.json" => json}))

      assert %{resource: "A.Res", name: "a", reply: true, qos: 2, timeout: 5_000} = a
      # defaults for what an entry leaves out
      assert a.payload_format == :json
      assert a.reply_format == :json
      assert a.reply_topic == "a/:device_id/reply/+"

      assert %{resource: "B.Res", reply: false, reply_topic: nil, reply_format: nil} = b
    end

    test "an unknown payload format is kept as such, for the consumer to refuse" do
      json =
        Jason.encode!(%{
          "R" => [%{"name" => "x", "topic" => "x", "payload_format" => "protobuf"}]
        })

      assert [%{payload_format: {:unknown, "protobuf"}}] =
               Bundle.actions(with_assets(%{"actions.json" => json}))
    end

    test "crl urls: one per line, blank lines ignored" do
      bundle = with_assets(%{"pki/crl_url.txt" => "https://a/1.crl\n\n https://b/2.crl \n"})
      assert Bundle.crl_urls(bundle) == ["https://a/1.crl", "https://b/2.crl"]
    end

    test "broker.json without TLS defaults to port 1883" do
      bundle = with_assets(%{"broker.json" => ~s({"host":"broker.lan","tls":false})})
      assert Bundle.broker(bundle) == %{host: "broker.lan", port: 1883, tls: false}
    end
  end
end
