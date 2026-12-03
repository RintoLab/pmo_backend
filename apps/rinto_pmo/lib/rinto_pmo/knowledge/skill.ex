defmodule RintoPMO.Knowledge.Skill do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Knowledge.Habit

  schema "skill_records" do
    field :name, :string
    field :actor_id, UUIDv7
    field :content_seq, :integer, default: 1
    field :body, :string
    field :approved_at, :utc_datetime_usec
    field :approved_by, UUIDv7
    field :artifact_ref, :string
    field :recorded_at, :utc_datetime_usec
    field :recorded_via, :map

    many_to_many :habits, Habit, join_through: "skill_sources"
  end
end
