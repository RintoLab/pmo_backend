defmodule RintoPMOWeb.V1.ProposalController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents.WorkingCopies
  alias RintoPMO.Utils

  def index(conn, %{"document_id" => id} = params) do
    with {:ok, filter} <- WorkingCopies.filter(params),
         {:ok, review} <- WorkingCopies.review(document(id), filter) do
      json(conn, %{
        data: review.proposals,
        meta: %{current_revision_id: review.current_revision_id}
      })
    end
  end

  def show(conn, %{"document_id" => id, "proposal_id" => proposal_id}) do
    with {:ok, change} <- WorkingCopies.show(document(id), proposal_id) do
      json(conn, %{data: change})
    end
  end

  def pin(conn, %{"document_id" => id, "proposal_id" => proposal_id}) do
    with {:ok, change} <- WorkingCopies.pin(document(id), proposal_id) do
      json(conn, %{data: change})
    end
  end

  defp document(id), do: Utils.module(:documents).get_document!(id)
end
