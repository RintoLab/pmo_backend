defmodule RintoPMO.EventBus.InboundWebhook do
  @moduledoc "A persistent, addressable inbound event source, not a delivery target."

  use Ecto.Schema

  @type t :: %__MODULE__{id: Ecto.UUID.t(), name: String.t()}
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "bus_inbound_webhooks" do
    field :name, :string
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
