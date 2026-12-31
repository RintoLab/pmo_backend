defmodule RintoPMO.Documents.NativeDocuments do
  @moduledoc false
  alias RintoPMO.Actors.Actor

  alias RintoPMO.Documents.{
    ContentBlocks,
    ContentRevision,
    Document,
    NativeDrafts,
    ResolutionAuthority,
    Scope
  }

  alias RintoPMO.References.{Guard, Web}
  alias RintoPMO.Repo

  @draft_keys ~w(working_copy_id working_copy_version resolve_pending_ids)
  @draft_identity ~w(working_copy_id working_copy_version)

  def preview(%{"scope" => "native", "title" => title, "markdown" => markdown} = attrs) do
    with :ok <- independent_fields(attrs),
         {:ok, source} <- normalized_source(title, markdown),
         :ok <- Guard.check_preview(Enum.join(source.body)) do
      {:ok, source}
    end
    |> Guard.unwrap_error()
  end

  def preview(_attrs),
    do: {:error, :validation_error, %{content: ["scope, title and markdown are required"]}}

  def create(
        %Actor{} = actor,
        %{"scope" => "native", "title" => title, "markdown" => markdown} = attrs
      ) do
    with :ok <- require_enabled(actor),
         :ok <- independent_fields(attrs),
         {:ok, source} <- normalized_source(title, markdown) do
      Repo.transact(&create_locked(&1, actor, attrs, source))
    end
    |> Guard.unwrap_error()
  end

  def create(_actor, _attrs),
    do: {:error, :validation_error, %{content: ["scope, title and markdown are required"]}}

  defp create_locked(repo, actor, attrs, source) do
    blocks = ContentBlocks.initialize(source, actor.id)

    with {:ok, document} <- insert_document(repo, attrs),
         {:ok, head} <- ContentRevision.append(repo, actor, {document, nil}, blocks, :create) do
      {:ok, %{document | latest_revision: head, creator_id: actor.id}}
    end
  end

  defp independent_fields(attrs) do
    case Enum.find(~w(kind status requirement_id), &Map.has_key?(attrs, &1)) do
      nil -> :ok
      field -> invalid(field, "does not apply to an independent document")
    end
  end

  defp normalized_source(title, markdown) do
    # Do not run a parser over malformed input. The same canonical reference
    # rewrite precedes preview and persistence, with no renderer in either path.
    source =
      if is_binary(markdown) and String.valid?(markdown),
        do: Web.normalize(markdown),
        else: markdown

    ContentBlocks.source(title, source)
  end

  defp insert_document(repo, attrs) do
    %Document{
      content_format: :blocks_v2,
      status: nil,
      kind: nil,
      locked: false,
      scope_binding_id: UUIDv7.generate()
    }
    |> Ecto.Changeset.cast(attrs, [:category_id])
    |> Ecto.Changeset.foreign_key_constraint(:category_id)
    |> repo.insert()
  end

  def update_content(document_id, %Actor{} = actor, attrs) do
    with :ok <- require_enabled(actor) do
      with_locked_head(document_id, &update_content_locked(&1, &2, &3, actor, attrs))
    end
  end

  @doc false
  def update_content_locked(
        repo,
        %Document{content_format: :blocks_v2} = document,
        head,
        actor,
        attrs,
        transport \\ :rest
      ) do
    with :ok <- Scope.verify_binding(document, attrs) do
      write_content_locked(repo, document, head, actor, attrs, transport)
    end
  end

  @doc """
  Host-agnostic content write kernel. The caller owns authorization, policy
  checks, parent locking, and the outer transaction.
  """
  def write_content_locked(
        repo,
        %Document{content_format: :blocks_v2} = document,
        head,
        actor,
        attrs,
        transport \\ :rest
      ) do
    with :ok <- assert_writable(document),
         {:ok, mode} <- content_intent(attrs),
         :ok <- check_mode(document, head, mode),
         :ok <- check_base(document, head, attrs) do
      do_update(repo, document, head, actor, normalize_changes(attrs), mode, transport)
    end
  end

  def update_lock(document_id, %Actor{} = actor, attrs) do
    with :ok <- Scope.require_owner(actor) do
      with_locked_head(document_id, &update_lock_locked(&1, &2, &3, actor, attrs))
    end
  end

  defp update_lock_locked(repo, document, head, actor, attrs) do
    with :ok <- Scope.verify_binding(document, attrs) do
      set_lock_locked(repo, document, head, actor, attrs)
    end
  end

  @doc """
  Host-agnostic lock-toggle kernel. The caller owns authorization, host policy
  (`OwnerPolicy.lock_mode_allowed?/1`), parent locking, and the outer transaction.
  """
  def set_lock_locked(repo, %Document{content_format: :blocks_v2} = document, head, actor, attrs) do
    with {:ok, _current_actor} <- ResolutionAuthority.lock_actor(repo, actor, :owner),
         :ok <- assert_writable(document),
         {:ok, locked} <- lock_input(document, head, attrs),
         :ok <- check_base(document, head, attrs),
         :ok <- check_drafts(repo, document, head, locked),
         {:ok, updated} <- repo.update(Ecto.Changeset.change(document, locked: locked)) do
      {:ok, %{updated | latest_revision: head}}
    end
  end

  defp with_locked_head(id, fun) do
    Repo.transact(fn repo ->
      with {:ok, document, head} <- Scope.locked_head(repo, id, :write),
           :ok <- require_independent(document) do
        fun.(repo, document, head)
      end
    end)
    |> Guard.unwrap_error()
  end

  defp require_independent(document) do
    if Scope.ownership(document) == :native, do: :ok, else: {:error, {:not_found, %{}}}
  end

  defp assert_writable(%Document{archived_at: nil}), do: :ok
  defp assert_writable(_), do: {:error, {:document_read_only, %{}}}

  defp content_intent(attrs) do
    with :ok <- required(attrs, ~w(base_revision_id intent expected_mode)) do
      case {attrs["intent"], attrs["expected_mode"]} do
        {"publish_now", "direct"} -> direct_payload(attrs)
        {"proposal_only", "manual"} -> manual_payload(attrs)
        _ -> invalid(:intent, "must match expected_mode")
      end
    end
  end

  defp direct_payload(attrs) do
    cond do
      Enum.any?(@draft_keys, &Map.has_key?(attrs, &1)) ->
        invalid(:intent, "direct publication forbids draft fields")

      content_change?(attrs) ->
        {:ok, :direct}

      true ->
        invalid(:content, "provide title or block_ops")
    end
  end

  defp manual_payload(attrs) do
    with :ok <- required(attrs, @draft_identity) do
      valid =
        case Map.take(attrs, @draft_identity) do
          %{"working_copy_id" => nil, "working_copy_version" => 0} ->
            true

          %{"working_copy_id" => id, "working_copy_version" => version} ->
            positive_id_version?(id, version)
        end

      cond do
        not valid ->
          invalid(
            :working_copy_version,
            "must be null/0 for a first save or a draft ID and positive version"
          )

        content_change?(attrs) or Map.has_key?(attrs, "resolve_pending_ids") ->
          {:ok, :manual}

        true ->
          invalid(:content, "provide title, block_ops or resolve_pending_ids")
      end
    end
  end

  defp positive_id_version?(id, version)
       when is_binary(id) and is_integer(version) and version > 0,
       do: match?({:ok, ^id}, UUIDv7.cast(id))

  defp positive_id_version?(_id, _version), do: false

  defp content_change?(attrs),
    do: Map.has_key?(attrs, "title") or Map.has_key?(attrs, "block_ops")

  defp required(attrs, keys) do
    case Enum.reject(keys, &Map.has_key?(attrs, &1)) do
      [] -> :ok
      missing -> {:error, {:intent_required, %{missing: missing}}}
    end
  end

  defp check_mode(document, head, expected) do
    if Scope.effective_mode(document) == expected,
      do: :ok,
      else: {:error, {:publish_mode_conflict, current(document, head)}}
  end

  defp check_base(document, head, %{"base_revision_id" => base}) when is_binary(base) do
    case UUIDv7.cast(base) do
      {:ok, id} when id == head.id -> :ok
      {:ok, _id} -> {:error, {:stale_document, current(document, head)}}
      :error -> invalid(:base_revision_id, "must be a UUID")
    end
  end

  defp check_base(_document, _head, _attrs), do: invalid(:base_revision_id, "must be a UUID")

  defp lock_input(document, head, %{"locked" => locked, "expected_locked" => expected})
       when is_boolean(locked) and is_boolean(expected) do
    if document.locked == expected,
      do: {:ok, locked},
      else: {:error, {:publish_mode_conflict, current(document, head)}}
  end

  defp lock_input(_document, _head, _attrs),
    do: invalid(:locked, "locked and expected_locked must be booleans")

  defp check_drafts(_repo, %{locked: state}, _head, state), do: :ok
  defp check_drafts(_repo, _document, _head, true), do: :ok
  defp check_drafts(repo, document, head, false), do: require_clean(repo, document, head, true)

  defp require_clean(repo, document, head, disclose?) do
    case NativeDrafts.live(repo, document, head) do
      {:ok, drafts} ->
        case NativeDrafts.remaining(drafts) do
          %{blockers: []} ->
            :ok

          details when disclose? ->
            {:error, {:unpublished_changes, Map.merge(current(document, head), details)}}

          _ ->
            {:error, {:unpublished_changes, current(document, head)}}
        end

      {:error, {code, _details}} when not disclose? ->
        {:error, {code, current(document, head)}}

      error ->
        error
    end
  end

  defp do_update(repo, document, head, actor, attrs, :manual, transport),
    do: NativeDrafts.save(repo, document, head, actor, attrs, transport)

  defp do_update(repo, document, head, actor, attrs, :direct, _transport) do
    with :ok <- require_clean(repo, document, head, false),
         {:ok, entries, refs} <-
           ContentBlocks.edit(head.blocks, attrs, actor.id) |> wrap_validation() do
      if equivalent?(head.blocks, entries),
        do: {:ok, Map.put(current(document, head), :outcome, :unchanged)},
        else: append_direct(repo, document, head, actor, entries, refs)
    end
  end

  defp append_direct(repo, document, head, actor, entries, refs) do
    with {:ok, new_head} <-
           ContentRevision.append(repo, actor, {document, head}, entries, :direct) do
      {:ok,
       Map.merge(current(document, new_head), %{
         outcome: :published,
         revision: new_head,
         previous_revision_id: head.id,
         creator_id: new_head.creator_id,
         inserted_block_ids: refs
       })}
    end
  end

  defp normalize_changes(%{"block_ops" => ops} = attrs) when is_list(ops) do
    Map.put(
      attrs,
      "block_ops",
      Enum.map(ops, fn
        %{"content" => value} = op when is_binary(value) ->
          if String.valid?(value), do: %{op | "content" => Web.normalize(value)}, else: op

        op ->
          op
      end)
    )
  end

  defp normalize_changes(attrs), do: attrs

  defp equivalent?(old, new),
    do: Enum.map(old, &block_identity/1) == Enum.map(new, &block_identity/1)

  defp block_identity(b), do: {b.role, b.block_id, b.content}

  defp current(document, head),
    do: %{
      scope: Atom.to_string(Scope.ownership(document)),
      scope_binding_id: document.scope_binding_id,
      current_revision_id: head.id,
      locked: document.locked,
      publish_mode: Atom.to_string(Scope.effective_mode(document))
    }

  defp require_enabled(%Actor{id: id, enabled: true, archived_at: nil}) when not is_nil(id),
    do: :ok

  defp require_enabled(_), do: {:error, :forbidden, %{}}

  defp invalid(field, detail), do: {:error, {:validation_error, %{field => [detail]}}}
  defp wrap_validation({:error, code, details}), do: {:error, {code, details}}
  defp wrap_validation(result), do: result
end
