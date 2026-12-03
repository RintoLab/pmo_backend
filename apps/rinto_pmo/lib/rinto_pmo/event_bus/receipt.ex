defmodule RintoPMO.EventBus.Receipt do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "bus_receipts" do
    field :source, :string
    field :inbound_webhook_id, :binary_id
    field :event_id, :string
    field :type, :string
    field :payload, :map
    field :card_version, :integer
    field :card_context, :map
    field :card_browser_base, :string
    field :digest, :binary
    field :accepted_at, :utc_datetime_usec
    field :job_id, :integer
    field :routing_error, :string
    field :failed, :boolean, default: false
  end
end
