defmodule RintoPMO.Knowledge.SkillRevisionFile do
  @moduledoc false
  use RintoPMO, :schema

  @primary_key false
  schema "skill_revision_files" do
    field :skill_revision_id, UUIDv7, primary_key: true
    field :path, :string, primary_key: true
    field :normalized_path, :string
    field :content, :string
  end
end
