defmodule SootDeviceProtocol.TLS do
  @moduledoc """
  The `:ssl` client options every outbound connection of the device uses,
  HTTP and MQTT alike.

  The server is always verified: its chain must lead to one of the
  `:trust_pems` certificates **and** its certificate must be issued for
  the host the device connects to (RFC 6125, with the `https` wildcard
  rules, through `:public_key.pkix_verify_hostname_match_fun/1`). A DNS
  name is also sent as SNI. When the device connects by IP address the
  certificate needs a matching `iPAddress` subject alternative name;
  there is no option to turn the check off.

  The client identity (`:cert_pem` / `:key_pem`) is passed to `:ssl` as
  DER in memory, so the private key never has to exist as a file.
  """

  @type option ::
          {:cert_pem, String.t() | nil}
          | {:key_pem, String.t() | nil}
          | {:trust_pems, [String.t()]}

  @doc """
  `:ssl` options for a client connection to `host`.

  Raises `ArgumentError` when `:trust_pems` holds no certificate (there
  would be nothing to verify the server against) or when a PEM does not
  decode.
  """
  @spec client_opts(String.t() | charlist(), [option()]) :: keyword()
  def client_opts(host, opts) do
    host = to_charlist(host)

    cacerts =
      opts |> Keyword.get(:trust_pems, []) |> List.wrap() |> Enum.flat_map(&decode_certs/1)

    if cacerts == [] do
      raise ArgumentError,
            "no trust certificates given for the TLS connection to #{host}; " <>
              "pass :trust_pems (the server is never accepted unverified)"
    end

    [
      verify: :verify_peer,
      cacerts: cacerts,
      depth: 5,
      server_name_indication: server_name(host),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ] ++ identity(Keyword.get(opts, :cert_pem), Keyword.get(opts, :key_pem))
  end

  @doc "The DER certificates in a PEM bundle, in order."
  @spec decode_certs(String.t()) :: [binary()]
  def decode_certs(pem) when is_binary(pem) do
    for {:Certificate, der, :not_encrypted} <- :public_key.pem_decode(pem), do: der
  end

  @doc "SHA-256 of a PEM certificate's DER, for telling two identities apart."
  @spec fingerprint(String.t()) :: binary()
  def fingerprint(cert_pem) when is_binary(cert_pem) do
    :crypto.hash(:sha256, cert_pem |> decode_certs() |> List.first() || cert_pem)
  end

  @doc """
  A hash of what makes two sets of `client_opts/2` different
  connections: the client certificate chain, the trust certificates and
  the server name. A pooled connection may only be reused by a request
  with the same key.
  """
  @spec connection_key(keyword()) :: binary()
  def connection_key(ssl_opts) do
    :crypto.hash(
      :sha256,
      :erlang.term_to_binary({
        Keyword.get(ssl_opts, :cert, []),
        ssl_opts |> Keyword.get(:cacerts, []) |> Enum.sort(),
        Keyword.get(ssl_opts, :server_name_indication)
      })
    )
  end

  # `:ssl` checks the certificate against the `server_name_indication`
  # value. For an IP literal it must be the address string: `:ssl` then
  # sends no SNI extension and matches iPAddress SANs.
  defp server_name(host), do: host

  defp identity(nil, _key_pem), do: []
  defp identity(_cert_pem, nil), do: []

  defp identity(cert_pem, key_pem) when is_binary(cert_pem) and is_binary(key_pem) do
    case decode_certs(cert_pem) do
      [] -> raise ArgumentError, "expected a PEM-encoded certificate"
      # leaf first, then any intermediates the PEM carries
      chain -> [cert: chain, key: decode_key!(key_pem)]
    end
  end

  defp decode_key!(pem) do
    pem
    |> :public_key.pem_decode()
    |> Enum.find_value(fn
      {type, der, :not_encrypted} when type in [:ECPrivateKey, :RSAPrivateKey, :PrivateKeyInfo] ->
        {type, der}

      _ ->
        nil
    end) || raise ArgumentError, "expected a PEM-encoded private key"
  end
end
