defmodule SootDeviceProtocol.Test.PKIBundleTest do
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.Test.PKI

  defp attach(fixture) do
    {:ok, bundle} = Bundle.parse_manifest(fixture.manifest_json)

    Enum.reduce(fixture.assets, bundle, fn {path, body}, acc ->
      Bundle.attach_asset(acc, path, body)
    end)
  end

  test "build_bundle/2 produces a manifest the device's verifier accepts" do
    ca = PKI.build_ca("/CN=Factory CA")

    fixture =
      PKI.build_bundle(ca,
        topics: [%{pattern: "tenants/:tenant_id/devices/:device_id/up", as: "up"}],
        streams: [%{name: "vibration", fingerprint: "fp", schema: %{}}]
      )

    assert :ok = Bundle.verify(attach(fixture), [ca.cert_pem])
  end

  test "fingerprint changes with the asset bytes" do
    ca = PKI.build_ca()
    a = PKI.build_bundle(ca, topics: [%{pattern: "a"}])
    b = PKI.build_bundle(ca, topics: [%{pattern: "b"}])
    refute a.fingerprint == b.fingerprint
  end

  describe "asset shapes are the ones soot_contracts publishes" do
    setup do
      ca = PKI.build_ca()

      fixture =
        PKI.build_bundle(ca,
          commands: [
            %{name: "reboot", payload_format: "empty"},
            %{name: :ping, reply: true, payload_format: :empty, reply_format: :cbor, qos: 0}
          ],
          actions: [%{name: "claim_config", reply: true, timeout: 1_000}],
          shadow: [desired_attributes: [:led], reported_attributes: [:led, :uptime_s]],
          topics: [%{pattern: "tenants/:tenant_id/devices/:device_id/up", as: "events_out"}],
          broker: [host: "mqtt.example.com"],
          crl_urls: ["https://pki.example.com/crl/1.crl"]
        )

      %{ca: ca, fixture: fixture, json: fn path -> Jason.decode!(fixture.assets[path]) end}
    end

    @nine ~w(acl name payload_format qos reply reply_format reply_topic timeout topic)

    test "the always-present assets", %{fixture: fixture} do
      empty = PKI.build_bundle(fixture.ca)

      assert Map.keys(empty.assets) |> Enum.sort() ==
               ~w(actions.json commands.json pki/fingerprints.json pki/trust_chain.pem
                  shadow.json topics.json)

      for asset <- ~w(actions.json commands.json shadow.json topics.json) do
        assert Jason.decode!(empty.assets[asset]) == %{}
      end
    end

    test "commands.json", %{json: json} do
      assert %{"MyApp.Device" => [reboot, ping]} = json.("commands.json")
      assert Enum.sort(Map.keys(reboot)) == @nine

      assert reboot == %{
               "name" => "reboot",
               "topic" => "tenants/:tenant_id/devices/:device_id/cmd/reboot",
               "reply" => false,
               "reply_topic" => nil,
               "timeout" => 5000,
               "payload_format" => "empty",
               "reply_format" => nil,
               "qos" => 1,
               "acl" => "device_owned"
             }

      assert %{"name" => "ping", "reply" => true, "reply_format" => "cbor", "qos" => 0} = ping
      assert ping["reply_topic"] == ping["topic"] <> "/reply/+"
    end

    test "actions.json", %{json: json} do
      assert %{"MyApp.Device" => [claim]} = json.("actions.json")
      assert Enum.sort(Map.keys(claim)) == @nine
      assert claim["topic"] == "tenants/:tenant_id/devices/:device_id/actions/claim_config"
      assert claim["reply_topic"] == claim["topic"] <> "/reply/+"
      assert claim["reply_format"] == "json"
      assert claim["timeout"] == 1000
    end

    test "shadow.json", %{json: json} do
      assert %{"MyApp.DeviceShadow" => shadow} = json.("shadow.json")

      assert Enum.sort(Map.keys(shadow)) ==
               ~w(acl base desired_attributes payload_format qos reported_attributes retain topics)

      assert shadow["base"] == "tenants/:tenant_id/devices/:device_id/shadow"
      assert shadow["desired_attributes"] == ["led"]
      assert shadow["reported_attributes"] == ["led", "uptime_s"]

      assert shadow["topics"]["desired"] == %{
               "topic" => shadow["base"] <> "/desired",
               "direction" => "inbound",
               "qos" => 1,
               "retain" => true
             }

      assert %{"direction" => "inbound", "retain" => false} = shadow["topics"]["delta"]
      assert %{"direction" => "outbound", "retain" => true} = shadow["topics"]["reported"]
      assert %{"direction" => "outbound", "retain" => false} = shadow["topics"]["get"]
    end

    test "topics.json", %{json: json} do
      assert json.("topics.json") == %{
               "MyApp.Device" => [
                 %{
                   "pattern" => "tenants/:tenant_id/devices/:device_id/up",
                   "as" => "events_out",
                   "direction" => "outbound",
                   "qos" => 1,
                   "retain" => false,
                   "payload_format" => "json",
                   "acl" => "device_owned"
                 }
               ]
             }
    end

    test "broker.json", %{json: json} do
      assert json.("broker.json") == %{
               "host" => "mqtt.example.com",
               "port" => 8883,
               "tls" => true,
               "client_certificate" => true,
               "mqtt_version" => 5,
               "client_id" => "device_id",
               "username" => "tenant_id"
             }
    end

    test "trust material and signed_by", %{ca: ca, fixture: fixture, json: json} do
      der = X509.Certificate.to_der(ca.cert)
      fingerprint = :crypto.hash(:sha256, der) |> Base.encode16(case: :lower)

      assert fixture.assets["pki/trust_chain.pem"] == ca.cert_pem
      assert json.("pki/fingerprints.json") == %{"fingerprints" => [fingerprint]}
      assert fixture.assets["pki/crl_url.txt"] == "https://pki.example.com/crl/1.crl\n"
      assert fixture.manifest["signed_by"] == fingerprint
    end

    test "resources can be named", %{ca: ca} do
      fixture =
        PKI.build_bundle(ca,
          commands: %{"Acme.Pump" => [%{name: "prime"}]},
          shadows: %{"Acme.PumpShadow" => %{base: "t/:tenant_id/p/:device_id/shadow"}}
        )

      assert %{"Acme.Pump" => [%{"name" => "prime"}]} =
               Jason.decode!(fixture.assets["commands.json"])

      assert %{"Acme.PumpShadow" => %{"base" => "t/:tenant_id/p/:device_id/shadow"}} =
               Jason.decode!(fixture.assets["shadow.json"])
    end

    test "the device's parsers read all of it", %{fixture: fixture} do
      bundle = attach(fixture)

      assert [%{name: "reboot", payload_format: :empty, reply: false, reply_topic: nil}, ping] =
               Bundle.commands(bundle)

      assert %{name: "ping", reply: true, reply_format: :cbor, qos: 0, resource: "MyApp.Device"} =
               ping

      assert [%{name: "claim_config", reply: true, reply_format: :json, timeout: 1_000}] =
               Bundle.actions(bundle)

      assert [shadow] = Bundle.shadows(bundle)
      assert shadow.resource == "MyApp.DeviceShadow"
      assert shadow.payload_format == :json
      assert shadow.desired_attributes == ["led"]
      assert shadow.topics.reported.retain
      refute shadow.topics.get.retain

      assert [%{as: "events_out", direction: :outbound, payload_format: :json}] =
               Bundle.topics(bundle)

      assert Bundle.broker(bundle) == %{host: "mqtt.example.com", port: 8883, tls: true}
      assert Bundle.trust_chain(bundle) == fixture.ca.cert_pem
      assert Bundle.crl_urls(bundle) == ["https://pki.example.com/crl/1.crl"]
    end
  end
end
