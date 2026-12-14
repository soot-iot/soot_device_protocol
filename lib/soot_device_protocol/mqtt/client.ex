defmodule SootDeviceProtocol.MQTT.Client do
  @moduledoc """
  Device-side MQTT client. A GenServer that owns a transport connection,
  keeps it up, and routes inbound messages to subscribed handlers.

  The transport is pluggable: `SootDeviceProtocol.MQTT.Transport.EMQTT`
  (the default) talks to a broker; `SootDeviceProtocol.MQTT.Transport.Test`
  is the in-memory one for tests.

  ## Connection lifecycle

  The client connects when it starts. If that fails (broker unreachable,
  device not enrolled yet, no contract bundle that names the broker yet)
  it still starts, and retries with capped exponential backoff with full
  jitter (`SootDeviceProtocol.Backoff`). That it is waiting for
  enrollment or for a broker address is logged once, not per attempt.
  When an established connection is lost it reconnects the same way.

  Subscriptions belong to the client, not to a connection: `subscribe/4`
  records the filter and handler, and every (re)connect subscribes all
  recorded filters again. `subscribe/4` therefore succeeds while
  disconnected. `publish/4` does not queue: while disconnected it
  returns `{:error, :not_connected}`.

  Processes that need to act on a reconnect (the shadow publishes its
  reported state again) call `watch/2` and receive
  `{:soot_mqtt, client_pid, :connected | :disconnected}`.

  A transport may report that its connection is stale
  (`c:SootDeviceProtocol.MQTT.Transport.stale?/1`; the emqtt transport
  does when the enrolled certificate in storage has been replaced). The
  client checks every `:stale_check_ms` and reconnects, which is how a
  renewed certificate is picked up. `reconnect/1` forces the same, and
  `refresh/1` makes the check (or, while disconnected, a connect
  attempt) happen now; `SootDeviceProtocol.Supervisor` calls it when a
  new contract bundle has arrived, since the bundle may name the
  broker.

  A subscription the broker refuses (its ACL denies the filter) is
  reported by `subscribe/4` as `{:error, {:subscribe_refused, code}}`
  and not recorded. One that is refused while subscriptions are being
  restored after a reconnect is logged and stays recorded.

  Handlers are arity-1 functions of a `SootDeviceProtocol.MQTT.Message`
  and run in the client's process, so anything that may block belongs in
  a process the handler hands off to.
  """

  use GenServer
  require Logger

  alias SootDeviceProtocol.{Backoff, Events}
  alias SootDeviceProtocol.MQTT.{Message, Transport}

  @default_stale_check_ms 60_000

  defmodule State do
    @moduledoc false
    defstruct [
      :transport_mod,
      :transport_opts,
      :transport,
      :backoff,
      :retry_timer,
      :stale_check_ms,
      :waiting_for,
      subscriptions: [],
      watchers: %{}
    ]
  end

  @type t :: GenServer.server()

  # ─── client API ──────────────────────────────────────────────────────

  @doc """
  Start the client.

    * `:transport`      — module implementing
      `SootDeviceProtocol.MQTT.Transport` (default
      `SootDeviceProtocol.MQTT.Transport.EMQTT`).
    * `:transport_opts` — keyword passed to the transport's `connect/2`
      on every connect.
    * `:initial_backoff_ms` / `:max_backoff_ms` — reconnect backoff
      (defaults 1 s and 5 min).
    * `:stale_check_ms` — how often to ask the transport whether the
      connection is stale (default 60 s; `nil` never).
    * `:name` — registered name (default this module; `nil` for none).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "Stop the client and disconnect the transport."
  @spec disconnect(t()) :: :ok
  def disconnect(server \\ __MODULE__), do: GenServer.stop(server)

  @doc "Whether the client currently has a broker connection."
  @spec connected?(t()) :: boolean()
  def connected?(server \\ __MODULE__), do: GenServer.call(server, :connected?)

  @doc """
  Drop the current connection, if any, and connect again now. Returns
  whether the new connection came up; if not, the usual retry continues.
  """
  @spec reconnect(t()) :: :ok | {:error, term()}
  def reconnect(server \\ __MODULE__), do: GenServer.call(server, :reconnect, 60_000)

  @doc """
  Look at the connection now instead of at the next retry or stale
  check: connect if there is none, reconnect if the transport says the
  current one is stale. Asynchronous.
  """
  @spec refresh(t()) :: :ok
  def refresh(server \\ __MODULE__), do: GenServer.cast(server, :refresh)

  @doc """
  Have `pid` sent `{:soot_mqtt, client_pid, :connected}` and
  `{:soot_mqtt, client_pid, :disconnected}` on every later change of the
  connection. Returns the current state.
  """
  @spec watch(t(), pid()) :: :connected | :disconnected
  def watch(server \\ __MODULE__, pid \\ self()) when is_pid(pid),
    do: GenServer.call(server, {:watch, pid})

  @doc """
  Publish a message. Returns `{:error, :not_connected}` while there is no
  connection; nothing is queued.
  """
  @spec publish(t(), String.t(), binary(), keyword()) :: :ok | {:error, term()}
  def publish(server \\ __MODULE__, topic, payload, opts \\ []) do
    GenServer.call(server, {:publish, Message.new(topic, payload, opts)})
  end

  @doc """
  Subscribe to `filter` and route incoming messages to `handler`, a
  `(message -> any())` function. The subscription is kept across
  reconnects; while disconnected it is recorded and made on connect.
  """
  @spec subscribe(t(), String.t(), 0 | 1 | 2, (Message.t() -> any())) :: :ok | {:error, term()}
  def subscribe(server \\ __MODULE__, filter, qos, handler) when is_function(handler, 1) do
    GenServer.call(server, {:subscribe, filter, qos, handler})
  end

  @doc "Unsubscribe and drop the matching handler."
  @spec unsubscribe(t(), String.t()) :: :ok | {:error, term()}
  def unsubscribe(server \\ __MODULE__, filter) do
    GenServer.call(server, {:unsubscribe, filter})
  end

  # ─── GenServer ──────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    # The transport's connection process is linked to us; its exit is
    # how a lost connection shows up.
    Process.flag(:trap_exit, true)

    state = %State{
      transport_mod: Keyword.get(opts, :transport, Transport.EMQTT),
      transport_opts: Keyword.get(opts, :transport_opts, []),
      stale_check_ms: Keyword.get(opts, :stale_check_ms, @default_stale_check_ms),
      backoff:
        Backoff.new(
          initial: Keyword.get(opts, :initial_backoff_ms, 1_000),
          max: Keyword.get(opts, :max_backoff_ms, 5 * 60_000)
        )
    }

    {:ok, state |> connect() |> schedule_stale_check()}
  end

  @impl true
  def handle_call(:connected?, _from, state), do: {:reply, connected(state), state}

  def handle_call(:reconnect, _from, state) do
    state = state |> drop_connection(:reconnect) |> cancel_retry() |> connect()
    {:reply, if(connected(state), do: :ok, else: {:error, :not_connected}), state}
  end

  def handle_call({:watch, pid}, _from, state) do
    ref = Process.monitor(pid)
    status = if connected(state), do: :connected, else: :disconnected
    {:reply, status, %{state | watchers: Map.put(state.watchers, ref, pid)}}
  end

  def handle_call({:publish, %Message{}}, _from, %State{transport: nil} = state),
    do: {:reply, {:error, :not_connected}, state}

  def handle_call({:publish, %Message{} = msg}, _from, state) do
    result = state.transport_mod.publish(state.transport, msg)

    Events.emit(
      [:soot_device, :mqtt, :publish],
      %{bytes: byte_size(msg.payload)},
      %{topic: msg.topic, qos: msg.qos, result: result}
    )

    {:reply, result, state}
  end

  def handle_call({:subscribe, filter, qos, handler}, _from, state) do
    case transport_subscribe(state, filter, qos) do
      :ok ->
        Events.emit([:soot_device, :mqtt, :subscribe], %{}, %{filter: filter, qos: qos})

        subscriptions =
          [{filter, qos, handler} | Enum.reject(state.subscriptions, &(elem(&1, 0) == filter))]

        {:reply, :ok, %{state | subscriptions: subscriptions}}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:unsubscribe, filter}, _from, state) do
    result =
      if state.transport, do: state.transport_mod.unsubscribe(state.transport, filter), else: :ok

    case result do
      :ok ->
        Events.emit([:soot_device, :mqtt, :unsubscribe], %{}, %{filter: filter})
        subscriptions = Enum.reject(state.subscriptions, &(elem(&1, 0) == filter))
        {:reply, :ok, %{state | subscriptions: subscriptions}}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  @impl true
  def handle_cast(:refresh, %State{transport: nil} = state),
    do: {:noreply, state |> cancel_retry() |> connect()}

  def handle_cast(:refresh, state), do: {:noreply, replace_if_stale(state)}

  @impl true
  def handle_info({:soot_mqtt_msg, %Message{} = msg}, state) do
    Events.emit(
      [:soot_device, :mqtt, :inbound],
      %{bytes: byte_size(msg.payload)},
      %{topic: msg.topic}
    )

    route(msg, state.subscriptions)
    {:noreply, state}
  end

  def handle_info({:soot_mqtt_disconnect, reason}, state), do: {:noreply, lost(state, reason)}

  def handle_info({:soot_mqtt_disconnect, pid, reason}, %State{transport: %{pid: pid}} = state),
    do: {:noreply, lost(state, reason)}

  # From a connection that has already been replaced.
  def handle_info({:soot_mqtt_disconnect, _pid, _reason}, state), do: {:noreply, state}

  def handle_info({:EXIT, pid, reason}, %State{transport: %{pid: pid}} = state),
    do: {:noreply, lost(state, reason)}

  # A connection attempt that failed, or a connection we already dropped.
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(:connect, %State{transport: nil} = state),
    do: {:noreply, connect(%{state | retry_timer: nil})}

  def handle_info(:connect, state), do: {:noreply, %{state | retry_timer: nil}}

  def handle_info(:stale_check, state),
    do: {:noreply, state |> replace_if_stale() |> schedule_stale_check()}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, %{state | watchers: Map.delete(state.watchers, ref)}}

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.transport, do: state.transport_mod.disconnect(state.transport)
    :ok
  end

  # ─── connection ─────────────────────────────────────────────────────

  defp connected(%State{transport: transport}), do: transport != nil

  defp connect(%State{} = state) do
    case safe_connect(state) do
      {:ok, transport} ->
        state = %{
          state
          | transport: transport,
            backoff: Backoff.reset(state.backoff),
            waiting_for: nil
        }

        Events.emit([:soot_device, :mqtt, :connect], %{}, %{transport: state.transport_mod})

        case resubscribe(state) do
          :ok ->
            Logger.info("soot_device_protocol mqtt: connected#{describe(transport)}")
            notify(state, :connected)
            state

          {:error, reason} ->
            lost(state, {:resubscribe_failed, reason})
        end

      {:error, reason} ->
        state |> log_connect_failure(reason) |> schedule_retry()
    end
  end

  # " to host:port" for a transport that knows where it connected.
  defp describe(%{endpoint: %{host: host, port: port}}), do: " to #{host}:#{port}"
  defp describe(_transport), do: ""

  defp replace_if_stale(state) do
    if state.transport && function_exported?(state.transport_mod, :stale?, 1) &&
         state.transport_mod.stale?(state.transport) do
      Logger.info("soot_device_protocol mqtt: identity or broker changed, reconnecting")
      state |> drop_connection(:stale) |> cancel_retry() |> connect()
    else
      state
    end
  end

  # Not failures: the device is waiting for enrollment, or for a
  # contract bundle that names the broker. Said once, not on every retry.
  defp log_connect_failure(%State{waiting_for: reason} = state, reason), do: state

  defp log_connect_failure(state, :not_enrolled) do
    Logger.info("soot_device_protocol mqtt: not connecting until the device is enrolled")
    %{state | waiting_for: :not_enrolled}
  end

  defp log_connect_failure(state, :no_broker) do
    Logger.warning(
      "soot_device_protocol mqtt: no broker to connect to; the contract bundle names none " <>
        "(yet) and no :host is configured"
    )

    %{state | waiting_for: :no_broker}
  end

  defp log_connect_failure(state, reason) do
    Logger.warning("soot_device_protocol mqtt connect failed: #{inspect(reason)}")
    %{state | waiting_for: nil}
  end

  defp safe_connect(state) do
    state.transport_mod.connect(state.transport_opts, self())
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp resubscribe(state) do
    state.subscriptions
    |> Enum.reverse()
    |> Enum.reduce_while(:ok, fn {filter, qos, _handler}, :ok ->
      case state.transport_mod.subscribe(state.transport, filter, qos) do
        :ok ->
          {:cont, :ok}

        {:error, {:subscribe_refused, code}} ->
          Logger.error(
            "soot_device_protocol mqtt: the broker refused the subscription to " <>
              "#{filter} (reason code #{code})"
          )

          {:cont, :ok}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp transport_subscribe(%State{transport: nil}, _filter, _qos), do: :ok

  defp transport_subscribe(state, filter, qos),
    do: state.transport_mod.subscribe(state.transport, filter, qos)

  defp lost(%State{transport: nil} = state, _reason), do: state

  defp lost(state, reason) do
    Logger.warning("soot_device_protocol mqtt connection lost: #{inspect(reason)}")
    state |> drop_connection(reason) |> schedule_retry()
  end

  defp drop_connection(%State{transport: nil} = state, _reason), do: state

  defp drop_connection(state, reason) do
    try do
      state.transport_mod.disconnect(state.transport)
    catch
      _kind, _error -> :ok
    end

    Events.emit([:soot_device, :mqtt, :disconnect], %{}, %{reason: reason})
    notify(state, :disconnected)
    %{state | transport: nil}
  end

  defp schedule_retry(%State{retry_timer: nil} = state) do
    {delay, backoff} = Backoff.next(state.backoff)
    %{state | backoff: backoff, retry_timer: Process.send_after(self(), :connect, delay)}
  end

  defp schedule_retry(state), do: state

  defp cancel_retry(%State{retry_timer: nil} = state), do: state

  defp cancel_retry(%State{retry_timer: timer} = state) do
    Process.cancel_timer(timer)
    %{state | retry_timer: nil}
  end

  defp schedule_stale_check(%State{stale_check_ms: nil} = state), do: state

  defp schedule_stale_check(%State{stale_check_ms: ms} = state) do
    Process.send_after(self(), :stale_check, ms)
    state
  end

  defp notify(state, event) do
    Enum.each(state.watchers, fn {_ref, pid} -> send(pid, {:soot_mqtt, self(), event}) end)
  end

  # ─── routing ────────────────────────────────────────────────────────

  defp route(%Message{topic: topic} = msg, subscriptions) do
    subscriptions
    |> Enum.filter(fn {filter, _qos, _handler} -> topic_matches?(filter, topic) end)
    |> Enum.each(fn {_filter, _qos, handler} -> safe_call(handler, msg) end)
  end

  defp safe_call(handler, msg) do
    handler.(msg)
  rescue
    error ->
      Logger.error("soot_device_protocol mqtt handler raised: #{inspect(error)}")
      :error
  end

  @doc """
  MQTT topic-filter wildcard match: `+` matches one segment, `#`
  matches the rest. Exposed for components that route by filter
  themselves (e.g. the commands dispatcher).
  """
  @spec topic_matches?(String.t(), String.t()) :: boolean()
  def topic_matches?(filter, topic) do
    do_match(String.split(filter, "/"), String.split(topic, "/"))
  end

  defp do_match([], []), do: true
  defp do_match(["#" | _], _rest), do: true
  defp do_match(["+" | f_rest], [_ | t_rest]), do: do_match(f_rest, t_rest)
  defp do_match([same | f_rest], [same | t_rest]), do: do_match(f_rest, t_rest)
  defp do_match(_, _), do: false
end
