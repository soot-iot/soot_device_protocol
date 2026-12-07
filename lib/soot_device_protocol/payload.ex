defmodule SootDeviceProtocol.Payload do
  @moduledoc """
  Encode and decode MQTT message bodies in the formats a contract bundle
  declares (`payload_format` / `reply_format`). The same table as the
  backend's `AshMqtt.Payload`:

  | format       | Elixir side                                       | content type                          |
  |--------------|---------------------------------------------------|---------------------------------------|
  | `:json`      | anything `Jason` encodes; decodes to string keys  | `application/json`                    |
  | `:cbor`      | anything `CBOR` encodes                           | `application/cbor`                    |
  | `:arrow_ipc` | `%{schema: schema, batches: [batch]}` (IPC stream) | `application/vnd.apache.arrow.stream` |
  | `:opaque`    | a binary, passed through untouched                | none                                  |
  | `:empty`     | `nil`; the body is zero bytes                     | none                                  |

  `:cbor` needs `{:cbor, "~> 1.0"}` in the application's deps. Without
  it `supported?(:cbor)` is `false`, and a command, action or shadow
  that declares the format is not set up (an error is logged when the
  contract is applied).
  """

  @compile {:no_warn_undefined, [CBOR]}

  @type format :: :json | :cbor | :arrow_ipc | :opaque | :empty

  @formats %{
    "json" => :json,
    "cbor" => :cbor,
    "arrow_ipc" => :arrow_ipc,
    "opaque" => :opaque,
    "empty" => :empty
  }

  @doc "The format a bundle names, as an atom. `nil` stays `nil`."
  @spec parse(String.t() | atom() | nil) :: {:ok, format() | nil} | :error
  def parse(nil), do: {:ok, nil}
  def parse(name) when is_binary(name), do: Map.fetch(@formats, name)

  def parse(name) when is_atom(name) do
    if name in Map.values(@formats), do: {:ok, name}, else: :error
  end

  @doc "Whether this build can encode and decode `format`."
  @spec supported?(format()) :: boolean()
  def supported?(:cbor), do: Code.ensure_loaded?(CBOR)
  def supported?(format) when format in [:json, :arrow_ipc, :opaque, :empty], do: true
  def supported?(_other), do: false

  @doc "The MQTT 5 content type published with a format, if it has one."
  @spec content_type(format()) :: String.t() | nil
  def content_type(:json), do: "application/json"
  def content_type(:cbor), do: "application/cbor"
  def content_type(:arrow_ipc), do: "application/vnd.apache.arrow.stream"
  def content_type(_other), do: nil

  @doc "Encode a term to a message body."
  @spec encode(format(), term()) :: {:ok, binary()} | {:error, term()}
  def encode(:json, term) do
    case Jason.encode(term) do
      {:ok, body} -> {:ok, body}
      {:error, error} -> {:error, {:invalid_payload, Exception.message(error)}}
    end
  end

  def encode(:cbor, term) do
    if supported?(:cbor),
      do: {:ok, CBOR.encode(term)},
      else: {:error, {:missing_dependency, :cbor}}
  rescue
    error -> {:error, {:invalid_payload, Exception.message(error)}}
  end

  def encode(:arrow_ipc, %{schema: schema, batches: batches}) when is_list(batches) do
    {:ok, IO.iodata_to_binary(Arrow.Ipc.Stream.encode(schema, batches))}
  rescue
    error -> {:error, {:invalid_payload, Exception.message(error)}}
  end

  def encode(:arrow_ipc, _other),
    do: {:error, {:invalid_payload, "expected %{schema: schema, batches: [batch]}"}}

  def encode(:opaque, body) when is_binary(body), do: {:ok, body}
  def encode(:opaque, _other), do: {:error, {:invalid_payload, "expected a binary"}}

  def encode(:empty, empty) when empty in [nil, ""], do: {:ok, ""}
  def encode(:empty, _other), do: {:error, {:invalid_payload, "expected no payload (nil)"}}

  @doc "Decode a message body."
  @spec decode(format(), binary()) :: {:ok, term()} | {:error, term()}
  def decode(:json, body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, term} -> {:ok, term}
      {:error, error} -> {:error, {:invalid_payload, Exception.message(error)}}
    end
  end

  def decode(:cbor, body) when is_binary(body) do
    if supported?(:cbor) do
      case CBOR.decode(body) do
        {:ok, term, ""} -> {:ok, term}
        {:ok, _term, _rest} -> {:error, {:invalid_payload, "trailing bytes after CBOR item"}}
        {:error, reason} -> {:error, {:invalid_payload, inspect(reason)}}
      end
    else
      {:error, {:missing_dependency, :cbor}}
    end
  rescue
    error -> {:error, {:invalid_payload, Exception.message(error)}}
  end

  def decode(:arrow_ipc, body) when is_binary(body) do
    case Arrow.Ipc.Stream.decode(body) do
      {:ok, %{schema: _, batches: _} = stream} -> {:ok, stream}
      {:error, error} -> {:error, {:invalid_payload, Exception.message(error)}}
    end
  rescue
    error -> {:error, {:invalid_payload, Exception.message(error)}}
  end

  def decode(:opaque, body) when is_binary(body), do: {:ok, body}
  def decode(:empty, ""), do: {:ok, nil}

  def decode(:empty, body) when is_binary(body),
    do: {:error, {:invalid_payload, "expected an empty body"}}
end
