defmodule RintoPMOWeb.V1.RequirementJSON do
  alias RintoPMO.Projects.Project
  alias RintoPMO.Requirements.{Requirement, Tracking}
  alias RintoPMOWeb.V1.DocumentJSON
  alias RintoPMOWeb.V1.TaskJSON

  def schedule(%{result: result}) do
    %{data: Map.update!(result, :tasks, &Enum.map(&1, fn task -> TaskJSON.data(task) end))}
  end

  def index(%{requirements: requirements}) do
    tracking = Tracking.summaries(requirements)
    %{data: Enum.map(requirements, &data(&1, tracking[&1.id]))}
  end

  def show(%{requirement: requirement, documents: documents}) do
    {:ok, tracking} = Tracking.summary(requirement.id)

    %{
      data:
        Map.put(
          data(requirement, tracking),
          :documents,
          Enum.map(documents, &DocumentJSON.summary/1)
        )
    }
  end

  defp data(%Requirement{} = requirement, tracking) do
    fields =
      Map.take(requirement, [
        :id,
        :project_id,
        :parent_id,
        :child_count,
        :title,
        :description,
        :priority,
        :status,
        :status_sequence,
        :scope_revision,
        :stage,
        :archived_at,
        :inserted_at,
        :updated_at
      ])
      |> Map.put(:workload, requirement.workload)
      |> Map.put(:tracking, tracking)

    case requirement.project do
      %Project{} = project ->
        Map.put(fields, :project, Map.take(project, [:id, :slug, :name, :status]))

      _not_loaded ->
        fields
    end
  end
end
