defmodule RintoPMO.Cases.CaseEdit do
  @moduledoc false
  use RintoPMO, :schema

  @type t :: %__MODULE__{}

  schema "case_edits" do
    field :case_id, UUIDv7
    field :seq, :integer
    field :actor_id, UUIDv7
    field :channel, :string
    field :at, :utc_datetime_usec
    field :changed_fields, {:array, :string}
    field :note, :string
  end
end
