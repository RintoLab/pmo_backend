defmodule RintoPMOWeb.V1.RequirementController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents
  alias RintoPMO.Requirements
  alias RintoPMO.Requirements.History
  alias RintoPMO.Reviews.Authority
  alias RintoPMOWeb.Plugs.ActorToken
  alias RintoPMOWeb.RequirementContentPage
  alias RintoPMOWeb.V1.{RequirementFilter, RequirementScheduleParams}

  def index(conn, params) do
    with {:ok, filters} <- RequirementFilter.parse_list(params),
         {:ok, window} <- RequirementScheduleParams.list_window(params) do
      {filters, allocations} = schedule_filter(filters, window)

      with {:ok, rows} <- Requirements.checked_search(filters) do
        render(conn, :index, requirements: rows, allocations: allocations)
      end
    end
  end

  defp schedule_filter(filters, nil), do: {filters, nil}

  defp schedule_filter(filters, {from, to}) do
    allocations = Requirements.Scheduling.by_requirement(from, to)
    {Map.put(filters, :requirement_ids, Map.keys(allocations)), allocations}
  end

  def show(conn, %{"id" => value}) do
    with {:ok, id} <- requirement_id(value) do
      case RequirementContentPage.rest(conn, id) do
        :inline -> inline(conn, id)
        {:ok, page} -> json(conn, %{data: page})
        error -> error
      end
    end
  end

  defp inline(conn, id) do
    with {:ok, requirement} <- Requirements.read_requirement(id),
         {:ok, _} <- Authority.read(caller(conn)) do
      render_requirement(conn, requirement, nil, true)
    end
  end

  def revisions(conn, %{"id" => value}) do
    with :ok <- exact_query(conn),
         {:ok, id} <- requirement_id(value),
         {:ok, rows} <- History.directory(caller(conn), id),
         do: json(conn, %{data: rows})
  end

  def revision(conn, %{"id" => value, "rid" => ref}) do
    with :ok <- exact_query(conn),
         {:ok, id} <- requirement_id(value),
         {:ok, rid} <- requirement_id(ref),
         {:ok, row} <- History.exact(caller(conn), id, rid),
         do: json(conn, %{data: row})
  end

  defp exact_query(%{query_string: ""}), do: :ok
  defp exact_query(_), do: {:error, :bad_request}
  defp caller(conn), do: ActorToken.draft_book_caller(conn)

  def document_references(conn, %{"id" => value}) do
    with {:ok, id} <- requirement_id(value),
         {:ok, references} <- Requirements.list_document_references(id) do
      json(conn, %{data: references})
    end
  end

  def create(conn, _params) do
    attrs = conn.body_params

    with :ok <- RequirementFilter.validate_creation_parent(attrs["parent_id"]),
         {:ok, outcome} <- Requirements.create_requirement(caller(conn), attrs) do
      render_write(put_status(conn, :created), outcome)
    end
  end

  def update(conn, %{"id" => value}) do
    with {:ok, id} <- requirement_id(value),
         {:ok, outcome} <- Requirements.update_requirement(caller(conn), id, conn.body_params) do
      render_write(conn, outcome)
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

  defp render_write(conn, %{result: "committed"} = receipt), do: json(conn, %{data: receipt})

  defp render_write(conn, {requirement, receipt}),
    do: render_requirement(conn, requirement, receipt.result)

  defp render_requirement(conn, requirement, result, include_content_ref \\ false) do
    documents = Documents.list_documents(%{requirement_id: requirement.id})

    render(conn, :show,
      requirement: requirement,
      include_schedule: true,
      include_content_ref: include_content_ref,
      result: result,
      documents: documents,
      multica_issues: Requirements.list_multica_issues(requirement)
    )
  end
end
