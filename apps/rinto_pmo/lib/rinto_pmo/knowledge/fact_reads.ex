defmodule RintoPMO.Knowledge.FactReads do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Knowledge.{Fact, FactIndex, FactLabel, FactRevision, Input, Label, Labels}

  @view {:default, {:enum, ~w(essential full)}, "essential"}
  @include_history {:default, :boolean, false}
  @fields [:subject, :applies_to, :statement]
  @registration [:actor_id, :registered_at, :registered_via]
  @review [
    :base_revision_id,
    :evidence,
    :proposed_at,
    :proposed_via,
    :reviewed_at,
    :reviewed_by,
    :snapshot_backfilled
  ]
  @budget 65_536

  def list(type, attrs) do
    specs = [
      view: @view,
      q: {:default, {:nonblank, 4_096}, nil},
      limit: {:default, {:integer, 1..50}, nil},
      label_ids: {:default, :ids, nil},
      label_match: {:default, {:enum, ~w(all any)}, nil}
    ]

    with {:ok, input} <- Input.parse(attrs, specs),
         {:ok, labels} <- label_filter(input),
         {:ok, rows} <- list_rows(type, input, labels) do
      budget(project(type, rows, input.view))
    end
  end

  def show(type, attrs) do
    with {:ok, input} <-
           Input.parse(attrs, id: :id, view: @view, include_revisions: @include_history) do
      type |> show_rows(input) |> show_view(type, input)
    end
  end

  defp show_rows(type, %{id: id, include_revisions: false}) do
    Repo.all(where(current(type, nil), [_r, f], f.id == ^id))
  end

  defp show_rows(type, %{id: id, include_revisions: true}) do
    from([current, f] in exclude(current(type, nil), :select),
      where: f.id == ^id,
      left_join: h in FactRevision,
      on: h.fact_id == f.id and h.id != current.id and h.status == :confirmed,
      select: {f, current, h},
      order_by: [desc: h.reviewed_at, desc: h.id]
    )
    |> Repo.all()
  end

  defp show_view([], _type, _input), do: {:error, :not_found}

  defp show_view(rows, type, %{include_revisions: false, view: view}) do
    [result] = project(type, rows, view)
    budget(result)
  end

  defp show_view([{fact, revision, _} | _] = rows, type, %{view: view}) do
    [current] = project(type, [{fact, revision}], view)
    history = for {_, _, %FactRevision{} = past} <- rows, do: revision_view(fact, past, view)
    budget(Map.put(current, :revisions, history))
  end

  def list_candidates(type, attrs) do
    spec = {:default, {:enum, ~w(pending rejected)}, "pending"}

    with {:ok, %{status: status}} <- Input.parse(attrs, status: spec) do
      candidates =
        revisions(type)
        |> by_candidate(status)
        |> order_by([_f, r], desc: r.proposed_at, desc: r.id)
        |> Repo.all()
        |> Enum.map(fn {fact, revision} -> candidate(fact, revision) end)

      budget(candidates)
    end
  end

  def approval(type, attrs) do
    with {:ok, %{id: id, revision_id: rid}} <- Input.parse(attrs, id: :id, revision_id: :id) do
      case Repo.one(where(revisions(type), [f, r], f.id == ^id and r.id == ^rid)) do
        nil -> {:error, :not_found}
        {fact, revision} -> {:ok, candidate(fact, revision)}
      end
    end
  end

  def classify(_fact, %{status: :rejected}), do: "rejected"
  def classify(%{current_revision_id: id}, %{id: id, status: :confirmed}), do: "current_confirmed"
  def classify(_fact, %{status: :confirmed}), do: "historical_confirmed"

  def classify(%{pending_revision_id: id, archived_at: nil}, %{id: id, status: :pending}),
    do: "current_pending"

  def classify(_fact, _revision), do: "superseded"

  defp by_candidate(query, "pending"),
    do:
      where(
        query,
        [f, r],
        f.pending_revision_id == r.id and r.status == :pending and is_nil(f.archived_at)
      )

  defp by_candidate(query, "rejected"), do: where(query, [_f, r], r.status == :rejected)

  defp revisions(type) do
    from f in Fact.of_type(type), join: r in FactRevision, on: r.fact_id == f.id, select: {f, r}
  end

  defp candidate(fact, revision) do
    classification = classify(fact, revision)

    revision_view(fact, revision, "full")
    |> Map.merge(%{
      status: Atom.to_string(revision.status),
      classification: classification,
      reviewable: classification == "current_pending",
      archived_at: fact.archived_at,
      current_revision_id: fact.current_revision_id,
      pending_revision_id: fact.pending_revision_id
    })
  end

  defp label_filter(%{label_ids: nil, label_match: nil}), do: {:ok, nil}
  defp label_filter(%{label_ids: nil}), do: Input.invalid(:label_match, "requires label_ids")
  defp label_filter(%{label_ids: ids, label_match: mode}), do: {:ok, {mode || "all", ids}}

  defp list_rows(type, %{q: nil, limit: cap}, labels) do
    query = current(type, labels) |> order_by([_r, f], f.id)
    query = if cap, do: limit(query, ^cap), else: query
    {:ok, Repo.all(query)}
  end

  defp list_rows(type, %{q: q, limit: cap}, labels) do
    with {:ok, hits} <- FactIndex.search_visible(visible(type, labels), q, cap || 10) do
      ranked_rows(type, hits, labels)
    end
    |> index_error(type)
  end

  defp index_error({:error, :fact_index_updating}, :habit), do: {:error, :habit_index_updating}

  defp index_error({:error, :ai_unavailable, %{stage: :fact_embedding}}, :habit),
    do: {:error, :ai_unavailable, %{stage: :habit_embedding}}

  defp index_error(result, _type), do: result

  defp ranked_rows(_type, [], _labels), do: {:ok, []}

  defp ranked_rows(type, hits, labels) do
    ids = Enum.map(hits, & &1.revision_id)
    rows = Repo.all(where(current(type, labels), [r], r.id in ^ids))
    by_revision = Map.new(rows, fn {_, revision} = row -> {revision.id, row} end)

    if map_size(by_revision) == length(ids) do
      {:ok, Enum.map(ids, &Map.fetch!(by_revision, &1))}
    else
      {:error, :fact_index_updating}
    end
  end

  defp current(type, labels) do
    from [r, f] in visible(type, labels), select: {f, r}
  end

  defp visible(type, labels),
    do: type |> FactIndex.current() |> FactIndex.filter_labels(type, labels)

  defp project(_type, rows, "essential"),
    do: Enum.map(rows, fn {f, r} -> revision_view(f, r, "essential") end)

  defp project(type, rows, "full") do
    ids = Enum.map(rows, fn {f, _r} -> f.id end)
    labels = labels_for(type, ids)

    Enum.map(rows, fn {fact, revision} ->
      revision_view(fact, revision, "full")
      |> Map.merge(Map.take(fact, @registration))
      |> Map.put(:labels, Map.get(labels, fact.id, []))
    end)
  end

  defp labels_for(_type, []), do: %{}

  defp labels_for(type, ids) do
    {binding, key} = Labels.binding_schema(type)

    from(b in binding,
      join: l in Label,
      on: l.id == b.label_id,
      where: field(b, ^key) in ^ids,
      order_by: [l.name, l.value, l.id],
      select: {field(b, ^key), l}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_, label} -> Label.view(label) end)
  end

  defp revision_view(fact, revision, "full") do
    revision_view(fact, revision, "essential")
    |> Map.merge(Map.take(revision, @review))
    |> Map.put(:proposed_by, revision.proposed_via["actor_id"])
  end

  defp revision_view(%{type: :fact} = fact, revision, "essential") do
    revision |> Map.take(@fields) |> Map.merge(%{fact_id: fact.id, revision_id: revision.id})
  end

  defp revision_view(%{type: :habit} = habit, revision, "essential") do
    revision
    |> Map.take(@fields)
    |> Map.merge(%{
      habit_id: habit.id,
      revision_id: revision.id,
      content_seq: revision.habit_content_seq
    })
  end

  defp budget(result) do
    size = result |> JSON.encode_to_iodata!() |> IO.iodata_length()

    if size <= @budget do
      {:ok, result}
    else
      {:error, :knowledge_result_too_large, %{required_bytes: size, available_bytes: @budget}}
    end
  end

  # Existing authenticated management view; deliberately not a consumer read.
  def management_list(filters) do
    query = from f in Fact.of_type(:fact), as: :fact, order_by: f.id

    facts =
      query
      |> legacy_label(Map.get(filters, :label_id))
      |> by_presence(:archived_at, Map.get(filters, :archived))
      |> by_presence(:current_revision_id, Map.get(filters, :confirmed))
      |> with_revisions()
      |> Repo.all()

    {:ok, Enum.map(facts, &management_view/1)}
  end

  def management_show(%{id: id}) do
    case Repo.one(with_revisions(from f in Fact.of_type(:fact), where: f.id == ^id)) do
      nil -> {:error, :not_found}
      fact -> {:ok, management_view(fact)}
    end
  end

  defp legacy_label(query, nil), do: query

  defp legacy_label(query, label) do
    where(
      query,
      exists(
        from b in FactLabel, where: b.fact_id == parent_as(:fact).id and b.label_id == ^label
      )
    )
  end

  defp by_presence(query, _field, nil), do: query
  defp by_presence(query, column, true), do: where(query, [f], not is_nil(field(f, ^column)))
  defp by_presence(query, column, false), do: where(query, [f], is_nil(field(f, ^column)))

  defp with_revisions(query) do
    from f in query, left_join: r in assoc(f, :revisions), order_by: r.id, preload: [revisions: r]
  end

  defp management_view(fact) do
    revisions = Enum.map(fact.revisions, &management_revision(&1, fact))
    current = Enum.find(revisions, &(&1.state == "current"))
    pending = Enum.filter(revisions, &(&1.state == "pending"))
    display = current || List.first(pending) || List.last(revisions) || %{}

    fact
    |> Map.take(
      [:id, :current_revision_id, :archived_at, :archived_by, :archived_via] ++ @registration
    )
    |> Map.merge(Map.take(display, [:subject, :applies_to]))
    |> Map.merge(%{
      current: current,
      pending: pending,
      history: Enum.reject(revisions, &(&1.state in ["pending", "current"]))
    })
  end

  defp management_revision(revision, fact) do
    classification = classify(fact, revision)

    state =
      case classification do
        "current_confirmed" -> "current"
        "historical_confirmed" -> "historical"
        "current_pending" -> "pending"
        "superseded" -> "stale"
        "rejected" -> "rejected"
      end

    confirmed = revision.status == :confirmed

    Map.take(revision, [:id | @fields] ++ @review)
    |> Map.merge(%{
      state: state,
      index: FactIndex.status(revision),
      confirmed_at: if(confirmed, do: revision.reviewed_at),
      confirmed_by: if(confirmed, do: revision.reviewed_by)
    })
  end
end
