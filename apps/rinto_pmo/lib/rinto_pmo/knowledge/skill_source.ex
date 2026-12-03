defmodule RintoPMO.Knowledge.SkillSource do
  @moduledoc false
  use RintoPMO, :schema

  @primary_key false
  schema "skill_sources" do
    field :skill_id, UUIDv7, primary_key: true
    field :habit_id, UUIDv7, primary_key: true
    field :recorded_at, :utc_datetime_usec
    field :recorded_via, :map
    field :covered_content_seq, :integer
    field :fully_covered, :boolean, default: false
  end
end
