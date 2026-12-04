defmodule RintoPMO.Requirements.MulticaIssue do
  @moduledoc "A PMO requirement's explicitly registered reference to a Multica issue."

  use RintoPMO, :schema

  alias RintoPMO.Requirements.Requirement

  @primary_key false
  schema "requirement_multica_issues" do
    belongs_to :requirement, Requirement, primary_key: true
    field :issue_id, Ecto.UUID, primary_key: true
  end
end
