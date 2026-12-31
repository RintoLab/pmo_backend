defmodule RintoPMO.Documents.Publication do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Annotations.Annotation
  alias RintoPMO.Documents

  alias RintoPMO.Documents.{
    ContentRevision,
    NativeDrafts,
    NativeProposals,
    NativeSelection,
    Scope
  }

  alias RintoPMO.{EventBus, PublishWebhooks, Repo}
  alias RintoPMO.References.Guard

  def preview(actor, %{"commits" => entries}) do
    Repo.transact(&preview_locked(&1, actor, entries)) |> Guard.unwrap_error()
  end

  def preview(_actor, _attrs), do: {:error, :validation_error, %{commits: ["is required"]}}

  defp preview_locked(repo, actor, entries) do
    with {:ok, plans, match} <- plan(repo, actor, entries) do
      {:ok, %{preview_match: match, previews: Enum.map(plans, &projection/1)}}
    end
  end

  def publish(actor, %{"commits" => entries, "preview_match" => match}) when is_binary(match) do
    Repo.transact(&publish_locked(&1, actor, entries, match)) |> Guard.unwrap_error()
  end

  def publish(_actor, _attrs), do: {:error, :validation_error, %{preview_match: ["is required"]}}

  defp publish_locked(repo, actor, entries, match) do
    with {:ok, plans, next_match} <- build_plans(repo, actor, entries, :write),
         :ok <- verify_preview(plans, next_match, match),
         {:ok, publications} <- traverse(plans, &publish_one(repo, actor, &1)) do
      {:ok, %{publications: publications}}
    end
  end

  @doc """
  Host-agnostic batch preview kernel over already authorized and deterministically
  locked `targets` (`%{document_id => {document, head}}`).
  """
  def preview_locked_documents(repo, actor, targets, entries) do
    with {:ok, plans, match} <- build_locked_plans(repo, actor, targets, entries, :read, false) do
      {:ok, %{preview_match: match, previews: Enum.map(plans, &projection/1)}}
    end
  end

  @doc """
  Host-agnostic batch publish kernel over already authorized and deterministically
  locked `targets` (`%{document_id => {document, head}}`).
  """
  def publish_locked_documents(repo, actor, targets, entries, match) when is_binary(match) do
    with {:ok, plans, next_match} <-
           build_locked_plans(repo, actor, targets, entries, :write, false),
         :ok <- verify_preview(plans, next_match, match),
         {:ok, publications} <- traverse(plans, &publish_one(repo, actor, &1)) do
      {:ok, %{publications: publications}}
    end
  end

  def publish_locked_documents(_repo, _actor, _targets, _entries, _match),
    do: invalid(:preview_match, "is required")

  def plan(repo, actor, entries), do: build_plans(repo, actor, entries, :read)

  defp build_plans(repo, actor, entries, mode) do
    with :ok <- Scope.require_owner(actor),
         {:ok, ids} <- document_ids(entries),
         {:ok, by_id} <- lock_in_order(repo, ids, mode) do
      build_locked_plans(repo, actor, by_id, entries, mode, true)
    else
      {:error, code, details} -> {:error, {code, details}}
      error -> error
    end
  end

  defp build_locked_plans(repo, actor, by_id, entries, mode, verify_binding?) do
    with :ok <- Scope.require_owner(actor),
         {:ok, ids} <- document_ids(entries),
         true <- Enum.all?(ids, &Map.has_key?(by_id, &1)),
         {:ok, plans} <- traverse(entries, &plan_one(repo, &1, by_id, mode, verify_binding?)) do
      {:ok, plans, preview_match(actor, plans)}
    else
      false -> {:error, {:not_found, %{}}}
      {:error, code, details} -> {:error, {code, details}}
      error -> error
    end
  end

  defp document_ids(entries) when is_list(entries) and entries != [] do
    identifiers = Enum.map(entries, &document_id/1)

    if Enum.all?(identifiers, &valid_id?/1) and unique?(identifiers),
      do: {:ok, identifiers},
      else: invalid(:commits, "must name distinct document IDs")
  end

  defp document_ids(_entries), do: invalid(:commits, "must be a non-empty array")
  defp document_id(%{"document_id" => id}), do: id
  defp document_id(_), do: nil

  defp lock_in_order(repo, ids, mode) do
    case traverse(Enum.sort(ids), fn id -> locked_target(repo, id, mode) end) do
      {:ok, rows} -> {:ok, Map.new(rows)}
      error -> error
    end
  end

  defp locked_target(repo, id, mode) do
    case Scope.locked_head(repo, id, mode) do
      {:ok, document, head} -> {:ok, {id, {document, head}}}
      error -> error
    end
  end

  defp plan_one(repo, entry, by_id, mode, verify_binding?) do
    {document, head} = Map.fetch!(by_id, entry["document_id"])

    with :ok <- Documents.reject_resolution_command(entry),
         :ok <- publication_preconditions(document, head, entry, verify_binding?),
         {:ok, ids} <- selection_ids(Map.get(entry, "proposal_ids")),
         {:ok, annotations} <- annotations_to_close(repo, document.id, entry, mode),
         {:ok, drafts} <- NativeDrafts.live(repo, document, head),
         {:ok, selected} <- NativeProposals.select(repo, document, head, drafts, ids),
         base = NativeDrafts.published_body(document, head),
         {:ok, published, ordered, successors} <- NativeSelection.plan(base, selected, drafts) do
      {:ok,
       %{
         document: document,
         head: head,
         base: base,
         body: published,
         selected: ordered,
         drafts: drafts,
         successors: successors,
         annotations: annotations,
         expected: entry["expected_selection"]
       }}
    else
      {:error, {code, details}} -> {:error, {code, Map.put(details, :document_id, document.id)}}
      error -> error
    end
  end

  defp publication_preconditions(document, head, entry, verify_binding?) do
    with :ok <- maybe_verify_binding(document, entry, verify_binding?),
         :ok <- publication_mode(document, entry) do
      compare_head(head.id, entry["base_revision_id"])
    end
  end

  defp maybe_verify_binding(document, entry, true), do: Scope.verify_binding(document, entry)
  defp maybe_verify_binding(_document, _entry, false), do: :ok

  defp compare_head(id, id), do: :ok
  defp compare_head(_id, nil), do: {:error, {:intent_required, %{missing: ["base_revision_id"]}}}

  defp compare_head(id, other) do
    if valid_id?(other),
      do: {:error, {:stale_document, %{current_revision_id: id}}},
      else: invalid(:base_revision_id, "must be a UUID")
  end

  defp publication_mode(%{archived_at: archived}, _entry) when not is_nil(archived),
    do: {:error, {:document_read_only, %{}}}

  defp publication_mode(document, %{"expected_mode" => "manual"}) do
    case Scope.effective_mode(document) do
      :manual -> :ok
      :read_only -> {:error, {:document_read_only, %{}}}
      mode -> {:error, {:publish_mode_conflict, %{publish_mode: mode}}}
    end
  end

  defp publication_mode(_document, _entry), do: invalid(:expected_mode, "must be manual")

  defp selection_ids(ids) when is_list(ids) and ids != [] do
    if unique?(ids) and Enum.all?(ids, &valid_id?/1), do: {:ok, ids}, else: invalid_selection()
  end

  defp selection_ids(_), do: invalid_selection()
  defp invalid_selection, do: invalid(:proposal_ids, "must contain distinct proposal UUIDs")

  defp annotations_to_close(repo, document_id, entry, mode) do
    ids = Map.get(entry, "confirm_annotation_ids", [])

    if is_list(ids) and unique?(ids) and Enum.all?(ids, &valid_id?/1),
      do: load_open_annotations(repo, document_id, ids, mode),
      else: invalid(:confirm_annotation_ids, "must contain distinct annotation UUIDs")
  end

  defp load_open_annotations(_repo, _document_id, [], _mode), do: {:ok, []}

  defp load_open_annotations(repo, document_id, ids, mode) do
    query =
      from a in Annotation, where: a.document_id == ^document_id and a.id in ^ids, order_by: a.id

    query = if mode == :write, do: lock(query, "FOR UPDATE"), else: lock(query, "FOR SHARE")
    annotations = repo.all(query)

    cond do
      length(annotations) != length(ids) ->
        invalid(:confirm_annotation_ids, "must name open annotations on this document")

      Enum.all?(annotations, &is_nil(&1.confirmed_at)) ->
        {:ok, annotations}

      mode == :write ->
        {:error, {:publication_preview_changed, %{}}}

      true ->
        invalid(:confirm_annotation_ids, "must name open annotations on this document")
    end
  end

  defp preview_match(actor, plans) do
    # A comparison value, never a credential. Deterministic encoding over a
    # versioned tuple; chosen and applied order is retained, unordered rows are
    # loaded by stable ID, and newly generated revision/pending IDs are absent.
    bytes =
      :erlang.term_to_binary({:d2_publication_v1, actor.id, Enum.map(plans, &comparison/1)}, [
        :deterministic
      ])

    :crypto.hash(:sha256, bytes) |> Base.url_encode64(padding: false)
  end

  defp comparison(plan) do
    {plan.document.id, plan.document.scope_binding_id, plan.document.requirement_id, plan.head.id,
     plan.document.locked, plan.body, expected_selection(plan.selected),
     Enum.map(plan.drafts, &draft_signature/1), Enum.map(plan.successors, &successor_signature/1),
     Enum.map(plan.annotations, &annotation_signature/1)}
  end

  defp draft_signature(draft),
    do: {draft.copy.id, draft.copy.version, draft.copy.actor_id, draft.body, draft.pending}

  defp successor_signature(draft),
    do: {draft.copy.id, draft.body, draft.pending, draft.new_pending}

  defp annotation_signature(a),
    do:
      {a.id, a.revision_id, a.change_snapshot_id, a.side, a.block_id, a.selection, a.confirmed_at,
       a.updated_at}

  defp expected_selection(selected), do: Enum.map(selected, &describe_selection/1)

  defp describe_selection(snapshot) do
    change = snapshot.change

    %{
      "proposal_id" => snapshot.id,
      "actor_id" => snapshot.actor_id,
      "working_copy_id" => snapshot.source_copy_id,
      "working_copy_version" => snapshot.source_copy_version,
      "diff" => %{
        "operation" => change["operation"],
        "anchor" => Map.drop(change, ~w(operation before after)),
        "before" => change["before"],
        "after" => change["after"]
      }
    }
  end

  defp verify_preview(plans, current, given) do
    if current == given and Enum.all?(plans, &(&1.expected == expected_selection(&1.selected))),
      do: :ok,
      else: {:error, {:publication_preview_changed, %{}}}
  end

  defp projection(plan) do
    %{
      document_id: plan.document.id,
      current_revision_id: plan.head.id,
      before: render_body(plan.base, plan.document.content_format),
      after: render_body(plan.body, plan.document.content_format),
      expected_selection: expected_selection(plan.selected),
      remaining: Enum.map(plan.successors, &remaining/1)
    }
  end

  defp render_body(body, _format) do
    %{title: body["title"], markdown: Enum.map_join(body["blocks"], "", & &1["content"])}
  end

  defp remaining(draft) do
    %{
      actor_id: draft.copy.actor_id,
      proposal_count: length(draft.changes),
      pending_count: length(draft.pending) + length(draft.new_pending),
      pending: draft.pending ++ draft.new_pending
    }
  end

  defp publish_one(repo, actor, plan) do
    with {:ok, revision} <- append(repo, actor, plan),
         {:ok, _} <- traverse(plan.selected, &publish_snapshot(repo, &1, revision.id)),
         {:ok, remaining} <-
           NativeDrafts.replace_after_publication(repo, revision, plan.successors),
         {:ok, _} <- traverse(plan.annotations, &close_annotation(repo, &1, revision.id)),
         :ok <- requirement_notices(repo, plan.document, revision, plan.selected) do
      result = %{
        document_id: plan.document.id,
        previous_revision_id: plan.head.id,
        current_revision_id: revision.id,
        creator_id: revision.creator_id,
        scope_binding_id: plan.document.scope_binding_id,
        content_format: plan.document.content_format,
        accepted: Enum.map(plan.selected, & &1.id),
        remaining: remaining
      }

      {:ok, Map.merge(result, receipt_scope(plan.document))}
    end
  end

  defp receipt_scope(document) do
    case Scope.ownership(document) do
      :native ->
        %{scope: :native, locked: document.locked}

      :dedicated ->
        %{scope: :dedicated, locked: document.locked}

      :requirement ->
        %{scope: :requirement, requirement_id: document.requirement_id, status: document.status}
    end
  end

  defp append(repo, actor, plan) do
    entries = NativeDrafts.entries(plan.head.blocks, plan.body)
    ContentRevision.append(repo, actor, {plan.document, plan.head}, entries, :manual)
  end

  defp requirement_notices(_repo, %{is_native: false}, _revision, _selected), do: :ok
  defp requirement_notices(_repo, %{requirement_id: nil}, _revision, _selected), do: :ok

  defp requirement_notices(repo, document, revision, selected) do
    with :ok <-
           PublishWebhooks.enqueue_publication(
             repo,
             document,
             revision,
             Enum.map(selected, & &1.id)
           ),
         :ok <-
           EventBus.record_document("document.published", %{
             "document_id" => document.id,
             "revision_id" => revision.id,
             "result" => "published"
           }) do
      :ok
    else
      {:error, _} -> {:error, {:admission_unavailable, %{document_id: document.id}}}
    end
  rescue
    _ in [DBConnection.ConnectionError, Ecto.ConstraintError, Postgrex.Error] ->
      {:error, {:admission_unavailable, %{document_id: document.id}}}
  end

  defp publish_snapshot(repo, snapshot, revision_id) do
    with {:ok, stored} <- NativeProposals.freeze(repo, snapshot) do
      stored |> Ecto.Changeset.change(published_revision_id: revision_id) |> repo.update()
    end
  end

  defp close_annotation(repo, annotation, revision_id) do
    annotation
    |> Annotation.confirm_changeset(%{confirmed_by_revision_id: revision_id})
    |> repo.update()
  end

  defp traverse(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, result} -> {:cont, {:ok, [result | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      error -> error
    end
  end

  defp valid_id?(id) when is_binary(id), do: match?({:ok, ^id}, UUIDv7.cast(id))
  defp valid_id?(_), do: false
  defp unique?(ids), do: MapSet.size(MapSet.new(ids)) == length(ids)
  defp invalid(field, message), do: {:error, {:validation_error, %{field => [message]}}}
end
