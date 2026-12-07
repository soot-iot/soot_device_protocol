defmodule SootDeviceProtocol.Identity do
  @moduledoc """
  Who the device is to the backend: a `device_id` and a `tenant_id`,
  both lower-case UUID strings assigned by the backend.

  The two values fill the `:device_id` and `:tenant_id` placeholders of
  every topic in the contract bundle, and they are what the device
  connects to the MQTT broker with (client id = device id, username =
  tenant id). The broker checks that pair against the operational
  certificate, so they are not the device's to choose.

  Enrollment stores them (`SootDeviceProtocol.Enrollment`). They can
  also be read back from the operational certificate, which is how a
  device enrolled by an earlier version of this library, which stored
  no tenant id, finds them:

    * the URI subject alternative name
      `urn:soot:tenant:<tenant_id>:device:<device_id>`, or
    * the subject `/O=<tenant_id>/CN=<device_id>`, when both are UUIDs.
  """

  @prefix "urn:soot:tenant:"
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  @type t :: %{tenant_id: String.t(), device_id: String.t()}

  @doc "The identity URI an operational certificate carries as a subject alternative name."
  @spec uri(String.t(), String.t()) :: String.t()
  def uri(tenant_id, device_id) when is_binary(tenant_id) and is_binary(device_id),
    do: @prefix <> tenant_id <> ":device:" <> device_id

  @doc """
  The inverse of `uri/2`.

      iex> SootDeviceProtocol.Identity.parse_uri("urn:soot:tenant:t1:device:d1")
      {:ok, %{tenant_id: "t1", device_id: "d1"}}

      iex> SootDeviceProtocol.Identity.parse_uri("urn:other")
      :error
  """
  @spec parse_uri(String.t()) :: {:ok, t()} | :error
  def parse_uri(@prefix <> rest) do
    case String.split(rest, ":device:") do
      [tenant_id, device_id] when tenant_id != "" and device_id != "" ->
        {:ok, %{tenant_id: normalize(tenant_id), device_id: normalize(device_id)}}

      _ ->
        :error
    end
  end

  def parse_uri(_other), do: :error

  @doc """
  The identity a PEM-encoded operational certificate names, from its
  identity URI or, failing that, from a `/O=<uuid>/CN=<uuid>` subject.
  """
  @spec from_certificate(String.t()) :: {:ok, t()} | :error
  def from_certificate(cert_pem) when is_binary(cert_pem) do
    case X509.Certificate.from_pem(cert_pem) do
      {:ok, cert} ->
        with :error <- from_san(cert), do: from_subject(cert)

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  @doc "Identifiers are compared and sent in lower case."
  @spec normalize(String.t()) :: String.t()
  def normalize(id) when is_binary(id), do: String.downcase(id)

  defp from_san(cert) do
    case X509.Certificate.extension(cert, :subject_alt_name) do
      {:Extension, _oid, _critical, names} when is_list(names) ->
        Enum.find_value(names, :error, &identity_name/1)

      _ ->
        :error
    end
  end

  defp identity_name({:uniformResourceIdentifier, uri}) do
    with :error <- parse_uri(to_string(uri)), do: nil
  end

  defp identity_name(_other), do: nil

  defp from_subject(cert) do
    subject = X509.Certificate.subject(cert)

    with [tenant_id] <- X509.RDNSequence.get_attr(subject, :organizationName),
         [device_id] <- X509.RDNSequence.get_attr(subject, :commonName),
         tenant_id = normalize(tenant_id),
         device_id = normalize(device_id),
         true <- tenant_id =~ @uuid and device_id =~ @uuid do
      {:ok, %{tenant_id: tenant_id, device_id: device_id}}
    else
      _ -> :error
    end
  end
end
