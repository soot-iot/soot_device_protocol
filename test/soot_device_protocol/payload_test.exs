defmodule SootDeviceProtocol.PayloadTest do
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.Payload

  test "parse/1 knows the five formats of the bundle" do
    for name <- ~w(json cbor arrow_ipc opaque empty) do
      assert {:ok, format} = Payload.parse(name)
      assert Atom.to_string(format) == name
      assert {:ok, ^format} = Payload.parse(format)
    end

    assert {:ok, nil} = Payload.parse(nil)
    assert :error = Payload.parse("protobuf")
    assert :error = Payload.parse(:protobuf)
  end

  test "json" do
    assert {:ok, body} = Payload.encode(:json, %{a: 1})
    assert {:ok, %{"a" => 1}} = Payload.decode(:json, body)
    assert {:error, {:invalid_payload, _}} = Payload.decode(:json, "{")
    assert {:error, {:invalid_payload, _}} = Payload.encode(:json, {:not, :json})
    assert Payload.content_type(:json) == "application/json"
  end

  test "cbor (the optional dependency is present in this project)" do
    assert Payload.supported?(:cbor)
    assert {:ok, body} = Payload.encode(:cbor, %{"a" => [1, 2.5, "x"]})
    assert {:ok, %{"a" => [1, 2.5, "x"]}} = Payload.decode(:cbor, body)
    assert {:error, {:invalid_payload, _}} = Payload.decode(:cbor, body <> "x")
    assert Payload.content_type(:cbor) == "application/cbor"
  end

  test "opaque and empty" do
    assert {:ok, <<0, 1>>} = Payload.encode(:opaque, <<0, 1>>)
    assert {:ok, <<0, 1>>} = Payload.decode(:opaque, <<0, 1>>)
    assert {:error, {:invalid_payload, _}} = Payload.encode(:opaque, %{})

    assert {:ok, ""} = Payload.encode(:empty, nil)
    assert {:ok, nil} = Payload.decode(:empty, "")
    assert {:error, {:invalid_payload, _}} = Payload.decode(:empty, "x")
    assert {:error, {:invalid_payload, _}} = Payload.encode(:empty, "x")
    assert Payload.content_type(:opaque) == nil
  end

  test "arrow_ipc round-trips an IPC stream" do
    {:ok, %{body: body}} =
      SootDeviceProtocol.Telemetry.Encoder.Arrow.encode(
        %{"name" => "s", "fields" => [%{"name" => "v", "type" => "int64", "required" => true}]},
        [{1, %{"v" => 7}}]
      )

    assert {:ok, %{schema: schema, batches: batches}} = Payload.decode(:arrow_ipc, body)
    assert {:ok, again} = Payload.encode(:arrow_ipc, %{schema: schema, batches: batches})
    assert {:ok, %{batches: ^batches}} = Payload.decode(:arrow_ipc, again)

    assert {:error, {:invalid_payload, _}} = Payload.decode(:arrow_ipc, "nope")
    assert {:error, {:invalid_payload, _}} = Payload.encode(:arrow_ipc, %{})
  end

  test "an unknown format is not supported" do
    refute Payload.supported?({:unknown, "protobuf"})
    refute Payload.supported?(nil)
  end
end
