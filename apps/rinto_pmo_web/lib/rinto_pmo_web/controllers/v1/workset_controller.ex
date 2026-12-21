defmodule RintoPMOWeb.V1.WorksetController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Reviews
  alias RintoPMOWeb.DraftBookContentPage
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
    with {:ok, q} <- ReviewFilter.query(params) do
      json(conn, %{data: Enum.map(Reviews.list_documents(id, q), &WorksetJSON.document_summary/1)})
    end
  end

  def document(conn, %{"id" => id, "document_id" => document_id}) do
    case DraftBookContentPage.rest(conn, :worksets, id, document_id) do
      :inline -> json(conn, %{data: WorksetJSON.document(Reviews.get_document!(id, document_id))})
      {:ok, page} -> json(conn, %{data: page})
      error -> error
    end
  end

  def create_document(conn, %{"id" => id}) do
    with {:ok, document} <- Reviews.create_document(id, conn.body_params) do
      conn |> put_status(:created) |> json(%{data: WorksetJSON.document(document)})
    end
  end

  def update_document(conn, %{"id" => id, "document_id" => document_id}) do
    with {:ok, document} <- Reviews.update_document(id, document_id, conn.body_params) do
      json(conn, %{data: WorksetJSON.document(document)})
    end
  end

  def revisions(conn, %{"id" => id, "document_id" => document_id}) do
    with :ok <- DraftBookContentPage.reject_history_paging(conn) do
      json(conn, %{
        data: Enum.map(Reviews.list_revisions(id, document_id), &WorksetJSON.revision_summary/1)
      })
    end
  end

  def revision(conn, %{"id" => id, "document_id" => document_id, "revision_id" => revision_id}) do
    with :ok <- DraftBookContentPage.reject_history_paging(conn) do
      json(conn, %{
        data: WorksetJSON.revision(Reviews.get_revision!(id, document_id, revision_id))
      })
    end
  end

  defp render_review(conn, id),
    do:
      render(conn, :show, workset: Reviews.get_review!(id), documents: Reviews.list_documents(id))
end
