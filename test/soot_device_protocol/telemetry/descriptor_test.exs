defmodule SootDeviceProtocol.Telemetry.DescriptorTest do
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.Telemetry.Descriptor

  @json """
  {"name": "vibration", "tenant_scope": "per_tenant", "fields": [
    {"name": "ts", "type": "timestamp_us", "required": true, "dictionary": false, "server_set": false, "monotonic": false},
    {"name": "ingest_ts", "type": "timestamp_us", "required": false, "dictionary": false, "server_set": true, "monotonic": false},
    {"name": "device_id", "type": "string", "required": false, "dictionary": true, "server_set": false, "monotonic": false},
    {"name": "sequence", "type": "uint64", "required": false, "dictionary": false, "server_set": false, "monotonic": true}
  ]}
  """

  test "normalises the bundle's JSON descriptor" do
    assert {:ok, [ts, ingest, device_id, sequence] = fields} =
             Descriptor.normalize(Jason.decode!(@json))

    assert ts == %{
             name: "ts",
             type: :timestamp_us,
             required: true,
             dictionary: false,
             server_set: false,
             monotonic: false
           }

    assert ingest.server_set
    assert device_id.dictionary
    assert sequence.monotonic

    assert Enum.map(Descriptor.client_fields(fields), & &1.name) == [
             "ts",
             "device_id",
             "sequence"
           ]

    assert Descriptor.monotonic_field(fields) == "sequence"
    assert Descriptor.default_timestamp_field(fields) == "ts"
  end

  test "accepts atom keys, atom types and missing flags, and is idempotent" do
    assert {:ok, [%{name: "x", type: :float32, required: false, server_set: false}] = fields} =
             Descriptor.normalize(%{fields: [%{name: :x, type: :float32}]})

    assert Descriptor.normalize(fields) == {:ok, fields}
    assert Descriptor.default_timestamp_field(fields) == nil
    assert Descriptor.monotonic_field(fields) == nil
  end

  test "rejects unusable descriptors" do
    assert {:error, :invalid_descriptor} = Descriptor.normalize(%{})
    assert {:error, :invalid_descriptor} = Descriptor.normalize(%{"fields" => []})
    assert {:error, {:invalid_field, 1}} = Descriptor.normalize([1])
    assert {:error, {:invalid_field_name, nil}} = Descriptor.normalize([%{"type" => "int8"}])

    assert {:error, {:unknown_field_type, "x", "int128"}} =
             Descriptor.normalize([%{"name" => "x", "type" => "int128"}])

    assert {:error, {:duplicate_field, "x"}} =
             Descriptor.normalize([%{name: "x", type: :int8}, %{name: :x, type: :int8}])
  end
end
