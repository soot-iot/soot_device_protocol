defmodule SootDeviceProtocol.HTTPClient.HTTPC.Profiles do
  @moduledoc """
  The `:httpc` profiles behind `SootDeviceProtocol.HTTPClient.HTTPC`.

  `:httpc` keeps connections alive per profile and picks a pooled
  connection by scheme, host and port alone. The TLS options of a
  request (the client certificate above all) only take effect when a
  connection is opened, so two requests with different TLS options must
  never share a profile. This process hands out one profile per
  `{base profile, TLS options}` pair and stops those that have not been
  used for a while.

  It is started by the `:soot_device_protocol` application.
  """

  use GenServer

  @idle_ms 10 * 60_000
  @sweep_ms 60_000
  # An idle connection is closed after this long (`:httpc` default: 2 min).
  @keep_alive_ms 30_000

  @doc false
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  The running `:httpc` profile for requests of `base` whose TLS options
  hash to `key` (`nil` for a request without TLS).
  """
  @spec checkout(atom(), binary() | nil) :: atom()
  def checkout(base, key) when is_atom(base) do
    GenServer.call(__MODULE__, {:checkout, base, key})
  catch
    # The application is not running (a script that loaded the code
    # without starting it): still one profile per key, just never swept.
    :exit, {:noproc, _} -> start_profile(profile_name(base, key))
  end

  @doc "The profiles currently running for `base`."
  @spec profiles(atom()) :: [atom()]
  def profiles(base) do
    GenServer.call(__MODULE__, {:profiles, base})
  end

  @doc """
  Stop every profile not used for `idle_ms` milliseconds, closing its
  connections; with `base`, only the profiles of that base. Runs by
  itself once a minute with a ten minute limit. `sweep(0, base)` closes
  every connection of `base` now; do not call it while a request on
  that base is in flight.
  """
  @spec sweep(non_neg_integer(), atom() | nil) :: :ok
  def sweep(idle_ms \\ @idle_ms, base \\ nil),
    do: GenServer.call(__MODULE__, {:sweep, idle_ms, base})

  # ─── GenServer ──────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    Process.send_after(self(), :sweep, @sweep_ms)
    # %{profile => {base, last used, monotonic ms}}
    {:ok, %{}}
  end

  @impl true
  def handle_call({:checkout, base, key}, _from, profiles) do
    profile = profile_name(base, key)
    start_profile(profile)
    {:reply, profile, Map.put(profiles, profile, {base, now()})}
  end

  def handle_call({:profiles, base}, _from, profiles) do
    {:reply, for({profile, {^base, _used}} <- profiles, do: profile), profiles}
  end

  def handle_call({:sweep, idle_ms, base}, _from, profiles) do
    {:reply, :ok, do_sweep(profiles, idle_ms, base)}
  end

  @impl true
  def handle_info(:sweep, profiles) do
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, do_sweep(profiles, @idle_ms, nil)}
  end

  def handle_info(_other, profiles), do: {:noreply, profiles}

  defp do_sweep(profiles, idle_ms, only) do
    limit = now() - idle_ms

    Map.filter(profiles, fn {profile, {base, used}} ->
      if used <= limit and only in [nil, base] do
        _ = :inets.stop(:httpc, profile)
        false
      else
        true
      end
    end)
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp profile_name(base, nil), do: base

  # `:httpc` profiles are atoms. One per identity and trust set this VM
  # ever connects with: a handful over a device's uptime, none of them
  # chosen by a peer.
  defp profile_name(base, key) when is_binary(key) do
    suffix = key |> binary_part(0, 8) |> Base.encode16(case: :lower)
    String.to_atom(Atom.to_string(base) <> "_" <> suffix)
  end

  defp start_profile(profile) do
    case :inets.start(:httpc, profile: profile) do
      {:ok, _pid} ->
        :ok = :httpc.set_options([keep_alive_timeout: @keep_alive_ms], profile)
        profile

      {:error, {:already_started, _pid}} ->
        profile
    end
  end
end
