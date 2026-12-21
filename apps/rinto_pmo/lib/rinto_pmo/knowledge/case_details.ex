defmodule RintoPMO.Knowledge.CaseDetails do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Cases.{Access, Reads, Snapshot}
  alias RintoPMO.Knowledge.{Fact, FactReads}

  @selection_fields ~w(revision_id classification current_revision_id pending_revision_id base_revision_id archived_at reviewable)a

  def mcp(type, params, access) do
    if Access.detail?(access, :case) do
      Snapshot.read(fn -> mcp_snapshot(type, params, access) end)
    else
      FactReads.show(type, params, :mcp)
    end
  end

  defp mcp_snapshot(type, params, access) do
    with {:ok, detail} <- FactReads.show(type, params, :mcp),
         %Fact{} = fact <- Repo.get_by(Fact, id: params.id, type: type),
         {:ok, cases} <- Reads.preload_for_knowledge(access, type, fact.id, selection(fact)) do
      {:ok, attach(detail, cases)}
    else
      nil -> {:error, :case_content_unavailable}
      error -> error
    end
  end

  def web(type, id, pin, access, read_detail) do
    Snapshot.read(fn ->
      with {:ok, detail} <- read_detail.(),
           %Fact{} = fact <- Repo.get_by(Fact, id: id, type: type),
           {:ok, selected} <- selected_revision(fact, pin),
           {:ok, cases} <- web_cases(access, fact, selected) do
        {:ok, detail |> Map.put(:selected_revision, selected) |> attach(cases)}
      else
        nil -> {:error, :not_found}
        error -> error
      end
    end)
  end

  defp selected_revision(%Fact{archived_at: nil, current_revision_id: id} = fact, nil)
       when not is_nil(id) do
    case selected_revision(fact, id) do
      {:ok, %{classification: "current_confirmed"}} = result -> result
      _ -> {:error, :case_content_unavailable}
    end
  end

  defp selected_revision(_, nil), do: {:ok, nil}

  defp selected_revision(fact, id) do
    with {:ok, snapshot} <- FactReads.approval(fact.type, %{id: fact.id, revision_id: id}) do
      {:ok, Map.take(snapshot, @selection_fields)}
    end
  end

  defp web_cases(_, _, nil), do: {:ok, :hidden}

  defp web_cases(access, fact, _selected),
    do: Reads.preload_for_knowledge(access, fact.type, fact.id, selection(fact))

  defp selection(%Fact{archived_at: nil, current_revision_id: nil, pending_revision_id: pending})
       when not is_nil(pending), do: %{only_pending: true}

  defp selection(_), do: %{}

  defp attach(detail, :hidden), do: detail
  defp attach(detail, cases), do: Map.put(detail, :cases, cases)
end
