defmodule SootDeviceProtocol.HTTPClient do
  @moduledoc """
  Behavior for the small HTTP client the device uses to:

    * `POST /enroll` with the bootstrap cert/key (mTLS).
    * `GET  /.well-known/soot/contract` and asset paths (mTLS, with the
      operational cert once enrolled).
    * `POST /ingest/<stream>` with telemetry batches (mTLS).

  The behavior is small so a target with a constrained HTTP stack —
  e.g. a Nerves device using `Mint.HTTP` directly, or a constrained
  device using `:httpc` — can plug in. The default
  `SootDeviceProtocol.HTTPClient.HTTPC` implementation uses Erlang's
  built-in `:httpc` so no Finch/Mint dependency is needed.

  ## SSL options

  Callers pass:

    * `:cert_pem` — PEM-encoded leaf cert presented at the TLS layer.
    * `:key_pem`  — PEM-encoded private key for that cert.
    * `:trust_pems` — list of CA PEMs to validate the server cert
      against.

  An implementation is expected to honor those options, to verify the
  server's chain against `:trust_pems` and its certificate against the
  URL's host name, and never to connect unverified
  (`SootDeviceProtocol.TLS.client_opts/2` builds such options for
  `:ssl`). An implementation that keeps connections alive must not
  reuse one for a request with a different `:cert_pem` (or different
  `:trust_pems`): a TLS connection keeps the client certificate it was
  opened with, whatever a later request passes.

  ## Response shape

  `{status, headers, body}` on success, where:

    * `status`  — integer.
    * `headers` — list of `{lower-case-name, value}` strings.
    * `body`    — raw response binary.
  """

  @type ssl_opts :: [
          cert_pem: String.t(),
          key_pem: String.t(),
          trust_pems: [String.t()]
        ]

  @type response :: {non_neg_integer(), [{String.t(), String.t()}], binary()}

  @callback request(
              method :: :get | :post,
              url :: String.t(),
              headers :: [{String.t(), String.t()}],
              body :: binary(),
              opts :: keyword()
            ) :: {:ok, response()} | {:error, term()}

  @doc """
  Convenience entry point. Pulls the implementation module from
  `opts[:client]`, defaulting to `SootDeviceProtocol.HTTPClient.HTTPC`.
  """
  @spec request(
          :get | :post,
          String.t(),
          [{String.t(), String.t()}],
          binary(),
          keyword()
        ) :: {:ok, response()} | {:error, term()}
  def request(method, url, headers \\ [], body \\ <<>>, opts \\ []) do
    {client, opts} = Keyword.pop(opts, :client, __MODULE__.HTTPC)
    client.request(method, url, headers, body, opts)
  end
end
