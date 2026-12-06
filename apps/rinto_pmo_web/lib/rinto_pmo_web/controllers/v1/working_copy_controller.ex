defmodule RintoPMOWeb.V1.WorkingCopyController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents.WorkingCopies
  alias RintoPMO.Utils
  alias RintoPMOWeb.Plugs.ActorToken

  def show(conn, %{"document_id" => id}) do
    with {:ok, copy} <- WorkingCopies.read(document(id), ActorToken.current_actor!(conn)) do
      json(conn, %{data: copy})
    end
  end

  def save(conn, %{"document_id" => id} = attrs) do
    with {:ok, copy} <- WorkingCopies.save(document(id), ActorToken.current_actor!(conn), attrs) do
      json(conn, %{data: copy})
    end
  end

  def review(conn, %{"document_id" => id}) do
    with {:ok, review} <- WorkingCopies.review(document(id)) do
      json(conn, %{
        data: review.proposals,
        meta: %{current_revision_id: review.current_revision_id}
      })
    end
  end

  def change(conn, %{"document_id" => id, "proposal_id" => proposal_id}) do
    with {:ok, change} <- WorkingCopies.show(document(id), proposal_id) do
      json(conn, %{data: change})
    end
  end

  def pin(conn, %{"document_id" => id, "proposal_id" => proposal_id}) do
    with {:ok, change} <- WorkingCopies.pin(document(id), proposal_id) do
      json(conn, %{data: change})
    end
  end

  def publish(conn, %{"document_id" => id} = params) do
    attrs =
      params
      |> Map.take([
        "base_revision_id",
        "proposal_ids",
        "change_summary",
        "confirm_annotation_ids"
      ])
      |> Map.put("actor_id", ActorToken.current_actor!(conn).id)
      |> Map.put("working_changes", true)

    with {:ok, publication} <- Utils.module(:documents).commit_proposals(document(id), attrs) do
      conn
      |> put_status(:created)
      |> put_view(json: RintoPMOWeb.V1.DocumentRevisionJSON)
      |> render(:published, publication: publication)
    end
  end

  defp document(id), do: Utils.module(:documents).get_document!(id)
end
