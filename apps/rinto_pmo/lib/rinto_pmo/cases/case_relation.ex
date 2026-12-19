defmodule RintoPMO.Cases.CaseRelation do
  @moduledoc false
  use RintoPMO, :schema

  schema "case_relations" do
    field :from_case_id, UUIDv7
    field :to_case_id, UUIDv7
    field :kind, :string
    field :created_at, :utc_datetime_usec
    field :actor_id, UUIDv7
    field :channel, :string
  end
end
