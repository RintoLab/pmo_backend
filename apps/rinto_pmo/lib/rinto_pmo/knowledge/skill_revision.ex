defmodule RintoPMO.Knowledge.SkillRevision do
  @moduledoc false
  use RintoPMO, :schema

  schema "skill_revisions" do
    field :skill_id, UUIDv7
    field :content_seq, :integer
    field :name, :string
    field :summary, :string
    field :body, :string
  end
end
