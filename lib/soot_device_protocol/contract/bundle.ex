defmodule SootDeviceProtocol.Contract.Bundle do
  @moduledoc """
  Device-side parser + verifier for contract bundles produced by
  `soot_contracts`. Mirrors the verification side of
  `SootContracts.Bundle` — `assemble`/`sign` belong to the backend; the
  device only ever consumes.

  A parsed bundle has the shape:

      %SootDeviceProtocol.Contract.Bundle{
        manifest:    %{...string-keyed manifest...},
        fingerprint: "<sha256 hex>",
        assets:      %{ "<path>" => binary }
      }

  `verify/2` requires every asset listed in the manifest to be present
  in `assets`, the SHA-256 of each asset's bytes to match, and the
  manifest signature to verify against one of the CA public keys
  derived from a list of PEM-encoded trust certs.

  The assets are read with `streams/1`, `commands/1`, `actions/1`,
  `shadows/1`, `topics/1`, `broker/1`, `trust_chain/1` and
  `crl_urls/1`; unknown keys are ignored, as the bundle format only
  ever adds keys. Topic patterns are filled in with `render/2`.
  """

  alias SootDeviceProtocol.Contract.CanonicalJSON
  alias SootDeviceProtocol.Payload

  defstruct [:manifest, :fingerprint, :assets]

  @type t :: %__MODULE__{
          manifest: map(),
          fingerprint: String.t(),
          assets: %{required(String.t()) => binary()}
        }

  @doc """
  Parse the manifest JSON returned by `GET /.well-known/soot/contract`
  into a `Bundle` with no assets attached yet.

  `attach_asset/3` is the natural follow-up: fetch each path under
  `manifest.assets`, attach its bytes, then call `verify/2`.
  """
  @spec parse_manifest(binary()) :: {:ok, t()} | {:error, term()}
  def parse_manifest(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"fingerprint" => fp, "assets" => assets} = manifest}
      when is_binary(fp) and is_map(assets) ->
        {:ok, %__MODULE__{manifest: manifest, fingerprint: fp, assets: %{}}}

      {:ok, _} ->
        {:error, :invalid_manifest_shape}

      {:error, reason} ->
        {:error, {:invalid_manifest_json, reason}}
    end
  end

  @doc "Attach `bytes` as the asset stored under `path` in the bundle."
  @spec attach_asset(t(), String.t(), binary()) :: t()
  def attach_asset(%__MODULE__{assets: assets} = bundle, path, bytes)
      when is_binary(path) and is_binary(bytes) do
    %{bundle | assets: Map.put(assets, path, bytes)}
  end

  @doc """
  Verify that:

    1. Every asset in `manifest.assets` is attached and its SHA-256
       matches the manifest's declared digest.
    2. The manifest fingerprint equals the SHA-256 of the canonical
       JSON of the asset index (so a tampered manifest body is
       caught even before the signature step).
    3. The manifest signature verifies against one of `trust_pems`'s
       public keys.

  `trust_pems` is a list of PEM strings containing CA certificates.
  `SootDeviceProtocol.Contract.Refresh` passes
  `SootDeviceProtocol.Trust.pems/2`: the anchors burned into the
  firmware image plus the CA certificates of the last verified bundle's
  `pki/trust_chain.pem`.
  """
  @spec verify(t(), [String.t()]) :: :ok | {:error, term()}
  def verify(%__MODULE__{} = bundle, trust_pems) when is_list(trust_pems) do
    with :ok <- verify_assets(bundle),
         :ok <- verify_fingerprint(bundle) do
      verify_signature(bundle, trust_pems)
    end
  end

  @doc """
  Convenience for callers that have the asset bytes already (e.g. from
  the `SootDeviceProtocol.Test.PKI` fixture): build a fully-attached
  bundle from a manifest map and an `%{path => bytes}` map.
  """
  @spec from_manifest(map(), %{required(String.t()) => binary()}) :: t()
  def from_manifest(manifest, assets) when is_map(manifest) and is_map(assets) do
    %__MODULE__{
      manifest: manifest,
      fingerprint: Map.fetch!(manifest, "fingerprint"),
      assets: assets
    }
  end

  @doc """
  The telemetry streams the bundle describes, keyed by stream name.

  Each stream is published as two assets: `streams/<name>.json`
  (fingerprint, ingest endpoint, sequence field) and
  `streams/<name>.arrow_schema` (the schema descriptor the fingerprint
  is computed from). A stream missing either asset, or whose assets do
  not parse, is left out.

      %{"vibration" => %{
          fingerprint: "<sha256 hex>",
          ingest_endpoint: "/ingest/vibration",
          descriptor: %{"name" => "vibration", "fields" => [...]}
        }}
  """
  @spec streams(t()) :: %{
          required(String.t()) => %{
            fingerprint: String.t(),
            ingest_endpoint: String.t(),
            descriptor: map()
          }
        }
  def streams(%__MODULE__{assets: assets}) do
    for {"streams/" <> file, body} <- assets,
        String.ends_with?(file, ".json"),
        name = String.trim_trailing(file, ".json"),
        {:ok, %{"schema_fingerprint" => fingerprint} = meta} <- [Jason.decode(body)],
        is_binary(fingerprint),
        {:ok, schema} <- [Map.fetch(assets, "streams/" <> name <> ".arrow_schema")],
        {:ok, %{"fields" => fields} = descriptor} <- [Jason.decode(schema)],
        is_list(fields),
        into: %{} do
      {name,
       %{
         fingerprint: fingerprint,
         ingest_endpoint: Map.get(meta, "ingest_endpoint") || "/ingest/" <> name,
         descriptor: descriptor
       }}
    end
  end

  @typedoc "A command (`commands.json`) or an action (`actions.json`)."
  @type request :: %{
          resource: String.t(),
          name: String.t(),
          topic: String.t(),
          reply: boolean(),
          reply_topic: String.t() | nil,
          timeout: pos_integer(),
          payload_format: Payload.format() | {:unknown, term()},
          reply_format: Payload.format() | {:unknown, term()} | nil,
          qos: 0 | 1 | 2,
          acl: String.t() | nil
        }

  @typedoc "One shadow declaration of `shadow.json`."
  @type shadow :: %{
          resource: String.t(),
          base: String.t(),
          topics: %{
            required(:desired | :delta | :reported | :get) => %{
              topic: String.t(),
              qos: 0 | 1 | 2,
              retain: boolean()
            }
          },
          payload_format: Payload.format() | {:unknown, term()},
          desired_attributes: [String.t()],
          reported_attributes: [String.t()],
          acl: String.t() | nil
        }

  @doc """
  The commands the backend may send this device (`commands.json`), over
  all resources, ordered by resource then name. Topics still carry
  their `:tenant_id` / `:device_id` placeholders; see `render/2`.
  Entries without a name or topic are left out.
  """
  @spec commands(t()) :: [request()]
  def commands(%__MODULE__{} = bundle), do: requests(bundle, "commands.json")

  @doc """
  The backend-served actions this device may call (`actions.json`), in
  the same shape as `commands/1`.
  """
  @spec actions(t()) :: [request()]
  def actions(%__MODULE__{} = bundle), do: requests(bundle, "actions.json")

  @doc """
  The plain topics of `topics.json`, over all resources. `direction` is
  from the device's side: `:inbound` topics are subscribed to,
  `:outbound` ones published.
  """
  @spec topics(t()) :: [
          %{
            resource: String.t(),
            pattern: String.t(),
            as: String.t() | nil,
            direction: :inbound | :outbound | :bidirectional | nil,
            qos: 0 | 1 | 2,
            retain: boolean(),
            payload_format: Payload.format() | {:unknown, term()},
            acl: String.t() | nil
          }
        ]
  def topics(%__MODULE__{} = bundle) do
    for {resource, entries} <- per_resource(bundle, "topics.json"),
        is_list(entries),
        %{"pattern" => pattern} = entry <- entries,
        is_binary(pattern) do
      %{
        resource: resource,
        pattern: pattern,
        as: entry["as"],
        direction: direction(entry["direction"]),
        qos: qos(entry["qos"]),
        retain: entry["retain"] == true,
        payload_format: format(entry["payload_format"]) || :json,
        acl: entry["acl"]
      }
    end
  end

  @doc "The shadow declarations of `shadow.json`, ordered by resource."
  @spec shadows(t()) :: [shadow()]
  def shadows(%__MODULE__{} = bundle) do
    for {resource, %{"base" => base} = entry} <- per_resource(bundle, "shadow.json"),
        is_binary(base) do
      default_qos = qos(entry["qos"])
      retain = entry["retain"] == true
      declared = if is_map(entry["topics"]), do: entry["topics"], else: %{}

      topics =
        for suffix <- [:desired, :delta, :reported, :get], into: %{} do
          topic = Map.get(declared, Atom.to_string(suffix), %{})

          {suffix,
           %{
             topic: string(topic["topic"]) || base <> "/" <> Atom.to_string(suffix),
             qos: if(is_integer(topic["qos"]), do: qos(topic["qos"]), else: default_qos),
             retain:
               if(is_boolean(topic["retain"]),
                 do: topic["retain"],
                 else: retain and suffix in [:desired, :reported]
               )
           }}
        end

      %{
        resource: resource,
        base: base,
        topics: topics,
        payload_format: format(entry["payload_format"]) || :json,
        desired_attributes: strings(entry["desired_attributes"]),
        reported_attributes: strings(entry["reported_attributes"]),
        acl: entry["acl"]
      }
    end
  end

  @doc """
  How to reach the MQTT broker (`broker.json`), or `nil` when the bundle
  does not say. The other values of that asset are fixed and are what
  `SootDeviceProtocol.MQTT.Transport.EMQTT` does anyway: MQTT 5, the
  enrolled client certificate, client id = device id, username = tenant
  id.
  """
  @spec broker(t()) :: %{host: String.t(), port: pos_integer(), tls: boolean()} | nil
  def broker(%__MODULE__{} = bundle) do
    case json(bundle, "broker.json") do
      %{"host" => host} = broker when is_binary(host) and host != "" ->
        tls = broker["tls"] != false
        default_port = if tls, do: 8883, else: 1883
        port = if is_integer(broker["port"]), do: broker["port"], else: default_port
        %{host: host, port: port, tls: tls}

      _ ->
        nil
    end
  end

  @doc "The PEM text of `pki/trust_chain.pem`, or `nil`."
  @spec trust_chain(t()) :: String.t() | nil
  def trust_chain(%__MODULE__{assets: assets}) do
    case Map.get(assets, "pki/trust_chain.pem") do
      pem when is_binary(pem) and pem != "" -> pem
      _ -> nil
    end
  end

  @doc """
  The URLs of `pki/crl_url.txt`, where the trust-chain authorities
  publish their CRLs. Nothing in this library fetches them (see
  `SootDeviceProtocol.Trust`).
  """
  @spec crl_urls(t()) :: [String.t()]
  def crl_urls(%__MODULE__{assets: assets}) do
    assets
    |> Map.get("pki/crl_url.txt", "")
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  @doc """
  Fill the `:tenant_id` and `:device_id` placeholders of a topic pattern
  with the device's identity. MQTT wildcards (`+`, `#`) pass through.

      iex> SootDeviceProtocol.Contract.Bundle.render(
      ...>   "tenants/:tenant_id/devices/:device_id/cmd/ping/reply/+",
      ...>   %{tenant_id: "t1", device_id: "d1"}
      ...> )
      {:ok, "tenants/t1/devices/d1/cmd/ping/reply/+"}

  A pattern with any other placeholder is `{:error,
  {:unknown_placeholder, name}}`: there is nothing to fill it with.
  """
  @spec render(String.t(), %{
          required(:tenant_id) => String.t(),
          required(:device_id) => String.t(),
          optional(any()) => any()
        }) ::
          {:ok, String.t()} | {:error, term()}
  def render(pattern, %{tenant_id: tenant_id, device_id: device_id})
      when is_binary(pattern) and is_binary(tenant_id) and is_binary(device_id) do
    pattern
    |> String.split("/")
    |> Enum.reduce_while([], fn
      ":tenant_id", acc -> {:cont, [tenant_id | acc]}
      ":device_id", acc -> {:cont, [device_id | acc]}
      ":" <> name, _acc -> {:halt, {:error, {:unknown_placeholder, name}}}
      segment, acc -> {:cont, [segment | acc]}
    end)
    |> case do
      {:error, _} = err -> err
      segments -> {:ok, segments |> Enum.reverse() |> Enum.join("/")}
    end
  end

  def render(_pattern, _identity), do: {:error, :no_identity}

  defp requests(bundle, asset) do
    for {resource, entries} <- per_resource(bundle, asset),
        is_list(entries),
        %{"name" => name, "topic" => topic} = entry <- entries,
        is_binary(name) and is_binary(topic) do
      reply = entry["reply"] == true
      payload_format = format(entry["payload_format"]) || :json

      %{
        resource: resource,
        name: name,
        topic: topic,
        reply: reply,
        reply_topic: if(reply, do: string(entry["reply_topic"]) || topic <> "/reply/+"),
        timeout: if(is_integer(entry["timeout"]), do: entry["timeout"], else: 5_000),
        payload_format: payload_format,
        reply_format:
          if(reply, do: format(entry["reply_format"]) || default_reply(payload_format)),
        qos: qos(entry["qos"]),
        acl: entry["acl"]
      }
    end
  end

  defp default_reply(:empty), do: :opaque
  defp default_reply(format), do: format

  defp per_resource(bundle, asset) do
    case json(bundle, asset) do
      map when is_map(map) -> Enum.sort_by(map, &elem(&1, 0))
      _ -> []
    end
  end

  defp json(%__MODULE__{assets: assets}, asset) do
    with {:ok, body} <- Map.fetch(assets, asset),
         {:ok, decoded} <- Jason.decode(body) do
      decoded
    else
      _ -> nil
    end
  end

  defp format(nil), do: nil

  defp format(name) do
    case Payload.parse(name) do
      {:ok, format} -> format
      :error -> {:unknown, name}
    end
  end

  defp qos(qos) when qos in [0, 1, 2], do: qos
  defp qos(_other), do: 1

  defp direction("inbound"), do: :inbound
  defp direction("outbound"), do: :outbound
  defp direction("bidirectional"), do: :bidirectional
  defp direction(_other), do: nil

  defp string(value) when is_binary(value) and value != "", do: value
  defp string(_other), do: nil

  defp strings(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp strings(_other), do: []

  # ─── verification steps ──────────────────────────────────────────────

  defp verify_assets(%__MODULE__{manifest: %{"assets" => index}, assets: blobs}) do
    paths = Map.keys(index)

    Enum.find_value(paths, :ok, fn path ->
      expected = Map.fetch!(index, path)
      bytes = Map.get(blobs, path)

      cond do
        is_nil(bytes) ->
          {:error, {:missing_asset, path}}

        actual_sha256(bytes) != Map.fetch!(expected, "sha256") ->
          {:error, {:asset_mismatch, path}}

        Map.fetch!(expected, "size") != byte_size(bytes) ->
          {:error, {:asset_size_mismatch, path}}

        true ->
          nil
      end
    end)
  end

  defp verify_fingerprint(%__MODULE__{manifest: manifest, fingerprint: fp}) do
    asset_index = Map.fetch!(manifest, "assets")
    derived = CanonicalJSON.encode!(asset_index) |> sha256_hex()

    if derived == fp do
      :ok
    else
      {:error, {:fingerprint_mismatch, %{declared: fp, derived: derived}}}
    end
  end

  defp verify_signature(%__MODULE__{manifest: manifest}, trust_pems) do
    with {:ok, signature} <- decode_signature(Map.get(manifest, "signature")),
         body <- signing_body(manifest),
         {:ok, _key} <- find_verifying_key(body, signature, trust_pems) do
      :ok
    end
  end

  defp signing_body(manifest) do
    manifest
    |> Map.drop(["signature", "signed_by"])
    |> CanonicalJSON.encode!()
  end

  defp decode_signature(nil), do: {:error, :unsigned_bundle}

  defp decode_signature(b64) when is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, bin} -> {:ok, bin}
      :error -> {:error, :invalid_signature_encoding}
    end
  end

  defp find_verifying_key(body, signature, trust_pems) do
    keys =
      trust_pems
      |> Enum.flat_map(&public_keys_for_pem/1)

    case Enum.find(keys, &:public_key.verify(body, :sha256, signature, &1)) do
      nil -> {:error, :signature_verification_failed}
      key -> {:ok, key}
    end
  end

  # Walks the raw :public_key PEM entries rather than X509.from_pem/1
  # because X509 raises on harmless extras like an `EC PARAMETERS`
  # block; trust chains seen in the wild include them.
  defp public_keys_for_pem(pem) when is_binary(pem) do
    pem
    |> :public_key.pem_decode()
    |> Enum.flat_map(fn
      {:Certificate, der, :not_encrypted} ->
        cert = :public_key.pkix_decode_cert(der, :otp)
        [X509.Certificate.public_key(cert)]

      _ ->
        []
    end)
  end

  defp actual_sha256(bytes), do: bytes |> sha256() |> Base.encode16(case: :lower)
  defp sha256(bytes), do: :crypto.hash(:sha256, bytes)
  defp sha256_hex(bin), do: :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)
end
