defmodule SootDeviceProtocol.Storage.LocalFreshVMTest do
  @moduledoc """
  A device reads what it stored before a restart in a VM that has not
  loaded every module yet (Nerves firmware runs in interactive mode).
  Values are decoded with `:safe`, which refuses atoms the VM does not
  know: the stored contract bundle used to be unreadable until
  something else had loaded `SootDeviceProtocol.Contract.Bundle`, so a
  restarted device started without its contract and, since the backend
  still served the same bundle, never applied one.
  """
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.Storage

  @tag :tmp_dir
  test "a stored contract bundle is read by a VM that has loaded nothing yet", %{tmp_dir: dir} do
    storage = Storage.Local.open!(dir)

    bundle = %Bundle{
      manifest: %{"version" => 1},
      fingerprint: "abc",
      assets: %{"broker.json" => "{}"}
    }

    :ok = Storage.put(storage, :contract_bundle, bundle)

    # No module of this library is named in the expression except the
    # storage itself.
    expression = """
    {:ok, value} = SootDeviceProtocol.Storage.Local.get(#{inspect(dir)}, :contract_bundle)
    IO.puts(value.fingerprint)
    """

    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    assert {output, 0} =
             System.cmd("elixir", paths ++ ["-e", expression], stderr_to_stdout: true)

    assert output =~ "abc"
  end
end
