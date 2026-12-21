defmodule RintoPMO.Documents do
  @moduledoc "Documents, immutable published revisions and status-based content updates."

  use RintoPMO, :context

  require Logger

  alias Ecto.Changeset
  alias RintoPMO.Actors.Actor
  alias RintoPMO.Documents.BlockOps
  alias RintoPMO.Documents.Document
  alias RintoPMO.Documents.DocumentBlock
  alias RintoPMO.Documents.DocumentLabel
  alias RintoPMO.Documents.DocumentRevision
  alias RintoPMO.Documents.Markdown
  alias RintoPMO.Documents.NativeDocuments
  alias RintoPMO.Documents.NativeDrafts
  alias RintoPMO.Documents.RequirementContent
  alias RintoPMO.Documents.ResolutionAuthority
  alias RintoPMO.Documents.Revisions
  alias RintoPMO.Documents.Scope
  alias RintoPMO.Documents.WorkingCopies
  alias RintoPMO.EventBus
  alias RintoPMO.Knowledge.{Label, Labels}
  alias RintoPMO.Links
  alias RintoPMO.PublishWebhooks
  alias RintoPMO.References
  alias RintoPMO.References.{Guard, Web}
  alias RintoPMO.Requirements.Requirement
  alias RintoPMO.Utils

  @behaviour RintoPMO.Documents.Behaviour

  @type reference_summary :: %{id: UUIDv7.t(), title: String.t(), kind: atom()}

  @doc """
  Lists non-archived documents with their latest revision.

  Pinned documents come first; within each group, newest first. `pin` is a
  person's bookmark, not a filter -- an absent key still returns both, because
  a list that hid unpinned documents would hide nearly everything.

  `filter` accepts `:status`, `:kind` and `:requirement_id`. Without
  a requirement scope, only independent documents are listed. A requirement id
  lists its direct documents; `"all"` includes every scope. Status and kind do
  not infer ownership or adoption, and absent status includes drafts too.
  """
  @impl true
  def list_documents(filter) when is_map(filter) do
    listed_documents()
    |> filter_documents(filter)
    |> order_by([document, revision], desc: document.pin, desc: revision.id)
    |> with_list_title()
    |> join(:left, [document: d], first in DocumentRevision,
      as: :first_revision,
      on:
        d.content_format == :blocks_v2 and first.document_id == d.id and
          is_nil(first.parent_id) and is_nil(first.title)
    )
    |> select(
      [document: d, revision: r, title_block: t, first_revision: first],
      {d, r, coalesce(t.content, r.title), first.creator_id}
    )
    |> Repo.all()
    |> Enum.map(fn {document, revision, title, creator} ->
      %{document | latest_revision: %{revision | title: title}, creator_id: creator}
    end)
  end

  @doc """
  Lists one page of the independent document library and its full match count.

  The count and page use the same filtered scope and database snapshot. The
  library cannot opt into requirement scopes.
  """
  @spec list_library(map()) :: %{documents: [Document.t()], total: non_neg_integer()}
  def list_library(%{sort: sort, limit: limit, offset: offset} = filters) do
    matches =
      library_documents()
      |> filter_documents(
        Map.reject(Map.take(filters, [:kind, :status]), fn {_, v} -> is_nil(v) end)
      )
      |> filter_library_fields(filters)
      |> Labels.filter_records(:document, filters)

    count = select(matches, [], %{total: count()})

    page =
      matches
      |> sort_library(sort)
      |> limit(^limit)
      |> offset(^offset)
      |> select([document: d, revision: r], %{document_id: d.id, revision_id: r.id})

    # The count produces one row even when the requested page has no rows.
    query =
      from total in subquery(count),
        left_join: entry in subquery(page),
        on: true,
        left_join: document in Document,
        as: :document,
        on: document.id == entry.document_id,
        left_join: revision in DocumentRevision,
        as: :revision,
        on: revision.id == entry.revision_id,
        select: {total.total, document, revision}

    [{total, _, _} | _] = rows = query |> sort_library(sort) |> Repo.all()

    documents =
      for {_total, %Document{} = document, revision} <- rows,
          do: %{document | latest_revision: revision}

    %{documents: documents, total: total}
  end

  @doc "Lists directory labels directly bound to documents in the unfiltered library scope."
  @spec list_library_label_candidates() :: [Labels.label()]
  def list_library_label_candidates do
    scope = select(library_documents(), [document: d], d.id)

    Repo.all(
      from label in Label,
        as: :label,
        where:
          exists(
            from binding in DocumentLabel,
              where:
                binding.label_id == parent_as(:label).id and
                  binding.document_id in subquery(scope)
          ),
        order_by: [label.name, label.position, label.value, label.id]
    )
    |> Enum.map(&Label.view/1)
  end

  defp library_documents, do: Scope.apply(listed_documents(), %{})

  defp filter_library_fields(query, filters) do
    Enum.reduce(filters, query, fn
      {:pin, pin}, query when is_boolean(pin) ->
        where(query, [document: d], d.pin == ^pin)

      {:name, name}, query when is_binary(name) ->
        where(query, [revision: r], fragment("strpos(lower(?), lower(?)) > 0", r.title, ^name))

      _, query ->
        query
    end)
  end

  defp sort_library(query, sort) do
    query = order_by(query, [document: d], desc: d.pin)

    query =
      case sort do
        :revision_desc -> order_by(query, [revision: r], desc: r.inserted_at)
        :revision_asc -> order_by(query, [revision: r], asc: r.inserted_at)
        :title_asc -> order_by(query, [revision: r], asc: fragment("lower(?)", r.title))
        :title_desc -> order_by(query, [revision: r], desc: fragment("lower(?)", r.title))
      end

    order_by(query, [document: d], asc: d.id)
  end

  @doc """
  Returns the other listed documents directly cited in the latest committed
  bodies of documents belonging to this requirement. This is a read-only
  projection, not a document association or a generic outbound link API.
  """
  @spec list_requirement_references(Requirement.t()) ::
          {:ok, [reference_summary()]} | {:error, :internal_server_error}
  def list_requirement_references(%Requirement{id: id}) do
    with {:ok, targets} <- requirement_reference_ids(id) do
      {:ok, load_reference_summaries(id, MapSet.to_list(targets))}
    end
  end

  defp requirement_reference_ids(requirement_id) do
    listed_documents()
    |> where([document: document], document.requirement_id == ^requirement_id)
    |> join(:inner, [revision: revision], block in DocumentBlock,
      on: block.revision_id == revision.id and (is_nil(block.role) or block.role == :body)
    )
    |> select([..., block], {block.id, block.content})
    |> Repo.all()
    |> Enum.reduce_while({:ok, MapSet.new()}, &collect_document_ids/2)
  end

  defp collect_document_ids({snapshot_id, content}, {:ok, ids}) do
    case References.extract(content) do
      {:ok, links} ->
        new_ids = for %{reference: %{type: "document", key: id}} <- links, do: id
        {:cont, {:ok, Enum.into(new_ids, ids)}}

      {:error, _reason} ->
        Logger.error(
          "Cannot read requirement references: invalid Markdown in block #{snapshot_id}"
        )

        {:halt, {:error, :internal_server_error}}
    end
  end

  defp load_reference_summaries(_requirement_id, []), do: []

  defp load_reference_summaries(requirement_id, ids) do
    listed_documents()
    |> where(
      [document: d],
      d.id in ^ids and (is_nil(d.requirement_id) or d.requirement_id != ^requirement_id)
    )
    |> with_list_title()
    |> order_by([document: d, revision: r, title_block: t], [coalesce(t.content, r.title), d.id])
    |> select([document: d, revision: r, title_block: t], %{
      id: d.id,
      title: coalesce(t.content, r.title),
      kind: d.kind
    })
    |> Repo.all()
  end

  defp with_list_title(query) do
    join(query, :left, [revision: r], t in DocumentBlock,
      as: :title_block,
      on: t.revision_id == r.id and t.role == :title
    )
  end

  defp listed_documents do
    from document in Document,
      as: :document,
      where: document.is_native and is_nil(document.archived_at),
      join: revision in subquery(Revisions.latest()),
      as: :revision,
      on: revision.document_id == document.id
  end

  @doc """
  Fetches a document with its latest revision and blocks.
  """
  @impl true
  def get_document!(id) do
    document = Repo.get!(from(d in Document, where: d.is_native), id)
    with_creator(%{document | latest_revision: latest_revision!(document, preload_blocks?: true)})
  end

  @doc false
  def with_creator(%Document{content_format: :blocks_v2} = document) do
    creator =
      Repo.one(
        from r in DocumentRevision,
          where: r.document_id == ^document.id and is_nil(r.parent_id) and is_nil(r.title),
          select: r.creator_id
      )

    %{document | creator_id: creator}
  end

  def with_creator(%Document{} = document), do: document

  @doc """
  Creates a document, its initial revision, and its blocks atomically.

  `attrs` takes `title`, an optional `change_summary`, and the
  body as `markdown` plus the `actor_id` to credit it to. The body is cut into
  blocks by `RintoPMO.Documents.Markdown` -- callers hand over a Markdown
  document, not a block list, because the grain is this layer's decision and a
  caller free to choose it would drift from every other caller.

  A missing or blank body is allowed: an empty document is a legitimate
  starting point, and there is nothing to credit to an actor either.

  Every document is created `:draft`, and `attrs` has no say in it -- see
  `RintoPMO.Documents.Document`. Only `formalize_document/1` clears the flag.

  """
  @impl true
  def create_document(attrs) do
    attrs = Web.normalize_fields(attrs, [:markdown, :change_summary])

    Guard.save(
      Guard.prose(attrs, [:markdown]),
      Guard.prose(attrs, [:change_summary]),
      &create_document_record(&1, attrs)
    )
  end

  defp create_document_record(repo, attrs) do
    with {:ok, attrs} <- split_markdown(attrs, attr(attrs, :actor_id, nil)) do
      insert_document(repo, attrs)
    end
  end

  # Creation does not go through `insert_revision/4` -- the first revision and
  # its blocks are nested into the document's own changeset -- so it needs its
  # own call into the index. Without this, a document created with references
  # in its body would have none of them indexed until something else happened
  # to save it.
  defp insert_document(repo, attrs) do
    %Document{}
    |> Document.creation_changeset(attrs)
    |> validate_requirement()
    |> repo.insert()
    |> case do
      {:ok, %Document{revisions: [revision]} = document} ->
        Links.sync_document(repo, revision)

        with :ok <- EventBus.record_document("document.created", %{"document_id" => document.id}) do
          {:ok, %{document | latest_revision: revision}}
        end

      {:error, %Changeset{} = changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Reports how a Markdown body would be cut into blocks, creating nothing.

  The grain is this layer's decision (see `create_document/1`), so an author has
  no way to check it before committing to it. Without this they would have to
  create a document, look, and then clean up -- which is how block boundaries
  nobody wanted end up in the history.
  """
  @impl true
  def preview_blocks(markdown) when is_binary(markdown) do
    markdown = Web.normalize(markdown)
    with :ok <- Guard.check_preview(markdown), do: Markdown.split(markdown)
  end

  @impl true
  def update_document_metadata(%Document{} = document, attrs) do
    Repo.transact(fn repo ->
      current =
        repo.one!(
          from d in Document, where: d.id == ^document.id and d.is_native, lock: "FOR UPDATE"
        )

      update_legacy_metadata(repo, current, attrs)
    end)
    |> unwrap_error()
  end

  defp update_legacy_metadata(_repo, %Document{content_format: :blocks_v2}, _attrs),
    do: {:error, {:intent_required, %{missing: ["scope"]}}}

  defp update_legacy_metadata(_repo, %Document{requirement_id: id}, _attrs) when not is_nil(id),
    do:
      {:error, {:intent_required, %{missing: ["scope", "scope_binding_id", "base_revision_id"]}}}

  defp update_legacy_metadata(_repo, _current, attrs)
       when is_map_key(attrs, "requirement_id") or is_map_key(attrs, :requirement_id),
       do:
         {:error,
          {:intent_required,
           %{missing: ["scope", "scope_binding_id", "base_revision_id", "expected_mode"]}}}

  defp update_legacy_metadata(repo, current, attrs) do
    changeset = current |> Document.metadata_changeset(attrs)

    changeset =
      if current.archived_at,
        do: Changeset.add_error(changeset, :archived_at, "cannot classify an archived document"),
        else: changeset

    with {:ok, updated} <- repo.update(changeset) do
      {:ok, %{updated | latest_revision: get_document!(updated.id).latest_revision}}
    end
  end

  @doc """
  Idempotently archives a document.

  Nothing else has to happen. Search leaves archived content out by joining to
  this flag rather than by reading a copy of it, so putting a document away
  takes it out of results the moment this row is written -- there is no
  projection to bring back into line, and nothing that could be forgotten.
  """
  @impl true
  def archive_document(%Document{} = document) do
    document
    |> Document.archive_changeset()
    |> Repo.update()
  end

  @doc """
  Idempotently adopts a `:draft` document as a `:formal` one.

  The one way out of the state every document is created in, and a person's
  action alone: it records that somebody looked at a document and decided it
  counts, which is not a judgement its author can make on its own behalf.
  Nothing about the content moves -- no revision, no proposal -- because adoption
  is about standing, not text.

  There is no way back. A document that turns out not to be worth keeping is
  archived, not returned to `:draft`; and one already consumed downstream is
  refused outright. See `RintoPMO.Documents.Document`.
  """
  @impl true
  def formalize_document(%Document{} = document) do
    document
    |> Document.formalize_changeset()
    |> Repo.update()
  end

  @doc """
  Idempotently pins a document so listings keep it at the front.

  A person's bookmark, not a judgement about the content: pinning does not
  adopt the document, unpinning does not archive it, and nothing about the
  revision history moves. A human action over HTTP -- the same rule `formalize_document/1` follows.
  """
  @impl true
  def pin_document(%Document{} = document) do
    document
    |> Document.pin_changeset()
    |> Repo.update()
  end

  @doc """
  Idempotently clears a document's pin.

  The mirror of `pin_document/1`. The document goes back to sorting with
  everything else; nothing else about it changes.
  """
  @impl true
  def unpin_document(%Document{} = document) do
    document
    |> Document.unpin_changeset()
    |> Repo.update()
  end

  @doc """
  Marks a document as consumed by whatever downstream took it.

  The end of the axis: nothing moves out of `:applied`, and asking twice is
  refused rather than answered idempotently -- filing one document as two work
  breakdowns is exactly what the state exists to prevent.

  Composes inside a caller's transaction, which is the point. Filing a
  breakdown creates tasks and consumes the document, and either both happen or
  the document is still there to be filed.
  """
  @impl true
  def apply_document(%Document{} = document) do
    document
    |> Document.apply_changeset()
    |> Repo.update()
  end

  @doc """
  Lists a document's immutable revisions, newest first.
  """
  @impl true
  def list_revisions(%Document{content_format: :blocks_v2} = document) do
    title = from b in DocumentBlock, where: b.role == :title
    document |> revision_list() |> preload(blocks: ^title) |> Repo.all()
  end

  def list_revisions(%Document{} = document), do: document |> revision_list() |> Repo.all()

  defp revision_list(document) do
    document
    |> Ecto.assoc(:revisions)
    |> order_by([revision], desc: revision.id)
  end

  @doc """
  Fetches one revision and its ordered block snapshot.
  """
  @impl true
  def get_revision!(%Document{} = document, id) do
    document
    |> Ecto.assoc(:revisions)
    |> where([revision], revision.id == ^id)
    |> Repo.one!()
    |> Repo.preload(:blocks)
  end

  @doc """
  Applies block operations to the latest snapshot and creates a new revision.
  """
  @impl true
  def create_revision(%Document{} = document, attrs) do
    attrs =
      attrs
      |> update_attr(:block_ops, &normalize_op_contents/1)
      |> Web.normalize_fields([:change_summary])

    insert_new_revision(document, attrs)
    |> unwrap_error()
  end

  defp normalize_op_contents(ops) when is_list(ops) do
    Enum.map(ops, fn
      op when is_map(op) -> Web.normalize_fields(op, [:content])
      other -> other
    end)
  end

  defp normalize_op_contents(other), do: other

  # Compare what will actually be stored, not intermediate operations that
  # might add and then remove an attachment before the revision is saved.
  defp changed_block_bodies(previous, entries) do
    old = Map.new(previous, &{&1.block_id, &1.content})

    for %{block_id: id, content: current} <- entries,
        current != old[id],
        do: {old[id], current}
  end

  defp insert_new_revision(%Document{} = document, attrs) do
    Repo.transact(fn repo ->
      {current, parent} = locked_head(repo, document, "FOR UPDATE")

      with :ok <- require_draft(current),
           :ok <- check_base(parent, attrs) do
        insert_revision(repo, current, parent, attrs)
      end
    end)
  end

  @doc false
  def locked_head(repo, document, mode, preload_blocks? \\ true) do
    query = from d in Document, where: d.id == ^document.id and d.is_native

    locked =
      case mode do
        "FOR SHARE" -> lock(query, "FOR SHARE")
        "FOR UPDATE" -> lock(query, "FOR UPDATE")
      end

    current = repo.one!(locked)
    {current, latest_revision!(repo, current, preload_blocks?: preload_blocks?)}
  end

  @doc false
  def check_base(parent, attrs) do
    case UUIDv7.cast(attr(attrs, :base_revision_id, nil)) do
      {:ok, id} -> ensure_current(parent, id)
      :error -> {:error, {:base_revision_required, %{}}}
    end
  end

  defp require_draft(%Document{archived_at: nil, status: :draft}), do: :ok

  defp require_draft(%Document{}), do: {:error, {:document_read_only, %{}}}

  @doc "Reads the head, revision index and working copy summaries together."
  @impl true
  def describe(%Document{} = document) do
    Repo.transact(fn repo ->
      {current, parent} = locked_head(repo, document, "FOR SHARE", true)

      {:ok,
       %{
         document: with_creator(%{current | latest_revision: parent}),
         revisions: list_revisions(current),
         working_copies: WorkingCopies.summaries(repo, current, parent)
       }}
    end)
  end

  @doc "Reads a published revision or one or more current working copies."
  @impl true
  def read_content(%Document{} = document, %Actor{} = actor, attrs) do
    with {:ok, target} <- content_target(attrs, actor) do
      Repo.transact(&read_scoped_target(&1, document.id, target, actor)) |> unwrap_error()
    end
  end

  defp read_scoped_target(repo, id, target, actor) do
    with {:ok, current, parent} <- Scope.locked_head(repo, id, :read) do
      if Scope.ownership(current) == :native,
        do: read_native_target(repo, current, parent, target, actor),
        else: read_content_target(repo, current, parent, target, actor)
    end
  end

  defp read_native_target(repo, current, parent, target, actor) do
    with {:ok, actor} <- ResolutionAuthority.lock_actor(repo, actor, :editor),
         {:ok, result} <- read_content_target(repo, current, parent, target, actor) do
      {:ok, Map.put(result, :action_permissions, ResolutionAuthority.permissions(current, actor))}
    end
  end

  defp content_target(%{"working_copy" => true, "revision_id" => _}, _actor),
    do: {:error, :validation_error, %{revision_id: ["cannot be combined with working_copy"]}}

  defp content_target(%{"working_copy" => true, "actor_id" => "me"}, actor),
    do: {:ok, {:own_copy, actor.id}}

  defp content_target(%{"working_copy" => true, "actor_id" => id}, _actor) do
    case UUIDv7.cast(id) do
      {:ok, id} -> {:ok, {:copies, id}}
      :error -> {:error, :validation_error, %{actor_id: ["must be a UUID or me"]}}
    end
  end

  defp content_target(%{"working_copy" => true}, _actor), do: {:ok, {:copies, nil}}

  defp content_target(%{"working_copy" => value}, _actor) when not is_boolean(value),
    do: {:error, :validation_error, %{working_copy: ["must be a boolean"]}}

  defp content_target(%{"actor_id" => _}, _actor),
    do: {:error, :validation_error, %{actor_id: ["requires working_copy: true"]}}

  defp content_target(%{"revision_id" => id}, _actor) do
    case UUIDv7.cast(id) do
      {:ok, id} -> {:ok, {:revision, id}}
      :error -> {:error, :validation_error, %{revision_id: ["must be a UUID"]}}
    end
  end

  defp content_target(_attrs, _actor), do: {:ok, {:revision, nil}}

  defp read_content_target(repo, document, base, {:revision, id}, _actor) do
    revision =
      if id, do: repo.get_by(DocumentRevision, document_id: document.id, id: id), else: base

    if revision do
      {:ok,
       %{
         document: document,
         current_revision_id: base.id,
         revision: repo.preload(revision, :blocks)
       }}
    else
      {:error, {:not_found, %{revision_id: id}}}
    end
  end

  defp read_content_target(
         repo,
         %Document{content_format: :blocks_v2} = document,
         base,
         target,
         actor
       ) do
    with {:ok, copies} <- NativeDrafts.read(repo, document, base, target, actor) do
      {:ok, %{document: document, current_revision_id: base.id, working_copies: copies}}
    end
  end

  defp read_content_target(repo, document, base, target, _actor) do
    copies = WorkingCopies.read_current(repo, document, base, target)
    {:ok, %{document: document, current_revision_id: base.id, working_copies: copies}}
  end

  @doc """
  Updates the caller's content. A draft is published; a formal document
  saves only the caller's working copy. Both paths check the committed head
  while holding the document lock.
  """
  @impl true
  def update_content(%Document{} = document, %Actor{} = actor, attrs) do
    Repo.transact(fn repo ->
      {current, parent} = locked_head(repo, document, "FOR UPDATE")

      with :ok <- editable_content(current),
           :ok <- check_base(parent, attrs),
           :ok <- content_present(attrs) do
        write_content(repo, current, parent, actor, attrs)
      end
    end)
    |> unwrap_error()
  end

  @doc "Public content write; resolves the protocol from the persisted scope under the document lock."
  @impl true
  def update_scoped_content(document, actor, attrs),
    do: update_scoped_content(document, actor, attrs, :rest)

  @doc false
  def update_scoped_content(
        %Document{id: id},
        %Actor{enabled: true, archived_at: nil} = actor,
        attrs,
        transport
      ) do
    Repo.transact(fn repo ->
      with :ok <- verify_content_command(attrs),
           {:ok, current, head} <- Scope.locked_head(repo, id, :write),
           :ok <- Scope.verify_binding(current, attrs) do
        scoped_content(repo, current, head, actor, attrs, transport)
      end
    end)
    |> unwrap_error()
  end

  def update_scoped_content(_document, _actor, _attrs, _transport), do: {:error, :forbidden, %{}}

  defp verify_content_command(%{"action" => _}),
    do: {:error, {:validation_error, %{action: ["not a content write field"]}}}

  defp verify_content_command(attrs), do: reject_resolution_command(attrs)

  @doc false
  def reject_resolution_command(attrs) do
    if Enum.any?(
         ~w(decision resolution pending_id expected_source_actor_id),
         &Map.has_key?(attrs, &1)
       ),
       do:
         {:error,
          {:validation_error, %{resolution: ["use the single pending resolution endpoint"]}}},
       else: :ok
  end

  defp scoped_content(
         repo,
         %Document{requirement_id: nil} = document,
         head,
         actor,
         attrs,
         transport
       ),
       do: NativeDocuments.update_content_locked(repo, document, head, actor, attrs, transport)

  defp scoped_content(repo, document, head, actor, attrs, _transport) do
    with {:ok, attrs} <- RequirementContent.verify(document, head, attrs) do
      if document.content_format == :blocks_v2,
        do: NativeDocuments.update_content_locked(repo, document, head, actor, attrs),
        else: write_legacy_scoped_content(repo, document, head, actor, attrs)
    end
  end

  defp write_legacy_scoped_content(repo, document, head, actor, attrs) do
    if Map.has_key?(attrs, "base_revision_id") do
      with :ok <- check_base(head, attrs),
           :ok <- legacy_scoped_content_present(document, attrs) do
        save_legacy_scoped(repo, document, head, actor, attrs)
      end
    else
      {:error, {:intent_required, %{missing: ["base_revision_id"]}}}
    end
  end

  defp legacy_scoped_content_present(%Document{status: :formal}, %{
         "resolve_pending_ids" => [_ | _]
       }),
       do: :ok

  defp legacy_scoped_content_present(_document, attrs), do: content_present(attrs)

  defp save_legacy_scoped(repo, %Document{status: :draft} = document, head, actor, attrs) do
    attrs =
      attrs
      |> Map.update("block_ops", [], &BlockOps.credit(&1, actor.id))
      |> Web.normalize_fields([:change_summary])

    case insert_revision(repo, document, head, attrs, skip_unchanged: true) do
      {:ok, :unchanged} ->
        {:ok, %{outcome: :unchanged, current_revision_id: head.id}}

      {:ok, revision} ->
        {:ok, %{outcome: :published, revision: revision, previous_revision_id: head.id}}

      error ->
        error
    end
  end

  defp save_legacy_scoped(repo, document, head, actor, attrs),
    do: write_content(repo, document, head, actor, attrs)

  defp editable_content(%Document{archived_at: nil, status: status})
       when status in [:draft, :formal], do: :ok

  defp editable_content(_document), do: {:error, {:document_read_only, %{}}}

  defp content_present(attrs) do
    if Map.has_key?(attrs, "title") or Map.has_key?(attrs, "block_ops") do
      :ok
    else
      {:error, {:validation_error, %{content: ["send title, block_ops or both"]}}}
    end
  end

  defp write_content(repo, %Document{status: :draft} = document, parent, actor, attrs) do
    attrs =
      attrs
      |> Map.update("block_ops", [], &BlockOps.credit(&1, actor.id))
      |> Web.normalize_fields([:change_summary])

    with {:ok, revision} <- insert_revision(repo, document, parent, attrs) do
      {:ok, %{outcome: :published, revision: revision}}
    end
  end

  defp write_content(repo, %Document{status: :formal} = document, parent, actor, attrs) do
    attrs = Map.put(attrs, "version", Map.get(attrs, "working_copy_version", 0))

    with {:ok, copy} <- WorkingCopies.save_locked(repo, document, parent, actor.id, attrs) do
      {:ok, %{outcome: :working_copy_saved, working_copy: copy}}
    end
  end

  @doc "Publishes exactly the selected current proposals in one transaction."
  @impl true
  def commit_proposals(%Document{} = document, attrs) do
    Repo.transact(fn repo -> commit_within(repo, document, attrs) end)
    |> unwrap_error()
  end

  @doc """
  Publishes several documents at once, in one transaction.

  A discussion that changed a design usually changed more than one document,
  and half of that landing is the worst outcome available: the documents then
  disagree, and nothing records which half is the new answer. So the whole
  selection lands or none of it does.

  `commits` is a list of `{document, attrs}`, each `attrs` exactly what
  `commit_proposals/2` takes -- including its own `proposal_ids`, which are
  named explicitly. Each document gets its own revision; the batch is atomic
  but does not create a cross-document commit record.

  ## Order

  Documents are locked in id order, not in the order they were listed. Two
  batches touching the same two documents from different directions would
  otherwise each hold what the other is waiting for. Revisions come back in the
  order they were asked for, because that is the order the caller's screen is
  in and the lock order is nobody's business.

  The same document twice in one batch is refused. It is two ideas about what
  one commit is, and the second would silently be against a revision the first
  had just replaced.
  """
  @impl true
  def commit_many(commits) when is_list(commits) do
    with :ok <- ensure_distinct_documents(commits) do
      Repo.transact(fn repo -> commit_each(repo, commits) end)
      |> unwrap_error()
    end
  end

  defp ensure_distinct_documents(commits) do
    ids = Enum.map(commits, fn {document, _attrs} -> document.id end)

    case ids -- Enum.uniq(ids) do
      [] -> :ok
      [duplicate | _rest] -> {:error, :duplicate_document, %{document_id: duplicate}}
    end
  end

  # `commit_within/3` and not `commit_proposals/2`: the inner call must not open
  # a transaction of its own. A nested `Repo.transact` that returns an error
  # rolls the outer one back on its way out, and by the time this saw the result
  # there would be no transaction left to report which document failed in.
  defp commit_each(repo, commits, commit \\ &commit_within/3) do
    commits
    |> Enum.with_index()
    |> Enum.sort_by(fn {{document, _attrs}, _asked} -> document.id end)
    |> Enum.reduce_while({:ok, []}, fn {{document, attrs}, asked}, {:ok, done} ->
      case commit.(repo, document, attrs) do
        {:ok, result} -> {:cont, {:ok, [{asked, result} | done]}}
        {:error, reason} -> {:halt, {:error, name_document(reason, document)}}
      end
    end)
    |> case do
      {:ok, done} -> {:ok, done |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))}
      {:error, _reason} = error -> error
    end
  end

  # "Which one failed" is the next question after any of these, and one commit
  # in a batch of four is not findable from a message about a stale revision.
  defp name_document({code, details}, %Document{} = document) when is_map(details),
    do: {code, Map.put(details, :document_id, document.id)}

  defp name_document(reason, _document), do: reason

  defp split_markdown(attrs, author_id) do
    case attr(attrs, :markdown, nil) do
      nil ->
        {:ok, put_blocks(attrs, [], author_id)}

      markdown when is_binary(markdown) ->
        case Markdown.split(markdown) do
          {:ok, contents} -> {:ok, put_blocks(attrs, contents, author_id)}
          {:error, _reason} -> {:error, invalid_markdown(attrs, author_id)}
        end

      _other ->
        {:error, invalid_markdown(attrs, author_id)}
    end
  end

  # Validate ownership while holding the requirement's row lock.
  defp validate_requirement(changeset) do
    case Changeset.get_field(changeset, :requirement_id) do
      nil ->
        changeset

      id ->
        case Repo.one(from r in Requirement, where: r.id == ^id, lock: "FOR UPDATE") do
          nil -> Changeset.add_error(changeset, :requirement_id, "does not exist")
          %Requirement{archived_at: nil} -> changeset
          %Requirement{} -> Changeset.add_error(changeset, :requirement_id, "is archived")
        end
    end
  end

  # Every block of a new document is credited to the one actor that wrote the
  # body. Per-block authorship only starts to differ once revisions land, and
  # those carry their own `actor_id` per operation.
  defp put_blocks(attrs, contents, actor_id) do
    blocks = Enum.map(contents, &%{actor_id: actor_id, content: &1})

    attrs
    |> Map.drop([:markdown, "markdown", :actor_id, "actor_id", :blocks, "blocks"])
    |> Map.put(:blocks, blocks)
  end

  defp invalid_markdown(attrs, author_id) do
    %Document{}
    |> Document.creation_changeset(put_blocks(attrs, [], author_id))
    |> Changeset.add_error(:markdown, "is invalid")
  end

  defp filter_documents(query, filter) do
    query = Scope.apply(query, filter)

    Enum.reduce(filter, query, fn
      {:status, status}, query ->
        where(query, [document], document.status == ^status)

      {_other, _value}, query ->
        query
    end)
  end

  defp insert_revision(repo, document, parent, attrs, opts \\ []) do
    revision = %DocumentRevision{
      id: next_revision_id(parent),
      document_id: document.id,
      parent_id: parent.id
    }

    changeset = DocumentRevision.next_changeset(revision, parent, attrs)

    cond do
      not changeset.valid? ->
        {:error, changeset}

      Changeset.get_field(changeset, :base_revision_id) != parent.id ->
        {:error, {:stale_document, %{current_revision_id: parent.id}}}

      true ->
        case BlockOps.apply(parent.blocks, attr(attrs, :block_ops, [])) do
          {:ok, block_entries} ->
            maybe_append(repo, parent, changeset, block_entries, attrs, opts[:skip_unchanged])

          {:error, code, details} ->
            {:error, {code, details}}
        end
    end
  end

  defp maybe_append(repo, parent, changeset, entries, attrs, skip?) do
    if skip? && unchanged?(parent, changeset, entries),
      do: {:ok, :unchanged},
      else: bind_and_insert_revision(repo, parent, changeset, entries, attrs)
  end

  defp unchanged?(parent, changeset, entries) do
    parent.title == Changeset.get_field(changeset, :title) and
      Enum.map(parent.blocks, &{&1.block_id, &1.content}) ==
        Enum.map(entries, &{&1.block_id, &1.content})
  end

  defp bind_and_insert_revision(repo, parent, changeset, entries, attrs) do
    with :ok <-
           Guard.bind_and_check(
             repo,
             changed_block_bodies(parent.blocks, entries),
             Guard.prose(attrs, [:change_summary])
           ) do
      supersede(repo, parent)

      changeset
      |> put_block_snapshots(entries, parent.blocks)
      |> repo.insert()
      |> index_revision(repo, parent)
    end
  end

  # Before the insert, not after: `document_revisions_one_latest_per_document`
  # permits one current revision per document at every moment rather than
  # merely at commit, and a partial unique index cannot be deferred. Both
  # statements are in the caller's transaction, so an insert that fails takes
  # this back with it and the parent is the latest again.
  defp supersede(repo, %DocumentRevision{id: id}) do
    DocumentRevision
    |> where([revision], revision.id == ^id)
    |> repo.update_all(set: [is_latest: false])
  end

  # In the same transaction as the revision, because an index written afterwards
  # has a window where the body says one thing and "who points at this?" says
  # another. See `RintoPMO.Links`.
  defp index_revision({:ok, %DocumentRevision{} = revision}, repo, parent) do
    Links.sync_document(repo, revision)
    retire_embeddings(repo, parent)
    {:ok, revision}
  end

  defp index_revision(result, _repo, _parent), do: result

  # Whatever the new revision needed has been carried onto its own rows, so the
  # superseded ones are holding four kilobytes apiece to answer a question
  # nobody asks: history is not searched. Clearing them also leaves exactly one
  # snapshot of each block carrying a vector, which is what lets the embedding
  # worker recognise its own backlog without qualifying every row.
  defp retire_embeddings(repo, %DocumentRevision{id: id}) do
    DocumentBlock
    |> where([block], block.revision_id == ^id)
    |> where([block], not is_nil(block.embedding))
    |> repo.update_all(set: [embedding: nil])
  end

  @doc false
  # Every block of a revision is written as a new row, including the ones nobody
  # touched -- so a vector would be lost on all of them each time one changed,
  # and nineteen blocks out of twenty would be re-embedded for nothing.
  #
  # They are not lost, because the previous revision's blocks are already in
  # hand here: `BlockOps.apply/2` was just run against them. A block whose
  # content is byte-for-byte what it was carries its vector forward; one that
  # changed, or that did not exist before, starts null and the embedding worker
  # picks it up.
  #
  # **The invalidation is structural.** Nothing compares anything at read time
  # and nothing has to remember to clear a column, because a new row simply has
  # no vector unless the text it holds is the text the vector was made from.
  defp put_block_snapshots(changeset, block_entries, previous_blocks) do
    previous = Map.new(previous_blocks, &{&1.block_id, &1})

    block_changesets =
      block_entries
      |> Enum.with_index()
      |> Enum.map(fn {entry, position} ->
        %DocumentBlock{
          block_id: entry.block_id,
          position: position,
          embedding: carried_forward(previous[entry.block_id], entry.content)
        }
        |> DocumentBlock.changeset(%{actor_id: entry.actor_id, content: entry.content})
      end)

    Changeset.put_assoc(changeset, :blocks, block_changesets)
  end

  defp carried_forward(%DocumentBlock{content: content, embedding: embedding}, content),
    do: embedding

  defp carried_forward(_absent_or_changed, _content), do: nil

  defp latest_revision!(%Document{} = document, options) do
    latest_revision!(Repo, document, options)
  end

  defp latest_revision!(repo, %Document{} = document, options) do
    revision =
      document
      |> Ecto.assoc(:revisions)
      |> where([candidate], candidate.is_latest)
      |> order_by([candidate], desc: candidate.id)
      |> limit(1)
      |> repo.one!()

    if Keyword.fetch!(options, :preload_blocks?) do
      repo.preload(revision, :blocks)
    else
      revision
    end
  end

  defp next_revision_id(%DocumentRevision{} = parent) do
    timestamp = max(System.system_time(:millisecond), UUIDv7.timestamp(parent.id) + 1)
    UUIDv7.generate(timestamp)
  end

  defp attr(attrs, key, default) do
    cond do
      Map.has_key?(attrs, key) -> Map.get(attrs, key)
      Map.has_key?(attrs, Atom.to_string(key)) -> Map.get(attrs, Atom.to_string(key))
      true -> default
    end
  end

  defp update_attr(attrs, key, update) do
    string_key = Atom.to_string(key)

    cond do
      Map.has_key?(attrs, key) -> Map.update!(attrs, key, update)
      Map.has_key?(attrs, string_key) -> Map.update!(attrs, string_key, update)
      true -> attrs
    end
  end

  defp ensure_current(%DocumentRevision{id: id}, id), do: :ok

  defp ensure_current(%DocumentRevision{id: id}, _other),
    do: {:error, {:stale_document, %{current_revision_id: id}}}

  @doc false
  def append_legacy_publication(
        repo,
        %Document{content_format: :legacy, requirement_id: required} = document,
        parent,
        %Actor{} = actor,
        body
      )
      when not is_nil(required) do
    revision = %DocumentRevision{
      id: next_revision_id(parent),
      document_id: document.id,
      parent_id: parent.id,
      creator_id: actor.id
    }

    changeset =
      DocumentRevision.next_changeset(revision, parent, %{
        base_revision_id: parent.id,
        title: body["title"]
      })

    entries =
      Enum.map(body["blocks"], fn b ->
        %{block_id: b["block_id"], actor_id: b["actor_id"], content: b["content"]}
      end)

    if changeset.valid?,
      do: bind_and_insert_revision(repo, parent, changeset, entries, %{}),
      else: {:error, changeset}
  end

  @impl true
  def commit_scoped_legacy(%Document{} = document, attrs) do
    Repo.transact(&commit_scoped_within(&1, document, attrs)) |> unwrap_error()
  end

  @impl true
  def commit_scoped_legacy_many(commits) do
    with :ok <- ensure_distinct_documents(commits) do
      Repo.transact(fn repo -> commit_each(repo, commits, &commit_scoped_within/3) end)
      |> unwrap_error()
    end
  end

  defp commit_scoped_within(repo, document, attrs) do
    with {:ok, current, head} <- Scope.locked_head(repo, document.id, :write),
         :ok <- Scope.verify_binding(current, attrs),
         :ok <- legacy_requirement(current),
         :ok <- check_base(head, attrs) do
      commit_within(repo, current, attrs)
    end
  end

  defp legacy_requirement(%Document{content_format: :legacy, requirement_id: id})
       when not is_nil(id), do: :ok

  defp legacy_requirement(_),
    do: {:error, {:validation_error, %{action: ["use publication preview and confirmation"]}}}

  defp commit_within(repo, document, attrs) do
    {current, parent} = locked_head(repo, document, "FOR UPDATE")

    with :ok <- require_owner(repo, attr(attrs, :actor_id, nil)),
         :ok <- WorkingCopies.require_formal(current),
         :ok <- check_base(parent, attrs),
         {:ok, ids} <- selected_ids(attrs),
         {:ok, plan} <- WorkingCopies.plan(repo, current, parent, ids) do
      publish_working_changes(repo, current, parent, attrs, plan)
    end
  end

  defp require_owner(repo, actor_id) do
    case repo.get_by(Actor, source: :human, enabled: true) do
      %{id: ^actor_id} -> :ok
      _ -> {:error, {:human_publication_required, %{}}}
    end
  end

  defp publish_working_changes(repo, document, parent, attrs, {selected, body}) do
    selected_ids = Enum.map(selected, & &1.id)

    revision =
      %DocumentRevision{
        id: next_revision_id(parent),
        document_id: document.id,
        parent_id: parent.id
      }
      |> DocumentRevision.next_changeset(parent, %{
        base_revision_id: parent.id,
        title: body["title"],
        change_summary: Web.normalize(attr(attrs, :change_summary, nil))
      })

    entries =
      Enum.map(body["blocks"], fn block ->
        %{block_id: block["block_id"], actor_id: block["actor_id"], content: block["content"]}
      end)

    with {:ok, revision} <- bind_and_insert_revision(repo, parent, revision, entries, attrs),
         :ok <- WorkingCopies.finish_publication(repo, document, parent, revision, selected),
         :ok <- confirm_annotations(document, revision, attrs),
         :ok <- PublishWebhooks.enqueue_publication(repo, document, revision, selected_ids),
         :ok <- record_publication(document, revision, "published") do
      {:ok,
       %{
         result: :published,
         revision: revision,
         current_revision_id: revision.id,
         document_id: document.id,
         accepted: selected_ids
       }}
    end
  end

  defp selected_ids(attrs) do
    case attr(attrs, :proposal_ids, nil) do
      ids when is_list(ids) and ids != [] ->
        case ids -- Enum.uniq(ids) do
          [] -> {:ok, ids}
          [duplicate | _rest] -> {:error, {:duplicate_proposal, %{proposal_id: duplicate}}}
        end

      [] ->
        {:error, {:nothing_to_commit, %{}}}

      nil ->
        {:error, {:nothing_to_commit, %{}}}

      _other ->
        {:error, {:validation_error, %{proposal_ids: ["must be an array"]}}}
    end
  end

  defp record_publication(document, revision, result) do
    EventBus.record_document("document.published", %{
      "document_id" => document.id,
      "revision_id" => revision.id,
      "result" => result
    })
  end

  defp confirm_annotations(document, revision, attrs) do
    attrs
    |> attr(:confirm_annotation_ids, [])
    |> List.wrap()
    |> Enum.reduce_while(:ok, fn annotation_id, :ok ->
      case confirm_annotation(document, revision, annotation_id) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # Scoped to the document, so an annotation from elsewhere cannot be confirmed
  # by a revision that could not have touched it. An annotation always belongs
  # to a document and the revision confirming it is in that same document, so
  # the two line up without anything having to check.
  #
  # This is the one place a confirmation carries a revision without a person
  # naming it separately: they named the annotation in the same breath as the
  # commit, which is exactly the claim "this change is what settled that".
  defp confirm_annotation(document, revision, annotation_id) do
    context = annotations()
    annotation = context.get_annotation!(document, annotation_id)

    case context.confirm_annotation(annotation, %{confirmed_by_revision_id: revision.id}) do
      {:ok, _annotation} -> :ok
      {:error, changeset} -> {:error, changeset}
    end
  rescue
    Ecto.NoResultsError ->
      {:error, {:annotation_not_found, %{annotation_id: annotation_id}}}
  end

  defp unwrap_error({:ok, value}), do: {:ok, value}
  defp unwrap_error({:error, %Changeset{} = changeset}), do: {:error, changeset}
  defp unwrap_error({:error, {code, details}}), do: {:error, code, details}

  # Already in the shape `RintoPMOWeb.FallbackController` renders -- a refusal
  # raised before this context wrapped anything, such as a body pointing at
  # something that is not there.
  defp unwrap_error({:error, code, details}), do: {:error, code, details}

  defp annotations, do: Utils.module(:annotations)
end
