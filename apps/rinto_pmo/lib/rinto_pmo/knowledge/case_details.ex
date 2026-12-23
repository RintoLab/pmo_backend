defmodule RintoPMO.Knowledge.CaseDetails do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Cases.{Access, Reads, Snapshot}
  alias RintoPMO.Knowledge.{Fact, FactReads}

  def mcp(type, params, access) do
    if Access.detail?(access, :case) do
      Snapshot.read(fn -> mcp_snapshot(type, params, access) end)
    else
      with {:ok, detail} <- FactReads.show(type, params, :mcp) do
        {:ok, Map.drop(detail, [:current_revision_id, :pending_revision_id])}
      end
    end
  end

  defp mcp_snapshot(type, params, access) do
    with {:ok, detail} <- FactReads.show(type, params, :mcp),
         %Fact{} = fact <- Repo.get_by(Fact, id: params.id, type: type),
         {:ok, cases} <- Reads.preload_for_knowledge(access, type, fact.id, selection(fact)) do
      detail = Map.drop(detail, [:current_revision_id, :pending_revision_id])
      {:ok, attach(detail, cases)}
    else
      nil -> {:error, :case_content_unavailable}
      error -> error
    end
  end

  def web_revision_cases(actor, %Fact{} = fact) do
    Reads.preload_for_knowledge(Access.web(actor), fact.type, fact.id, selection(fact))
  end

  defp selection(%Fact{archived_at: nil, current_revision_id: nil, pending_revision_id: pending})
       when not is_nil(pending),
       do: %{only_pending: true}

  defp selection(_), do: %{}

  defp attach(detail, :hidden), do: detail
  defp attach(detail, cases), do: Map.put(detail, :cases, cases)
end
