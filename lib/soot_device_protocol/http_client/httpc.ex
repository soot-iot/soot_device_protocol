defmodule SootDeviceProtocol.HTTPClient.HTTPC do
  @moduledoc """
  `:httpc`-backed implementation of `SootDeviceProtocol.HTTPClient`.

  Requests go through a dedicated `:httpc` profile (`:profile` option).
  For an `https` URL the TLS options come from `SootDeviceProtocol.TLS`:
  the server's chain is verified against `:trust_pems` and its
  certificate against the URL's host, and `:cert_pem` / `:key_pem` are
  presented as the client identity when given. An `https` request
  without trust certificates fails with `{:error, {:tls_options, _}}`.
  """

  alias SootDeviceProtocol.TLS

  @behaviour SootDeviceProtocol.HTTPClient

  @impl true
  def request(method, url, headers, body, opts) do
    profile = ensure_profile(opts)

    httpc_request = build_request(method, url, headers, body)
    request_options = [body_format: :binary]

    with {:ok, http_options} <- http_options(url, opts),
         {:ok, {{_version, status, _reason}, resp_headers, resp_body}} <-
           :httpc.request(method, httpc_request, http_options, request_options, profile) do
      normalized = Enum.map(resp_headers, fn {k, v} -> {to_string(k), to_string(v)} end)
      {:ok, {status, normalized, IO.iodata_to_binary(resp_body)}}
    end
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

  defp ensure_profile(opts) do
    profile = Keyword.get(opts, :profile, :soot_device_protocol_default)

    case :inets.start(:httpc, profile: profile) do
      {:ok, _pid} -> profile
      {:error, {:already_started, _pid}} -> profile
    end
  end
end
