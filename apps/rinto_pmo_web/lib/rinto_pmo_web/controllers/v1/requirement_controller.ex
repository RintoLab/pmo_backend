defmodule RintoPMOWeb.V1.RequirementController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents
  alias RintoPMO.Projects
  alias RintoPMO.Requirements
  alias RintoPMOWeb.Plugs.ActorToken
  alias RintoPMOWeb.V1.{RequirementFilter, RequirementScheduleParams}

  def overview(conn, params), do: list(conn, :all, params)

  def index(conn, %{"project_slug" => slug} = params),
    do: list(conn, Projects.get_project_by_slug!(slug), params)

  defp list(conn, project, params) do
    with {:ok, filters} <- RequirementFilter.parse_list(project, params),
         {:ok, window} <- RequirementScheduleParams.list_window(params) do
      {filters, allocations} = schedule_filter(filters, window)

      render(conn, :index,
        requirements: Requirements.search_requirements(project, filters),
        allocations: allocations
      )
    end
  end

  defp schedule_filter(filters, nil), do: {filters, nil}

  defp schedule_filter(filters, {from, to}) do
    allocations = Requirements.Scheduling.by_requirement(from, to)
    {Map.put(filters, :requirement_ids, Map.keys(allocations)), allocations}
  end

  def show(conn, %{"project_slug" => slug, "id" => id}) do
    project = Projects.get_project_by_slug!(slug)
    render_requirement(conn, Requirements.get_requirement!(project, id))
  end

  def show_by_id(conn, %{"id" => value}) do
    with {:ok, id} <- requirement_id(value) do
      render_requirement(conn, Requirements.get_requirement_detail!(id))
    end
  end

  def document_references(conn, %{"id" => value}) do
    with {:ok, id} <- requirement_id(value),
         {:ok, references} <- Requirements.list_document_references(id) do
      json(conn, %{data: references})
    end
  end

  def create_unscoped(conn, _params) do
    attrs = conn.body_params

    with {:ok, project} <- creation_project(attrs),
         {:ok, requirement} <-
           Requirements.create_requirement(
             project,
             Map.delete(attrs, "project_slug"),
             ActorToken.current_actor!(conn).id,
             :rest
           ) do
      conn |> put_status(:created) |> render_requirement(requirement)
    end
  end

  def create(conn, %{"project_slug" => slug}) do
    project = Projects.get_project_by_slug!(slug)

    with {:ok, requirement} <-
           Requirements.create_requirement(
             project,
             conn.body_params,
             ActorToken.current_actor!(conn).id,
             :rest
           ) do
      conn |> put_status(:created) |> render_requirement(requirement)
    end
  end

  def update(conn, %{"project_slug" => slug, "id" => id}) do
    project = Projects.get_project_by_slug!(slug)
    requirement = Requirements.get_requirement!(project, id)

    with {:ok, requirement} <- Requirements.update_requirement(requirement, conn.body_params) do
      render_requirement(conn, requirement)
    end
  end

  def update_by_id(conn, %{"id" => value}) do
    with {:ok, id} <- requirement_id(value),
         {:ok, requirement} <-
           Requirements.update_requirement(Requirements.get_requirement!(id), conn.body_params) do
      render_requirement(conn, requirement)
    end
  end

  def delete(conn, %{"project_slug" => slug, "id" => id}) do
    project = Projects.get_project_by_slug!(slug)
    requirement = Requirements.get_requirement!(project, id)

    with {:ok, _requirement} <- Requirements.archive_requirement(requirement) do
      send_resp(conn, :no_content, "")
    end
  end

  defp creation_project(%{"project_slug" => slug} = attrs)
       when is_binary(slug) and slug != "" do
    if is_nil(attrs["parent_id"]) do
      {:ok, Projects.get_project_by_slug!(slug)}
    else
      {:error, :bad_request, %{parent_id: ["supply project_slug or parent_id, not both"]}}
    end
  end

  defp creation_project(%{"parent_id" => value} = attrs) when not is_nil(value) do
    if Map.has_key?(attrs, "project_slug") do
      {:error, :bad_request, %{project_slug: ["omit project_slug when supplying parent_id"]}}
    else
      with {:ok, id} <- requirement_id(value, :parent_id) do
        {:ok, Requirements.get_requirement!(id).project}
      end
    end
  end

  defp creation_project(_attrs),
    do: {:error, :bad_request, %{project_slug: ["supply project_slug or parent_id"]}}

  defp requirement_id(value, field \\ :id) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :bad_request, %{field => ["is invalid"]}}
    end
  end

  defp render_requirement(conn, requirement) do
    requirement =
      if Ecto.assoc_loaded?(requirement.project),
        do: requirement,
        else: Requirements.get_requirement!(requirement.id)

    documents = Documents.list_documents(%{requirement_id: requirement.id})

    render(conn, :show,
      requirement: requirement,
      include_schedule: true,
      documents: documents,
      multica_issues: Requirements.list_multica_issues(requirement)
    )
  end
end
