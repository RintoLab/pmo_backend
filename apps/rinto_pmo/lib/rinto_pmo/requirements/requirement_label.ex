defmodule RintoPMO.Requirements.RequirementLabel do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Knowledge.Label
  alias RintoPMO.Requirements.Requirement

  @primary_key false
  schema "requirement_labels" do
    belongs_to :requirement, Requirement, primary_key: true
    belongs_to :label, Label, primary_key: true
  end
end
