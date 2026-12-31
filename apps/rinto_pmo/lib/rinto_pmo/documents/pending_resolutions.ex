defmodule RintoPMO.Documents.PendingResolutions do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Documents.{
    ContentRevision,
    NativeDrafts,
    NativeSelection,
    PendingMerge,
    PendingResolution,
    ResolutionAuthority,
    Scope
  }

  alias RintoPMO.References.Guard
  alias RintoPMO.Repo

  @required ~w(scope scope_binding_id base_revision_id expected_mode working_copy_id working_copy_version expected_source_actor_id)
  @kernel_required ~w(base_revision_id expected_mode working_copy_id working_copy_version expected_source_actor_id)

  def preview(actor, id, pending_id, attrs) do
    run(actor, id, pending_id, attrs, "preview", :read, fn _repo, plan ->
      {:ok, preview_view(plan)}
    end)
  end

  def confirm(actor, id, pending_id, attrs) do
    run(actor, id, pending_id, attrs, "confirm", :write, fn repo, plan ->
      if match_value(plan) == attrs["preview_match"],
        do: execute(repo, plan),
        else: error(:publication_preview_changed)
    end)
  end

  @doc """
  Host-agnostic pending resolution preview kernel. Caller holds authorization
  and a lock on `document`.
  """
  def preview_locked(repo, actor, document, head, pending_id, attrs) do
    run_locked(repo, actor, document, head, pending_id, attrs, "preview", fn _repo, plan ->
      {:ok, preview_view(plan)}
    end)
  end

  @doc """
  Host-agnostic pending resolution confirmation kernel. Caller holds
  authorization and a write lock on `document`.
  """
  def confirm_locked(repo, actor, document, head, pending_id, attrs) do
    run_locked(repo, actor, document, head, pending_id, attrs, "confirm", fn repo, plan ->
      if match_value(plan) == attrs["preview_match"],
        do: execute(repo, plan),
        else: error(:publication_preview_changed)
    end)
  end

  defp run_locked(repo, actor, document, head, pending_id, attrs, action, apply) do
    with :ok <- input(document.id, pending_id, attrs, action, false),
         :ok <- owner(actor),
         {:ok, current} <- ResolutionAuthority.lock_actor(repo, actor, :owner),
         :ok <- kernel_preconditions(document, head, attrs),
         {:ok, plan} <- build(repo, document, head, current, pending_id, attrs) do
      apply.(repo, plan)
    end
  end

  defp run(actor, id, pending_id, attrs, action, lock, apply) do
    Repo.transact(fn repo ->
      with :ok <- input(id, pending_id, attrs, action, true),
           :ok <- owner(actor),
           {:ok, document, head} <- Scope.locked_head(repo, id, lock),
           {:ok, current} <- ResolutionAuthority.lock_actor(repo, actor, :owner),
           :ok <- preconditions(document, head, attrs),
           {:ok, plan} <- build(repo, document, head, current, pending_id, attrs) do
        apply.(repo, plan)
      end
    end)
    |> Guard.unwrap_error()
  end

  defp owner(%{source: :human, enabled: true, archived_at: nil}), do: :ok
  defp owner(_), do: error(:forbidden)

  defp input(id, pending_id, attrs, action, native_scope?) when is_map(attrs) do
    cond do
      not valid_id?(id) -> error(:not_found)
      not valid_id?(pending_id) -> invalid(:pending_id, "must be a UUID")
      true -> validate_packet(attrs, action, native_scope?)
    end
  end

  defp input(_, _, _, _, _), do: invalid(:resolution, "must be an object")

  defp validate_packet(attrs, action, native_scope?) do
    mandatory = packet_preconditions(action, native_scope?)
    known = packet_fields(mandatory, attrs["decision"])
    missing = Enum.reject(mandatory, &Map.has_key?(attrs, &1))

    cond do
      missing != [] ->
        error(:intent_required, %{missing: missing})

      not valid_decision?(attrs, action) ->
        invalid(:decision, "provide an explicit action and decision")

      Map.keys(attrs) -- known != [] ->
        invalid(:resolution, "fields do not match this decision")

      not valid_preconditions?(attrs, action, native_scope?) ->
        invalid(:resolution, "invalid scope, head, mode or working copy")

      not valid_resolution?(attrs) ->
        invalid(:resolution, "describe one operation")

      true ->
        :ok
    end
  end

  defp packet_preconditions("confirm", true), do: ["preview_match" | @required]
  defp packet_preconditions("preview", true), do: @required
  defp packet_preconditions("confirm", false), do: ["preview_match" | @kernel_required]
  defp packet_preconditions("preview", false), do: @kernel_required

  defp packet_fields(mandatory, "merge_publish"), do: ~w(action decision resolution) ++ mandatory
  defp packet_fields(mandatory, _), do: ~w(action decision) ++ mandatory

  defp valid_decision?(attrs, action),
    do: attrs["action"] == action and attrs["decision"] in ~w(merge_publish discard)

  defp valid_resolution?(%{"decision" => "merge_publish"} = attrs),
    do: is_map(attrs["resolution"])

  defp valid_resolution?(_attrs), do: true

  defp valid_preconditions?(attrs, action, native_scope?) do
    valid_scope_preconditions?(attrs, native_scope?) and
      attrs["expected_mode"] == "manual" and
      Enum.all?(
        ~w(base_revision_id working_copy_id expected_source_actor_id),
        &valid_id?(attrs[&1])
      ) and
      is_integer(attrs["working_copy_version"]) and attrs["working_copy_version"] > 0 and
      (action == "preview" or is_binary(attrs["preview_match"]))
  end

  defp valid_scope_preconditions?(_attrs, false), do: true

  defp valid_scope_preconditions?(attrs, true) do
    attrs["scope"] == "native" and
      (is_nil(attrs["scope_binding_id"]) or valid_id?(attrs["scope_binding_id"]))
  end

  defp preconditions(document, head, attrs) do
    with :ok <- Scope.verify_binding(document, attrs) do
      if Scope.ownership(document) != :native do
        error(:not_found)
      else
        kernel_preconditions(document, head, attrs)
      end
    end
  end

  defp kernel_preconditions(document, head, attrs) do
    cond do
      document.archived_at ->
        error(:document_read_only)

      not document.locked ->
        error(:publish_mode_conflict, %{publish_mode: :direct})

      head.id != attrs["base_revision_id"] ->
        error(:stale_document, %{current_revision_id: head.id})

      true ->
        :ok
    end
  end

  defp build(repo, document, head, actor, pending_id, attrs) do
    with {:ok, drafts} <- NativeDrafts.live(repo, document, head),
         {:ok, draft} <- target(drafts, attrs),
         {:ok, item} <- pending(draft, pending_id),
         :ok <- NativeDrafts.validate_resolutions(repo, document, draft.copy, drafts, [item]) do
      after_drop = %{draft | pending: Enum.reject(draft.pending, &(&1["id"] == pending_id))}

      plan = %{
        document: document,
        head: head,
        actor: actor,
        item: item,
        copy: draft.copy,
        base: NativeDrafts.published_body(document, head),
        drafts: drafts,
        after_drop: after_drop,
        decision: attrs["decision"],
        resolution: attrs["resolution"],
        pruned: Enum.map(drafts, &if(&1.copy.id == draft.copy.id, do: after_drop, else: &1))
      }

      preview_effect(repo, plan)
    end
  end

  defp target(drafts, %{
         "working_copy_id" => id,
         "working_copy_version" => version,
         "expected_source_actor_id" => actor_id
       }) do
    case Enum.find(drafts, &(&1.copy.actor_id == actor_id)) do
      %{copy: %{id: ^id, version: ^version}} = draft ->
        {:ok, draft}

      nil ->
        error(:working_copy_conflict)

      %{copy: copy} ->
        error(:working_copy_conflict, %{
          working_copy_id: copy.id,
          working_copy_version: copy.version
        })
    end
  end

  defp pending(draft, id) do
    case Enum.find(draft.pending, &(&1["id"] == id)) do
      nil -> invalid(:pending_id, "does not name an active conflict on this copy")
      item -> {:ok, item}
    end
  end

  defp preview_effect(_repo, %{decision: "discard"} = plan) do
    {:ok,
     Map.merge(plan, %{
       published: plan.base,
       successors: plan.pruned,
       attachments: [],
       effect: %{operation: "drop_pending", pending_id: plan.item["id"]}
     })}
  end

  defp preview_effect(repo, plan) do
    with {:ok, merge} <- PendingMerge.build(repo, plan, plan.resolution, :preview),
         changed = ContentRevision.changed_references(plan.head, merge.entries),
         {:ok, attachments} <- Guard.resolution_preview(repo, changed, plan.actor.id) do
      successors = NativeSelection.rebase_after_merge(plan.base, merge.body, plan.pruned)

      {:ok,
       Map.merge(plan, %{
         published: merge.body,
         successors: successors,
         attachments: attachments,
         effect: merge.effect
       })}
    else
      {:error, code, details} -> error(code, details)
      error -> error
    end
  end

  defp match_value(plan) do
    attachment_state =
      Enum.map(plan.attachments, fn
        {:bound, key} -> {:bound, key}
        {:staged, key, u} -> {:staged, key, u.actor_id, u.bind_expires_at, u.content_type}
      end)

    input =
      {:d2_pending_v1, plan.actor.id, plan.document.id, plan.document.scope_binding_id,
       plan.head.id, plan.document.locked, PendingResolution.carrier(plan.copy), plan.item,
       plan.decision, plan.effect, plan.published, attachment_state,
       Enum.map(plan.drafts, &{&1.copy.id, &1.copy.version, &1.body, &1.pending}),
       Enum.map(
         plan.successors,
         &{&1.copy.id, &1.body, &1.pending, Map.get(&1, :new_pending, [])}
       )}

    :crypto.hash(:sha256, :erlang.term_to_binary(input, [:deterministic]))
    |> Base.url_encode64(padding: false)
  end

  defp preview_view(plan) do
    %{
      document_id: plan.document.id,
      current_revision_id: plan.head.id,
      scope_binding_id: plan.document.scope_binding_id,
      locked: true,
      decision: plan.decision,
      pending_id: plan.item["id"],
      source: PendingResolution.source(plan.item),
      carrier: PendingResolution.carrier(plan.copy),
      operator: %{actor_id: plan.actor.id},
      before: render_body(plan.base),
      after: render_body(plan.published),
      effect: plan.effect,
      remaining: NativeDrafts.remaining(plan.successors),
      preview_match: match_value(plan)
    }
  end

  defp render_body(body),
    do: %{title: body["title"], markdown: Enum.map_join(body["blocks"], & &1["content"])}

  defp execute(repo, %{decision: "discard"} = plan) do
    with {:ok, _} <- NativeDrafts.discard_pending(repo, plan.after_drop) do
      finish(repo, plan, plan.head, :discarded, %{content_changed: false}, %{})
    end
  end

  defp execute(repo, plan) do
    with {:ok, merge} <- PendingMerge.build(repo, plan, plan.resolution, :confirm),
         successors = NativeSelection.rebase_after_merge(plan.base, merge.body, plan.pruned),
         {:ok, head} <-
           ContentRevision.append(
             repo,
             plan.actor,
             {plan.document, plan.head},
             merge.entries,
             :manual,
             resolution_attachments: plan.attachments
           ),
         {:ok, _} <- NativeDrafts.replace_after_publication(repo, head, successors) do
      effect = Map.drop(merge.effect, ["client_ref"])

      target =
        if effect["operation"] == "set_title",
          do: hd(head.blocks).block_id,
          else: plan.item["block_id"]

      block_id = Map.get(merge.refs, merge.effect["client_ref"], target)

      finish(
        repo,
        plan,
        head,
        :merged_published,
        Map.put(effect, "block_id", block_id),
        merge.refs
      )
    end
  end

  defp finish(repo, plan, head, outcome, details, refs) do
    with {:ok, drafts} <- NativeDrafts.live(repo, plan.document, head),
         draft = Enum.find(drafts, &(&1.copy.actor_id == plan.copy.actor_id)),
         remaining = NativeDrafts.remaining(drafts),
         result = %{
           head: head,
           outcome: outcome,
           details: details,
           remaining: remaining,
           copy: draft && draft.copy
         },
         {:ok, record} <- PendingResolution.record(repo, plan, result) do
      result = %{
        resolution: PendingResolution.view(record),
        previous_revision_id: plan.head.id,
        current_revision_id: head.id,
        locked: true,
        remaining: remaining
      }

      {:ok, if(map_size(refs) == 0, do: result, else: Map.put(result, :inserted_block_ids, refs))}
    end
  end

  @doc """
  Host-agnostic pending resolution history kernel. Caller holds authorization
  and a lock on `document`.
  """
  def list_locked(repo, actor, document, params) do
    with {:ok, current} <- ResolutionAuthority.lock_actor(repo, actor, :editor),
         {:ok, filters} <- history_filters(params) do
      query = from r in PendingResolution, where: r.document_id == ^document.id
      {:ok, read_history(repo, within_history_authority(query, current), filters)}
    end
  end

  def list(actor, id, params) do
    Repo.transact(fn repo ->
      with true <- valid_id?(id),
           {:ok, document, _} <- Scope.locked_head(repo, id, :read),
           :native <- Scope.ownership(document) do
        list_locked(repo, actor, document, params)
      else
        other when other in [false, :requirement, :dedicated] -> error(:not_found)
        error -> error
      end
    end)
    |> Guard.unwrap_error()
  end

  defp within_history_authority(query, %{source: :human}), do: query

  defp within_history_authority(query, actor),
    do: where(query, [r], r.source_actor_id == ^actor.id)

  defp history_filters(%{"pending_id" => id} = params) when map_size(params) == 1 do
    if valid_id?(id), do: {:ok, {:one, id}}, else: invalid(:pending_id, "must be a UUID")
  end

  defp history_filters(params) do
    with [] <- Map.keys(params) -- ~w(limit cursor),
         raw_limit when is_binary(raw_limit) <- Map.get(params, "limit", "20"),
         {limit, ""} when limit in 1..50 <- Integer.parse(raw_limit),
         {:ok, cursor} <- decode_cursor(params["cursor"]) do
      {:ok, {limit, cursor}}
    else
      _ -> invalid(:cursor, "use a valid cursor and limit, or a single pending_id")
    end
  end

  defp decode_cursor(nil), do: {:ok, nil}

  defp decode_cursor(value) when is_binary(value) and byte_size(value) <= 128 do
    with {:ok, bytes} <- Base.url_decode64(value, padding: false),
         [time, id] <- :binary.split(bytes, "|", [:global]),
         true <- valid_id?(id),
         {:ok, timestamp, 0} <- DateTime.from_iso8601(time) do
      {:ok, {timestamp, id}}
    end
  end

  defp decode_cursor(_), do: :error

  defp read_history(repo, query, {:one, id}),
    do: history_page(repo.all(where(query, [r], r.pending_id == ^id)), nil)

  defp read_history(repo, query, {limit, cursor}) do
    query = after_cursor(query, cursor)

    rows =
      repo.all(
        from r in query, order_by: [desc: r.inserted_at, desc: r.pending_id], limit: ^(limit + 1)
      )

    {page, next} = Enum.split(rows, limit)
    cursor = if next != [], do: encode_cursor(List.last(page))
    history_page(page, cursor)
  end

  defp after_cursor(query, nil), do: query

  defp after_cursor(query, {time, id}),
    do:
      where(query, [r], r.inserted_at < ^time or (r.inserted_at == ^time and r.pending_id < ^id))

  defp encode_cursor(row),
    do:
      Base.url_encode64(DateTime.to_iso8601(row.inserted_at) <> "|" <> row.pending_id,
        padding: false
      )

  defp history_page(rows, cursor),
    do: %{data: Enum.map(rows, &PendingResolution.view(&1, true)), meta: %{next_cursor: cursor}}

  defp valid_id?(id) when is_binary(id), do: match?({:ok, ^id}, UUIDv7.cast(id))
  defp valid_id?(_), do: false
  defp error(code, attrs \\ %{}), do: {:error, {code, attrs}}
  defp invalid(field, message), do: error(:validation_error, %{field => [message]})
end
