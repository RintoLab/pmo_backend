defmodule RintoPMO.EventBus.Channel do
  @moduledoc """
  A trusted channel executes one send (no private retry loop). The stable
  delivery ID can serve as the downstream idempotency key. Target IDs are
  immutable destination identities, not addresses supplied by the envelope.
  An adapter must check any channel-specific authorization before use.
  """
  @type result :: :ok | {:error, :rejected | :temporary | :unknown}
  @callback send_event(target_id :: binary(), delivery_id :: binary(), envelope :: map()) ::
              result() | {:observed, result(), map()}
end
