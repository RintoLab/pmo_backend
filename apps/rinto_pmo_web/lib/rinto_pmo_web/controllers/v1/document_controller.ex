defmodule RintoPMOWeb.V1.DocumentController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents
  alias RintoPMO.Documents.{Categories, NativeDocuments, NativeLibrary, Scope, ScopeTransfer}
  alias RintoPMO.Utils
  alias RintoPMOWeb.Plugs.ActorToken
  alias RintoPMOWeb.V1.DocumentFilter
  alias RintoPMOWeb.V1.DocumentLibraryParams
  alias RintoPMOWeb.V1.LabelFilterParams
  alias RintoPMOWeb.V1.TaskJSON

  def index(conn, %{"scope" => "requirement_candidates", "requirement_id" => requirement_id}) do
    with {:ok, documents} <- NativeLibrary.requirement_candidates(requirement_id) do
      render(conn, :index, documents: documents)
    end
  end

  def index(conn, params) do
    with {:ok, filter} <- DocumentFilter.parse(params),
         {:ok, label_filter} <- LabelFilterParams.parse_rest(conn.query_string, params),
         {:ok, scope} <- Scope.parse(params) do
      filter = filter |> Map.merge(label_filter) |> Map.merge(scope)
      documents = Utils.module(:documents).list_documents(filter)
      render(conn, :index, documents: documents)
    end
  end

  def library(conn, params) do
    with {:ok, filters} <- DocumentLibraryParams.parse(params) do
      page =
        if filters[:scope] == :native,
          do: NativeLibrary.page(filters),
          else: Documents.list_library(filters)

      render(conn, :library, page)
    end
  end

  def update(conn, %{"id" => id, "scope" => "requirement"} = params),
    do: transfer(conn, id, params)

  def update(conn, %{"id" => id, "requirement_id" => _} = params),
    do: transfer(conn, id, params)

  def update(conn, %{"id" => id, "scope" => "native", "category_id" => _} = params) do
    with :ok <- Scope.require_owner(ActorToken.current_actor!(conn)),
         {:ok, document} <- Categories.assign(id, params) do
      render(conn, :show, document: Documents.with_creator(document))
    end
  end

  def update(conn, %{"id" => id} = params) do
    context = Utils.module(:documents)

    with {:ok, document} <- context.update_document_metadata(context.get_document!(id), params) do
      render(conn, :show, document: document)
    end
  end

  defp transfer(conn, id, params) do
    actor = ActorToken.current_actor!(conn)

    with :ok <- Scope.require_owner(actor),
         {:ok, document} <- ScopeTransfer.perform(id, actor, params) do
      render(conn, :show, document: Documents.with_creator(document))
    end
  end

  def show(conn, %{"id" => id}) do
    document = Utils.module(:documents).get_document!(id)
    render(conn, :show, document: document)
  end

  @doc """
  Writes a document, credited to whoever is calling.

  Credits the authenticated actor, ignoring any actor supplied in the body.
  """
  def create(conn, %{"scope" => "native"} = params) do
    with {:ok, document} <- NativeDocuments.create(ActorToken.current_actor!(conn), params) do
      conn |> put_status(:created) |> render(:show, document: document)
    end
  end

  def create(conn, %{"requirement_id" => id} = params) when is_binary(id) and id != "" do
    if Map.get(params, "scope", "requirement") == "requirement",
      do: create_requirement(conn, params),
      else: {:error, :validation_error, %{scope: ["must be native or requirement"]}}
  end

  def create(_conn, %{"scope" => "requirement"}),
    do: {:error, :validation_error, %{requirement_id: ["is required for requirement creation"]}}

  def create(_conn, _params),
    do: {:error, :intent_required, %{missing: ["scope or explicit requirement_id"]}}

  defp create_requirement(conn, params) do
    attrs = Map.put(params, "actor_id", ActorToken.current_actor!(conn).id)

    with {:ok, document} <- Utils.module(:documents).create_document(attrs) do
      conn
      |> put_status(:created)
      |> render(:show, document: document)
    end
  end

  @doc """
  Reports how a Markdown body would be cut into blocks, creating nothing.

  The split is the server's decision, so this is the only way an author can see
  the grain before living with it.
  """
  def preview_blocks(conn, %{"scope" => "native"} = params) do
    with {:ok, %{title: title, body: body}} <- NativeDocuments.preview(params) do
      sections = [
        %{position: 0, role: :title, content: title}
        | Enum.map(Enum.with_index(body, 1), fn {text, position} ->
            %{position: position, role: :body, content: text}
          end)
      ]

      json(conn, %{data: %{blocks: sections}})
    end
  end

  def preview_blocks(conn, %{"markdown" => markdown}) when is_binary(markdown) do
    case Utils.module(:documents).preview_blocks(markdown) do
      {:ok, contents} -> render(conn, :preview_blocks, contents: contents)
      {:error, :unresolvable_references, _details} = error -> error
      {:error, _reason} -> {:error, :invalid_markdown, %{markdown: ["is invalid"]}}
    end
  end

  def preview_blocks(_conn, _params) do
    {:error, :bad_request, %{markdown: ["can't be blank"]}}
  end

  def publish_lock(conn, %{"id" => id} = params) do
    case NativeDocuments.update_lock(id, ActorToken.current_actor!(conn), params) do
      {:ok, document} ->
        render(conn, :show, document: Documents.with_creator(document))

      {:error, :unpublished_changes, details} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_status(:conflict)
        |> json(%{error: "unpublished_changes", message: "存在未提交的修改，请先提交修改", details: details})

      error ->
        error
    end
  end

  def delete(conn, %{"id" => id}) do
    context = Utils.module(:documents)
    document = context.get_document!(id)

    with {:ok, _document} <- context.archive_document(document) do
      send_resp(conn, :no_content, "")
    end
  end

  @doc """
  Adopts a `draft` document as a `formal` one.

  A person's action -- see `RintoPMO.Documents.formalize_document/1` -- so it is
  reachable only here. An `applied` document is
  refused: there is no way back along this axis.
  """
  def formalize(conn, %{"id" => id} = params) do
    context = Utils.module(:documents)

    with {:ok, document} <-
           Scope.requirement_action(
             id,
             ActorToken.current_actor!(conn),
             params,
             &context.formalize_document/1
           ) do
      render(conn, :show, document: Documents.with_creator(document))
    end
  end

  @doc """
  Pins a document so listings keep it at the front.

  A person's bookmark -- see `RintoPMO.Documents.pin_document/1` -- so it is
  reachable only here. Idempotent: pinning an
  already pinned document changes nothing.
  """
  def pin(conn, %{"id" => id}) do
    context = Utils.module(:documents)
    document = context.get_document!(id)

    with {:ok, document} <- context.pin_document(document) do
      render(conn, :show, document: document)
    end
  end

  @doc """
  Clears a document's pin.

  The mirror of `pin/2`. Idempotent: unpinning a document that was not pinned
  changes nothing.
  """
  def unpin(conn, %{"id" => id}) do
    context = Utils.module(:documents)
    document = context.get_document!(id)

    with {:ok, document} <- context.unpin_document(document) do
      render(conn, :show, document: document)
    end
  end

  @doc """
  Files an adopted task document as a work breakdown.

  A person must first adopt the task document with
  `POST /documents/{id}/formalize`.

  Answers `201` with every task created, in document order, using the same
  shape as `GET /tasks`.

  The document comes out `applied` and cannot be filed twice. Editing it
  afterwards changes nothing about the tasks, deliberately: work that turned
  out wrong is cancelled, work that is missing comes from another document.
  """
  def file_breakdown(conn, %{"id" => id} = params) do
    tasks_context = Utils.module(:tasks)

    with {:ok, tasks} <-
           Scope.requirement_action(
             id,
             ActorToken.current_actor!(conn),
             params,
             &tasks_context.file_breakdown/1
           ) do
      conn
      |> put_status(:created)
      |> put_view(TaskJSON)
      |> render(:index, tasks: tasks)
    end
  end

  def sync_tasks(conn, %{"id" => id} = params) do
    tasks_context = Utils.module(:tasks)
    attrs = Map.drop(params, ["id", "scope", "scope_binding_id", "expected_requirement_id"])

    with {:ok, result} <-
           Scope.requirement_action(
             id,
             ActorToken.current_actor!(conn),
             params,
             &tasks_context.sync_document(&1, attrs)
           ) do
      conn |> put_view(TaskJSON) |> render(:sync, result: result)
    end
  end
end
