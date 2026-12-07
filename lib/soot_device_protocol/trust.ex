defmodule SootDeviceProtocol.Trust do
  @moduledoc """
  The certificate authorities the device trusts, for verifying contract
  bundles and for TLS (HTTP and MQTT).

  There are two sets:

    * the **bootstrap anchors**: the `:trust_pems` a component is
      started with, normally a file in the firmware image. They are
      always trusted. Nothing received over the network can remove
      them.
    * the **learned anchors**: the CA certificates in
      `pki/trust_chain.pem` of the contract bundle the device last
      verified, kept in storage.

  `pems/2` is the union, and that is what bundle signatures and server
  certificates are checked against.

  ## The rule

  A bundle is verified against the union as it stands *before* the
  bundle is looked at. Only when that succeeds does its trust chain
  replace the learned set (`learn/2`). So:

    * a bundle signed by an authority the device does not already trust
      is rejected, and its trust chain is never read;
    * a trusted authority can introduce a new one (CA rotation): publish
      a bundle, signed by the old CA, that lists both; devices that
      fetched it accept bundles and servers of the new CA from then on;
    * an authority that later bundles stop listing drops out of the
      learned set, but a bootstrap anchor stays trusted whatever a
      bundle says.

  A device that was offline for the whole overlap, and so never saw a
  bundle signed by a CA it trusts that lists the new one, cannot follow
  the rotation; keep the old CA signing until the fleet has caught up,
  or ship firmware with the new anchor.

  Only CA certificates (basic constraints `CA:TRUE`) are learned.

  ## Revocation

  Certificate revocation is not checked: `pki/crl_url.txt` is exposed
  as `SootDeviceProtocol.Contract.Bundle.crl_urls/1` but no CRL is
  fetched. A compromised server key is dealt with by rotating the CA
  that issued it out of the bundle's trust chain, which works for
  learned anchors only; a bootstrap anchor can only be withdrawn with
  new firmware.
  """

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.Storage

  @key :contract_trust_pems

  @doc "Bootstrap anchors followed by the learned ones, as PEM strings."
  @spec pems(Storage.binding() | nil, [String.t()]) :: [String.t()]
  def pems(storage, static) when is_list(static), do: static ++ learned(storage)

  @doc "The learned anchors in `storage`, one PEM string per certificate."
  @spec learned(Storage.binding() | nil) :: [String.t()]
  def learned(nil), do: []

  def learned(storage) do
    case Storage.get(storage, @key) do
      {:ok, pems} when is_list(pems) -> Enum.filter(pems, &is_binary/1)
      _ -> []
    end
  end

  @doc """
  Replace the learned anchors with the CA certificates of `bundle`'s
  trust chain. Call it only with a bundle that has just been verified
  against `pems/2`. A bundle without a trust chain leaves the learned
  set as it is.
  """
  @spec learn(Storage.binding(), Bundle.t()) :: :ok | {:error, term()}
  def learn(storage, %Bundle{} = bundle) do
    case Bundle.trust_chain(bundle) do
      nil -> :ok
      pem -> Storage.put(storage, @key, ca_certificates(pem))
    end
  end

  @doc "The CA certificates in a PEM bundle, each as its own PEM string."
  @spec ca_certificates(String.t()) :: [String.t()]
  def ca_certificates(pem) when is_binary(pem) do
    for {:Certificate, der, :not_encrypted} = entry <- :public_key.pem_decode(pem),
        ca?(der) do
      :public_key.pem_encode([entry])
    end
  end

  defp ca?(der) do
    cert = X509.Certificate.from_der!(der)

    case X509.Certificate.extension(cert, :basic_constraints) do
      {:Extension, _oid, _critical, {:BasicConstraints, true, _path_len}} -> true
      _ -> false
    end
  rescue
    _ -> false
  end
end
