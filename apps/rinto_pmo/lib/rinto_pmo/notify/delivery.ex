defmodule RintoPMO.Notify.Delivery do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "notify_deliveries" do
    field :bot_id, :binary_id
    field :binding_version, :integer
    field :kind, :string
    field :source, :string
    field :event_id, :string
    field :payload, :map, redact: true
    field :digest, :binary
    field :priority, :integer
    field :status, :string
    field :attempts, :integer, default: 0
    field :first_attempt_at, :utc_datetime_usec
    field :next_attempt_at, :utc_datetime_usec, virtual: true
    field :sent_at, :utc_datetime_usec
    field :dispatch_job_id, :integer
    field :lease_id, :binary_id
    field :lease_until, :utc_datetime_usec
    field :lease_attempt, :integer
    field :in_flight, :boolean, default: false
    field :ambiguous, :boolean, default: false
    field :message_id, :string
    field :error_code, :string
    timestamps(type: :utc_datetime_usec)
  end
end
