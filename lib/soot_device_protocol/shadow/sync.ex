defmodule SootDeviceProtocol.Shadow.Sync do
  @moduledoc """
  Keeps the device's shadow in step with the backend's
  (`AshMqtt.Runtime.ShadowListener` on the other side).

  ## Topics

  The four topics, their QoS and retain flags, the payload format and
  the attribute lists come from `shadow.json` of the contract bundle
  (`SootDeviceProtocol.Contract.Bundle.shadows/1`), with the
  `:tenant_id` / `:device_id` placeholders filled from the enrolled
  identity. There is no default topic: without a shadow in the bundle
  (or before the device is enrolled) nothing is subscribed or
  published, and reported values are only kept in storage.

  | topic      | direction | meaning                                              |
  |------------|-----------|------------------------------------------------------|
  | `desired`  | in        | the complete desired state                           |
  | `delta`    | in        | the desired attributes whose reported value differs  |
  | `reported` | out       | the device's complete reported state                 |
  | `get`      | out       | "send me the desired state"                          |

  A bundle with several shadow declarations needs the `:resource`
  option to say which one is this device's; with one declaration that
  one is used.

  ## Lifecycle

    1. At start the reported state is read from storage
       (`:shadow_reported`, default `%{}`), and the shadow declaration
       from the bundle cached there.
    2. Whenever the declaration is (or becomes) usable and on every MQTT
       (re)connect, the process subscribes to `desired` and `delta`,
       publishes `reported` (unless it is empty) and then publishes
       `get`; the backend answers that on `desired`. Updates made while
       disconnected are persisted and so are part of that publish.
    3. For every key of a `desired` or `delta` message the handler
       registered for it is called. What the handlers accept is merged
       into the reported state, persisted, and, if anything changed,
       published.
    4. `report/3` is for everything else the device wants to say about
       itself (an uptime ticker, a firmware version).
    5. `apply_contract/2` (which `SootDeviceProtocol.Supervisor` wires
       the contract refresher to) switches to a new bundle's
       declaration: old topics are unsubscribed, step 2 runs for the
       new ones.

  ## Declared attributes

  `desired_attributes` and `reported_attributes` list the keys the
  backend sends and accepts; an empty list means any.

    * A `desired`/`delta` key that is not a declared desired attribute
      is ignored (and logged).
    * `report/3` returns `{:error, {:undeclared_attribute, key}}` for a
      key that is not a declared reported attribute.
    * Only declared reported attributes are published. A value a
      handler accepted for a key that is not one stays in the device's
      state without being published.

  ## Handler contract

  Handlers are arity-2 functions: `(value, meta) -> result`.

    * `value` — the desired value for the key.
    * `meta`  — `%{key: String.t(), source: :desired | :delta,
                   reported_value: term}`.

    * `:ok`                — apply `value` as-is to the reported state.
    * `{:ok, accepted}`    — apply `accepted` instead.
    * `{:error, reason}`   — leave the reported state untouched and log.

  A handler is called for every key of every message, changed or not,
  so it is also what re-applies the desired state to hardware after a
  reboot; make it idempotent. Keys with no registered handler are
  accepted as-is.

  ## Payload format

  Shadow payloads are maps, in the declared `payload_format` (`json` or
  `cbor`; `cbor` needs the `:cbor` dependency, see
  `SootDeviceProtocol.Payload`).
  """

  use GenServer
  require Logger

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.{Enrollment, MQTT, Payload, Storage}
  alias SootDeviceProtocol.MQTT.Message

  @reported_key :shadow_reported

  defmodule State do
    @moduledoc false
    defstruct [
      :mqtt_client,
      :storage,
      :resource,
      :bundle,
      :shadow,
      :reviewed,
      publish_on_connect?: true,
      handlers: %{},
      reported: %{}
    ]
  end

  # ─── client API ──────────────────────────────────────────────────────

  @doc """
  Start the shadow process.

    * `:mqtt_client` (required) — the `SootDeviceProtocol.MQTT.Client`.
    * `:storage` (required) — holds the reported state, the enrolled
      identity and the cached bundle.
    * `:handlers` — `%{key => handler}`, keys as strings or atoms.
    * `:resource` — the backend resource (`"MyApp.DeviceShadow"`, a
      string or module) whose `shadow.json` entry to use when the
      bundle has several.
    * `:bundle` — a bundle to use instead of the cached one.
    * `:publish_on_boot?` — `false` suppresses the `reported` publish
      of step 2 (default `true`).
    * `:name` — registered name (default this module).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "Read the device's current view of reported state."
  @spec current(GenServer.server()) :: map()
  def current(server \\ __MODULE__), do: GenServer.call(server, :current)

  @doc """
  Push a reported-state update for `key`. Persists, publishes to the
  `reported` topic, and returns the new reported map. A key the bundle
  does not declare as a reported attribute is refused.
  """
  @spec report(GenServer.server(), atom() | String.t(), term()) :: {:ok, map()} | {:error, term()}
  def report(server \\ __MODULE__, key, value),
    do: GenServer.call(server, {:report, key, value})

  @doc "Register or replace the handler function for `key` at runtime."
  @spec register_handler(GenServer.server(), atom() | String.t(), (term(), map() -> any())) :: :ok
  def register_handler(server \\ __MODULE__, key, handler) when is_function(handler, 2) do
    GenServer.call(server, {:register_handler, key, handler})
  end

  @doc """
  Use `bundle`'s shadow declaration from now on. Asynchronous, so it is
  safe to call from the contract refresher's `:on_change`.
  """
  @spec apply_contract(GenServer.server(), Bundle.t()) :: :ok
  def apply_contract(server \\ __MODULE__, %Bundle{} = bundle),
    do: GenServer.cast(server, {:apply_contract, bundle})

  @doc """
  The shadow declaration in use, with its topics filled in, or `nil`
  while there is none (no bundle, no shadow in it, not enrolled).
  """
  @spec declaration(GenServer.server()) :: Bundle.shadow() | nil
  def declaration(server \\ __MODULE__), do: GenServer.call(server, :declaration)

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

    # Keys arrive as strings from the wire; handlers may be registered
    # under atoms.
    handlers =
      opts |> Keyword.get(:handlers, %{}) |> Map.new(fn {k, v} -> {normalize_key(k), v} end)

    state = %State{
      mqtt_client: mqtt,
      storage: storage,
      resource: resource_name(Keyword.get(opts, :resource)),
      bundle: Keyword.get(opts, :bundle) || cached_bundle(storage),
      handlers: handlers,
      reported: load_reported(storage),
      publish_on_connect?: Keyword.get(opts, :publish_on_boot?, true)
    }

    _ = MQTT.Client.watch(mqtt, self())
    {:ok, sync(state)}
  end

  @impl true
  def handle_call(:current, _from, state), do: {:reply, state.reported, state}
  def handle_call(:declaration, _from, state), do: {:reply, state.shadow, state}

  def handle_call({:report, key, value}, _from, state) do
    key = normalize_key(key)

    if reportable?(state.shadow, key) do
      state = persist(%{state | reported: Map.put(state.reported, key, value)})
      publish_reported(state)
      {:reply, {:ok, state.reported}, state}
    else
      {:reply, {:error, {:undeclared_attribute, key}}, state}
    end
  end

  def handle_call({:register_handler, key, handler}, _from, state) do
    handlers = Map.put(state.handlers, normalize_key(key), handler)
    {:reply, :ok, %{state | handlers: handlers}}
  end

  @impl true
  def handle_cast({:apply_contract, %Bundle{} = bundle}, state) do
    {:noreply, sync(%{state | bundle: bundle})}
  end

  def handle_cast(:refresh, state), do: {:noreply, sync(state)}

  @impl true
  def handle_info({:shadow_inbound, source, topic, %Message{} = msg}, state) do
    case state.shadow do
      %{topics: %{^source => %{topic: ^topic}}} -> {:noreply, apply_inbound(state, source, msg)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:soot_mqtt, _client, :connected}, state) do
    # Enrollment may have finished since the last look. If the
    # declaration is unchanged, announce ourselves on the new connection.
    case sync(state) do
      %State{shadow: shadow} = synced when shadow == state.shadow ->
        announce(synced)
        {:noreply, synced}

      synced ->
        {:noreply, synced}
    end
  end

  def handle_info({:soot_mqtt, _client, :disconnected}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  # ─── declaration ────────────────────────────────────────────────────

  defp sync(%State{} = state) do
    wanted = wanted(state)
    state = review(state)

    if wanted == state.shadow do
      state
    else
      unsubscribe(state)
      state = %{state | shadow: subscribe(state.mqtt_client, wanted)}
      announce(state)
      state
    end
  end

  defp wanted(%State{bundle: nil}), do: nil

  defp wanted(%State{} = state) do
    with %{} = shadow <- pick(state),
         true <- usable_format?(shadow.payload_format),
         %{} = identity <- identity(state.storage),
         {:ok, shadow} <- render(shadow, identity) do
      shadow
    else
      _ -> nil
    end
  end

  defp pick(%State{bundle: bundle, resource: resource}) do
    case {Bundle.shadows(bundle), resource} do
      {[shadow], nil} ->
        shadow

      {shadows, resource} when is_binary(resource) ->
        Enum.find(shadows, &(&1.resource == resource))

      _ ->
        nil
    end
  end

  defp usable_format?(format), do: format in [:json, :cbor] and Payload.supported?(format)

  defp render(shadow, identity) do
    Enum.reduce_while(shadow.topics, {:ok, shadow}, fn {kind, topic}, {:ok, acc} ->
      case Bundle.render(topic.topic, identity) do
        {:ok, rendered} -> {:cont, {:ok, put_in(acc.topics[kind].topic, rendered)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp subscribe(_client, nil), do: nil

  defp subscribe(client, shadow) do
    me = self()

    results =
      for source <- [:desired, :delta] do
        %{topic: topic, qos: qos} = shadow.topics[source]
        handler = fn msg -> send(me, {:shadow_inbound, source, topic, msg}) end

        with {:error, reason} <- MQTT.Client.subscribe(client, topic, qos, handler) do
          Logger.error("shadow: could not subscribe to #{topic}: #{inspect(reason)}")
          :error
        end
      end

    # A refused subscription leaves the shadow inactive; the next
    # connect or bundle tries again.
    if Enum.all?(results, &(&1 == :ok)), do: shadow
  end

  defp unsubscribe(%State{shadow: nil}), do: :ok

  defp unsubscribe(%State{shadow: shadow, mqtt_client: client}) do
    for source <- [:desired, :delta] do
      _ = MQTT.Client.unsubscribe(client, shadow.topics[source].topic)
    end

    :ok
  end

  # Tell the backend what we have and ask for what it wants.
  defp announce(%State{shadow: nil}), do: :ok

  defp announce(%State{} = state) do
    if state.publish_on_connect?, do: publish_reported(state)
    publish(state, :get, %{})
  end

  # Say once per bundle why the shadow is not in use.
  defp review(%State{bundle: nil} = state), do: state

  defp review(%State{bundle: bundle} = state) do
    if state.reviewed != bundle.fingerprint, do: explain(state, Bundle.shadows(bundle))
    %{state | reviewed: bundle.fingerprint}
  end

  defp explain(_state, []) do
    Logger.warning(
      "the contract bundle declares no shadow; reported state is kept on the device only"
    )
  end

  defp explain(state, shadows) do
    case pick(state) do
      nil ->
        Logger.error(
          "the contract bundle declares the shadows " <>
            "#{Enum.map_join(shadows, ", ", & &1.resource)} and " <>
            if(state.resource,
              do: "none of them is #{state.resource}",
              else: "the :resource option does not say which to use"
            ) <> "; the shadow is not synchronised"
        )

      shadow ->
        if not usable_format?(shadow.payload_format) do
          Logger.error(
            "the shadow #{shadow.resource} is declared with payload_format " <>
              "#{inspect(shadow.payload_format)}, which this build cannot handle " <>
              "(`:cbor` needs the :cbor dependency); the shadow is not synchronised"
          )
        end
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

  defp resource_name(nil), do: nil
  defp resource_name(name) when is_binary(name), do: name
  defp resource_name(module) when is_atom(module), do: inspect(module)

  # ─── reconcile flow ─────────────────────────────────────────────────

  defp apply_inbound(state, source, %Message{payload: payload}) do
    case Payload.decode(state.shadow.payload_format, payload) do
      {:ok, map} when is_map(map) ->
        reconcile(state, source, map)

      {:ok, _} ->
        Logger.warning("shadow #{source} payload was not a map; ignored")
        state

      {:error, reason} ->
        Logger.warning("shadow #{source} payload did not decode: #{inspect(reason)}")
        state
    end
  end

  defp reconcile(state, source, incoming) do
    {incoming, undeclared} =
      incoming
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> Map.split_with(fn {key, _value} ->
        allowed?(state.shadow.desired_attributes, key)
      end)

    if undeclared != %{} do
      Logger.warning(
        "shadow #{source}: ignoring keys that are not declared desired attributes: " <>
          inspect(Map.keys(undeclared))
      )
    end

    {accepted, errors} =
      Enum.reduce(incoming, {state.reported, []}, fn {key, value}, {acc, errs} ->
        meta = %{key: key, source: source, reported_value: Map.get(acc, key)}

        case run_handler(state.handlers, key, value, meta) do
          {:keep, accepted_value} -> {Map.put(acc, key, accepted_value), errs}
          {:reject, reason} -> {acc, [{key, reason} | errs]}
        end
      end)

    if errors != [] do
      Logger.warning("shadow #{source} handler errors: #{inspect(errors)}")
    end

    if accepted == state.reported do
      state
    else
      state = persist(%{state | reported: accepted})
      publish_reported(state)
      state
    end
  end

  defp run_handler(handlers, key, value, meta) do
    case Map.get(handlers, key) do
      nil ->
        {:keep, value}

      fun when is_function(fun, 2) ->
        try do
          case fun.(value, meta) do
            :ok -> {:keep, value}
            {:ok, accepted} -> {:keep, accepted}
            {:error, reason} -> {:reject, reason}
          end
        rescue
          error -> {:reject, error}
        end
    end
  end

  defp persist(state) do
    case Storage.put(state.storage, @reported_key, state.reported) do
      :ok ->
        state

      {:error, reason} ->
        Logger.warning("shadow persist failed: #{inspect(reason)}")
        state
    end
  end

  defp reportable?(nil, _key), do: true
  defp reportable?(shadow, key), do: allowed?(shadow.reported_attributes, key)

  defp allowed?([], _key), do: true
  defp allowed?(attributes, key), do: key in attributes

  defp publish_reported(%State{shadow: nil}), do: :ok

  defp publish_reported(%State{shadow: shadow, reported: reported} = state) do
    document = Map.filter(reported, fn {key, _value} -> reportable?(shadow, key) end)
    if document != %{}, do: publish(state, :reported, document), else: :ok
  end

  defp publish(%State{shadow: shadow} = state, kind, document) do
    %{topic: topic, qos: qos, retain: retain} = shadow.topics[kind]

    with {:ok, body} <- Payload.encode(shadow.payload_format, document) do
      MQTT.Client.publish(state.mqtt_client, topic, body,
        qos: qos,
        retain: retain,
        content_type: Payload.content_type(shadow.payload_format)
      )
    end
  end

  defp load_reported(storage) do
    case Storage.get(storage, @reported_key) do
      {:ok, value} when is_map(value) -> value
      _ -> %{}
    end
  end

  defp normalize_key(key) when is_atom(key), do: Atom.to_string(key)
  defp normalize_key(key) when is_binary(key), do: key
end
