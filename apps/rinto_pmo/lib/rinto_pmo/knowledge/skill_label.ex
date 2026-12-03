defmodule RintoPMO.Knowledge.SkillLabel do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Knowledge.{Label, Skill}

  @primary_key false
  schema "skill_labels" do
    belongs_to :skill, Skill, primary_key: true
    belongs_to :label, Label, primary_key: true
  end
end
