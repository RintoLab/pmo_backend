defmodule RintoPMOWeb.V1.RequirementController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents
  alias RintoPMO.Requirements
  alias RintoPMOWeb.Plugs.ActorToken
  alias RintoPMOWeb.V1.{RequirementFilter, RequirementScheduleParams}

  def index(conn, params) do
    with {:ok, filters} <- RequirementFilter.parse_list(params),
         {:ok, window} <- RequirementScheduleParams.list_window(params) do
      {filters, allocations} = schedule_filter(filters, window)

      render(conn, :index,
        requirements: Requirements.search_requirements(filters),
        allocations: allocations
      )
    end
  end

  defp schedule_filter(filters, nil), do: {filters, nil}

  defp schedule_filter(filters, {from, to}) do
    allocations = Requirements.Scheduling.by_requirement(from, to)
    {Map.put(filters, :requirement_ids, Map.keys(allocations)), allocations}
  end

  def show(conn, %{"id" => value}) do
    with {:ok, id} <- requirement_id(value) do
      render_requirement(conn, Requirements.get_requirement!(id))
    end
  end

  def document_references(conn, %{"id" => value}) do
    with {:ok, id} <- requirement_id(value),
         {:ok, references} <- Requirements.list_document_references(id) do
      json(conn, %{data: references})
    end
  end

  def create(conn, _params) do
    attrs = conn.body_params

    with :ok <- RequirementFilter.validate_creation_parent(attrs["parent_id"]),
         {:ok, requirement} <-
           Requirements.create_requirement(
             attrs,
             ActorToken.current_actor!(conn).id,
             :rest
           ) do
      conn
      |> put_status(:created)
      |> render_requirement(Requirements.get_requirement!(requirement.id))
    end
  end

  def update(conn, %{"id" => value}) do
    with {:ok, id} <- requirement_id(value),
         {:ok, requirement} <-
           Requirements.update_requirement(Requirements.get_requirement!(id), conn.body_params) do
      render_requirement(conn, requirement)
    end
  end

  def delete(conn, %{"id" => value}) do
    with {:ok, id} <- requirement_id(value),
         {:ok, _requirement} <-
           Requirements.archive_requirement(Requirements.get_requirement!(id)) do
      send_resp(conn, :no_content, "")
    end
  end

  defp requirement_id(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :bad_request, %{id: ["is invalid"]}}
    end
  end

  defp render_requirement(conn, requirement) do
    documents = Documents.list_documents(%{requirement_id: requirement.id})

    render(conn, :show,
      requirement: requirement,
      include_schedule: true,
      documents: documents,
      multica_issues: Requirements.list_multica_issues(requirement)
    )
  end
end
