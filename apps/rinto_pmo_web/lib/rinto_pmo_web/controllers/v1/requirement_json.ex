defmodule RintoPMOWeb.V1.RequirementJSON do
  alias RintoPMO.Projects.Project
  alias RintoPMO.Requirements.Requirement
  alias RintoPMOWeb.V1.DocumentJSON
  alias RintoPMOWeb.V1.TaskJSON

  def schedule(%{result: result}) do
    %{data: Map.update!(result, :tasks, &Enum.map(&1, fn task -> TaskJSON.data(task) end))}
  end

  def index(%{requirements: requirements}), do: %{data: Enum.map(requirements, &data/1)}

  def show(%{requirement: requirement, documents: documents, multica_issue_ids: issue_ids}) do
    # Do not emit a guessed permalink while the deployment's UUID route is unverified.
    multica_issues = Enum.map(issue_ids, &%{issue_id: &1, url: nil})

    result =
      requirement
      |> data()
      |> Map.put(:documents, Enum.map(documents, &DocumentJSON.summary/1))
      |> Map.put(:multica_issues, multica_issues)

    %{data: result}
  end

  defp data(%Requirement{} = requirement) do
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
        :stage,
        :archived_at,
        :inserted_at,
        :updated_at
      ])
      |> Map.put(:workload, requirement.workload)

    case requirement.project do
      %Project{} = project ->
        Map.put(fields, :project, Map.take(project, [:id, :slug, :name, :status]))

      _not_loaded ->
        fields
    end
  end
end
