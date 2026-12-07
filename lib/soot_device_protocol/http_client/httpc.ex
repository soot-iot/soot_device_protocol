defmodule SootDeviceProtocol.HTTPClient.HTTPC do
  @moduledoc """
  `:httpc`-backed implementation of `SootDeviceProtocol.HTTPClient`.

  For an `https` URL the TLS options come from `SootDeviceProtocol.TLS`:
  the server's chain is verified against `:trust_pems` and its
  certificate against the URL's host, and `:cert_pem` / `:key_pem` are
  presented as the client identity when given. An `https` request
  without trust certificates fails with `{:error, {:tls_options, _}}`.

  ## Connections and identity

  `:httpc` keeps connections alive and would reuse one for any later
  request to the same host and port, whatever certificate that request
  was meant to present. A TLS connection is therefore only ever reused
  by requests with the same client certificate and the same trust
  certificates: each such combination has an `:httpc` profile of its
  own, named after the `:profile` option (default
  `:soot_device_protocol_default`) and a hash of the certificates. A
  request made after enrollment, or after the stored certificate was
  replaced, opens a new connection as the new identity; connections of
  the old one are closed when they have been idle for 30 seconds and
  their profile is stopped after ten minutes
  (`SootDeviceProtocol.HTTPClient.HTTPC.Profiles`).
  """

  alias SootDeviceProtocol.HTTPClient.HTTPC.Profiles
  alias SootDeviceProtocol.TLS

  @behaviour SootDeviceProtocol.HTTPClient

  @impl true
  def request(method, url, headers, body, opts) do
    httpc_request = build_request(method, url, headers, body)
    request_options = [body_format: :binary]

    with {:ok, http_options} <- http_options(url, opts),
         profile = profile(http_options, opts),
         {:ok, {{_version, status, _reason}, resp_headers, resp_body}} <-
           httpc_request(method, httpc_request, http_options, request_options, profile) do
      normalized = Enum.map(resp_headers, fn {k, v} -> {to_string(k), to_string(v)} end)
      {:ok, {status, normalized, IO.iodata_to_binary(resp_body)}}
    end
  end

  defp httpc_request(method, request, http_options, request_options, profile) do
    :httpc.request(method, request, http_options, request_options, profile)
  catch
    # The profile was stopped under us; the caller retries as for any
    # other transport error.
    :exit, reason -> {:error, {:httpc_profile, reason}}
  end

  defp build_request(:get, url, headers, _body) do
    {String.to_charlist(url), to_httpc_headers(headers)}
  end

  defp build_request(:post, url, headers, body) do
    content_type =
      Enum.find_value(headers, ~c"application/octet-stream", fn {k, v} ->
        if String.downcase(k) == "content-type", do: String.to_charlist(v), else: nil
      end)

    {String.to_charlist(url), to_httpc_headers(headers), content_type, body}
  end

  defp to_httpc_headers(headers) do
    Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
  end

  defp http_options(url, opts) do
    timeout = Keyword.get(opts, :timeout, 15_000)
    base = [timeout: timeout, connect_timeout: timeout]

    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) ->
        {:ok, Keyword.put(base, :ssl, TLS.client_opts(host, opts))}

      _plain ->
        {:ok, base}
    end
  rescue
    error in ArgumentError -> {:error, {:tls_options, Exception.message(error)}}
  end

  # The profile is the connection pool: one per client certificate and
  # trust set, so a pooled connection always matches the request.
  defp profile(http_options, opts) do
    base = Keyword.get(opts, :profile, :soot_device_protocol_default)

    key =
      case Keyword.fetch(http_options, :ssl) do
        {:ok, ssl} -> TLS.connection_key(ssl)
        :error -> nil
      end

    Profiles.checkout(base, key)
  end
end
