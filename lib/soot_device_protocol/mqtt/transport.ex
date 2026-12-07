defmodule SootDeviceProtocol.MQTT.Transport do
  @moduledoc """
  Behavior every MQTT transport implements.

  The device-side runtime client (`SootDeviceProtocol.MQTT.Client`)
  calls these in the abstract; concrete implementations are:

    * `SootDeviceProtocol.MQTT.Transport.EMQTT` — production, talks to
      a real broker via `:emqtt`.
    * `SootDeviceProtocol.MQTT.Transport.Test` — in-memory; records
      calls and lets tests inject incoming messages.

  Connect to the broker, publish/subscribe under MQTT 5 semantics, and
  forward incoming messages to the owning process as
  `{:soot_mqtt_msg, %SootDeviceProtocol.MQTT.Message{}}`.

  A lost connection is reported to the owner as
  `{:soot_mqtt_disconnect, reason}`, or, when the transport state is a
  struct with a `:pid` field naming its connection process, as
  `{:soot_mqtt_disconnect, pid, reason}` or by that (linked) process
  exiting; reports about a pid other than the current one are ignored. The
  owner reconnects by calling `connect/2` again; a transport does not
  reconnect on its own.
  """

  alias SootDeviceProtocol.MQTT.Message

  @type state :: any()

  @callback connect(opts :: keyword(), owner :: pid()) :: {:ok, state()} | {:error, term()}
  @callback publish(state(), Message.t()) :: :ok | {:error, term()}
  @callback subscribe(state(), topic_filter :: String.t(), qos :: 0 | 1 | 2) ::
              :ok | {:error, term()}
  @callback unsubscribe(state(), topic_filter :: String.t()) :: :ok | {:error, term()}
  @callback disconnect(state()) :: :ok

  @doc """
  Whether the connection should be replaced although it is up, for
  example because it was authenticated with a certificate that has since
  been renewed.
  """
  @callback stale?(state()) :: boolean()

  @optional_callbacks stale?: 1
end
