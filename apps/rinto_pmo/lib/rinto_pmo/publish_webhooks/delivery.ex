defmodule RintoPMO.PublishWebhooks.Delivery do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.PublishWebhooks.Attempt

  @type t :: %__MODULE__{}
  @statuses [:queued, :sending, :succeeded, :failed]

  schema "publish_webhook_deliveries" do
    field :rule_id, UUIDv7
    field :rule_name, :string
    field :event_id, UUIDv7
    field :test, :boolean
    field :body, :string
    field :status, Ecto.Enum, values: @statuses, default: :queued
    field :attempt_count, :integer, default: 1
    field :finished_at, :utc_datetime_usec
    has_many :attempts, Attempt

    timestamps(updated_at: false)
  end

  def statuses, do: @statuses
end
