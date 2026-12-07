defmodule SootDeviceProtocol.EnrollmentIdentityTest do
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.{Enrollment, Storage}
  alias SootDeviceProtocol.Storage.Memory

  test "client_identity/3 prefers explicit material, then the enrolled identity, else nothing" do
    {:ok, storage} = Memory.open()

    assert Enrollment.client_identity(storage, nil, nil) == []
    assert Enrollment.client_identity(storage, "C", "K") == [cert_pem: "C", key_pem: "K"]

    for {key, value} <- [
          operational_cert_pem: "OC",
          operational_key_pem: "OK",
          operational_chain_pem: "CH",
          device_id: "d",
          tenant_id: "t"
        ],
        do: Storage.put(storage, key, value)

    assert Enrollment.client_identity(storage, nil, nil) == [cert_pem: "OC", key_pem: "OK"]
    assert Enrollment.client_identity(storage, "C", nil) == [cert_pem: "OC", key_pem: "OK"]
    assert Enrollment.client_identity(storage, "C", "K") == [cert_pem: "C", key_pem: "K"]
  end
end
