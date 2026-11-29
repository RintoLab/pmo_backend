defmodule RintoPMO.PublishWebhooks.Attempt do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.PublishWebhooks.Delivery

  @type t :: %__MODULE__{}

  schema "publish_webhook_attempts" do
    belongs_to :delivery, Delivery
    field :number, :integer
    field :job_id, :integer
    field :destination, :binary, redact: true
    field :destination_host, :string
    field :destination_changed, :boolean, default: false
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    field :duration_ms, :integer
    field :http_status, :integer
    field :error, :string
  end
end
