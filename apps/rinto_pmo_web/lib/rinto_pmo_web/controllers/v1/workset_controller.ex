defmodule RintoPMOWeb.V1.WorksetController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Reviews
  alias RintoPMO.Reviews.{Authority, DraftBook}
  alias RintoPMOWeb.DraftBookContentPage
  alias RintoPMOWeb.Plugs.ActorToken
  alias RintoPMOWeb.V1.LabelFilterParams
  alias RintoPMOWeb.V1.ReviewFilter
  alias RintoPMOWeb.V1.WorksetJSON

  def index(conn, params) do
    with {:ok, filters} <- ReviewFilter.parse(params) do
      render(conn, :index, worksets: Reviews.list_reviews(filters))
    end
  end

  def show(conn, %{"id" => id}), do: render_review(conn, id)

  def create(conn, _params) do
    with {:ok, review} <- Reviews.create_review(conn.body_params) do
      conn |> put_status(:created) |> render_review(review.id)
    end
  end

  def update(conn, %{"id" => id}) do
    with {:ok, review} <- Reviews.update_review(id, conn.body_params) do
      render_review(conn, review.id)
    end
  end

  def delete(conn, %{"id" => id}) do
    with {:ok, _review} <- Reviews.set_archived(id, true), do: send_resp(conn, :no_content, "")
  end

  def restore(conn, %{"id" => id}) do
    with {:ok, review} <- Reviews.set_archived(id, false), do: render_review(conn, review.id)
  end

  def documents(conn, %{"id" => id} = params) do
    caller = ActorToken.draft_book_caller(conn)

    with {:ok, _} <- Authority.read(caller),
         {:ok, q} <- ReviewFilter.query(params),
         {:ok, label_filter} <- LabelFilterParams.parse_rest(conn.query_string, params),
         {:ok, documents} <- Reviews.directory(id, q, Map.to_list(label_filter)),
         {:ok, _} <- Authority.read(caller) do
      json(conn, %{data: Enum.map(documents, &WorksetJSON.document_summary/1)})
    end
  end

  def document(conn, %{"id" => id, "document_id" => document_id}) do
    case DraftBookContentPage.rest(conn, :worksets, id, document_id) do
      :inline ->
        with {:ok, item} <-
               DraftBook.read_document(ActorToken.draft_book_caller(conn), id, document_id),
             do: json(conn, %{data: WorksetJSON.document(item, include_content_ref: true)})

      {:ok, page} ->
        json(conn, %{data: page})

      error ->
        error
    end
  end

  def create_document(conn, %{"id" => id}) do
    with {:ok, document} <-
           DraftBook.create(ActorToken.draft_book_caller(conn), id, conn.body_params) do
      conn
      |> put_status(:created)
      |> json(%{data: WorksetJSON.document(document, include_content_ref: true)})
    end
  end

  def update_document(conn, %{"id" => id, "document_id" => document_id}) do
    with {:ok, document} <-
           DraftBook.update(ActorToken.draft_book_caller(conn), id, document_id, conn.body_params) do
      json(conn, %{data: WorksetJSON.document(document, include_content_ref: true)})
    end
  end

  def revisions(conn, %{"id" => id, "document_id" => document_id}) do
    with :ok <- DraftBookContentPage.reject_history_paging(conn),
         {:ok, versions} <-
           DraftBook.revisions(ActorToken.draft_book_caller(conn), id, document_id) do
      json(conn, %{
        data: Enum.map(versions, &WorksetJSON.revision_summary(&1, include_content_ref: true))
      })
    end
  end

  def revision(conn, %{"id" => id, "document_id" => document_id, "revision_id" => revision_id}) do
    with :ok <- DraftBookContentPage.reject_history_paging(conn),
         {:ok, version} <-
           DraftBook.read_revision(
             ActorToken.draft_book_caller(conn),
             id,
             document_id,
             revision_id
           ) do
      json(conn, %{
        data: Map.put(WorksetJSON.revision(version, include_content_ref: true), :workset_id, id)
      })
    end
  end

  defp render_review(conn, id) do
    caller = ActorToken.draft_book_caller(conn)

    with {:ok, _} <- Authority.read(caller),
         {:ok, %{review: workset, items: documents}} <- Reviews.list_book_documents(id),
         {:ok, _} <- Authority.read(caller) do
      render(conn, :show, workset: workset, documents: documents)
    end
  end
end
