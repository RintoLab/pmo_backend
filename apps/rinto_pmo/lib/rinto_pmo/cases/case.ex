defmodule RintoPMO.Cases.Case do
  @moduledoc false
  use RintoPMO, :schema

  @type t :: %__MODULE__{}

  schema "cases" do
    field :title, :string
    field :conditions, :string
    field :options, {:array, :string}
    field :decision, :string
    field :rationale, :string
    field :decided_by, :map
    field :sources, {:array, :map}
    field :seq, :integer, default: 1
    field :created_at, :utc_datetime_usec
    field :created_by, UUIDv7
    field :channel, :string
    field :pending_delete_actor_id, UUIDv7
    field :pending_delete_channel, :string
    field :pending_delete_at, :utc_datetime_usec
  end
end
