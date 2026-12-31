defmodule RintoPMO.Knowledge.FactReads do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Documents.Markdown
  alias RintoPMO.Knowledge.{Change, Content, Fact, FactIndex, FactRevision, Input, Label, Labels}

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
  @history_fields [
                    :id,
                    :fact_id,
                    :status,
                    :habit_content_seq,
                    :content_document_id,
                    :document_revision_id
                  ] ++ @fields ++ @review
  @budget 65_536
  @summary_codepoints 160

  def list(type, attrs, authorize \\ fn -> :ok end) do
    specs = [
      view: @view,
      q: {:default, {:nonblank, 4_096}, nil},
      limit: {:default, {:integer, 1..50}, nil},
      label_ids: {:default, :ids, nil},
      label_match: {:default, {:enum, ~w(all any)}, nil}
    ]

    with {:ok, input} <- Input.parse(attrs, specs),
         {:ok, labels} <- label_filter(input),
         {:ok, rows} <- list_rows(type, input, labels, authorize),
         {:ok, values} <- project(type, rows, input.view) do
      budget(values)
    end
  end

  def show(type, attrs, surface \\ :default) do
    with {:ok, input} <-
           Input.parse(attrs, id: :id, view: @view, include_revisions: @include_history),
         {:ok, detail, doc_id} <- show_record(type, input, surface) do
      detail =
        if surface == :mcp and is_binary(doc_id),
          do: Map.put(detail, :content_document_id, doc_id),
          else: detail

      if surface == :mcp and input.view == "essential" do
        labels = labels_for(type, [input.id])
        {:ok, Map.put(detail, :labels, Map.get(labels, input.id, []))}
      else
        {:ok, detail}
      end
    end
  end

  defp show_record(type, %{id: id, include_revisions: false, view: view}, _surface) do
    case Repo.all(where(current(type, nil), [_r, f], f.id == ^id)) do
      [] ->
        {:error, :not_found}

      [{fact, _rev} = row] ->
        with {:ok, [result]} <- project(type, [row], view),
             do: {:ok, result, fact.document_id}
    end
  end

  defp show_record(type, %{id: id, include_revisions: true, view: view}, surface) do
    rows =
      revisions(type)
      |> where([f], f.id == ^id)
      |> order_by([_f, r], desc: r.proposed_at, desc: r.id)
      |> exclude(:select)
      |> select([f, r], {f, struct(r, ^@history_fields)})
      |> Repo.all()

    doc_id =
      case rows do
        [{fact, _} | _] -> fact.document_id
        [] -> nil
      end

    with {:ok, result} <- history_view(rows, view, surface), do: {:ok, result, doc_id}
  end

  defp history_view([], _view, _surface), do: {:error, :not_found}

  defp history_view([{fact, _} | _] = rows, view, surface) do
    with {:ok, history} <- Change.map_all(rows, &history_revision(&1, view, surface)),
         {:ok, header} <- history_header(fact, rows, view) do
      {:ok, header |> Map.merge(revision_pointers(fact)) |> Map.put(:revisions, history)}
    end
  end

  defp history_revision({fact, revision}, view, surface) do
    with {:ok, data} <- revision_projection(fact, revision, view) do
      entry = Map.merge(data, revision_state(fact, revision))

      entry =
        if surface == :mcp,
          do: put_history_content_ref(entry, fact, revision),
          else: entry

      {:ok, entry}
    end
  end

  defp put_history_content_ref(entry, fact, revision) do
    doc_id = revision.content_document_id || fact.document_id
    rev_id = revision.document_revision_id

    entry =
      if is_binary(doc_id), do: Map.put(entry, :content_document_id, doc_id), else: entry

    if is_binary(rev_id), do: Map.put(entry, :document_revision_id, rev_id), else: entry
  end

  defp history_header(fact, rows, view) do
    current =
      Enum.find(rows, fn {_, revision} ->
        is_nil(fact.archived_at) and revision.id == fact.current_revision_id
      end)

    case current do
      nil ->
        {:ok, record_view(fact, view)}

      row ->
        with {:ok, [result]} <- project(fact.type, [row], view), do: {:ok, result}
    end
  end

  defp record_view(fact, "essential"), do: record_id(fact)

  defp record_view(fact, "full") do
    labels = labels_for(fact.type, [fact.id])
    full_record(record_id(fact), fact, labels)
  end

  def list_candidates(type, attrs) do
    spec = {:default, {:enum, ~w(pending rejected)}, "pending"}

    with {:ok, %{status: status}} <- Input.parse(attrs, status: spec),
         rows =
           revisions(type)
           |> by_candidate(status)
           |> order_by([_f, r], desc: r.proposed_at, desc: r.id)
           |> Repo.all(),
         {:ok, candidates} <- Change.map_all(rows, &hydrate_candidate/1) do
      budget(candidates)
    end
  end

  defp hydrate_candidate({fact, revision}) do
    with {:ok, hydrated} <- hydrate_dedicated(fact, revision) do
      {:ok, candidate(fact, hydrated)}
    end
  end

  def approval(type, attrs) do
    with {:ok, %{id: id, revision_id: rid}} <- Input.parse(attrs, id: :id, revision_id: :id) do
      case Repo.one(where(revisions(type), [f, r], f.id == ^id and r.id == ^rid)) do
        nil -> {:error, :not_found}
        {fact, revision} -> approval_snapshot(fact, revision)
      end
    end
  end

  defp approval_snapshot(fact, revision) do
    with {:ok, source} <- Content.resolve(Repo, fact, revision) do
      # The existing card renderer refers to statement/subject. The content is
      # from this exact mapped business revision, not from a stored old field.
      view = candidate(fact, %{revision | subject: source.title, statement: source.markdown})
      {:ok, Map.put(view, :content_source, :dedicated)}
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

  @doc false
  def revision_state(fact, revision) do
    %{status: Atom.to_string(revision.status), classification: classify(fact, revision)}
  end

  defp revision_pointers(fact),
    do: Map.take(fact, [:archived_at, :current_revision_id, :pending_revision_id])

  defp candidate(fact, revision) do
    state = revision_state(fact, revision)

    revision_view(fact, revision, "full")
    |> Map.merge(state)
    |> Map.merge(revision_pointers(fact))
    |> Map.put(:reviewable, state.classification == "current_pending")
  end

  defp label_filter(%{label_ids: nil, label_match: nil}), do: {:ok, nil}
  defp label_filter(%{label_ids: nil}), do: Input.invalid(:label_match, "requires label_ids")
  defp label_filter(%{label_ids: ids, label_match: mode}), do: {:ok, {mode || "all", ids}}

  defp list_rows(type, %{q: nil, limit: cap}, labels, _authorize) do
    query = current(type, labels) |> order_by([_r, f], f.id)
    query = if cap, do: limit(query, ^cap), else: query
    {:ok, Repo.all(query)}
  end

  defp list_rows(type, %{q: q, limit: cap}, labels, authorize) do
    with {:ok, hits} <- FactIndex.search_visible(visible(type, labels), q, cap || 10, authorize) do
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
    do: Change.map_all(rows, fn {f, r} -> revision_projection(f, r, "essential") end)

  defp project(type, rows, "full") do
    ids = Enum.map(rows, fn {f, _r} -> f.id end)
    labels = labels_for(type, ids)

    Change.map_all(rows, fn {fact, revision} ->
      with {:ok, value} <- revision_projection(fact, revision, "full"),
           do: {:ok, full_record(value, fact, labels)}
    end)
  end

  defp full_record(view, fact, labels) do
    view
    |> Map.merge(Map.take(fact, @registration))
    |> Map.put(:labels, Map.get(labels, fact.id, []))
  end

  defp labels_for(_type, []), do: %{}

  defp labels_for(type, ids) do
    {binding, key} = Labels.binding_schema(type)

    from(b in binding,
      join: l in Label,
      on: l.id == b.label_id,
      where: field(b, ^key) in ^ids,
      order_by: [l.name, l.position, l.value, l.id],
      select: {field(b, ^key), l}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_, label} -> Label.view(label) end)
  end

  defp revision_projection(fact, revision, view) do
    with {:ok, snapshot} <- Content.resolve(Repo, fact, revision),
         {:ok, body} <- dedicated_text(snapshot.markdown, view) do
      metadata = revision_view(fact, revision, view) |> Map.drop(@fields ++ [:evidence])

      {:ok,
       Map.merge(metadata, Map.merge(body, %{title: snapshot.title, content_source: :dedicated}))}
    end
  end

  defp dedicated_text(markdown, "full"), do: {:ok, %{markdown: markdown}}

  defp dedicated_text(markdown, "essential") do
    case Markdown.visible_text(markdown) do
      {:ok, text} -> {:ok, %{summary: text |> String.trim() |> prefix(@summary_codepoints, [])}}
      {:error, _} -> {:error, :content_integrity_error}
    end
  end

  # A grapheme can contain unbounded combining marks. Count codepoints so
  # even a maximum-sized source cannot exceed the per-item response budget.
  defp prefix(_text, 0, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()
  defp prefix("", _, acc), do: prefix("", 0, acc)

  defp prefix(<<codepoint::utf8, rest::binary>>, remaining, acc),
    do: prefix(rest, remaining - 1, [<<codepoint::utf8>> | acc])

  defp revision_view(fact, revision, "full") do
    revision_view(fact, revision, "essential")
    |> Map.merge(Map.take(revision, @review))
    |> Map.put(:proposed_by, revision.proposed_via["actor_id"])
  end

  defp revision_view(fact, revision, "essential") do
    view =
      revision
      |> Map.take(@fields)
      |> Map.merge(record_id(fact))
      |> Map.put(:revision_id, revision.id)

    if fact.type == :habit,
      do: Map.put(view, :content_seq, revision.habit_content_seq),
      else: view
  end

  defp record_id(%{type: :fact, id: id}), do: %{fact_id: id}
  defp record_id(%{type: :habit, id: id}), do: %{habit_id: id}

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
    facts =
      Fact.of_type(:fact)
      |> order_by([f], f.id)
      |> Labels.filter_records(:fact, filters)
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
    state = management_state(classify(fact, revision))
    confirmed = revision.status == :confirmed
    revision = maybe_hydrate(fact, revision)

    Map.take(revision, [:id | @fields] ++ @review)
    |> Map.merge(%{
      state: state,
      index: FactIndex.status(revision),
      confirmed_at: if(confirmed, do: revision.reviewed_at),
      confirmed_by: if(confirmed, do: revision.reviewed_by)
    })
  end

  defp management_state("current_confirmed"), do: "current"
  defp management_state("historical_confirmed"), do: "historical"
  defp management_state("current_pending"), do: "pending"
  defp management_state("superseded"), do: "stale"
  defp management_state("rejected"), do: "rejected"

  defp maybe_hydrate(fact, revision) do
    case hydrate_dedicated(fact, revision) do
      {:ok, hydrated} -> hydrated
      {:error, _} -> revision
    end
  end

  defp hydrate_dedicated(fact, revision) do
    with {:ok, source} <- Content.resolve(Repo, fact, revision) do
      {:ok, %{revision | subject: source.title, statement: source.markdown}}
    end
  end
end
