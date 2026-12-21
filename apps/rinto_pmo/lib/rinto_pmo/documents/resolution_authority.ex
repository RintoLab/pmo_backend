defmodule RintoPMO.Documents.ResolutionAuthority do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Actors.Actor
  alias RintoPMO.MCPCredentials

  # The caller holds the parent document lock. A shared lock (not KEY SHARE)
  # orders this admission against actor updates and credential revocation.
  def lock_actor(repo, %{id: id}, action) do
    true = repo.in_transaction?()

    case repo.one(from a in Actor, where: a.id == ^id, lock: "FOR SHARE") do
      %Actor{enabled: true, archived_at: nil, source: source} = current
      when source in [:human, :multica] ->
        if action == :owner and source != :human, do: forbidden(), else: {:ok, current}

      _ ->
        forbidden()
    end
  end

  def authorize_own(repo, actor, transport) do
    with {:ok, current} <- lock_actor(repo, actor, :editor),
         :ok <- transport_grant(repo, current, transport) do
      {:ok, current}
    end
  end

  def permissions(document, actor) do
    owner = actor.source == :human
    writable = is_nil(document.archived_at)

    %{
      review_all_pending: owner,
      resolve_pending: owner and writable,
      unlock: owner and writable,
      read_resolution_history: if(owner, do: "all", else: "own"),
      save_own_pending_with_receipt: writable
    }
  end

  defp transport_grant(_repo, _actor, :rest), do: :ok

  defp transport_grant(repo, actor, {:mcp, credential_id}) when is_binary(credential_id),
    do: MCPCredentials.lock_document_update_grant(repo, credential_id, actor)

  defp transport_grant(_repo, _actor, _unknown), do: forbidden()
  defp forbidden, do: {:error, {:forbidden, %{}}}
end
