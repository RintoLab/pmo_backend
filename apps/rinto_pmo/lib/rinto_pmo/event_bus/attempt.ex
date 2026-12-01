defmodule RintoPMO.EventBus.Attempt do
  @moduledoc false
  use Ecto.Schema
  @primary_key false
  schema "bus_attempts" do
    field :delivery_id, :binary_id, primary_key: true
    field :number, :integer, primary_key: true
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    field :state, :string
    field :reason, :string
    field :detail, :map
  end
end
