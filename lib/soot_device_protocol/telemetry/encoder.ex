defmodule SootDeviceProtocol.Telemetry.Encoder do
  @moduledoc """
  Behaviour for the on-the-wire batch encoder.

  The pipeline hands the encoder the stream's schema descriptor (as
  published in the contract bundle) and the rows of one batch, each
  paired with its sequence number, oldest first. The encoder returns the
  request body and its content type, or `{:error, reason}` when a row
  does not fit the schema.

  `SootDeviceProtocol.Telemetry.Encoder.Arrow` is the default and the
  only encoder shipped: the backend ingests Arrow IPC streams and
  nothing else. The behaviour exists so a test or a non-standard
  backend can substitute its own through the pipeline's `:encoder`
  option.
  """

  @type entry :: {sequence :: non_neg_integer(), row :: map()}

  @callback encode(descriptor :: map() | list(), entries :: [entry()]) ::
              {:ok, %{body: binary(), content_type: String.t()}} | {:error, term()}
end
