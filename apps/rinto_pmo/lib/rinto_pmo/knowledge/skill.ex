defmodule RintoPMO.Knowledge.Skill do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Knowledge.Habit

  schema "skill_records" do
    field :name, :string
    field :artifact_ref, :string
    field :recorded_at, :utc_datetime_usec
    field :recorded_via, :map

    many_to_many :habits, Habit, join_through: "skill_sources"
  end
end
