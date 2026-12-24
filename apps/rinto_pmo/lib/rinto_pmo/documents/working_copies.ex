defmodule RintoPMO.Documents.WorkingCopies do
  @moduledoc "Persistent per-actor working bodies and individually reviewable net changes."
  use RintoPMO, :context

  alias RintoPMO.Documents

  alias RintoPMO.Documents.{
    BlockOps,
    ChangeCache,
    ChangeSnapshot,
    Document,
    NativeProposals,
    Scope,
    WorkingCopy,
    WorkingDiff
  }

  alias RintoPMO.References.Guard

  def summaries(repo, document, base) do
    document
    |> copies_query(base)
    |> select([copy], %{
      actor_id: copy.actor_id,
      version: copy.version,
      pending_count: fragment("cardinality(?)", copy.pending),
      updated_at: copy.updated_at
    })
    |> repo.all()
  end

  def read_current(repo, %Document{status: status} = document, base, {:own_copy, id})
      when status in [:draft, :formal],
      do: [view(find(repo, document, base, id))]

  def read_current(repo, %Document{status: :formal} = document, base, {:copies, id}) do
    query = copies_query(document, base)
    query = if id, do: where(query, [copy], copy.actor_id == ^id), else: query

    query |> repo.all() |> Enum.map(&view/1)
  end

  def read_current(_repo, _document, _base, _target), do: []

  def save_locked(repo, current, base, actor_id, attrs) do
    copy = find(repo, current, base, actor_id)

    with :ok <- check_version(copy, attrs),
         {:ok, body, pending} <- edit(repo, copy, actor_id, attrs),
         {:ok, saved} <- store(repo, copy, body, pending) do
      {:ok, view(saved)}
    end
  end

  def filter(%{"actor_id" => id}) do
    case UUIDv7.cast(id) do
      {:ok, id} -> {:ok, %{actor_id: id}}
      :error -> {:error, :validation_error, %{actor_id: ["must be a UUID"]}}
    end
  end

  def filter(_params), do: {:ok, %{}}

  def review(%Document{} = document, filter \\ %{}) do
    Repo.transact(fn repo ->
      {current, base} = Documents.locked_head(repo, document, "FOR SHARE")
      changes = review_changes(repo, current, base)

      proposals =
        for change <- changes, matches?(change, filter), do: review_item(change, changes)

      {:ok, %{current_revision_id: base.id, proposals: proposals}}
    end)
    |> Guard.unwrap_error()
  end

  defp review_changes(repo, %Document{status: :formal, archived_at: nil} = document, base) do
    {_copies, changes} = calculate(repo, document, base)
    changes
  end

  defp review_changes(_repo, _document, _base), do: []

  defp matches?(row, %{actor_id: id}), do: row.actor_id == id
  defp matches?(_row, _filter), do: true

  defp review_item(change, changes) do
    conflicts =
      for other <- changes,
          other.actor_id != change.actor_id,
          WorkingDiff.conflict?(change.change, other.change),
          do: other.id

    change |> ChangeSnapshot.view() |> Map.put("conflicting_proposal_ids", conflicts)
  end

  def show(document, id) do
    Repo.transact(fn repo ->
      with {:ok, found} <- lookup(repo, document, id), do: visible_snapshot(repo, found)
    end)
    |> Guard.unwrap_error()
    |> case do
      {:ok, snapshot} -> {:ok, ChangeSnapshot.view(snapshot)}
      error -> error
    end
  end

  defp visible_snapshot(repo, %ChangeSnapshot{source_copy_id: id} = snapshot) when not is_nil(id),
    do: NativeProposals.visible(repo, snapshot)

  defp visible_snapshot(repo, snapshot) do
    with {:ok, _, _} <- Scope.locked_head(repo, snapshot.document_id, :read), do: {:ok, snapshot}
  end

  def pin_scoped(document_id, id, attrs) do
    Repo.transact(fn repo ->
      with {:ok, document, head} <- Scope.locked_head(repo, document_id, :read),
           :ok <- Scope.verify_binding(document, attrs),
           :ok <- Documents.check_base(head, attrs),
           {:ok, snapshot} <- pin(repo, document, id) do
        {:ok, Map.put(ChangeSnapshot.view(snapshot), "uri", "rinto://proposal/#{snapshot.id}")}
      end
    end)
    |> Guard.unwrap_error()
  end

  def pin(document, id) do
    with {:ok, snapshot} <- Guard.unwrap_error(Repo.transact(&pin(&1, document, id))) do
      {:ok, Map.put(ChangeSnapshot.view(snapshot), "uri", "rinto://proposal/#{snapshot.id}")}
    end
  end

  @doc false
  def pin(repo, document, id) do
    with {:ok, snapshot} <- lookup(repo, document, id), do: pin_visible(repo, snapshot)
  end

  defp pin_visible(repo, %ChangeSnapshot{source_copy_id: source} = snapshot)
       when not is_nil(source),
       do: NativeProposals.pin_active(repo, snapshot)

  defp pin_visible(repo, snapshot) do
    with {:ok, _} <- visible_snapshot(repo, snapshot) do
      if snapshot.inserted_at, do: {:ok, snapshot}, else: persist(repo, snapshot)
    end
  end

  @doc false
  def pin_reference(repo, id) do
    with {:ok, snapshot} <- lookup(repo, nil, id),
         {:ok, _document} <- Scope.lock_parent(repo, snapshot.document_id, :try_read) do
      pin_visible(repo, snapshot)
    else
      {:error, {:not_found, _}} -> error(:proposal_expired, %{proposal_id: id})
      error -> error
    end
  end

  @doc false
  def snapshots([]), do: %{}

  def snapshots(ids) do
    cached = ChangeCache.fetch_many(ids)
    needs_db = Enum.reject(ids, &match?({_snapshot, false}, cached[&1]))
    payloads = Map.new(cached, fn {id, {snapshot, _dirty}} -> {id, snapshot} end)
    Map.merge(payloads, persisted_by_id(Repo, needs_db))
  end

  defp persisted_by_id(_repo, []), do: %{}

  defp persisted_by_id(repo, ids) do
    repo.all(from s in ChangeSnapshot, where: s.id in ^ids)
    |> Map.new(&{&1.id, &1})
  end

  defp lookup(repo, document, id) do
    case UUIDv7.cast(id) do
      {:ok, id} ->
        cached =
          if document, do: ChangeCache.fetch(document.id, id), else: ChangeCache.fetch_any(id)

        filters = if document, do: [id: id, document_id: document.id], else: [id: id]
        lookup_cached(repo, cached, filters, id)

      :error ->
        error(:bad_request, %{proposal_id: id})
    end
  end

  defp lookup_cached(_repo, {snapshot, false}, _filters, _id), do: {:ok, snapshot}

  defp lookup_cached(repo, cached, filters, id) do
    case repo.get_by(ChangeSnapshot, filters) || cached_payload(cached) do
      nil -> error(:proposal_expired, %{proposal_id: id})
      snapshot -> {:ok, snapshot}
    end
  end

  defp cached_payload({snapshot, true}), do: snapshot
  defp cached_payload(nil), do: nil

  defp persist(repo, snapshot) do
    ChangeCache.mark_dirty(snapshot.document_id, snapshot.id)

    with {:ok, _} <- repo.insert(snapshot, on_conflict: :nothing, conflict_target: :id) do
      {:ok, repo.get!(ChangeSnapshot, snapshot.id)}
    end
  end

  @doc false
  def require_formal(%Document{archived_at: nil, status: :formal}), do: :ok

  def require_formal(%Document{archived_at: nil, status: :draft}),
    do: error(:proposal_publication_requires_formal)

  def require_formal(%Document{}), do: error(:document_read_only)

  defp find(repo, document, base, actor_id) do
    repo.get_by(WorkingCopy,
      document_id: document.id,
      base_revision_id: base.id,
      actor_id: actor_id
    ) ||
      %WorkingCopy{
        document_id: document.id,
        base_revision_id: base.id,
        actor_id: actor_id,
        body: WorkingDiff.body(base)
      }
  end

  defp check_version(copy, attrs) do
    if attrs["version"] == copy.version,
      do: :ok,
      else:
        error(:working_copy_conflict, %{current_version: copy.version, working_copy_id: copy.id})
  end

  defp edit(repo, copy, actor_id, attrs) do
    title = Map.get(attrs, "title", copy.body["title"])
    operations = BlockOps.credit(Map.get(attrs, "block_ops", []), actor_id)

    with :ok <- validate_title(title),
         {:ok, edited} <- apply_ops(copy.body, operations),
         {:ok, pending} <- remove_pending(copy.pending, Map.get(attrs, "resolve_pending_ids", [])),
         :ok <- check_body(repo, copy.body, edited) do
      title_actor_id =
        if title == copy.body["title"],
          do: copy.body["title_actor_id"] || actor_id,
          else: actor_id

      {:ok, Map.merge(edited, %{"title" => title, "title_actor_id" => title_actor_id}), pending}
    end
  end

  defp validate_title(title) when is_binary(title) do
    if String.trim(title) == "",
      do: error(:validation_error, %{title: ["is required"]}),
      else: :ok
  end

  defp validate_title(_), do: error(:validation_error, %{title: ["must be a string"]})

  defp apply_ops(body, operations) do
    case WorkingDiff.apply_ops(body, operations) do
      {:error, code, details} -> error(code, details)
      result -> result
    end
  end

  defp remove_pending(pending, ids) when is_list(ids) do
    if Enum.all?(ids, fn id -> Enum.any?(pending, &(&1["id"] == id)) end) do
      {:ok, Enum.reject(pending, &(&1["id"] in ids))}
    else
      error(:validation_error, %{resolve_pending_ids: ["contains an unknown pending change"]})
    end
  end

  defp remove_pending(_, _),
    do: error(:validation_error, %{resolve_pending_ids: ["must be an array"]})

  defp check_body(repo, old, new) do
    previous = Map.new(old["blocks"], &{&1["block_id"], &1["content"]})

    if Enum.all?(new["blocks"], &valid_block?/1) do
      changed =
        for %{"block_id" => id, "content" => text} <- new["blocks"],
            previous[id] != text,
            do: {previous[id], text}

      Guard.bind_and_check(repo, changed)
    else
      error(:invalid_block_op, %{reason: "Blocks need a valid block UUID and nonempty Markdown"})
    end
  end

  defp valid_block?(%{"block_id" => id, "content" => text}),
    do: UUIDv7.cast(id) == {:ok, id} and is_binary(text) and String.trim(text) != ""

  defp store(repo, copy, body, pending) do
    copy
    |> Ecto.Changeset.change(body: body, pending: pending, version: copy.version + 1)
    |> repo.insert_or_update()
  end

  defp view(copy) do
    Map.merge(copy.body, %{
      "id" => copy.id,
      "document_id" => copy.document_id,
      "actor_id" => copy.actor_id,
      "base_revision_id" => copy.base_revision_id,
      "version" => copy.version,
      "updated_at" => copy.updated_at,
      "pending" => copy.pending
    })
  end

  defp calculate(repo, document, base) do
    copies = current_copies(repo, document, base)
    before = WorkingDiff.body(base)

    changes =
      Enum.flat_map(copies, fn copy ->
        Enum.map(WorkingDiff.changes(before, copy.body), &candidate(document, copy, &1))
      end)

    entries = ChangeCache.assign(document.id, base.id, changes)
    dirty_ids = for {candidate, true} <- entries, do: candidate.id
    persisted = persisted_by_id(repo, dirty_ids)

    {copies,
     Enum.map(entries, fn {candidate, _} -> Map.get(persisted, candidate.id, candidate) end)}
  end

  defp candidate(%Document{requirement_id: nil}, copy, change), do: {copy.actor_id, change}
  defp candidate(_document, copy, change), do: {copy.actor_id, change, copy.id, copy.version}

  defp current_copies(repo, document, base), do: repo.all(copies_query(document, base))

  defp copies_query(document, base) do
    from c in WorkingCopy,
      where: c.document_id == ^document.id and c.base_revision_id == ^base.id,
      order_by: c.actor_id
  end

  @doc false
  def plan(repo, document, base, ids) do
    {_copies, changes} = calculate(repo, document, base)

    with {:ok, selected} <- verify_selection(repo, document, changes, ids),
         :ok <- compatible(selected),
         {:ok, body} <- apply_selected(WorkingDiff.body(base), selected, changes) do
      {:ok, {selected, body}}
    end
  end

  defp verify_selection(repo, document, current, ids) do
    by_change = Map.new(current, &{source_identity(&1), &1})

    traverse(ids, &verify_active(repo, document, by_change, &1))
  end

  defp verify_active(repo, document, current, id) do
    with {:ok, snapshot} <- lookup(repo, document, id) do
      if is_nil(snapshot.published_revision_id) and
           Map.has_key?(current, source_identity(snapshot)),
         do: {:ok, snapshot},
         else: error(:proposal_expired, %{proposal_id: id})
    end
  end

  defp source_identity(snapshot),
    do:
      {snapshot.base_revision_id, snapshot.actor_id, snapshot.source_copy_id,
       snapshot.source_copy_version, snapshot.change}

  defp compatible(selected) do
    conflicts =
      for a <- selected,
          b <- selected,
          a.id < b.id,
          a.actor_id != b.actor_id and WorkingDiff.conflict?(a.change, b.change),
          do: [a.id, b.id]

    if conflicts == [], do: :ok, else: error(:conflicting_selection, %{conflicts: conflicts})
  end

  defp apply_selected(body, selected, current) do
    by_key = Map.new(selected, &{{&1.actor_id, &1.change}, &1})

    current
    |> Enum.flat_map(fn candidate ->
      case Map.fetch(by_key, {candidate.actor_id, candidate.change}) do
        {:ok, selected} -> [selected]
        :error -> []
      end
    end)
    |> Enum.sort_by(&(&1.change["operation"] in ["move", "insert"]))
    |> Enum.reduce_while({:ok, body, [], %{}}, &place_selected/2)
    |> case do
      {:ok, body, applied, aliases} -> verify_positions(body, applied, aliases)
      error -> error
    end
  end

  defp place_selected(candidate, {:ok, body, applied, aliases}) do
    equivalent =
      Enum.find(applied, fn other ->
        other.actor_id != candidate.actor_id and
          WorkingDiff.equivalent?(other.change, candidate.change)
      end)

    if equivalent do
      {:cont, {:ok, body, applied, alias_insert(aliases, candidate.change, equivalent.change)}}
    else
      change = WorkingDiff.translate_anchors(candidate.change, aliases)

      case WorkingDiff.apply(body, change, candidate.actor_id) do
        {:ok, updated} ->
          {:cont, {:ok, updated, [candidate | applied], aliases}}

        {:error, reason} ->
          {:halt, error(:unresolved_dependency, %{proposal_id: candidate.id, reason: reason})}
      end
    end
  end

  defp alias_insert(aliases, %{"operation" => "insert", "block_id" => id}, %{
         "block_id" => selected
       }),
       do: Map.put(aliases, id, selected)

  defp alias_insert(aliases, _, _), do: aliases

  defp verify_positions(body, applied, aliases) do
    index = body["blocks"] |> Enum.map(& &1["block_id"]) |> Enum.with_index() |> Map.new()

    invalid =
      Enum.find(applied, fn %{change: change} ->
        case WorkingDiff.translate_anchors(change, aliases) do
          %{"anchors" => anchors, "block_id" => id} ->
            anchor = Enum.find(anchors, &(is_nil(&1) or Map.has_key?(index, &1)))
            anchor && Map.fetch!(index, anchor) >= Map.fetch!(index, id)

          _ ->
            false
        end
      end)

    if invalid,
      do: error(:unresolved_dependency, %{proposal_id: invalid.id, reason: :incompatible_order}),
      else: {:ok, body}
  end

  @doc false
  def finish_publication(repo, document, base, revision, selected) do
    with {:ok, _} <- traverse(selected, &mark_published(repo, &1, revision)),
         {:ok, _} <- carry_forward(repo, document, base, revision, selected) do
      :ok
    end
  end

  defp mark_published(repo, snapshot, revision) do
    result = if snapshot.inserted_at, do: {:ok, snapshot}, else: persist(repo, snapshot)

    with {:ok, saved} <- result do
      ChangeCache.mark_dirty(saved.document_id, saved.id)
      saved |> Ecto.Changeset.change(published_revision_id: revision.id) |> repo.update()
    end
  end

  defp carry_forward(repo, document, base, revision, selected) do
    original = WorkingDiff.body(base)
    published = WorkingDiff.body(revision)

    traverse(current_copies(repo, document, base), fn copy ->
      {body, pending} = rebase(copy, original, published, selected)
      repo.delete!(copy)

      if body != published or pending != [] do
        successor = %WorkingCopy{
          document_id: document.id,
          base_revision_id: revision.id,
          actor_id: copy.actor_id
        }

        store(repo, successor, body, pending)
      else
        {:ok, nil}
      end
    end)
  end

  defp rebase(copy, original, published, selected) do
    changes = WorkingDiff.changes(original, copy.body)
    {remaining, aliases} = surviving_changes(changes, selected, published)

    result =
      Enum.reduce(remaining, {published, []}, fn change, {current, pending} ->
        case WorkingDiff.apply(
               current,
               WorkingDiff.translate_anchors(change, aliases),
               copy.actor_id
             ) do
          {:ok, body} ->
            {body, pending}

          {:error, reason} ->
            item =
              Map.merge(change, %{
                "id" => UUIDv7.generate(),
                "base_revision_id" => copy.base_revision_id,
                "reason" => Atom.to_string(reason)
              })

            {current, [item | pending]}
        end
      end)

    {body, added} = result
    {body, copy.pending ++ Enum.reverse(added)}
  end

  defp surviving_changes(changes, selected, body) do
    published_ids = MapSet.new(body["blocks"], & &1["block_id"])

    Enum.reduce(changes, {[], %{}}, fn change, {remaining, aliases} ->
      accepted =
        Enum.find(selected, fn %{change: landed} ->
          WorkingDiff.equivalent?(landed, change) and
            (landed["operation"] != "insert" or MapSet.member?(published_ids, landed["block_id"]))
        end)

      if accepted do
        {remaining, alias_insert(aliases, change, accepted.change)}
      else
        {[change | remaining], aliases}
      end
    end)
    |> then(fn {remaining, aliases} -> {Enum.reverse(remaining), aliases} end)
  end

  defp traverse(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp error(code, details \\ %{}), do: {:error, {code, details}}
end
