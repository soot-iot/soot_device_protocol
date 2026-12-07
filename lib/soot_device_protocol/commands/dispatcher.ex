defmodule SootDeviceProtocol.Commands.Dispatcher do
  @moduledoc """
  Receives the commands the backend sends this device and runs the
  handlers registered for them.

  The device supplies handlers by command name; everything else about a
  command comes from `commands.json` of the contract bundle
  (`SootDeviceProtocol.Contract.Bundle.commands/1`): the topic (its
  `:tenant_id` / `:device_id` placeholders filled with the enrolled
  identity), the QoS, the payload format, and whether and how to reply.
  There are no default topics: a handler whose command the bundle does
  not list is not subscribed anywhere.

      Dispatcher.start_link(
        mqtt_client: client,
        storage: storage,
        handlers: %{
          "reboot" => fn _payload, _meta -> :ok end,
          "read_config" => fn %{"key" => key}, _meta -> {:reply, %{"value" => lookup(key)}} end
        }
      )

  ## When subscriptions are made

  At start (from the bundle cached in storage), whenever
  `apply_contract/2` hands over a new bundle
  (`SootDeviceProtocol.Supervisor` wires the contract refresher to it),
  and on every MQTT (re)connect, which is also how a device that was
  not enrolled yet at start gets its subscriptions. Each time the
  wanted set is compared with the current one: topics that are gone
  are unsubscribed, new ones subscribed.

  When a bundle is applied the dispatcher logs a warning for each
  handler without a command in the bundle and each bundle command
  without a handler, and an error for a command whose `payload_format`
  or `reply_format` this build cannot handle
  (`SootDeviceProtocol.Payload.supported?/1`); such a command is not
  subscribed.

  ## Handlers

  A handler is `(payload, meta) -> result`. It runs in the dispatcher
  process, one command at a time.

  `payload` is the message body decoded with the command's
  `payload_format`: `:json` and `:cbor` give the decoded term, `:opaque`
  the binary, `:empty` gives `nil`, `:arrow_ipc` gives
  `%{schema: _, batches: _}`. A body that does not decode is answered
  with an `invalid_payload` error and the handler is not called.

  `meta` is `%{name: String.t(), command: map(), message: Message.t()}`.

  | result            | reply (only for a `reply: true` command)                |
  |-------------------|----------------------------------------------------------|
  | `:ok`             | success with no content                                  |
  | `{:reply, term}`  | `term` encoded with the command's `reply_format`         |
  | `{:error, reason}`| an error reply; `reason` is an atom or string, else `command_error` |
  | raises            | an error reply `handler_crashed`                         |

  ## Replies

  A `reply: true` command arrives with an MQTT 5 response topic
  (`<topic>/reply/<id>`) and correlation data. The reply goes to that
  topic, with the same correlation data, at the command's QoS, and only
  if the topic matches the command's `reply_topic` pattern; a request
  naming any other response topic is run but not answered. A command
  without `reply: true` is never answered.

  Every reply carries the MQTT 5 user property `soot-status` (`ok` or
  `error`), and an error reply also `soot-error` with the error code.
  The body is in the declared `reply_format`:

  | `reply_format`      | success without content | error                                             |
  |---------------------|-------------------------|---------------------------------------------------|
  | `:json`, `:cbor`    | `{"ok": true}`          | `{"ok": false, "error": code, "reason": text}`    |
  | `:opaque`           | empty                   | the error code as text                            |
  | `:empty`, `:arrow_ipc` | empty                | empty (the user properties say what happened)     |
  """

  use GenServer
  require Logger

  alias SootDeviceProtocol.Contract.Bundle
  alias SootDeviceProtocol.{Enrollment, MQTT, Payload, Storage}
  alias SootDeviceProtocol.MQTT.Message

  defmodule State do
    @moduledoc false
    defstruct [:mqtt_client, :storage, :bundle, :reviewed, handlers: %{}, active: %{}]
  end

  @type handler :: (term(), map() -> :ok | {:reply, term()} | {:error, term()})

  # ─── client API ──────────────────────────────────────────────────────

  @doc """
  Start the dispatcher.

    * `:mqtt_client` (required) — the `SootDeviceProtocol.MQTT.Client`.
    * `:storage` (required) — where the enrolled identity and the
      cached bundle are read from.
    * `:handlers` — `%{name => handler}`, names as strings or atoms.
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
  Use `bundle` from now on: subscribe to the commands it lists for the
  registered handlers and drop subscriptions it no longer lists.
  Asynchronous, so it is safe to call from the contract refresher's
  `:on_change`.
  """
  @spec apply_contract(GenServer.server(), Bundle.t()) :: :ok
  def apply_contract(server \\ __MODULE__, %Bundle{} = bundle),
    do: GenServer.cast(server, {:apply_contract, bundle})

  @doc "Register or replace the handler for the command `name`."
  @spec register(GenServer.server(), String.t() | atom(), handler()) :: :ok
  def register(server \\ __MODULE__, name, handler) when is_function(handler, 2),
    do: GenServer.call(server, {:register, to_string(name), handler})

  @doc "Drop a command's handler and subscription."
  @spec unregister(GenServer.server(), String.t() | atom()) :: :ok
  def unregister(server \\ __MODULE__, name),
    do: GenServer.call(server, {:unregister, to_string(name)})

  @doc "The names of the commands currently subscribed to."
  @spec list(GenServer.server()) :: [String.t()]
  def list(server \\ __MODULE__), do: GenServer.call(server, :list)

  @doc "The topic each subscribed command arrives on."
  @spec topics(GenServer.server()) :: %{required(String.t()) => String.t()}
  def topics(server \\ __MODULE__), do: GenServer.call(server, :topics)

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
      opts
      |> Keyword.get(:handlers, %{})
      |> Map.new(fn {name, handler} when is_function(handler, 2) ->
        {to_string(name), handler}
      end)

    state = %State{
      mqtt_client: mqtt,
      storage: storage,
      handlers: handlers,
      bundle: Keyword.get(opts, :bundle) || cached_bundle(storage)
    }

    _ = MQTT.Client.watch(mqtt, self())
    {:ok, sync(state)}
  end

  @impl true
  def handle_call({:register, name, handler}, _from, state) do
    state = %{state | handlers: Map.put(state.handlers, name, handler), reviewed: nil}
    {:reply, :ok, sync(state)}
  end

  def handle_call({:unregister, name}, _from, state) do
    {:reply, :ok, sync(%{state | handlers: Map.delete(state.handlers, name)})}
  end

  def handle_call(:list, _from, state) do
    {:reply, state.active |> Map.keys() |> Enum.sort(), state}
  end

  def handle_call(:topics, _from, state) do
    {:reply, Map.new(state.active, fn {name, command} -> {name, command.topic} end), state}
  end

  @impl true
  def handle_cast({:apply_contract, %Bundle{} = bundle}, state) do
    {:noreply, sync(%{state | bundle: bundle})}
  end

  def handle_cast(:refresh, state), do: {:noreply, sync(state)}

  @impl true
  def handle_info({:command_inbound, name, topic, %Message{} = msg}, state) do
    case Map.get(state.active, name) do
      %{topic: ^topic} = command ->
        run_command(state, command, Map.fetch!(state.handlers, name), msg)

      _ ->
        Logger.debug("command #{name} on #{topic} is no longer subscribed; dropping")
    end

    {:noreply, state}
  end

  # Enrollment may have finished since the last look.
  def handle_info({:soot_mqtt, _client, :connected}, state), do: {:noreply, sync(state)}
  def handle_info({:soot_mqtt, _client, :disconnected}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  # ─── subscriptions ──────────────────────────────────────────────────

  defp sync(%State{} = state) do
    wanted = wanted(state)
    state = review(state)

    gone =
      for {name, command} <- state.active,
          wanted[name] == nil or wanted[name].topic != command.topic,
          do: {name, command}

    Enum.each(gone, fn {_name, command} ->
      _ = MQTT.Client.unsubscribe(state.mqtt_client, command.topic)
    end)

    kept = Map.drop(state.active, Enum.map(gone, &elem(&1, 0)))

    active =
      Enum.reduce(wanted, kept, fn {name, command}, acc ->
        cond do
          Map.has_key?(acc, name) ->
            Map.put(acc, name, command)

          subscribe(state.mqtt_client, command) == :ok ->
            Map.put(acc, name, command)

          true ->
            acc
        end
      end)

    %{state | active: active}
  end

  # The commands to be subscribed to: in the bundle, with a handler, in
  # formats this build handles, on a topic the identity fills.
  defp wanted(%State{bundle: nil}), do: %{}

  defp wanted(%State{} = state) do
    case identity(state.storage) do
      nil ->
        %{}

      identity ->
        for command <- declared(state.bundle),
            Map.has_key?(state.handlers, command.name),
            supported?(command),
            {:ok, command} <- [render(command, identity)],
            into: %{},
            do: {command.name, command}
    end
  end

  defp declared(bundle), do: bundle |> Bundle.commands() |> Enum.uniq_by(& &1.name)

  defp supported?(command) do
    Payload.supported?(command.payload_format) and
      (not command.reply or Payload.supported?(command.reply_format))
  end

  defp render(command, identity) do
    with {:ok, topic} <- Bundle.render(command.topic, identity),
         {:ok, reply_topic} <- render_reply(command, identity) do
      {:ok, %{command | topic: topic, reply_topic: reply_topic}}
    end
  end

  defp render_reply(%{reply: false}, _identity), do: {:ok, nil}
  defp render_reply(%{reply_topic: pattern}, identity), do: Bundle.render(pattern, identity)

  defp subscribe(client, %{name: name, topic: topic, qos: qos}) do
    me = self()
    handler = fn msg -> send(me, {:command_inbound, name, topic, msg}) end

    with {:error, reason} <- MQTT.Client.subscribe(client, topic, qos, handler) do
      Logger.error("command #{name}: could not subscribe to #{topic}: #{inspect(reason)}")
      {:error, reason}
    end
  end

  # Say once per bundle (and set of handlers) what does not line up.
  defp review(%State{bundle: nil} = state), do: state

  defp review(%State{bundle: bundle, reviewed: reviewed} = state) do
    key = {bundle.fingerprint, state.handlers |> Map.keys() |> Enum.sort()}

    if key != reviewed do
      all = Bundle.commands(bundle)
      commands = Enum.uniq_by(all, & &1.name)
      names = MapSet.new(commands, & &1.name)

      for name <- Map.keys(state.handlers), not MapSet.member?(names, name) do
        Logger.warning(
          "command handler #{inspect(name)} has no command in the contract bundle; " <>
            "it is not subscribed to anything"
        )
      end

      for command <- commands, not Map.has_key?(state.handlers, command.name) do
        Logger.warning(
          "the contract bundle declares the command #{inspect(command.name)} " <>
            "(#{command.resource}) but the device has no handler for it"
        )
      end

      for command <- all -- commands do
        Logger.warning(
          "the contract bundle declares the command #{inspect(command.name)} more than once; " <>
            "ignoring the one of #{command.resource}"
        )
      end

      for command <- commands, Map.has_key?(state.handlers, command.name) do
        review_command(command)
      end
    end

    %{state | reviewed: key}
  end

  defp review_command(command) do
    if not supported?(command) do
      Logger.error(
        "command #{inspect(command.name)} is declared with payload_format " <>
          "#{inspect(command.payload_format)} / reply_format #{inspect(command.reply_format)}, " <>
          "which this build cannot handle (`:cbor` needs the :cbor dependency); " <>
          "the command is not subscribed"
      )
    end

    with {:error, reason} <- Bundle.render(command.topic, %{tenant_id: "t", device_id: "d"}) do
      Logger.error(
        "command #{inspect(command.name)}: cannot fill the topic #{command.topic}: " <>
          inspect(reason)
      )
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

  # ─── execution ──────────────────────────────────────────────────────

  defp run_command(state, command, handler, %Message{} = msg) do
    case Payload.decode(command.payload_format, msg.payload) do
      {:ok, payload} ->
        meta = %{name: command.name, command: command, message: msg}
        reply(state, command, msg, invoke(command, handler, payload, meta))

      {:error, reason} ->
        Logger.warning("command #{command.name} rejected: #{inspect(reason)}")
        reply(state, command, msg, {:error, :invalid_payload, inspect(reason)})
    end
  end

  defp invoke(command, handler, payload, meta) do
    case handler.(payload, meta) do
      :ok ->
        :ok

      {:reply, term} ->
        {:reply, term}

      {:error, reason} ->
        Logger.warning("command #{command.name} handler error: #{inspect(reason)}")
        {:error, error_code(reason), error_text(reason)}

      other ->
        Logger.warning("command #{command.name} handler returned unexpected #{inspect(other)}")
        {:error, :invalid_handler_result, "the handler returned an unexpected value"}
    end
  rescue
    error ->
      Logger.error(
        "command #{command.name} handler raised: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      {:error, :handler_crashed, "the handler raised"}
  end

  defp error_code(reason) when is_atom(reason), do: reason
  defp error_code(reason) when is_binary(reason), do: reason
  defp error_code(_other), do: :command_error

  defp error_text(reason) when is_binary(reason), do: reason
  defp error_text(reason), do: inspect(reason)

  defp reply(_state, %{reply: false}, _msg, _outcome), do: :ok
  defp reply(_state, _command, %Message{response_topic: nil}, _outcome), do: :ok

  defp reply(state, command, %Message{response_topic: topic} = msg, outcome) do
    if MQTT.Client.topic_matches?(command.reply_topic, topic) do
      {status, body} = encode_outcome(command, outcome)

      result =
        MQTT.Client.publish(state.mqtt_client, topic, body,
          qos: command.qos,
          content_type: Payload.content_type(command.reply_format),
          correlation_data: msg.correlation_data,
          user_properties: status
        )

      with {:error, reason} <- result do
        Logger.warning("command #{command.name}: reply not published: #{inspect(reason)}")
      end
    else
      Logger.warning(
        "command #{command.name}: not replying, the response topic #{inspect(topic)} " <>
          "is not #{command.reply_topic}"
      )
    end

    :ok
  end

  defp encode_outcome(command, {:reply, term}) do
    case Payload.encode(command.reply_format, term) do
      {:ok, body} ->
        {[{"soot-status", "ok"}], body}

      {:error, reason} ->
        Logger.error(
          "command #{command.name}: the handler's reply does not encode as " <>
            "#{command.reply_format}: #{inspect(reason)}"
        )

        encode_outcome(command, {:error, :invalid_reply, "the reply could not be encoded"})
    end
  end

  defp encode_outcome(command, :ok) do
    {[{"soot-status", "ok"}], status_body(command.reply_format, %{"ok" => true}, "")}
  end

  defp encode_outcome(command, {:error, code, text}) do
    code = to_string(code)
    document = %{"ok" => false, "error" => code, "reason" => text}

    {[{"soot-status", "error"}, {"soot-error", code}],
     status_body(command.reply_format, document, code)}
  end

  defp status_body(format, document, _text) when format in [:json, :cbor] do
    {:ok, body} = Payload.encode(format, document)
    body
  end

  defp status_body(:opaque, _document, text), do: text
  defp status_body(_format, _document, _text), do: ""
end
