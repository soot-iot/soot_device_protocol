defmodule SootDeviceProtocol.Storage.LocalSyncTest do
  # The rest of the suite runs with `storage_sync: false` (see
  # test_helper.exs); this is the path a device takes.
  use ExUnit.Case, async: false

  alias SootDeviceProtocol.Storage

  setup do
    Application.put_env(:soot_device_protocol, :storage_sync, true)
    on_exit(fn -> Application.put_env(:soot_device_protocol, :storage_sync, false) end)
  end

  @tag :tmp_dir
  test "put/3 with syncing stores, replaces and leaves no temporary file", %{tmp_dir: dir} do
    storage = Storage.Local.open!(dir)

    assert :ok = Storage.put(storage, :identity, %{device_id: "d-1"})
    assert {:ok, %{device_id: "d-1"}} = Storage.get(storage, :identity)

    assert :ok = Storage.put(storage, :identity, %{device_id: "d-2"})
    assert {:ok, %{device_id: "d-2"}} = Storage.get(storage, :identity)

    assert [_one_file] = File.ls!(dir)
  end
end
