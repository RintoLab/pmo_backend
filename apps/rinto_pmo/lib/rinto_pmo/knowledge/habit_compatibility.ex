defmodule RintoPMO.Knowledge.HabitCompatibility do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Knowledge.{
    Fact,
    FactIndex,
    FactRevision,
    HabitLabel,
    RevisionWrites,
    SemanticRead,
    Skill,
    SkillSource
  }

  # The existing REST management/confirmation contract and hidden tool fixture
  # use body + content_seq. They still address the same typed revision records.
  defdelegate register(attrs, audit), to: RevisionWrites, as: :register_legacy_habit

  def update(%{id: id} = attrs, audit) do
    Repo.transact(fn ->
      with {:ok, revision} <- RevisionWrites.update_legacy_habit(attrs, audit),
           {:ok, row} <- record(id) do
        {:ok, Map.merge(view(row), revision_fields(revision))}
      end
    end)
  end

  def confirm(%{id: id} = attrs, audit) do
    with {:ok, result} <- RevisionWrites.confirm_legacy_habit(attrs, audit) do
      {:ok,
       result
       |> Map.take([:content_seq, :confirmed_at, :confirmed_by, :status, :archived])
       |> Map.merge(%{id: id, confirmed: true})}
    end
  end

  def archive(%{ids: ids} = attrs, audit) do
    Repo.transact(fn ->
      with {:ok, _rows} <- RevisionWrites.archive(:habit, attrs, audit) do
        {:ok, Repo.all(where(management(), [h], h.id in ^ids)) |> Enum.map(&view/1)}
      end
    end)
  end

  def list(filters) do
    management()
    |> by_state(:confirmed_at, Map.get(filters, :confirmed))
    |> by_state(:archived_at, Map.get(filters, :archived))
    |> by_label(Map.get(filters, :label_id))
    |> Repo.all()
    |> Enum.map(&view/1)
  end

  def show(id) do
    with {:ok, row} <- record(id), do: {:ok, Map.put(view(row), :skills, skills(id))}
  end

  defp record(id) do
    case Repo.one(where(management(), [h], h.id == ^id)) do
      nil -> {:error, :not_found}
      row -> {:ok, row}
    end
  end

  defp management do
    latest =
      from r in FactRevision,
        where: r.fact_id == parent_as(:habit).id,
        order_by: [desc: r.habit_content_seq],
        limit: 1

    from h in Fact.of_type(:habit),
      as: :habit,
      inner_lateral_join: r in subquery(latest),
      on: true,
      order_by: h.id,
      select: {h, r}
  end

  defp by_state(query, _field, nil), do: query

  defp by_state(query, :confirmed_at, value),
    do: where(query, [_h, r], r.status == :confirmed == ^value)

  defp by_state(query, :archived_at, value),
    do: where(query, [h], not is_nil(h.archived_at) == ^value)

  defp by_label(query, nil), do: query

  defp by_label(query, id) do
    bound = from b in HabitLabel, where: b.label_id == ^id, select: b.habit_id
    where(query, [h], h.id in subquery(bound))
  end

  defp view({habit, revision}) do
    habit
    |> Map.take([
      :id,
      :actor_id,
      :registered_at,
      :registered_via,
      :archived_at,
      :archived_by,
      :archived_via
    ])
    |> Map.merge(%{reference: habit.habit_reference, archived: not is_nil(habit.archived_at)})
    |> Map.merge(revision_fields(revision))
  end

  defp revision_fields(revision) do
    confirmed = revision.status == :confirmed

    %{
      body: revision.statement,
      content_seq: revision.habit_content_seq,
      confirmed: confirmed,
      confirmed_at: if(confirmed, do: revision.reviewed_at),
      confirmed_by: if(confirmed, do: revision.reviewed_by)
    }
  end

  defp skills(id) do
    Repo.all(
      from s in Skill,
        join: src in SkillSource,
        on: src.skill_id == s.id,
        where: src.habit_id == ^id,
        order_by: s.id,
        select:
          map(s, [
            :id,
            :name,
            :artifact_ref,
            :actor_id,
            :content_seq,
            :recorded_at,
            :recorded_via,
            :approved_at
          ])
    )
    |> Enum.map(&Map.put(&1, :approved, not is_nil(&1.approved_at)))
  end

  def temporary_skill(label_id, query),
    do: effective(label_id) |> SemanticRead.markdown(query, :habit)

  def list_effective(label_id, query) do
    with {:ok, rows} <-
           SemanticRead.match_all(effective(label_id), query, :habit, [:id, :version, :text]) do
      {:ok, Enum.map(rows, &%{id: &1.id, content_seq: &1.version, body: &1.text})}
    end
  end

  def search(%{label_id: label_id, q: query, limit: limit}) do
    with {:ok, ranked} <- SemanticRead.rank(effective(label_id), query, :habit, {:limit, limit}) do
      {:ok,
       Enum.map(
         ranked,
         &%{habit_id: &1.id, content_seq: &1.version, body: &1.text, score: &1.score}
       )}
    end
  end

  defp effective(label_id) do
    :habit
    |> FactIndex.current()
    |> FactIndex.filter_labels(:habit, label_filter(label_id))
    |> select([r, h], %{
      id: h.id,
      version: r.habit_content_seq,
      text: r.statement,
      embedding: r.embedding,
      confirmed_at: r.reviewed_at
    })
  end

  defp label_filter(nil), do: nil
  defp label_filter(id), do: {"any", [id]}
end
