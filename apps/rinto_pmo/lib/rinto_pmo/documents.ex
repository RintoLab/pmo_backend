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

  `filter` accepts `:project`, `:status`, `:kind` and `:requirement_id`. Without
  a requirement scope, only independent documents are listed. A requirement id
  lists its direct documents; `"all"` includes every scope. Status and kind do
  not infer ownership or adoption, and absent status includes drafts too.
  """
  @impl true
  def list_documents(filter) when is_map(filter) do
    listed_documents()
    |> filter_documents(filter)
    |> order_by([document, revision], desc: document.pin, desc: revision.id)
    |> select([document, revision], {document, revision})
    |> Repo.all()
    |> Enum.map(fn {document, revision} ->
      %{document | latest_revision: revision}
    end)
  end

  @doc """
  Lists one page of the independent document library and its full match count.

  The count and page use the same filtered scope and database snapshot. The
  library cannot opt into project or requirement scopes.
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
        order_by: [label.name, label.value, label.id]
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
      on: block.revision_id == revision.id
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
    |> order_by([document: d, revision: r], [r.title, d.id])
    |> select([document: d, revision: r], %{id: d.id, title: r.title, kind: d.kind})
    |> Repo.all()
  end

  defp listed_documents do
    from document in Document,
      as: :document,
      where: is_nil(document.archived_at),
      join: revision in subquery(Revisions.latest()),
      as: :revision,
      on: revision.document_id == document.id
  end

  @doc """
  Fetches a document with its latest revision and blocks.
  """
  @impl true
  def get_document!(id) do
    document = Repo.get!(Document, id)
    %{document | latest_revision: latest_revision!(document, preload_blocks?: true)}
  end

  @doc """
  Creates a document, its initial revision, and its blocks atomically.

  `attrs` takes `title`, an optional `project_id` and `change_summary`, and the
  body as `markdown` plus the `actor_id` to credit it to. The body is cut into
  blocks by `RintoPMO.Documents.Markdown` -- callers hand over a Markdown
  document, not a block list, because the grain is this layer's decision and a
  caller free to choose it would drift from every other caller.

  A missing or blank body is allowed: an empty document is a legitimate
  starting point, and there is nothing to credit to an actor either.

  Every document is created `:draft`, and `attrs` has no say in it -- see
  `RintoPMO.Documents.Document`. Only `formalize_document/1` clears the flag.

  ## No `project_id` means the default project

  When `requirement_id` is present, its project is used and a conflicting
  explicit project is rejected. Otherwise, omitting it files the document in
  the project reserved as the default (see
  `RintoPMO.Projects`) rather than leaving it belonging to nothing. Most notes
  are not written with a project in mind, and asking for one before anything
  can be written down is a question at exactly the wrong moment -- but a
  document filed nowhere is one nothing lists, which is how a note is lost.

  Sending `project_id` explicitly still wins, including a client that has
  always sent one.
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
    with {:ok, attrs} <- put_requirement_project(attrs),
         {:ok, attrs} <- put_default_project(attrs),
         {:ok, attrs} <- split_markdown(attrs, attr(attrs, :actor_id, nil)) do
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

  @doc """
  Moves a document to another project.

  ## What this is for

  A document that landed in the wrong project, corrected shortly after it was
  written. For example, omitting `project_id` files a document in the default
  project (see `create_document/1`) rather than the intended project.

  **It is not a general re-filing tool, and there is deliberately no check
  stopping it from behaving as one.** An `:applied` document has already been
  filed as a work breakdown, and the tasks that came out of it took a copy of
  the project id at that moment (`RintoPMO.Tasks.file_breakdown/1`) -- moving
  the document afterwards leaves the work where it was, with no way to move it
  after the fact. Refusing the call would be the stricter answer; the honest
  one is that this is a single-operator system and the rule is a habit, not a
  guard. Move documents that were just written, not documents something else
  has already acted on.

  ## A person's action

  A human action over HTTP -- the same
  rule `formalize_document/1` follows. Which project a document belongs to is
  the judgement an author got wrong, so an author is not the one who gets to
  correct it.

  Nothing else has to move with it. No copy of `project_id` is kept anywhere:
  search filters by joining the document row (`RintoPMO.Search`), and the
  earlier attempt to denormalise it onto blocks was removed for exactly the
  reason this function would have broken it. One column, and everything
  downstream is in line the moment it is written.

  A `project_id` that names nothing comes back as a changeset error, and so
  does a missing one: a document filed nowhere is one nothing lists, which is
  what `create_document/1` reaches for the default project to avoid.
  """
  @impl true
  def refile_document(%Document{} = document, project_id) do
    Repo.transact(fn repo ->
      current = repo.one!(from d in Document, where: d.id == ^document.id, lock: "FOR UPDATE")

      current
      |> Document.refile_changeset(project_id)
      |> validate_requirement(false)
      |> repo.update()
    end)
  end

  @impl true
  def update_document_metadata(%Document{} = document, attrs) do
    Repo.transact(fn repo ->
      current = repo.one!(from d in Document, where: d.id == ^document.id, lock: "FOR UPDATE")
      changeset = current |> Document.metadata_changeset(attrs) |> validate_requirement(false)

      changeset =
        if current.archived_at,
          do:
            Changeset.add_error(changeset, :archived_at, "cannot classify an archived document"),
          else: changeset

      with {:ok, updated} <- repo.update(changeset) do
        {:ok, %{updated | latest_revision: get_document!(updated.id).latest_revision}}
      end
    end)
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
  def list_revisions(%Document{} = document) do
    document
    |> Ecto.assoc(:revisions)
    |> order_by([revision], desc: revision.id)
    |> Repo.all()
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
    query = from d in Document, where: d.id == ^document.id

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
      {current, parent} = locked_head(repo, document, "FOR SHARE", false)

      {:ok,
       %{
         document: %{current | latest_revision: parent},
         revisions: list_revisions(current),
         working_copies: WorkingCopies.summaries(repo, current, parent)
       }}
    end)
  end

  @doc "Reads a published revision or one or more current working copies."
  @impl true
  def read_content(%Document{} = document, %Actor{} = actor, attrs) do
    with {:ok, target} <- content_target(attrs, actor) do
      Repo.transact(fn repo ->
        {current, parent} = locked_head(repo, document, "FOR SHARE")
        read_content_target(repo, current, parent, target)
      end)
      |> unwrap_error()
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

  defp read_content_target(repo, document, base, {:revision, id}) do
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

  defp read_content_target(repo, document, base, target) do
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
  defp commit_each(repo, commits) do
    commits
    |> Enum.with_index()
    |> Enum.sort_by(fn {{document, _attrs}, _asked} -> document.id end)
    |> Enum.reduce_while({:ok, []}, fn {{document, attrs}, asked}, {:ok, done} ->
      case commit_within(repo, document, attrs) do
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

  # A document with no project of its own goes to the default one. Resolved to
  # an id here rather than left to the changeset, so that everything downstream
  # sees a document that belongs somewhere.
  #
  # A missing default project is refused rather than quietly filed nowhere: it
  # means the reserved slug has been renamed or the setup task was never run,
  # and both are things to fix rather than to work around one document at a
  # time.
  defp put_requirement_project(attrs) do
    changeset =
      %Document{project_id: attr(attrs, :project_id, nil)}
      |> Document.metadata_changeset(attrs)
      |> validate_requirement(true)

    if changeset.valid? do
      {:ok,
       attrs
       |> Map.drop([:project_id, "project_id"])
       |> Map.put("project_id", Changeset.get_field(changeset, :project_id))}
    else
      {:error, changeset}
    end
  end

  # Scope is selected explicitly; kind never implies ownership or adoption.
  # The foreign key checks existence. Creation, metadata updates and refiling
  # check project ownership here while holding the requirement's row lock.
  defp validate_requirement(changeset, derive_project?) do
    case Changeset.get_field(changeset, :requirement_id) do
      nil ->
        changeset

      id ->
        validate_requirement_record(
          changeset,
          Repo.one(from r in Requirement, where: r.id == ^id, lock: "FOR UPDATE"),
          derive_project?
        )
    end
  end

  defp validate_requirement_record(changeset, nil, _derive),
    do: Changeset.add_error(changeset, :requirement_id, "does not exist")

  defp validate_requirement_record(changeset, requirement, derive_project?) do
    project_id = Changeset.get_field(changeset, :project_id)

    cond do
      requirement.archived_at != nil ->
        Changeset.add_error(changeset, :requirement_id, "is archived")

      derive_project? and is_nil(project_id) ->
        Changeset.put_change(changeset, :project_id, requirement.project_id)

      project_id != requirement.project_id ->
        Changeset.add_error(changeset, :requirement_id, "must belong to the document's project")

      true ->
        changeset
    end
  end

  defp put_default_project(attrs) do
    case attr(attrs, :project_id, nil) do
      nil ->
        case projects().get_default_project() do
          nil ->
            {:error, {:default_project_missing, %{slug: RintoPMO.Projects.default_slug()}}}

          project ->
            # Both key forms dropped first: `attrs` may carry either, and the
            # changeset stringifies keys, where two spellings of the same field
            # would collapse into whichever landed last.
            attrs
            |> Map.drop([:project_id, "project_id"])
            |> Map.put("project_id", project.id)
            |> then(&{:ok, &1})
        end

      _named ->
        {:ok, attrs}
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
      {:project, :unassigned}, query ->
        where(query, [document], is_nil(document.project_id))

      {:project, project_id}, query ->
        where(query, [document], document.project_id == ^project_id)

      {:status, status}, query ->
        where(query, [document], document.status == ^status)

      {_other, _value}, query ->
        query
    end)
  end

  defp insert_revision(repo, document, parent, attrs) do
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
            bind_and_insert_revision(repo, parent, changeset, block_entries, attrs)

          {:error, code, details} ->
            {:error, {code, details}}
        end
    end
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

  # And which project a document with none of its own belongs to.
  defp projects, do: Utils.module(:projects)
end
