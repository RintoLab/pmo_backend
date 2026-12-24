defmodule RintoPMOWeb.V1.RequirementJSON do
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
      |> Map.merge(%{
        content_source: requirement.content_source,
        body_revision_id: requirement.body_revision_id,
        blocks: requirement.body_blocks || []
      })
      |> with_content_ref(requirement, assigns[:include_content_ref])
      |> with_result(assigns[:result])
      |> Map.put(:documents, Enum.map(documents, &DocumentJSON.summary/1))
      |> Map.put(:multica_issues, issue_references(issues))

    %{
      data: if(assigns[:include_schedule], do: schedule_intent(result, requirement), else: result)
    }
  end

  defp with_content_ref(row, requirement, true)
       when is_binary(requirement.document_id) and is_binary(requirement.body_revision_id) do
    Map.merge(row, %{
      content_document_id: requirement.document_id,
      document_revision_id: requirement.body_revision_id
    })
  end

  defp with_content_ref(row, _requirement, _), do: row

  defp with_result(row, nil), do: row
  defp with_result(row, result), do: Map.put(row, :result, result)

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
    Map.take(requirement, [
      :id,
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
  end
end
