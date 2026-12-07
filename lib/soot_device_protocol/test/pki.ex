defmodule SootDeviceProtocol.Test.PKI do
  @moduledoc """
  Lightweight CA + cert helpers for tests. Generates an ephemeral CA,
  issues client certs, and signs canonical-JSON manifests the way the
  backend's `soot_contracts` would.

  Two bundle builders are provided:

    * `build_signed_bundle/2` — raw `%{path => bytes}` assets in.
    * `build_bundle/2`        — descriptor-style: takes commands,
      actions, a shadow, topics, a broker and streams and produces the
      asset files in the shapes `soot_contracts` publishes, signed by
      the supplied CA.

  `issue_device/3` and `enroll/4` make the operational identity an
  enrolled device has.
  """

  alias SootDeviceProtocol.Contract.CanonicalJSON

  @spec build_ca(String.t()) :: %{cert_pem: String.t(), private: term(), cert: term()}
  def build_ca(subject \\ "/CN=Test CA") do
    private = X509.PrivateKey.new_ec(:secp256r1)
    cert = X509.Certificate.self_signed(private, subject, template: :root_ca)

    %{
      cert_pem: X509.Certificate.to_pem(cert),
      private: private,
      cert: cert
    }
  end

  @doc """
  Issue a leaf certificate signed by `ca`.

  Options:

    * `:san` — subject alternative names: DNS names as strings, IP
      addresses as `:inet` tuples (`{127, 0, 0, 1}`). Without it a
      `CN=<name>` subject gets `<name>` as its only DNS name, which is
      what a TLS client checks the host against.
    * `:template` — an `X509.Certificate.Template` name (default
      `:server`, which is also usable as a client certificate).
  """
  @spec issue(map(), String.t(), keyword()) :: %{cert_pem: String.t(), key_pem: String.t()}
  def issue(ca, subject, opts \\ []) do
    private = X509.PrivateKey.new_ec(:secp256r1)
    public = X509.PublicKey.derive(private)

    san =
      case Keyword.get(opts, :san) do
        nil -> subject |> String.split("CN=") |> List.last() |> List.wrap()
        names -> names
      end

    cert =
      X509.Certificate.new(public, subject, ca.cert, ca.private,
        template: Keyword.get(opts, :template, :server),
        extensions: [
          subject_alt_name:
            X509.Certificate.Extension.subject_alt_name(Enum.map(san, &san_entry/1))
        ]
      )

    %{
      cert_pem: X509.Certificate.to_pem(cert),
      key_pem: X509.PrivateKey.to_pem(private)
    }
  end

  @doc """
  Sign a PEM-encoded CSR with `ca`, as the backend's enrollment endpoint
  does: the CSR contributes only its public key. The certificate's
  subject is `/O=<tenant_id>/CN=<device_id>` and it carries the identity
  URI `urn:soot:tenant:<tenant_id>:device:<device_id>` as a subject
  alternative name.
  """
  @spec sign_csr(map(), String.t(), %{tenant_id: String.t(), device_id: String.t()}) ::
          %{cert_pem: String.t(), device_id: String.t(), tenant_id: String.t()}
  def sign_csr(ca, csr_pem, %{tenant_id: tenant_id, device_id: device_id}) do
    csr = X509.CSR.from_pem!(csr_pem)
    true = X509.CSR.valid?(csr)

    cert = device_certificate(ca, X509.CSR.public_key(csr), tenant_id, device_id)
    %{cert_pem: X509.Certificate.to_pem(cert), device_id: device_id, tenant_id: tenant_id}
  end

  @doc """
  An operational device certificate and its key, as enrollment would
  leave them: subject `/O=<tenant_id>/CN=<device_id>` plus the identity
  URI. For tests that need an enrolled device without running
  enrollment; `enroll/4` writes one to storage.
  """
  @spec issue_device(map(), String.t(), String.t()) :: %{
          cert_pem: String.t(),
          key_pem: String.t()
        }
  def issue_device(ca, tenant_id, device_id) do
    private = X509.PrivateKey.new_ec(:secp256r1)
    cert = device_certificate(ca, X509.PublicKey.derive(private), tenant_id, device_id)
    %{cert_pem: X509.Certificate.to_pem(cert), key_pem: X509.PrivateKey.to_pem(private)}
  end

  @doc """
  Put an operational identity for `tenant_id` / `device_id` into
  `storage`, exactly what a successful enrollment stores. Returns the
  certificate and key.
  """
  @spec enroll(SootDeviceProtocol.Storage.binding(), map(), String.t(), String.t()) :: %{
          cert_pem: String.t(),
          key_pem: String.t()
        }
  def enroll(storage, ca, tenant_id, device_id) do
    alias SootDeviceProtocol.Storage

    identity = issue_device(ca, tenant_id, device_id)
    :ok = Storage.put(storage, :operational_cert_pem, identity.cert_pem)
    :ok = Storage.put(storage, :operational_chain_pem, identity.cert_pem <> ca.cert_pem)
    :ok = Storage.put(storage, :operational_key_pem, identity.key_pem)
    :ok = Storage.put(storage, :tenant_id, tenant_id)
    :ok = Storage.put(storage, :device_id, device_id)
    identity
  end

  @doc "A random lower-case UUID (version 4), like the backend's ids."
  @spec uuid() :: String.t()
  def uuid do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)

    <<a::48, 4::4, b::12, 2::2, c::62>>
    |> Base.encode16(case: :lower)
    |> then(fn <<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>> ->
      Enum.join([a, b, c, d, e], "-")
    end)
  end

  defp device_certificate(ca, public_key, tenant_id, device_id) do
    uri = SootDeviceProtocol.Identity.uri(tenant_id, device_id)

    X509.Certificate.new(public_key, "/O=#{tenant_id}/CN=#{device_id}", ca.cert, ca.private,
      template: :server,
      extensions: [
        subject_alt_name:
          X509.Certificate.Extension.subject_alt_name([
            {:uniformResourceIdentifier, String.to_charlist(uri)}
          ])
      ]
    )
  end

  defp san_entry(ip) when is_tuple(ip), do: {:iPAddress, ip |> Tuple.to_list() |> ip_bytes()}
  defp san_entry(name) when is_binary(name), do: name

  defp ip_bytes(parts) when length(parts) == 4, do: :erlang.list_to_binary(parts)
  defp ip_bytes(parts), do: for(part <- parts, into: <<>>, do: <<part::16>>)

  @doc """
  Build a signed contract bundle from a raw asset map. Lower-level
  than `build_bundle/2`; useful when a test wants exact control over
  the asset bytes.
  """
  @spec build_signed_bundle(map(), %{required(String.t()) => binary()}) :: %{
          manifest: map(),
          manifest_json: binary(),
          assets: %{required(String.t()) => binary()},
          fingerprint: String.t()
        }
  def build_signed_bundle(ca, assets \\ default_assets()) do
    sign_assets(ca, assets, "test-ca")
  end

  @device "MyApp.Device"
  @shadow "MyApp.DeviceShadow"
  @prefix "tenants/:tenant_id/devices/:device_id"

  @doc """
  Build a signed contract bundle with the asset shapes `soot_contracts`
  publishes (its README, "Bundle layout").

      build_bundle(ca,
        commands: [%{name: "reboot", payload_format: "empty"}, %{name: "ping", reply: true}],
        actions:  [%{name: "claim_config", reply: true}],
        shadow:   [desired_attributes: ["led"], reported_attributes: ["led", "uptime_s"]],
        topics:   [%{pattern: "tenants/:tenant_id/devices/:device_id/up", as: "up"}],
        broker:   [host: "mqtt.example.com"],
        streams:  [%{name: "vibration", fingerprint: "fp", schema: %{}}]
      )

  Options:

    * `:commands`, `:actions` — a list of entries, published under the
      resource `"#{@device}"`, or a `%{"Resource" => [entry]}` map. An
      entry needs a `:name`; the other eight keys get the backend's
      defaults: `topic` `#{@prefix}/cmd/<name>` (actions:
      `.../actions/<name>`), `reply: false`, `reply_topic`
      `<topic>/reply/+` when `reply` is true, `timeout: 5000`,
      `payload_format: "json"`, `reply_format` (the payload format, or
      `"opaque"` for an `"empty"` command, when `reply` is true),
      `qos: 1`, `acl: "device_owned"`.
    * `:shadow` — `true` or a keyword/map of overrides for one shadow
      under `"#{@shadow}"` with base `#{@prefix}/shadow`;
      `:shadows` — a `%{"Resource" => entry}` map instead.
    * `:topics` — like `:commands`; an entry needs a `:pattern`.
    * `:broker` — keyword/map with `:host` (and `:port`, `:tls`) for
      `broker.json`; without it the asset is absent, as in a real
      bundle.
    * `:streams` — telemetry streams.
    * `:trust_pem` — `pki/trust_chain.pem` (default: the CA's
      certificate). `pki/fingerprints.json` is computed from it.
    * `:crl_urls` — lines of `pki/crl_url.txt`; absent without.

  Returns `%{ca:, manifest:, manifest_json:, assets:, fingerprint:}`.
  """
  @spec build_bundle(map(), keyword()) :: map()
  def build_bundle(ca, opts \\ []) do
    streams = Keyword.get(opts, :streams, [])
    trust_pem = Keyword.get(opts, :trust_pem, ca.cert_pem)

    stream_assets =
      Enum.flat_map(streams, fn %{name: name} = s ->
        descriptor =
          s
          |> Map.put_new(:tenant_scope, :shared)
          |> Map.put_new(:retention, %{})
          |> Map.put_new(:ingest_endpoint, "/ingest/#{name}")
          |> Map.put_new(:sequence_field, nil)
          |> Map.put_new(:schema_fingerprint, Map.get(s, :fingerprint, ""))
          |> Map.put_new(:schema, %{})

        [
          {"streams/#{name}.json", encode_pretty(Map.drop(descriptor, [:schema]))},
          {"streams/#{name}.arrow_schema", encode_pretty(descriptor.schema)}
        ]
      end)

    fingerprints =
      for {:Certificate, der, _} <- :public_key.pem_decode(trust_pem) do
        :crypto.hash(:sha256, der) |> Base.encode16(case: :lower)
      end

    pki_assets =
      [
        {"pki/trust_chain.pem", trust_pem},
        {"pki/fingerprints.json", encode_pretty(%{"fingerprints" => fingerprints})}
      ] ++
        case Keyword.get(opts, :crl_urls, []) do
          [] -> []
          urls -> [{"pki/crl_url.txt", Enum.map_join(urls, &(&1 <> "\n"))}]
        end

    commands = per_resource(Keyword.get(opts, :commands, []), &request(&1, "cmd"))
    actions = per_resource(Keyword.get(opts, :actions, []), &request(&1, "actions"))
    topics = per_resource(Keyword.get(opts, :topics, []), &topic/1)

    base_assets =
      [
        {"topics.json", encode_pretty(topics)},
        {"commands.json", encode_pretty(commands)},
        {"actions.json", encode_pretty(actions)},
        {"shadow.json", encode_pretty(shadows(opts))}
      ] ++
        case Keyword.get(opts, :broker) do
          nil -> []
          broker -> [{"broker.json", encode_pretty(broker(Map.new(broker)))}]
        end

    assets = Map.new(base_assets ++ stream_assets ++ pki_assets)

    ca
    |> sign_assets(assets, ca_fingerprint(ca))
    |> Map.put(:ca, ca)
  end

  defp per_resource(entries, fun) when is_list(entries) do
    if entries == [], do: %{}, else: %{@device => Enum.map(entries, fun)}
  end

  defp per_resource(by_resource, fun) when is_map(by_resource) do
    Map.new(by_resource, fn {resource, entries} ->
      {resource_name(resource), Enum.map(entries, fun)}
    end)
  end

  defp resource_name(name) when is_binary(name), do: name
  defp resource_name(module) when is_atom(module), do: inspect(module)

  defp request(entry, segment) do
    entry = stringify(entry)
    name = to_string(Map.fetch!(entry, "name"))
    topic = entry["topic"] || "#{@prefix}/#{segment}/#{name}"
    reply = entry["reply"] == true
    payload_format = to_string(entry["payload_format"] || "json")

    defaults = %{
      "reply_topic" => if(reply, do: topic <> "/reply/+"),
      "timeout" => 5_000,
      "reply_format" => default_reply_format(reply, payload_format),
      "qos" => 1,
      "acl" => "device_owned"
    }

    entry
    |> Map.take(Map.keys(defaults))
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> then(&Map.merge(defaults, &1))
    |> Map.merge(%{
      "name" => name,
      "topic" => topic,
      "reply" => reply,
      "payload_format" => payload_format
    })
  end

  defp default_reply_format(false, _payload_format), do: nil
  defp default_reply_format(true, "empty"), do: "opaque"
  defp default_reply_format(true, payload_format), do: payload_format

  defp topic(entry) do
    entry = stringify(entry)

    %{
      "pattern" => Map.fetch!(entry, "pattern"),
      "as" => entry["as"],
      "direction" => entry["direction"] || "outbound",
      "qos" => entry["qos"] || 1,
      "retain" => entry["retain"] == true,
      "payload_format" => entry["payload_format"] || "json",
      "acl" => entry["acl"] || "device_owned"
    }
  end

  defp shadows(opts) do
    case {Keyword.get(opts, :shadows), Keyword.get(opts, :shadow)} do
      {%{} = by_resource, _} ->
        Map.new(by_resource, fn {resource, entry} -> {resource_name(resource), shadow(entry)} end)

      {_, shadow} when shadow in [nil, false] ->
        %{}

      {_, true} ->
        %{@shadow => shadow(%{})}

      {_, entry} ->
        %{@shadow => shadow(entry)}
    end
  end

  defp shadow(entry) do
    entry = entry |> Map.new() |> stringify()
    base = entry["base"] || "#{@prefix}/shadow"
    qos = entry["qos"] || 1
    retain = Map.get(entry, "retain", true)

    topics =
      for {suffix, direction, retained?} <- [
            {"desired", "inbound", retain},
            {"delta", "inbound", false},
            {"reported", "outbound", retain},
            {"get", "outbound", false}
          ],
          into: %{} do
        {suffix,
         %{
           "topic" => base <> "/" <> suffix,
           "direction" => direction,
           "qos" => qos,
           "retain" => retained?
         }}
      end

    %{
      "base" => base,
      "topics" => topics,
      "qos" => qos,
      "retain" => retain,
      "payload_format" => entry["payload_format"] || "json",
      "acl" => entry["acl"] || "device_owned",
      "desired_attributes" => Enum.map(entry["desired_attributes"] || [], &to_string/1),
      "reported_attributes" => Enum.map(entry["reported_attributes"] || [], &to_string/1)
    }
  end

  defp broker(broker) do
    broker = stringify(broker)
    tls = Map.get(broker, "tls", true)

    %{
      "host" => Map.fetch!(broker, "host"),
      "port" => broker["port"] || if(tls, do: 8883, else: 1883),
      "tls" => tls,
      "client_certificate" => tls,
      "mqtt_version" => 5,
      "client_id" => "device_id",
      "username" => "tenant_id"
    }
  end

  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  # ─── helpers ────────────────────────────────────────────────────────

  defp sign_assets(ca, assets, signed_by) do
    asset_index = build_asset_index(assets)

    fingerprint =
      asset_index
      |> CanonicalJSON.encode!()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    manifest_unsigned = %{
      "version" => 1,
      "generated_at" => "2026-04-26T12:00:00Z",
      "fingerprint" => fingerprint,
      "assets" => asset_index
    }

    body = CanonicalJSON.encode!(manifest_unsigned)
    signature = :public_key.sign(body, :sha256, ca.private) |> Base.encode64()

    manifest =
      manifest_unsigned
      |> Map.put("signed_by", signed_by)
      |> Map.put("signature", signature)

    %{
      manifest: manifest,
      manifest_json: CanonicalJSON.encode!(manifest),
      assets: assets,
      fingerprint: fingerprint
    }
  end

  defp build_asset_index(assets) do
    Map.new(assets, fn {path, body} ->
      {path,
       %{
         "sha256" => :crypto.hash(:sha256, body) |> Base.encode16(case: :lower),
         "size" => byte_size(body)
       }}
    end)
  end

  defp encode_pretty(value), do: CanonicalJSON.encode!(value) <> "\n"

  defp ca_fingerprint(%{cert: cert}),
    do: :crypto.hash(:sha256, X509.Certificate.to_der(cert)) |> Base.encode16(case: :lower)

  defp default_assets do
    %{
      "topics.json" => "{}\n",
      "commands.json" => "{}\n",
      "actions.json" => "{}\n",
      "shadow.json" => "{}\n"
    }
  end
end
