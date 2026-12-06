defmodule RintoPMOWeb.V1.DocumentRevisionController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Utils
  alias RintoPMOWeb.Plugs.ActorToken

  def index(conn, %{"document_id" => document_id}) do
    document = get_document!(document_id)
    revisions = Utils.module(:documents).list_revisions(document)

    render(conn, :index, revisions: revisions)
  end

  def show(conn, %{"document_id" => document_id, "revision_id" => revision_id}) do
    document = get_document!(document_id)
    revision = Utils.module(:documents).get_revision!(document, revision_id)

    render(conn, :show, revision: revision)
  end

  @doc "Publishes only the owner's selected formal net changes."
  def commit(conn, %{"document_id" => document_id} = params) do
    document = get_document!(document_id)

    attrs =
      params
      |> Map.delete("document_id")
      |> Map.put("actor_id", ActorToken.current_actor!(conn).id)

    with {:ok, publication} <- Utils.module(:documents).commit_proposals(document, attrs) do
      conn
      |> put_status(:created)
      |> render(:published, publication: publication)
    end
  end

  defp get_document!(document_id) do
    Utils.module(:documents).get_document!(document_id)
  end
end
