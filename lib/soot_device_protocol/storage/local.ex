defmodule SootDeviceProtocol.Storage.Local do
  @moduledoc """
  File-system-backed `SootDeviceProtocol.Storage`. Each key becomes a
  file under the configured root directory; the value is the file's
  binary content (encoded as a versioned `:erlang.term_to_binary/1`
  blob).

  Keys are atoms or short strings; arbitrary terms are accepted but the
  on-disk file name uses a SHA-256 of the canonical term encoding to
  avoid filename collisions.

  Atomic writes go through a sibling `*.tmp` file followed by a rename,
  so a crash mid-write never leaves a half-written value, and the file
  is synced to the disk before `put/3` returns, so a value survives a
  power cut right after it was stored (`config :soot_device_protocol,
  storage_sync: false` turns the syncing off, for test suites).

  Values are read back with `:erlang.binary_to_term(bin, [:safe])`: a
  value may hold the atoms of this library's modules and structs (they
  are loaded if need be) and otherwise only atoms the reading code
  itself names.
  """

  @behaviour SootDeviceProtocol.Storage

  @spec open(Path.t()) :: {:ok, SootDeviceProtocol.Storage.binding()} | {:error, term()}
  def open(root) do
    case File.mkdir_p(root) do
      :ok -> {:ok, {__MODULE__, root}}
      {:error, _} = err -> err
    end
  end

  @spec open!(Path.t()) :: SootDeviceProtocol.Storage.binding()
  def open!(root) do
    case open(root) do
      {:ok, binding} -> binding
      {:error, reason} -> raise "could not open storage root #{inspect(root)}: #{inspect(reason)}"
    end
  end

  @impl true
  def get(root, key) do
    path = path_for(root, key)

    case File.read(path) do
      {:ok, bin} ->
        decode(bin)

      {:error, :enoent} ->
        :error

      {:error, _} ->
        :error
    end
  end

  # Values are decoded with `:safe`, which refuses atoms the VM does not
  # know yet. Firmware runs in interactive mode, where a module (and the
  # atoms of its structs) is only loaded on first use: right after boot
  # a value stored before the restart, the contract bundle for one, can
  # name atoms nothing has loaded yet. So a value that does not decode
  # is tried once more with every module of this library loaded.
  defp decode(bin) do
    {:ok, :erlang.binary_to_term(bin, [:safe])}
  rescue
    ArgumentError ->
      load_library()

      try do
        {:ok, :erlang.binary_to_term(bin, [:safe])}
      rescue
        ArgumentError -> :error
      end
  end

  defp load_library do
    case :application.get_key(:soot_device_protocol, :modules) do
      {:ok, modules} -> _ = :code.ensure_modules_loaded(modules)
      :undefined -> _ = Code.ensure_loaded(SootDeviceProtocol.Contract.Bundle)
    end

    :ok
  end

  @impl true
  def put(root, key, value) do
    path = path_for(root, key)
    tmp = path <> ".tmp"
    bin = :erlang.term_to_binary(value)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- write_synced(tmp, bin),
         :ok <- File.rename(tmp, path) do
      sync(path)
    else
      {:error, _} = err -> err
    end
  end

  # The value is on the disk when `put/3` returns, not in the page
  # cache: a device that loses power a few seconds after it enrolled
  # must find its identity when it comes back, because its enrollment
  # token is used up. The file is synced before the rename (so the name
  # never points at a half-written value) and again after it, which
  # makes ext4 and f2fs commit the rename as well.
  #
  # `config :soot_device_protocol, storage_sync: false` leaves the
  # syncing out. That is for test suites, which write to a temporary
  # directory hundreds of times; a device keeps the default.
  defp write_synced(path, bin) do
    with {:ok, fd} <- :file.open(path, [:write, :raw, :binary]) do
      result = write_and_sync(fd, bin)
      _ = :file.close(fd)
      result
    end
  end

  defp write_and_sync(fd, bin) do
    with :ok <- :file.write(fd, bin) do
      if sync?(), do: :file.sync(fd), else: :ok
    end
  end

  defp sync(path) do
    if sync?() do
      case :file.open(path, [:read, :raw]) do
        {:ok, fd} ->
          _ = :file.sync(fd)
          _ = :file.close(fd)
          :ok

        {:error, _} = err ->
          err
      end
    else
      :ok
    end
  end

  defp sync?, do: Application.get_env(:soot_device_protocol, :storage_sync, true)

  @impl true
  def delete(root, key) do
    path = path_for(root, key)

    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, _} = err -> err
    end
  end

  @impl true
  def list(root) do
    case File.ls(root) do
      {:ok, entries} ->
        keys =
          entries
          |> Enum.reject(&String.ends_with?(&1, ".tmp"))
          |> Enum.map(&decode_key/1)
          |> Enum.reject(&is_nil/1)

        {:ok, keys}

      {:error, _} = err ->
        err
    end
  end

  defp path_for(root, key), do: Path.join(root, encode_key(key))

  # Atoms and short ASCII strings get a stable, human-readable filename;
  # anything else gets a sha256 hexdigest. The "k:" / "h:" prefix is
  # what `decode_key/1` uses to round-trip atom keys back from listings.
  defp encode_key(key) when is_atom(key), do: "k:" <> Atom.to_string(key)

  defp encode_key(key) when is_binary(key) do
    if String.match?(key, ~r/\A[A-Za-z0-9._-]{1,128}\z/) do
      "k:" <> key
    else
      hash_key(key)
    end
  end

  defp encode_key(key), do: hash_key(key)

  defp hash_key(key) do
    "h:" <> Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(key)), case: :lower)
  end

  defp decode_key("k:" <> rest) do
    case rest do
      "" -> nil
      v -> v
    end
  end

  # Hashed keys can't be reversed; surface them as the encoded form so
  # callers can still iterate / delete by exact match.
  defp decode_key("h:" <> _ = full), do: full
  defp decode_key(_), do: nil
end
