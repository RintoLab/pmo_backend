defmodule RintoPMO.Requirements.RequirementLabel do
  @moduledoc false
  use RintoPMO, :schema
  import Ecto.Query

  alias RintoPMO.Knowledge.Label
  alias RintoPMO.Requirements.Requirement

  @primary_key false
  schema "requirement_labels" do
    belongs_to :requirement, Requirement, primary_key: true
    belongs_to :label, Label, primary_key: true
  end

  def filter_requirements(query, ids, _mode) when ids in [nil, []], do: query

  def filter_requirements(query, ids, mode) do
    matching =
      from binding in __MODULE__,
        where: binding.label_id in ^ids,
        group_by: binding.requirement_id,
        select: binding.requirement_id

    matching =
      if mode == :all,
        do: having(matching, [b], count(b.label_id) == ^length(ids)),
        else: matching

    where(query, [r], r.id in subquery(matching))
  end
end
