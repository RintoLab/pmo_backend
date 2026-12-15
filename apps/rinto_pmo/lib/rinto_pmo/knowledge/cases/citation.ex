defmodule RintoPMO.Knowledge.Cases.Citation do
  @moduledoc false
  use RintoPMO, :schema

  @primary_key false
  schema "habit_revision_cases" do
    field :habit_id, UUIDv7
    field :habit_revision_id, UUIDv7
    field :case_id, UUIDv7
    field :case_revision_id, UUIDv7
    field :change_kind, :string
    field :effect, :string
    field :impact_note, :string
  end
end
