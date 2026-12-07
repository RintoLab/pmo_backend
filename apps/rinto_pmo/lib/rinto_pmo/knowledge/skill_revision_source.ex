defmodule RintoPMO.Knowledge.SkillRevisionSource do
  @moduledoc false
  use RintoPMO, :schema

  @primary_key false
  schema "skill_revision_sources" do
    field :skill_revision_id, UUIDv7, primary_key: true
    field :source_id, UUIDv7, primary_key: true
    field :source_revision_id, UUIDv7, primary_key: true
  end
end
