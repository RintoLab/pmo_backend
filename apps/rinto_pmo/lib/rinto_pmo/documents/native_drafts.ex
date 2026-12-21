defmodule RintoPMO.Documents.NativeDrafts do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Documents.{
    ContentBlocks,
    PendingResolution,
    ResolutionAuthority,
    Scope,
    WorkingCopy,
    WorkingDiff
  }

  alias RintoPMO.References.Guard

  def save(repo, document, head, actor, attrs, transport) do
    ids = Map.get(attrs, "resolve_pending_ids", [])
    protected? = Scope.ownership(document) == :native and match?([_ | _], ids)

    with {:ok, actor} <- save_actor(repo, actor, protected?, transport),
         {:ok, copy} <- current_copy(repo, document, head, actor.id),
         :ok <- check_identity(copy, attrs),
         {:ok, prior, pending} <- recover(copy, head),
         {:ok, remaining} <- resolve(pending, ids),
         {:ok, selected} <- resolution_items(repo, document, head, copy, pending, ids, protected?),
         {:ok, entries, refs} <- ContentBlocks.edit(prior, attrs, actor.id),
         :ok <- check_references(repo, prior, entries, actor, protected?),
         {:ok, saved} <- store(repo, copy, document, head, actor.id, entries, remaining),
         context = %{document: document, head: head, copy: copy, actor: actor},
         {:ok, receipts} <- record_own(repo, context, selected, saved, prior, entries) do
      result = %{
        outcome: :working_copy_saved,
        current_revision_id: head.id,
        working_copy: view(saved, head, entries, remaining) |> Map.put(:actor_id, actor.id),
        inserted_block_ids: refs
      }

      {:ok, if(receipts == [], do: result, else: Map.put(result, :pending_resolutions, receipts))}
    end
    |> wrap_validation()
  end

  defp save_actor(repo, actor, true, transport),
    do: ResolutionAuthority.authorize_own(repo, actor, transport)

  defp save_actor(_repo, actor, false, _transport), do: {:ok, actor}

  defp resolution_items(_repo, _document, _head, _copy, _pending, _ids, false), do: {:ok, []}

  defp resolution_items(repo, document, head, copy, pending, ids, true) do
    selected = Enum.map(ids, fn id -> Enum.find(pending, &(&1["id"] == id)) end)

    with {:ok, drafts} <- live(repo, document, head),
         :ok <- validate_resolutions(repo, document, copy, drafts, selected) do
      {:ok, selected}
    end
  end

  def validate_resolutions(repo, document, copy, drafts, selected) do
    counts = drafts |> Enum.flat_map(& &1.pending) |> Enum.frequencies_by(& &1["id"])

    Enum.reduce_while(selected, :ok, fn item, :ok ->
      result =
        if counts[item["id"]] == 1,
          do: PendingResolution.validate_source(repo, document, copy, item),
          else: conflict(copy)

      if result == :ok, do: {:cont, :ok}, else: {:halt, result}
    end)
  end

  defp record_own(_repo, _context, [], _saved, _prior, _entries), do: {:ok, []}

  defp record_own(repo, context, selected, saved, [title | body], [next_title | next_body]) do
    with {:ok, live} <- live(repo, context.document, context.head) do
      result = %{
        head: context.head,
        copy: saved,
        outcome: :saved_by_author,
        remaining: remaining(live),
        details: %{
          title_changed: title.content != next_title.content,
          body_changed: body_identity(body) != body_identity(next_body)
        }
      }

      record_items(repo, context, selected, result)
    end
  end

  defp record_items(repo, context, selected, result) do
    selected
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case PendingResolution.record(repo, Map.put(context, :item, item), result) do
        {:ok, row} -> {:cont, {:ok, [PendingResolution.view(row) | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp body_identity(entries), do: Enum.map(entries, &{&1.block_id, &1.content})

  def read(repo, document, head, {:own_copy, id}, %{id: id}) do
    with {:ok, copy} <- current_copy(repo, document, head, id) do
      read_own(copy, head, id, Scope.effective_mode(document))
    end
  end

  def read(repo, document, head, {:copies, id}, actor) do
    with :ok <- authorize_copies(id, actor),
         {:ok, drafts} <- live(repo, document, head) do
      copies =
        for %{copy: copy, body: body, pending: pending} <- drafts,
            is_nil(id) or id == copy.actor_id,
            do: view(copy, head, entries(head.blocks, body), pending)

      {:ok, copies}
    else
      {:error, code, details} -> {:error, {code, details}}
      error -> error
    end
  end

  defp authorize_copies(id, %{id: id}), do: :ok
  defp authorize_copies(_id, actor), do: Scope.require_owner(actor)

  defp read_own(_copy, head, actor_id, :direct),
    do:
      {:ok, [%{view(nil, head, head.blocks, []) | version: nil} |> Map.put(:actor_id, actor_id)]}

  defp read_own(nil, _head, _actor_id, :read_only), do: {:ok, []}

  defp read_own(copy, head, actor_id, _mode) do
    with {:ok, entries, pending} <- recover(copy, head) do
      {:ok, [view(copy, head, entries, pending) |> Map.put(:actor_id, actor_id)]}
    end
  end

  def live(repo, document, head) do
    query = from c in WorkingCopy, where: c.document_id == ^document.id, order_by: c.actor_id

    query =
      if document.content_format == :legacy,
        do: where(query, [c], c.base_revision_id == ^head.id),
        else: query

    copies = repo.all(query)
    base = published_body(document, head)

    Enum.reduce_while(copies, {:ok, []}, fn copy, {:ok, acc} ->
      with true <- copy.base_revision_id == head.id,
           {:ok, body, pending} <- recover_body(document, copy, head) do
        {:cont,
         {:ok,
          [
            %{copy: copy, body: body, changes: WorkingDiff.changes(base, body), pending: pending}
            | acc
          ]}}
      else
        _ -> {:halt, conflict(copy)}
      end
    end)
    |> case do
      {:ok, live} -> {:ok, Enum.reverse(live)}
      error -> error
    end
  end

  def published_body(%{content_format: :legacy}, head),
    do: Map.put(WorkingDiff.body(head), "title_actor_id", head.creator_id)

  def published_body(_document, head), do: draft_body(head.blocks)

  defp recover_body(
         %{content_format: :legacy},
         %{body: %{"title" => title, "blocks" => blocks}, pending: pending} = copy,
         _head
       )
       when is_binary(title) and is_list(blocks) and is_list(pending) do
    if body_valid?(blocks, pending),
      do: {:ok, Map.put_new(copy.body, "title_actor_id", copy.actor_id), pending},
      else: conflict(copy)
  end

  defp recover_body(%{content_format: :legacy}, copy, _head), do: conflict(copy)

  defp recover_body(_document, copy, head) do
    with {:ok, entries, pending} <- recover(copy, head), do: {:ok, draft_body(entries), pending}
  end

  def blockers(repo, document, head) do
    with {:ok, drafts} <- live(repo, document, head) do
      {:ok, Enum.map(Enum.reject(drafts, &clean?/1), &blocker/1)}
    end
  end

  def clean?(draft), do: draft.changes == [] and draft.pending == []

  def blocker(%{copy: copy, changes: changes, pending: pending}) do
    %{
      actor_id: copy.actor_id,
      working_copy_id: copy.id,
      working_copy_version: copy.version,
      proposal_count: length(changes),
      pending_count: length(pending)
    }
  end

  def remaining(drafts) do
    blockers =
      for draft <- drafts do
        pending = draft.pending ++ Map.get(draft, :new_pending, [])

        blocker(%{draft | pending: pending})
        |> Map.put(:pending_ids, for(%{"id" => id} <- pending, do: id))
        |> maybe_estimated_pending(Map.get(draft, :new_pending, []))
      end
      |> Enum.reject(&(&1.proposal_count == 0 and &1.pending_count == 0))

    %{
      blockers: blockers,
      proposal_count: Enum.sum_by(blockers, & &1.proposal_count),
      pending_count: Enum.sum_by(blockers, & &1.pending_count)
    }
  end

  defp maybe_estimated_pending(blocker, []), do: blocker

  defp maybe_estimated_pending(blocker, pending),
    do: Map.put(blocker, :estimated_pending, Enum.map(pending, &PendingResolution.source/1))

  def discard_pending(repo, %{changes: [], pending: [], copy: copy}), do: retire(repo, copy)

  def discard_pending(repo, %{pending: pending, copy: copy}),
    do: repo.update(Ecto.Changeset.change(copy, pending: pending, version: copy.version + 1))

  def replace_after_publication(repo, revision, drafts) do
    Enum.reduce_while(drafts, {:ok, []}, &replace_draft(repo, revision, &1, &2))
    |> case do
      {:ok, saved} -> {:ok, Enum.reverse(saved)}
      error -> error
    end
  end

  defp replace_draft(repo, revision, draft, {:ok, saved}) do
    with {:ok, _} <- repo.delete(draft.copy),
         {:ok, copy} <- insert_successor(repo, revision, draft) do
      receipt = if copy, do: [successor_receipt(copy, draft) | saved], else: saved
      {:cont, {:ok, receipt}}
    else
      error -> {:halt, error}
    end
  end

  defp successor_receipt(copy, draft) do
    result = blocker(%{copy: copy, changes: draft.changes, pending: copy.pending})
    Map.merge(result, %{base_revision_id: copy.base_revision_id, pending: copy.pending})
  end

  defp insert_successor(repo, revision, draft) do
    pending = draft.pending ++ Enum.map(draft.new_pending, &Map.put(&1, "id", UUIDv7.generate()))

    if draft.changes == [] and pending == [] do
      {:ok, nil}
    else
      repo.insert(%WorkingCopy{
        document_id: revision.document_id,
        base_revision_id: revision.id,
        actor_id: draft.copy.actor_id,
        version: 1,
        body: draft.body,
        pending: pending
      })
    end
  end

  defp current_copy(repo, document, head, actor_id) do
    case repo.all(
           from c in WorkingCopy, where: c.document_id == ^document.id and c.actor_id == ^actor_id
         ) do
      [] -> {:ok, nil}
      [%WorkingCopy{base_revision_id: id} = copy] when id == head.id -> {:ok, copy}
      [copy | _] -> conflict(copy)
    end
  end

  defp check_identity(nil, %{"working_copy_id" => nil, "working_copy_version" => 0}), do: :ok

  defp check_identity(%WorkingCopy{id: id, version: version}, %{
         "working_copy_id" => id,
         "working_copy_version" => version
       }),
       do: :ok

  defp check_identity(copy, _attrs), do: conflict(copy)

  defp recover(nil, head), do: {:ok, head.blocks, []}

  defp recover(
         %WorkingCopy{
           body: %{"title" => title, "title_actor_id" => title_actor, "blocks" => blocks},
           pending: pending
         } = copy,
         %{blocks: [title_block | _]}
       )
       when is_binary(title) and is_list(blocks) and is_list(pending) do
    if valid_id?(title_actor) and body_valid?(blocks, pending) do
      title = %{
        role: :title,
        block_id: title_block.block_id,
        content: title,
        actor_id: title_actor
      }

      {:ok, [title | Enum.map(blocks, &body_entry/1)], pending}
    else
      conflict(copy)
    end
  end

  defp recover(copy, _head), do: conflict(copy)

  defp body_valid?(blocks, pending) do
    Enum.all?(blocks, &valid_block?/1) and unique_ids?(blocks, "block_id") and
      Enum.all?(pending, &valid_pending?/1) and unique_ids?(pending, "id")
  end

  defp valid_block?(%{"block_id" => id, "actor_id" => actor, "content" => content}),
    do: valid_id?(id) and valid_id?(actor) and is_binary(content)

  defp valid_block?(_), do: false

  defp valid_pending?(%{"id" => id}), do: valid_id?(id)
  defp valid_pending?(_), do: false
  defp valid_id?(id) when is_binary(id), do: match?({:ok, ^id}, UUIDv7.cast(id))
  defp valid_id?(_), do: false

  defp unique_ids?(items, key),
    do: MapSet.size(MapSet.new(items, &Map.fetch!(&1, key))) == length(items)

  defp body_entry(%{"block_id" => id, "actor_id" => actor, "content" => content}),
    do: %{role: :body, block_id: id, actor_id: actor, content: content}

  defp resolve(pending, ids) when is_list(ids) do
    available = MapSet.new(pending, & &1["id"])
    selection = MapSet.new(ids)

    if MapSet.size(selection) == length(ids) and MapSet.subset?(selection, available) do
      {:ok, Enum.reject(pending, &MapSet.member?(selection, &1["id"]))}
    else
      invalid_pending()
    end
  end

  defp resolve(_pending, _ids), do: invalid_pending()

  defp invalid_pending,
    do:
      {:error,
       {:validation_error,
        %{resolve_pending_ids: ["must name distinct pending items in your draft"]}}}

  defp store(repo, copy, document, head, actor_id, entries, pending) do
    body = draft_body(entries)

    cond do
      pending == [] and WorkingDiff.changes(draft_body(head.blocks), body) == [] ->
        retire(repo, copy)

      is_nil(copy) ->
        repo.insert(%WorkingCopy{
          document_id: document.id,
          base_revision_id: head.id,
          actor_id: actor_id,
          version: 1,
          body: body,
          pending: pending
        })

      copy.body == body and copy.pending == pending ->
        {:ok, copy}

      true ->
        repo.update(
          Ecto.Changeset.change(copy, body: body, pending: pending, version: copy.version + 1)
        )
    end
  end

  defp retire(_repo, nil), do: {:ok, nil}

  defp retire(repo, copy) do
    case repo.delete(copy) do
      {:ok, _} -> {:ok, nil}
      error -> error
    end
  end

  def entries([title | _], %{"title" => text, "title_actor_id" => author, "blocks" => blocks}) do
    [
      %{role: :title, block_id: title.block_id, content: text, actor_id: author}
      | Enum.map(blocks, &body_entry/1)
    ]
  end

  def draft_body([title | body]) do
    %{
      "title" => title.content,
      "title_actor_id" => title.actor_id,
      "blocks" => Enum.map(body, &WorkingDiff.block_view/1)
    }
  end

  defp check_references(repo, [_title | prior], [_title_next | entries], actor, protected?) do
    previous = Map.new(prior, &{&1.block_id, &1.content})

    changed =
      for b <- entries, previous[b.block_id] != b.content, do: {previous[b.block_id], b.content}

    if protected?,
      do: Guard.bind_resolution_and_check(repo, changed, actor.id, nil),
      else: Guard.bind_and_check(repo, changed)
  end

  defp view(nil, head, _entries, []),
    do: %{
      id: nil,
      version: 0,
      persisted: false,
      base_revision_id: head.id,
      blocks: head.blocks,
      pending: []
    }

  defp view(copy, head, entries, pending),
    do: %{
      id: copy.id,
      version: copy.version,
      persisted: true,
      base_revision_id: head.id,
      actor_id: copy.actor_id,
      blocks: entries,
      pending: pending
    }

  defp conflict(nil), do: {:error, {:working_copy_conflict, %{}}}

  defp conflict(copy),
    do:
      {:error,
       {:working_copy_conflict, %{working_copy_id: copy.id, working_copy_version: copy.version}}}

  defp wrap_validation({:error, code, details}), do: {:error, {code, details}}
  defp wrap_validation(result), do: result
end
