defmodule RintoPMO.Knowledge.HabitManagement do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Documents.DocumentBlock

  alias RintoPMO.Knowledge.{
    Content,
    Fact,
    FactIndex,
    FactReads,
    FactRevision,
    Habits,
    Labels,
    RevisionWrites,
    SemanticRead,
    Skill,
    SkillSource
  }

  # The existing REST management/confirmation contract and hidden tool fixture
  # use body + content_seq. They still address the same typed revision records.
  defdelegate register(attrs, audit), to: RevisionWrites, as: :register_habit_body

  def update(attrs, audit) do
    with {:ok, row} <- RevisionWrites.edit_habit_body(attrs, audit), do: {:ok, view(row)}
  end

  def confirm(%{id: id} = attrs, audit) do
    with {:ok, result} <- RevisionWrites.confirm_habit_sequence(attrs, audit) do
      {:ok,
       result
       |> Map.take([:content_seq, :confirmed_at, :confirmed_by, :status, :archived])
       |> Map.merge(%{id: id, confirmed: true})}
    end
  end

  def approval(attrs) do
    with {:ok, %{statement: body} = result} <- Habits.approval(attrs) do
      {:ok, result |> Map.delete(:statement) |> Map.put(:body, body)}
    end
  end

  def archive(%{ids: ids} = attrs, audit) do
    Repo.transact(fn ->
      with {:ok, _rows} <- RevisionWrites.archive(:habit, attrs, audit) do
        {:ok, Repo.all(where(management(:latest), [h], h.id in ^ids)) |> Enum.map(&view/1)}
      end
    end)
  end

  def list(filters, selection \\ :preferred) do
    management(selection)
    |> by_state(:confirmed_at, Map.get(filters, :confirmed))
    |> by_state(:archived_at, Map.get(filters, :archived))
    |> Labels.filter_records(:habit, filters)
    |> Repo.all()
    |> Enum.map(&list_view(&1, selection))
  end

  def show(id) do
    # Read the displayed revision and history in the same database snapshot.
    query = exclude(management(:preferred), :select)

    from([h, selected] in query,
      where: h.id == ^id,
      join: r in FactRevision,
      on: r.fact_id == h.id,
      select: {h, selected, r},
      order_by: [desc: r.habit_content_seq]
    )
    |> Repo.all()
    |> detail()
  end

  def show(id, :latest) do
    case Repo.one(where(management(:latest), [h], h.id == ^id)) do
      nil -> {:error, :not_found}
      row -> {:ok, Map.put(view(row), :skills, skills(id))}
    end
  end

  defp detail([]), do: {:error, :not_found}

  defp detail([{habit, selected, _} | _] = rows) do
    history = for {_, _, r} <- rows, do: history_revision(habit, r)

    {:ok,
     list_view({habit, selected}, :preferred)
     |> Map.merge(Map.take(habit, [:current_revision_id, :pending_revision_id]))
     |> Map.put(:revisions, history)
     |> Map.put(:skills, skills(habit.id))}
  end

  defp list_view({habit, revision} = row, :preferred),
    do: Map.merge(view(row), FactReads.revision_state(habit, revision))

  defp list_view(row, :latest), do: view(row)

  defp management(:latest) do
    from h in Fact.of_type(:habit),
      join: r in FactRevision,
      on: r.fact_id == h.id and r.habit_content_seq == h.habit_content_seq,
      order_by: h.id,
      select: {h, r}
  end

  defp management(:preferred) do
    from h in Fact.of_type(:habit),
      join: r in FactRevision,
      on:
        r.fact_id == h.id and
          (r.id == coalesce(h.current_revision_id, h.pending_revision_id) or
             (is_nil(h.current_revision_id) and is_nil(h.pending_revision_id) and
                r.habit_content_seq == h.habit_content_seq)),
      order_by: h.id,
      select: {h, r}
  end

  defp by_state(query, _field, nil), do: query

  defp by_state(query, :confirmed_at, value),
    do: where(query, [_h, r], r.status == :confirmed == ^value)

  defp by_state(query, :archived_at, value),
    do: where(query, [h], not is_nil(h.archived_at) == ^value)

  defp view({habit, revision}) do
    revision = hydrate_revision(habit, revision)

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

  defp history_revision(habit, revision) do
    revision = hydrate_revision(habit, revision)

    revision_fields(revision)
    |> Map.put(:revision_id, revision.id)
    |> Map.merge(
      Map.take(revision, [
        :subject,
        :applies_to,
        :evidence,
        :base_revision_id,
        :proposed_at,
        :proposed_via,
        :reviewed_at,
        :reviewed_by,
        :snapshot_backfilled
      ])
    )
    |> Map.merge(FactReads.revision_state(habit, revision))
  end

  defp hydrate_revision(habit, revision) do
    case Content.resolve(Repo, habit, revision) do
      {:ok, source} -> %{revision | subject: source.title, statement: source.markdown}
      {:error, _} -> revision
    end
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
    |> join(:left, [r, _h], t in DocumentBlock,
      on: t.revision_id == r.document_revision_id and t.role == :title and t.position == 0
    )
    |> join(:left, [r, _h], body in subquery(FactIndex.effective_body_subquery()),
      on: body.revision_id == r.document_revision_id
    )
    |> join(:left, [r, _h], chunk in subquery(FactIndex.ready_chunk_subquery()),
      on: chunk.revision_id == r.document_revision_id
    )
    |> select([r, h, t, body, chunk], %{
      id: h.id,
      version: r.habit_content_seq,
      text:
        fragment(
          "concat_ws(E'\\n\\n', NULLIF(btrim(?), ''), NULLIF(?, ''))",
          t.content,
          body.body
        ),
      embedding: chunk.embedding,
      confirmed_at: r.reviewed_at
    })
  end

  defp label_filter(nil), do: nil
  defp label_filter(id), do: {"any", [id]}
end
