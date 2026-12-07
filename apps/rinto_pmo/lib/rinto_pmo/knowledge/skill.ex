defmodule RintoPMO.Knowledge.Skill do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Knowledge.Fact

  schema "skill_records" do
    field :current_revision_id, UUIDv7
    field :name, :string
    field :actor_id, UUIDv7
    field :content_seq, :integer, default: 1
    field :body, :string
    field :approved_at, :utc_datetime_usec
    field :approved_by, UUIDv7
    field :artifact_ref, :string
    field :recorded_at, :utc_datetime_usec
    field :recorded_via, :map

    many_to_many :habits, Fact,
      join_through: "skill_sources",
      join_keys: [skill_id: :id, habit_id: :id],
      where: [type: :habit]
  end
end
