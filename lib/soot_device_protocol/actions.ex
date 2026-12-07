defmodule SootDeviceProtocol.Actions do
  @moduledoc """
  Calls the actions the backend serves over MQTT (`actions.json` of the
  contract bundle; `AshMqtt.Runtime.Listener` on the other side).

      {:ok, result} = SootDeviceProtocol.Actions.call(actions, "claim_config", %{"slot" => 1})
      :ok = SootDeviceProtocol.Actions.call(actions, "report_fault", %{"code" => 7})

  An action is found by name. Its topic (with the `:tenant_id` /
  `:device_id` placeholders filled from the enrolled identity), QoS,
  payload format, whether there is a reply and how long to wait for it
  all come from the bundle
  (`SootDeviceProtocol.Contract.Bundle.actions/1`).

  ## Request and reply

  The payload is encoded with the action's `payload_format` and
  published to its topic. For an action without `reply: true` that is
  all, and `call/4` returns `:ok` once the broker has the message.

  For a `reply: true` action the request carries an MQTT 5 response
  topic `<topic>/reply/<id>`, with a fresh random id, and the id as
  correlation data. This process holds one subscription per such action
  on `<topic>/reply/+` (made when the bundle is applied and on every
  reconnect) and hands the reply to the caller waiting for that id. The
  backend answers in the action's format with

      {"ok": true, "result": ...}
      {"ok": false, "error": {"class": "invalid", "errors": [...]}}

  which `call/4` returns as `{:ok, result}` and
  `{:error, {:action_failed, error}}`.

  ## Errors

    * `{:error, :unknown_action}` — the bundle lists no such action (or
      there is no bundle yet).
    * `{:error, :not_enrolled}` — no identity to fill the topic with.
    * `{:error, {:unsupported_format, format}}` — see
      `SootDeviceProtocol.Payload.supported?/1`.
    * `{:error, {:invalid_payload, detail}}` — the payload does not
      encode in the action's format.
    * `{:error, :not_connected}` (or another publish error) — nothing
      was sent; requests are not queued.
    * `{:error, :reply_not_subscribed}` — the broker refused the
      subscription to the action's reply topic, so a reply could not
      be heard; nothing was sent.
    * `{:error, :timeout}` — no reply within the action's `timeout`
      (override with `timeout:`). The backend may still have run it.
    * `{:error, {:invalid_reply, detail}}` / `{:error,
      {:unexpected_reply, term}}` — a reply that is not what the backend
      is documented to send.
  """

  use GenServer
  require Logger

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.{Enrollment, MQTT, Payload, Storage}
  alias SootDeviceProtocol.MQTT.Message

  defmodule State do
    @moduledoc false
    defstruct [:mqtt_client, :storage, :bundle, actions: %{}, subscribed: %{}, pending: %{}]
  end

  # ─── client API ──────────────────────────────────────────────────────

  @doc """
  Start the process.

    * `:mqtt_client` (required) — the `SootDeviceProtocol.MQTT.Client`.
    * `:storage` (required) — where the enrolled identity and the
      cached bundle are read from.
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
  Call the action `name` with `payload` (a map for the `json` and `cbor`
  formats). Returns `:ok` for an action without a reply, `{:ok, result}`
  for one with. See the module documentation for the errors.

  Options: `:timeout` — milliseconds to wait for the reply instead of
  the action's declared timeout.
  """
  @spec call(GenServer.server(), String.t() | atom(), term(), keyword()) ::
          :ok | {:ok, term()} | {:error, term()}
  def call(server \\ __MODULE__, name, payload \\ %{}, opts \\ []) do
    GenServer.call(server, {:call, to_string(name), payload, opts}, :infinity)
  end

  @doc "The names of the actions the current bundle offers."
  @spec list(GenServer.server()) :: [String.t()]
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

    state = %State{
      mqtt_client: mqtt,
      storage: storage,
      bundle: Keyword.get(opts, :bundle) || cached_bundle(storage)
    }

    _ = MQTT.Client.watch(mqtt, self())
    {:ok, sync(state)}
  end

  @impl true
  def handle_call(:list, _from, state) do
    names = if state.bundle, do: state.bundle |> Bundle.actions() |> Enum.map(& &1.name), else: []
    {:reply, names |> Enum.uniq() |> Enum.sort(), state}
  end

  def handle_call({:call, name, payload, opts}, from, state) do
    # The identity may have arrived since the last look.
    state = if map_size(state.actions) == 0, do: sync(state), else: state

    with {:ok, action} <- fetch_action(state, name),
         :ok <- check_formats(action),
         {:ok, body} <- Payload.encode(action.payload_format, payload) do
      request(state, action, body, opts, from)
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  @impl true
  def handle_cast({:apply_contract, %Bundle{} = bundle}, state) do
    {:noreply, sync(%{state | bundle: bundle})}
  end

  def handle_cast(:refresh, state), do: {:noreply, sync(state)}

  @impl true
  def handle_info({:action_reply, %Message{} = msg}, state) do
    id = msg.correlation_data || msg.topic |> String.split("/") |> List.last()

    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        Logger.debug("action reply on #{msg.topic} matches no pending call; dropping")
        {:noreply, state}

      {%{from: from, timer: timer, action: action}, pending} ->
        Process.cancel_timer(timer)
        GenServer.reply(from, decode_reply(action, msg))
        {:noreply, %{state | pending: pending}}
    end
  end

  def handle_info({:action_timeout, id}, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        {:noreply, state}

      {%{from: from}, pending} ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{state | pending: pending}}
    end
  end

  def handle_info({:soot_mqtt, _client, :connected}, state), do: {:noreply, sync(state)}
  def handle_info({:soot_mqtt, _client, :disconnected}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  # ─── the call ───────────────────────────────────────────────────────

  defp fetch_action(%State{bundle: nil}, _name), do: {:error, :unknown_action}

  defp fetch_action(%State{} = state, name) do
    cond do
      action = state.actions[name] -> {:ok, action}
      Enum.any?(Bundle.actions(state.bundle), &(&1.name == name)) -> unusable(state, name)
      true -> {:error, :unknown_action}
    end
  end

  # In the bundle but not in `actions`: say why.
  defp unusable(state, name) do
    action = Enum.find(Bundle.actions(state.bundle), &(&1.name == name))

    with :ok <- check_formats(action),
         {:ok, identity} <- fetch_identity(state.storage),
         {:ok, _rendered} <- render(action, identity) do
      {:error, :reply_not_subscribed}
    end
  end

  defp check_formats(action) do
    formats = [action.payload_format | if(action.reply, do: [action.reply_format], else: [])]

    case Enum.find(formats, &(not Payload.supported?(&1))) do
      nil -> :ok
      format -> {:error, {:unsupported_format, format}}
    end
  end

  defp request(state, %{reply: false} = action, body, _opts, _from) do
    {:reply, publish(state, action, body, []), state}
  end

  defp request(state, action, body, opts, from) do
    id = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    response_topic = action.topic <> "/reply/" <> id

    case publish(state, action, body, response_topic: response_topic, correlation_data: id) do
      :ok ->
        timeout = Keyword.get(opts, :timeout, action.timeout)
        timer = Process.send_after(self(), {:action_timeout, id}, timeout)
        pending = Map.put(state.pending, id, %{from: from, timer: timer, action: action})
        {:noreply, %{state | pending: pending}}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  defp publish(state, action, body, extra) do
    MQTT.Client.publish(
      state.mqtt_client,
      action.topic,
      body,
      [qos: action.qos, content_type: Payload.content_type(action.payload_format)] ++ extra
    )
  end

  defp decode_reply(action, %Message{payload: payload}) do
    case Payload.decode(action.reply_format, payload) do
      {:ok, %{"ok" => true} = reply} -> {:ok, Map.get(reply, "result")}
      {:ok, %{"ok" => false} = reply} -> {:error, {:action_failed, reply["error"]}}
      {:ok, other} -> {:error, {:unexpected_reply, other}}
      {:error, {:invalid_payload, detail}} -> {:error, {:invalid_reply, detail}}
      {:error, other} -> {:error, {:invalid_reply, other}}
    end
  end

  # ─── the bundle's actions and their reply subscriptions ─────────────

  defp sync(%State{} = state) do
    actions = usable(state)

    wanted =
      for {_name, %{reply: true} = action} <- actions,
          Payload.supported?(action.reply_format),
          into: %{},
          do: {action.reply_topic, action.qos}

    for {filter, _qos} <- state.subscribed, not Map.has_key?(wanted, filter) do
      _ = MQTT.Client.unsubscribe(state.mqtt_client, filter)
    end

    me = self()

    subscribed =
      for {filter, qos} <- wanted,
          Map.has_key?(state.subscribed, filter) or
            subscribe(state.mqtt_client, filter, qos, me) == :ok,
          into: %{},
          do: {filter, qos}

    # An action whose replies cannot be heard is not offered.
    actions =
      Map.filter(actions, fn {_name, action} ->
        not action.reply or Map.has_key?(subscribed, action.reply_topic)
      end)

    %{state | actions: actions, subscribed: subscribed}
  end

  defp subscribe(client, filter, qos, me) do
    handler = fn msg -> send(me, {:action_reply, msg}) end

    with {:error, reason} <- MQTT.Client.subscribe(client, filter, qos, handler) do
      Logger.error("actions: could not subscribe to #{filter}: #{inspect(reason)}")
      {:error, reason}
    end
  end

  defp usable(%State{bundle: nil}), do: %{}

  defp usable(%State{} = state) do
    case identity(state.storage) do
      nil ->
        %{}

      identity ->
        for action <- state.bundle |> Bundle.actions() |> Enum.uniq_by(& &1.name),
            {:ok, action} <- [render(action, identity)],
            into: %{},
            do: {action.name, action}
    end
  end

  defp render(action, identity) do
    with {:ok, topic} <- Bundle.render(action.topic, identity),
         {:ok, reply_topic} <- render_reply(action, identity) do
      {:ok, %{action | topic: topic, reply_topic: reply_topic}}
    end
  end

  defp render_reply(%{reply: false}, _identity), do: {:ok, nil}
  defp render_reply(%{reply_topic: pattern}, identity), do: Bundle.render(pattern, identity)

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
