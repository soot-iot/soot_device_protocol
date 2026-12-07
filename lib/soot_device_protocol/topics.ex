defmodule SootDeviceProtocol.Topics do
  @moduledoc """
  The plain topics the backend declares for its devices (`topics.json`
  of the contract bundle; `topic` declarations of an `AshMqtt.Resource`
  on the other side).

      :ok = SootDeviceProtocol.Topics.publish(topics, "status", %{"door" => "open"})

      :ok =
        SootDeviceProtocol.Topics.subscribe(topics, "announcements", fn payload, meta ->
          Logger.info("\#{meta.topic}: \#{inspect(payload)}")
        end)

  A topic is found by its `as` name. Its pattern (with the `:tenant_id`
  / `:device_id` placeholders filled from the enrolled identity), QoS,
  retain flag and payload format all come from the bundle
  (`SootDeviceProtocol.Contract.Bundle.topics/1`). A name the bundle
  does not list is refused: the broker's ACL would refuse it too. A
  declaration without an `as` name cannot be addressed and is ignored.

  ## Direction

  The bundle states each topic's direction from the device's side:

    * `:outbound` — the device may `publish/4`;
    * `:inbound` — the device may `subscribe/3`;
    * `:bidirectional` (also when the bundle states none) — both.

  ## Publishing

  The payload is encoded in the topic's `payload_format`
  (`SootDeviceProtocol.Payload`) and published with the declared QoS and
  retain flag. Nothing is queued: while the device is disconnected
  `publish/4` returns `{:error, :not_connected}`. A pattern with a
  wildcard is only a subscription filter, so publishing to it needs the
  concrete topic: `publish(topics, name, payload, topic: "...")`, which
  must match the filter.

  ## Subscribing

  A handler is `(payload, meta) -> any`, with the payload decoded in the
  topic's format and `meta` `%{name: String.t(), topic: String.t(),
  message: SootDeviceProtocol.MQTT.Message.t()}`. It runs in this
  process; hand long work to another one. A message that does not decode
  is logged and dropped, and so is a handler's exception.

  Handlers given at start (`:handlers`) wait for the bundle and the
  identity: each is subscribed as soon as the bundle lists its topic,
  and follows the bundle when the backend publishes a new one. A handler
  whose topic the bundle does not list is named in a warning.
  `subscribe/3` on a running process is checked against the bundle at
  once.

  ## Errors

    * `{:error, :unknown_topic}` — the bundle lists no topic with that
      name (or there is no bundle yet).
    * `{:error, {:not_publishable, direction}}` /
      `{:error, {:not_subscribable, direction}}` — the declared direction
      does not allow it.
    * `{:error, :not_enrolled}` — no identity to fill the pattern with.
    * `{:error, {:unknown_placeholder, name}}` — the pattern has a
      placeholder other than `:tenant_id` / `:device_id`.
    * `{:error, {:unsupported_format, format}}`,
      `{:error, {:invalid_payload, detail}}`.
    * `{:error, :wildcard_topic}` — publishing to a filter without
      `:topic`; `{:error, :topic_outside_filter}` — a `:topic` that the
      declared filter does not match.
    * `{:error, :not_connected}`, `{:error, {:subscribe_refused, code}}`
      and other transport errors.
  """

  use GenServer
  require Logger

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.{Enrollment, MQTT, Payload, Storage}
  alias SootDeviceProtocol.MQTT.Message

  @type handler :: (term(), map() -> any())

  defmodule State do
    @moduledoc false
    defstruct [:mqtt_client, :storage, :bundle, handlers: %{}, topics: %{}, subscribed: %{}]
  end

  # ─── client API ──────────────────────────────────────────────────────

  @doc """
  Start the process.

    * `:mqtt_client` (required) — the `SootDeviceProtocol.MQTT.Client`.
    * `:storage` (required) — where the enrolled identity and the
      cached bundle are read from.
    * `:handlers` — `%{name => handler}` to subscribe once the bundle
      lists the topics.
    * `:bundle` — a bundle to use instead of the cached one.
    * `:name` — registered name (default this module).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  Publish `payload` on the topic named `name`. See the module
  documentation for the errors.

  Options: `:topic` — the concrete topic, for a declaration whose
  pattern has a wildcard.
  """
  @spec publish(GenServer.server(), String.t() | atom(), term(), keyword()) ::
          :ok | {:error, term()}
  def publish(server \\ __MODULE__, name, payload, opts \\ []) do
    GenServer.call(server, {:publish, to_string(name), payload, opts}, 30_000)
  end

  @doc """
  Subscribe `handler` to the topic named `name`, replacing an earlier
  handler for that name. See the module documentation for the errors.
  """
  @spec subscribe(GenServer.server(), String.t() | atom(), handler()) :: :ok | {:error, term()}
  def subscribe(server \\ __MODULE__, name, handler) when is_function(handler, 2) do
    GenServer.call(server, {:subscribe, to_string(name), handler}, 30_000)
  end

  @doc "Drop the handler for `name` and its subscription."
  @spec unsubscribe(GenServer.server(), String.t() | atom()) :: :ok
  def unsubscribe(server \\ __MODULE__, name) do
    GenServer.call(server, {:unsubscribe, to_string(name)}, 30_000)
  end

  @doc """
  The topics the device can use right now, by name: what the current
  bundle declares, with the patterns filled in.
  """
  @spec list(GenServer.server()) :: [
          %{
            name: String.t(),
            topic: String.t(),
            direction: :inbound | :outbound | :bidirectional,
            qos: 0 | 1 | 2,
            retain: boolean(),
            payload_format: Payload.format(),
            subscribed?: boolean()
          }
        ]
  def list(server \\ __MODULE__), do: GenServer.call(server, :list)

  @doc """
  Use `bundle` from now on. Asynchronous, so it is safe to call from the
  contract refresher's `:on_change`.
  """
  @spec apply_contract(GenServer.server(), Bundle.t()) :: :ok
  def apply_contract(server \\ __MODULE__, %Bundle{} = bundle),
    do: GenServer.cast(server, {:apply_contract, bundle})

  @doc """
  Look at the cached bundle's declarations and the enrolled identity
  again. `SootDeviceProtocol.Supervisor` calls this when enrollment has
  just succeeded. Asynchronous.
  """
  @spec refresh(GenServer.server()) :: :ok
  def refresh(server \\ __MODULE__), do: GenServer.cast(server, :refresh)

  # ─── GenServer ──────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    mqtt = Keyword.fetch!(opts, :mqtt_client)
    storage = Keyword.fetch!(opts, :storage)

    handlers =
      for {name, handler} <- Keyword.get(opts, :handlers, %{}), into: %{} do
        if not is_function(handler, 2) do
          raise ArgumentError, "the handler for topic #{inspect(name)} must be a 2-arity function"
        end

        {to_string(name), handler}
      end

    state = %State{
      mqtt_client: mqtt,
      storage: storage,
      handlers: handlers,
      bundle: Keyword.get(opts, :bundle) || cached_bundle(storage)
    }

    _ = MQTT.Client.watch(mqtt, self())
    {:ok, state |> sync() |> warn_unlisted()}
  end

  @impl true
  def handle_call(:list, _from, state) do
    list =
      for {name, topic} <- Enum.sort(state.topics) do
        %{
          name: name,
          topic: topic.topic,
          direction: topic.direction,
          qos: topic.qos,
          retain: topic.retain,
          payload_format: topic.payload_format,
          subscribed?: Map.has_key?(state.subscribed, name)
        }
      end

    {:reply, list, state}
  end

  def handle_call({:publish, name, payload, opts}, _from, state) do
    state = resync_if_empty(state)

    result =
      with {:ok, topic} <- fetch(state, name),
           :ok <- allowed(topic, [:outbound, :bidirectional], :not_publishable),
           {:ok, target} <- publish_topic(topic, Keyword.get(opts, :topic)),
           {:ok, body} <- Payload.encode(topic.payload_format, payload) do
        MQTT.Client.publish(state.mqtt_client, target, body,
          qos: topic.qos,
          retain: topic.retain,
          content_type: Payload.content_type(topic.payload_format)
        )
      end

    {:reply, result, state}
  end

  def handle_call({:subscribe, name, handler}, _from, state) do
    state = resync_if_empty(state)

    with {:ok, topic} <- fetch(state, name),
         :ok <- allowed(topic, [:inbound, :bidirectional], :not_subscribable),
         :ok <- ensure_subscribed(state, name, topic) do
      {:reply, :ok,
       %{
         state
         | handlers: Map.put(state.handlers, name, handler),
           subscribed: Map.put(state.subscribed, name, topic.topic)
       }}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call({:unsubscribe, name}, _from, state) do
    with {:ok, filter} <- Map.fetch(state.subscribed, name) do
      _ = MQTT.Client.unsubscribe(state.mqtt_client, filter)
    end

    {:reply, :ok,
     %{
       state
       | handlers: Map.delete(state.handlers, name),
         subscribed: Map.delete(state.subscribed, name)
     }}
  end

  @impl true
  def handle_cast({:apply_contract, %Bundle{} = bundle}, state) do
    {:noreply, %{state | bundle: bundle} |> sync() |> warn_unlisted()}
  end

  def handle_cast(:refresh, state), do: {:noreply, sync(state)}

  @impl true
  def handle_info({:topic_message, name, %Message{} = msg}, state) do
    with {:ok, handler} <- Map.fetch(state.handlers, name),
         {:ok, topic} <- Map.fetch(state.topics, name) do
      deliver(name, topic, handler, msg)
    end

    {:noreply, state}
  end

  def handle_info({:soot_mqtt, _client, :connected}, state), do: {:noreply, sync(state)}
  def handle_info({:soot_mqtt, _client, :disconnected}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  # ─── lookups ────────────────────────────────────────────────────────

  # The identity may have arrived since the last look.
  defp resync_if_empty(%State{topics: topics} = state) when map_size(topics) == 0, do: sync(state)
  defp resync_if_empty(state), do: state

  defp fetch(%State{bundle: nil}, _name), do: {:error, :unknown_topic}

  defp fetch(%State{} = state, name) do
    case {state.topics[name], declared(state.bundle)[name]} do
      {%{} = topic, _declared} -> {:ok, topic}
      {nil, nil} -> {:error, :unknown_topic}
      {nil, declared} -> unusable(state, declared)
    end
  end

  # In the bundle but not in `topics`: say why.
  defp unusable(state, declared) do
    with :ok <- check_format(declared),
         {:ok, identity} <- fetch_identity(state.storage),
         {:ok, _topic} <- Bundle.render(declared.pattern, identity) do
      {:error, :unknown_topic}
    end
  end

  defp check_format(%{payload_format: format}) do
    if Payload.supported?(format), do: :ok, else: {:error, {:unsupported_format, format}}
  end

  defp allowed(%{direction: direction}, directions, error) do
    if direction in directions, do: :ok, else: {:error, {error, direction}}
  end

  defp publish_topic(%{topic: filter}, nil) do
    if wildcard?(filter), do: {:error, :wildcard_topic}, else: {:ok, filter}
  end

  defp publish_topic(%{topic: filter}, topic) when is_binary(topic) do
    if not wildcard?(topic) and matches?(filter, topic),
      do: {:ok, topic},
      else: {:error, :topic_outside_filter}
  end

  defp wildcard?(topic), do: String.contains?(topic, ["+", "#"])

  @doc false
  def matches?(filter, topic),
    do: match_levels(String.split(filter, "/"), String.split(topic, "/"))

  defp match_levels(["#"], _rest), do: true
  defp match_levels(["+" | filter], [_level | topic]), do: match_levels(filter, topic)
  defp match_levels([level | filter], [level | topic]), do: match_levels(filter, topic)
  defp match_levels([], []), do: true
  defp match_levels(_filter, _topic), do: false

  # ─── messages ───────────────────────────────────────────────────────

  defp deliver(name, topic, handler, %Message{} = msg) do
    case Payload.decode(topic.payload_format, msg.payload) do
      {:ok, payload} ->
        handler.(payload, %{name: name, topic: msg.topic, message: msg})

      {:error, reason} ->
        Logger.warning("topic #{name}: dropping a message on #{msg.topic}: #{inspect(reason)}")
    end
  rescue
    error ->
      Logger.error(
        "topic #{name}: the handler raised: " <> Exception.format(:error, error, __STACKTRACE__)
      )
  end

  # ─── the bundle's topics and the subscriptions of the handlers ──────

  defp sync(%State{} = state) do
    topics = usable(state)

    wanted =
      for {name, _handler} <- state.handlers,
          %{direction: direction} = topic <- [topics[name]],
          direction in [:inbound, :bidirectional],
          into: %{},
          do: {name, topic}

    for {name, filter} <- state.subscribed,
        not match?(%{topic: ^filter}, wanted[name]) do
      _ = MQTT.Client.unsubscribe(state.mqtt_client, filter)
    end

    subscribed =
      for {name, topic} <- wanted,
          state.subscribed[name] == topic.topic or
            ensure_subscribed(state, name, topic) == :ok,
          into: %{},
          do: {name, topic.topic}

    %{state | topics: topics, subscribed: subscribed}
  end

  defp ensure_subscribed(state, name, topic) do
    me = self()
    handler = fn msg -> send(me, {:topic_message, name, msg}) end

    with {:error, reason} <-
           MQTT.Client.subscribe(state.mqtt_client, topic.topic, topic.qos, handler) do
      Logger.error("topic #{name}: could not subscribe to #{topic.topic}: #{inspect(reason)}")
      {:error, reason}
    end
  end

  defp warn_unlisted(%State{bundle: nil} = state), do: state

  defp warn_unlisted(%State{} = state) do
    declared = declared(state.bundle)

    for {name, _handler} <- state.handlers do
      case declared[name] do
        nil ->
          Logger.warning(
            "topic handler #{inspect(name)} has no topic in the contract bundle; " <>
              "it is not subscribed to anything"
          )

        %{direction: :outbound} ->
          Logger.warning(
            "topic handler #{inspect(name)}: the contract bundle declares the topic " <>
              "outbound (device publishes); it is not subscribed"
          )

        _ ->
          :ok
      end
    end

    state
  end

  defp usable(%State{bundle: nil}), do: %{}

  defp usable(%State{} = state) do
    case identity(state.storage) do
      nil ->
        %{}

      identity ->
        for {name, declared} <- declared(state.bundle),
            Payload.supported?(declared.payload_format),
            {:ok, topic} <- [Bundle.render(declared.pattern, identity)],
            into: %{},
            do: {name, Map.put(declared, :topic, topic)}
    end
  end

  # By `as` name; the first declaration of a name wins.
  defp declared(%Bundle{} = bundle) do
    bundle
    |> Bundle.topics()
    |> Enum.filter(&(is_binary(&1.as) and &1.as != ""))
    |> Enum.reverse()
    # as on the backend: no direction means both
    |> Map.new(&{&1.as, %{&1 | direction: &1.direction || :bidirectional}})
  end

  defp fetch_identity(storage) do
    case identity(storage) do
      nil -> {:error, :not_enrolled}
      identity -> {:ok, identity}
    end
  end

  defp identity(storage) do
    case Enrollment.read_identity(storage) do
      {:ok, %{tenant_id: tenant_id} = identity} when is_binary(tenant_id) -> identity
      _ -> nil
    end
  end

  defp cached_bundle(storage) do
    case Storage.get(storage, :contract_bundle) do
      {:ok, %Bundle{} = bundle} -> bundle
      _ -> nil
    end
  end
end
