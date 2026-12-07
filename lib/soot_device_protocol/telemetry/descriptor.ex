defmodule SootDeviceProtocol.Telemetry.Descriptor do
  @moduledoc """
  Normalised form of a telemetry stream's schema descriptor.

  The backend publishes one descriptor per stream in the contract
  bundle (`streams/<name>.arrow_schema`, produced by
  `SootTelemetry.Schema.Fingerprint.descriptor/1`):

      {"name": "vibration", "tenant_scope": "per_tenant",
       "fields": [
         {"name": "ts", "type": "timestamp_us", "required": true,
          "dictionary": false, "server_set": false, "monotonic": false},
         ...]}

  `normalize/1` accepts that JSON-decoded map (string keys) or the same
  shape with atom keys and returns a list of fields with string names
  and atom types, in declaration order. Everything on the device that
  needs the schema (the Arrow encoder, the batch window builder) works
  from this list.
  """

  @types ~w(int8 int16 int32 int64 uint8 uint16 uint32 uint64 float32 float64
            bool string binary timestamp_us timestamp_ms timestamp_s date32)a

  @type field_type ::
          :int8
          | :int16
          | :int32
          | :int64
          | :uint8
          | :uint16
          | :uint32
          | :uint64
          | :float32
          | :float64
          | :bool
          | :string
          | :binary
          | :timestamp_us
          | :timestamp_ms
          | :timestamp_s
          | :date32

  @type field :: %{
          name: String.t(),
          type: field_type(),
          required: boolean(),
          dictionary: boolean(),
          server_set: boolean(),
          monotonic: boolean()
        }

  @type t :: [field()]

  @doc "Every field type the backend's stream DSL allows."
  @spec types() :: [field_type()]
  def types, do: @types

  @doc """
  Normalise a descriptor map (or a bare field list) into `t:t/0`.

  Returns `{:error, reason}` for a descriptor without fields, a field
  without a name, an unknown type or a duplicate field name.
  """
  @spec normalize(map() | list()) :: {:ok, t()} | {:error, term()}
  def normalize(%{"fields" => fields}) when is_list(fields), do: normalize(fields)
  def normalize(%{fields: fields}) when is_list(fields), do: normalize(fields)

  def normalize([_ | _] = fields) do
    result =
      Enum.reduce_while(fields, {:ok, []}, fn raw, {:ok, acc} ->
        case normalize_field(raw) do
          {:ok, field} -> {:cont, {:ok, [field | acc]}}
          {:error, _} = err -> {:halt, err}
        end
      end)

    with {:ok, reversed} <- result do
      fields = Enum.reverse(reversed)
      names = Enum.map(fields, & &1.name)

      case names -- Enum.uniq(names) do
        [] -> {:ok, fields}
        [dup | _] -> {:error, {:duplicate_field, dup}}
      end
    end
  end

  def normalize(_other), do: {:error, :invalid_descriptor}

  @doc "Fields the device fills in: everything that is not `server_set`."
  @spec client_fields(t()) :: t()
  def client_fields(fields), do: Enum.reject(fields, & &1.server_set)

  @doc "Name of the `monotonic` field the row sequence is written to, if any."
  @spec monotonic_field(t()) :: String.t() | nil
  def monotonic_field(fields) do
    Enum.find_value(client_fields(fields), fn f -> f.monotonic && f.name end)
  end

  @doc """
  Name of the field a row's timestamp is written to when none is
  configured: the first client-side `timestamp_*` field.
  """
  @spec default_timestamp_field(t()) :: String.t() | nil
  def default_timestamp_field(fields) do
    Enum.find_value(client_fields(fields), fn f -> timestamp?(f.type) && f.name end)
  end

  @doc "Is `type` one of the timestamp types?"
  @spec timestamp?(field_type()) :: boolean()
  def timestamp?(type), do: type in [:timestamp_us, :timestamp_ms, :timestamp_s]

  defp normalize_field(raw) when is_map(raw) do
    with {:ok, name} <- field_name(get(raw, :name)),
         {:ok, type} <- field_type(name, get(raw, :type)) do
      {:ok,
       %{
         name: name,
         type: type,
         required: get(raw, :required) == true,
         dictionary: get(raw, :dictionary) == true,
         server_set: get(raw, :server_set) == true,
         monotonic: get(raw, :monotonic) == true
       }}
    end
  end

  defp normalize_field(raw), do: {:error, {:invalid_field, raw}}

  defp get(raw, key) do
    case raw do
      %{^key => value} -> value
      _ -> Map.get(raw, Atom.to_string(key))
    end
  end

  defp field_name(name) when is_binary(name) and name != "", do: {:ok, name}
  defp field_name(name) when is_atom(name) and not is_nil(name), do: {:ok, Atom.to_string(name)}
  defp field_name(name), do: {:error, {:invalid_field_name, name}}

  defp field_type(_name, type) when type in @types, do: {:ok, type}

  defp field_type(name, type) when is_binary(type) do
    case Enum.find(@types, &(Atom.to_string(&1) == type)) do
      nil -> {:error, {:unknown_field_type, name, type}}
      atom -> {:ok, atom}
    end
  end

  defp field_type(name, type), do: {:error, {:unknown_field_type, name, type}}
end
