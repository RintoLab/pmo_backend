defmodule RintoPMOWeb.V1.RequirementJSON do
  alias RintoPMO.Projects.Project
  alias RintoPMO.Requirements.{MulticaIssue, Requirement, Tracking}
  alias RintoPMOWeb.V1.DocumentJSON

  def index(%{requirements: requirements} = assigns) do
    tracking = Tracking.summaries(requirements)

    rows =
      Enum.map(requirements, fn requirement ->
        requirement
        |> data(tracking[requirement.id])
        |> list_schedule(requirement, assigns)
      end)

    %{data: rows}
  end

  defp list_schedule(row, requirement, %{allocations: allocations}) do
    row = schedule_intent(row, requirement)
    if allocations, do: Map.put(row, :allocations, allocations[requirement.id]), else: row
  end

  defp list_schedule(row, _requirement, _assigns), do: row
  defp schedule_intent(row, r), do: Map.put(row, :planned_start_on, r.planned_start_on)

  def show(%{requirement: requirement, documents: documents, multica_issues: issues} = assigns) do
    {:ok, tracking} = Tracking.summary(requirement.id)

    result =
      requirement
      |> data(tracking)
      |> Map.put(:documents, Enum.map(documents, &DocumentJSON.summary/1))
      |> Map.put(:multica_issues, issue_references(issues))

    %{
      data: if(assigns[:include_schedule], do: schedule_intent(result, requirement), else: result)
    }
  end

  @doc false
  def issue_references(issues) do
    origin = Application.get_env(:rinto_pmo_web, :multica_web_origin)
    Enum.map(issues, &issue_reference(&1, origin))
  end

  defp issue_reference(%MulticaIssue{issue_id: id, workspace_slug: slug}, origin) do
    # The stored slug is a validated path segment and the ID is a UUID.
    %{issue_id: id, url: if(origin, do: "#{origin}/#{slug}/issues/#{id}")}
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
