defmodule RintoPMOWeb.V1.DocumentRevisionController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents
  alias RintoPMO.Documents.RevisionDiscussion
  alias RintoPMO.References.Guard
  alias RintoPMO.Utils
  alias RintoPMOWeb.Plugs.ActorToken
  alias RintoPMOWeb.V1.CommitController

  def index(conn, %{"document_id" => document_id}) do
    document = get_document!(document_id)
    revisions = Utils.module(:documents).list_revisions(document)

    render(conn, :index, revisions: revisions)
  end

  def show(conn, %{"document_id" => document_id, "revision_id" => revision_id}) do
    with {:ok, %{document: document, revision: revision}} <-
           RevisionDiscussion.read_revision(
             ActorToken.draft_book_caller(conn),
             document_id,
             revision_id
           ) do
      render(conn, :show, revision: revision, document: document)
    end
  end

  @doc "Publishes only the owner's selected formal net changes."
  def commit(conn, %{"document_id" => _, "action" => _} = params) do
    outer = Map.take(params, ["action", "preview_match"])
    entry = Map.drop(params, ["action", "preview_match"])
    CommitController.publication_action(conn, Map.put(outer, "commits", [entry]))
  end

  def commit(conn, %{"document_id" => document_id} = params) do
    document = get_document!(document_id)

    attrs =
      params
      |> Map.delete("document_id")
      |> Map.put("actor_id", ActorToken.current_actor!(conn).id)

    with :ok <- Guard.unwrap_error(Documents.reject_resolution_command(attrs)),
         {:ok, publication} <- Utils.module(:documents).commit_scoped_legacy(document, attrs) do
      conn
      |> put_status(:created)
      |> render(:published, publication: publication)
    end
  end

  defp get_document!(document_id) do
    Utils.module(:documents).get_document!(document_id)
  end
end
