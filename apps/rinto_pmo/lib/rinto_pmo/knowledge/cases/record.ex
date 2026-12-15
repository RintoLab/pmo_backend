defmodule RintoPMO.Knowledge.Cases.Record do
  @moduledoc false
  use RintoPMO, :schema

  schema "cases" do
    field :current_revision_id, UUIDv7
    field :registered_by_id, UUIDv7
    field :registered_by, :map
    field :registered_at, :utc_datetime_usec
    field :registered_via, :string
    field :updated_at, :utc_datetime_usec
  end
end
