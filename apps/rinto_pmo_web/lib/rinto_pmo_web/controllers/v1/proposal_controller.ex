defmodule RintoPMOWeb.V1.ProposalController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents.{NativeProposals, Scope, WorkingCopies}
  alias RintoPMO.Utils
  alias RintoPMOWeb.Plugs.ActorToken

  def index(conn, %{"document_id" => id} = params) do
    document = document(id)

    with {:ok, filter} <- WorkingCopies.filter(params),
         {:ok, review} <- review(document, ActorToken.current_actor!(conn), filter) do
      json(conn, %{data: review.proposals, meta: review.meta})
    end
  end

  def show(conn, %{"document_id" => id, "proposal_id" => proposal_id}) do
    with {:ok, change} <- WorkingCopies.show(document(id), proposal_id) do
      json(conn, %{data: change})
    end
  end

  def pin(conn, %{"document_id" => id, "proposal_id" => proposal_id} = params) do
    with {:ok, change} <- WorkingCopies.pin_scoped(id, proposal_id, params) do
      json(conn, %{data: change})
    end
  end

  defp review(document, actor, filter) do
    if Scope.ownership(document) in [:native, :requirement],
      do: NativeProposals.review(document.id, actor, filter),
      else: legacy_review(document, filter)
  end

  defp legacy_review(document, filter) do
    with {:ok, review} <- WorkingCopies.review(document, filter) do
      {:ok, Map.put(review, :meta, %{current_revision_id: review.current_revision_id})}
    end
  end

  defp document(id), do: Utils.module(:documents).get_document!(id)
end
