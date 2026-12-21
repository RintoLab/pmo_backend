defmodule RintoPMO.Cases.KnowledgeTargets do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Cases.{Access, FactLink}
  alias RintoPMO.Knowledge.{Fact, FactRevision}

  @fields [
    :id,
    :fact_id,
    :status,
    :subject,
    :applies_to,
    :statement,
    :evidence,
    :habit_content_seq
  ]

  def lock(target_id, type) do
    case Repo.one(from f in Fact, where: f.id == ^target_id, lock: "FOR UPDATE") do
      %Fact{type: ^type} = fact -> {:ok, fact}
      _ -> {:error, :not_found}
    end
  end

  def allow_change(access, fact, desired) do
    case selection(access, fact) do
      {:selected, rid, status} -> verify(fact.id, rid, status)
      :historical -> allow_historical(fact, desired)
      :hidden -> {:error, :not_found}
    end
  end

  defp verify(id, rid, status) do
    if Repo.exists?(
         from r in FactRevision, where: r.id == ^rid and r.fact_id == ^id and r.status == ^status
       ),
       do: :ok,
       else: {:error, :case_content_unavailable}
  end

  defp allow_historical(fact, desired) do
    history =
      from r in FactRevision,
        where:
          r.fact_id == ^fact.id and (^(not is_nil(fact.archived_at)) or r.status == :rejected)

    cond do
      not Repo.exists?(history) -> {:error, :not_found}
      desired -> {:error, :case_knowledge_conflict}
      true -> :ok
    end
  end

  def preload(access, case_id, type) do
    facts = linked(case_id, type)
    selected = Enum.flat_map(facts, &chosen(access, &1))
    ids = Enum.map(selected, fn {_, rid, _} -> rid end)

    revisions =
      from(r in FactRevision, where: r.id in ^ids, select: struct(r, ^@fields))
      |> Repo.all()
      |> Map.new(&{&1.id, &1})

    Enum.reduce_while(selected, {:ok, []}, &collect(&1, &2, revisions))
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  def linked(case_id, type) do
    Repo.all(
      from f in Fact.of_type(type),
        join: l in FactLink,
        on: l.fact_id == f.id,
        where: l.case_id == ^case_id,
        order_by: f.id
    )
  end

  defp chosen(access, fact) do
    case selection(access, fact) do
      {:selected, id, status} -> [{fact, id, status}]
      _ -> []
    end
  end

  defp selection(_, %Fact{archived_at: archived}) when not is_nil(archived), do: :historical

  defp selection(_, %Fact{current_revision_id: id}) when not is_nil(id),
    do: {:selected, id, :confirmed}

  defp selection(access, %Fact{pending_revision_id: id, type: type}) when not is_nil(id) do
    if Access.candidate?(access, type), do: {:selected, id, :pending}, else: :hidden
  end

  defp selection(_, _), do: :historical

  defp collect({fact, id, status}, {:ok, acc}, revisions) do
    case revisions[id] do
      %FactRevision{fact_id: fact_id, status: ^status} = revision when fact_id == fact.id ->
        {:cont, {:ok, [project(fact, revision) | acc]}}

      _ ->
        {:halt, {:error, :case_content_unavailable}}
    end
  end

  defp project(fact, revision) do
    value =
      revision
      |> Map.take([:status, :subject, :applies_to, :statement, :evidence])
      |> Map.merge(%{id: fact.id, revision_id: revision.id, type: fact.type})

    if fact.type == :habit,
      do: Map.put(value, :content_seq, revision.habit_content_seq),
      else: value
  end
end
