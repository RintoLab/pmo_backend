defmodule RintoPMO.Links do
  @moduledoc """
  Keeps the `links` index following the bodies it was read out of.

  Every function here takes a `repo` and is called **inside the transaction that
  wrote the body**. That is not a style choice: an index written in a second
  transaction has a window where the text says one thing and the index says
  another, and every reader in that window is wrong.

  For the same reason none of the write side goes through a behaviour. Only
  reads are injected (`RintoPMO.Links.Behaviour`). Mocking `sync/5` would let a
  document test pass while the index it was supposed to maintain went unwritten
  -- the test would be asserting the mock, not the system.

  ## Following a body

  There is no diffing. A body that changed has its rows deleted and rewritten
  from the new text, which is both simpler and the only version that cannot
  drift: whatever went wrong last time is gone the next time the body is saved.

  ## An unparseable body indexes as nothing

  `RintoPMO.References.extract/1` can fail, and when it does this records no
  links rather than failing the write. The index is not the truth (see
  `RintoPMO.Links.Link`), and refusing to save a task because its description
  confused a Markdown parser would trade something that matters for something
  that does not.
  """

  use RintoPMO, :context

  alias RintoPMO.Annotations.Annotation
  alias RintoPMO.Annotations.AnnotationReply
  alias RintoPMO.Documents.ChangeSnapshot
  alias RintoPMO.Documents.Document
  alias RintoPMO.Documents.DocumentBlock
  alias RintoPMO.Documents.DocumentRevision
  alias RintoPMO.Documents.Revisions
  alias RintoPMO.Links.Link
  alias RintoPMO.References
  alias RintoPMO.Tasks.Task
  alias RintoPMO.Text

  @typedoc """
  One reference pointing at the thing that was asked about.

  `source` names where the text lives; `label` is what that text called the
  target, which is what a reader is shown when the target itself is gone.
  """
  @type backlink :: %{
          source_type: String.t(),
          source_id: UUIDv7.t(),
          document_id: UUIDv7.t() | nil,
          document_title: String.t() | nil,
          title: String.t() | nil,
          excerpt: String.t() | nil,
          label: String.t(),
          position: non_neg_integer(),
          archived: boolean()
        }

  defmodule Behaviour do
    @moduledoc false

    @callback backlinks(RintoPMO.References.Reference.t()) :: [RintoPMO.Links.backlink()]
  end

  @behaviour Behaviour

  @doc """
  Everything whose text points at `reference`, newest first.

  **Only the read side is injected.** `sync/5` and friends are part of writing
  correctly, and a mock in their place would let a document test pass over an
  index that was never written.

  A source whose own target has since been deleted still answers here. That is
  the point of keeping the row: the reference was really made, and reporting it
  as broken is more useful than pretending it never happened.
  """
  @impl true
  def backlinks(%References.Reference{} = reference) do
    case References.id(reference) do
      nil ->
        []

      id ->
        Link
        |> where([link], link.target_type == ^reference.type and link.target_id == ^id)
        |> join(:left, [link], source in Document, on: source.id == link.source_document_id)
        |> where([link, source], is_nil(link.source_document_id) or source.is_native)
        |> exclude_dedicated_target(reference.type, id)
        |> order_by([link], desc: link.id)
        |> Repo.all()
        |> describe()
    end
  end

  defp exclude_dedicated_target(query, type, id) do
    case dedicated_target(type, id) do
      nil -> query
      target -> where(query, not exists(subquery(target)))
    end
  end

  # Deleted or genuinely absent targets still show broken incoming links. An
  # existing dedicated target has no ordinary surface at all.
  defp dedicated_target("document", id),
    do: from(d in Document, where: d.id == ^id and not d.is_native)

  defp dedicated_target("block", id) do
    from b in DocumentBlock,
      join: r in DocumentRevision,
      on: r.id == b.revision_id,
      join: d in Document,
      on: d.id == r.document_id,
      where: b.block_id == ^id and not d.is_native
  end

  defp dedicated_target(type, id) when type in ["annotation", "proposal"] do
    schema = if type == "annotation", do: Annotation, else: ChangeSnapshot

    from row in schema,
      join: d in Document,
      on: d.id == row.document_id,
      where: row.id == ^id and not d.is_native
  end

  defp dedicated_target(_type, _id), do: nil

  @doc """
  Rewrites the index for one piece of text.

  `opts` may carry `:document_id`, the document the text lives in, which is what
  scopes a later document-wide cleanup.
  """
  @spec sync(Ecto.Repo.t(), String.t(), UUIDv7.t(), String.t() | nil, keyword()) :: :ok
  def sync(repo, source_type, source_id, content, opts \\ []) do
    purge(repo, source_type, source_id)
    document_id = Keyword.get(opts, :document_id)

    if ordinary_document?(repo, document_id),
      do: insert_all(repo, source_type, source_id, document_id, content)

    :ok
  end

  @doc """
  Rewrites the index for every block of a document's newest revision.

  Deletes by document rather than by block, because a revision can drop a block
  entirely and a per-block rewrite would leave the dropped one's references
  behind. `revision.blocks` must be loaded.
  """
  @spec sync_document(Ecto.Repo.t(), DocumentRevision.t()) :: :ok
  def sync_document(repo, %DocumentRevision{blocks: blocks} = revision) when is_list(blocks) do
    Link
    |> where([link], link.source_type == "document_block")
    |> where([link], link.source_document_id == ^revision.document_id)
    |> repo.delete_all()

    if ordinary_document?(repo, revision.document_id) do
      blocks
      |> Enum.reject(&(&1.role == :title))
      |> Enum.each(
        &insert_all(repo, "document_block", &1.block_id, revision.document_id, &1.content)
      )
    end

    :ok
  end

  @doc """
  Drops everything one source had written.

  Called where a source is really deleted. Missing one costs a stale row that
  `mix rinto.index.rebuild` clears, which is the point of the index being
  rebuildable rather than a reason to be careless.
  """
  @spec purge(Ecto.Repo.t(), String.t(), UUIDv7.t()) :: :ok
  def purge(repo, source_type, source_id) do
    Link
    |> where([link], link.source_type == ^source_type and link.source_id == ^source_id)
    |> repo.delete_all()

    :ok
  end

  @doc false
  # An annotation and a reply each know their document only indirectly, which is
  # the one thing worth a named helper rather than a call site remembering it.
  def sync_annotation(repo, %Annotation{} = annotation) do
    sync(repo, "annotation", annotation.id, annotation.content,
      document_id: annotation.document_id
    )
  end

  @doc false
  def sync_reply(repo, %AnnotationReply{} = reply) do
    document_id =
      Annotation
      |> where([annotation], annotation.id == ^reply.annotation_id)
      |> select([annotation], annotation.document_id)
      |> repo.one()

    sync(repo, "annotation_reply", reply.id, reply.content, document_id: document_id)
  end

  @doc false
  # Call **before** the annotation is deleted: the database cascades its replies
  # away, which this does not see, so their rows have to be read out while the
  # replies still exist.
  def purge_annotation(repo, %Annotation{} = annotation) do
    AnnotationReply
    |> where([reply], reply.annotation_id == ^annotation.id)
    |> select([reply], reply.id)
    |> repo.all()
    |> Enum.each(&purge(repo, "annotation_reply", &1))

    purge(repo, "annotation", annotation.id)
  end

  @doc """
  Empties the reference index and reads it back out of every body in the system.

  This is what makes "these are indexes, not truths" checkable rather than
  merely asserted. It is also the backfill for content written before an index
  existed, and the repair for any sync a future write path forgets.

  One transaction, so a run that dies leaves the previous indexes rather than
  half of new ones. That means a long transaction on a large corpus, which is
  accepted: this is a tool a person runs, not something on a request path.

  ## Nothing here touches an embedding

  Every vector lives on the row it describes, so there is nothing to rebuild:
  a vector is missing only because the text changed and nothing has recomputed
  it yet, which is the embedding worker's business rather than this one's.

  `links` is truncated and rewritten because a link row costs nothing to
  produce -- it is read straight out of text already in hand.

  Returns a tally per kind of source read.
  """
  @spec rebuild(Ecto.Repo.t()) :: %{String.t() => non_neg_integer()}
  def rebuild(repo \\ Repo) do
    repo.transact(fn repo ->
      repo.delete_all(Link)

      tally = %{
        "document" => rebuild_documents(repo),
        "annotation" => rebuild_annotations(repo),
        "task" => rebuild_tasks(repo)
      }

      {:ok, tally}
    end)
    |> case do
      {:ok, tally} -> tally
    end
  end

  # Only the newest revision of each document, matching what the write path
  # indexes. Loaded a page at a time rather than streamed with a preload, which
  # `Repo.stream/2` does not do.
  defp ordinary_document?(_repo, nil), do: true

  defp ordinary_document?(repo, id),
    do: repo.exists?(from d in Document, where: d.id == ^id and d.is_native)

  defp rebuild_documents(repo) do
    Revisions.ordinary_latest()
    |> order_by([revision], asc: revision.document_id)
    |> repo.all()
    |> Enum.chunk_every(100)
    |> Enum.reduce(0, fn revisions, count ->
      loaded = repo.preload(revisions, :blocks)
      Enum.each(loaded, &sync_document(repo, &1))
      count + length(loaded)
    end)
  end

  # Replies re-project their annotation rather than carrying rows of their own,
  # so reading every annotation covers both -- but each reply's own links still
  # have to be read, since those are per-reply.
  defp rebuild_annotations(repo) do
    annotations =
      repo.all(
        from a in Annotation, join: d in Document, on: d.id == a.document_id and d.is_native
      )

    Enum.each(annotations, &sync_annotation(repo, &1))

    AnnotationReply
    |> join(:inner, [reply], a in Annotation, on: a.id == reply.annotation_id)
    |> join(:inner, [_reply, a], d in Document, on: d.id == a.document_id and d.is_native)
    |> repo.all()
    |> Enum.each(&sync_reply(repo, &1))

    length(annotations)
  end

  defp rebuild_tasks(repo) do
    tasks = repo.all(Task)
    Enum.each(tasks, &sync(repo, "task", &1.id, &1.description))
    length(tasks)
  end

  # Describing sources

  # Deliberately not shared with `RintoPMO.References.Resolver`, which projects
  # *targets* by URI. The overlap is three of these five kinds, keyed
  # differently and shaped differently; a common layer for that would cost more
  # in indirection than the duplication does. If a third consumer wants the
  # same projections, that is when it is worth extracting.
  defp describe([]), do: []

  defp describe(links) do
    sources = links |> Enum.group_by(& &1.source_type, & &1.source_id) |> load_sources()

    Enum.map(links, fn link ->
      sources
      |> Map.get({link.source_type, link.source_id}, %{})
      |> Map.merge(%{
        source_type: link.source_type,
        source_id: link.source_id,
        label: link.label,
        position: link.position
      })
      |> then(&Map.merge(source_defaults(), &1))
    end)
  end

  defp source_defaults do
    %{document_id: nil, document_title: nil, title: nil, excerpt: nil, archived: false}
  end

  defp load_sources(by_type) do
    Enum.reduce(by_type, %{}, fn {source_type, ids}, acc ->
      Map.merge(acc, load_source(source_type, Enum.uniq(ids)))
    end)
  end

  # `source_id` for a block is its stable `block_id`, and only the newest
  # revision is indexed, so this reads the same snapshot the index was built
  # from rather than any historical copy.
  defp load_source("document_block", block_ids) do
    DocumentBlock
    |> join(:inner, [block], revision in subquery(Revisions.ordinary_latest()),
      on: revision.id == block.revision_id
    )
    |> join(:inner, [_block, revision], document in Document,
      on: document.id == revision.document_id
    )
    |> join(:left, [_block, revision], title in DocumentBlock,
      on: title.revision_id == revision.id and title.role == :title
    )
    |> where([block], block.block_id in ^block_ids)
    |> select(
      [block, revision, document, title],
      {block, revision.document_id, coalesce(title.content, revision.title), document.archived_at}
    )
    |> Repo.all()
    |> Map.new(fn {block, document_id, title, archived_at} ->
      {{"document_block", block.block_id},
       %{
         document_id: document_id,
         document_title: title,
         title: title,
         excerpt: excerpt(block.content),
         archived: not is_nil(archived_at)
       }}
    end)
  end

  defp load_source("annotation", ids) do
    Annotation
    |> join(:inner, [annotation], revision in subquery(Revisions.ordinary_latest()),
      on: revision.document_id == annotation.document_id
    )
    |> join(:left, [_annotation, revision], title in DocumentBlock,
      on: title.revision_id == revision.id and title.role == :title
    )
    |> where([annotation], annotation.id in ^ids)
    |> select(
      [annotation, revision, title],
      {annotation, coalesce(title.content, revision.title)}
    )
    |> Repo.all()
    |> Map.new(fn {annotation, title} ->
      {{"annotation", annotation.id},
       %{
         document_id: annotation.document_id,
         document_title: title,
         title: title,
         excerpt: excerpt(annotation.content)
       }}
    end)
  end

  defp load_source("annotation_reply", ids) do
    AnnotationReply
    |> join(:inner, [reply], annotation in Annotation, on: annotation.id == reply.annotation_id)
    |> join(:inner, [_reply, annotation], revision in subquery(Revisions.ordinary_latest()),
      on: revision.document_id == annotation.document_id
    )
    |> join(:left, [_reply, _annotation, revision], title in DocumentBlock,
      on: title.revision_id == revision.id and title.role == :title
    )
    |> where([reply], reply.id in ^ids)
    |> select(
      [reply, annotation, revision, title],
      {reply, annotation.document_id, coalesce(title.content, revision.title)}
    )
    |> Repo.all()
    |> Map.new(fn {reply, document_id, title} ->
      {{"annotation_reply", reply.id},
       %{
         document_id: document_id,
         document_title: title,
         title: title,
         excerpt: excerpt(reply.content)
       }}
    end)
  end

  defp load_source("task", ids) do
    Task
    |> where([task], task.id in ^ids)
    |> Repo.all()
    |> Map.new(&{{"task", &1.id}, %{title: &1.title, excerpt: excerpt(&1.description)}})
  end

  defp load_source(_unknown, _ids), do: %{}

  defp excerpt(text),
    do: Text.excerpt(text, Application.fetch_env!(:rinto_pmo, __MODULE__)[:max_excerpt_chars])

  defp insert_all(_repo, _source_type, _source_id, _document_id, content)
       when content in [nil, ""],
       do: :ok

  defp insert_all(repo, source_type, source_id, document_id, content) do
    case References.extract(content) do
      {:ok, []} ->
        :ok

      {:ok, found} ->
        found
        |> Enum.filter(&References.linkable?(&1.reference))
        |> rows(source_type, source_id, document_id)
        |> Enum.each(&repo.insert!/1)

        :ok

      {:error, _reason} ->
        :ok
    end
  end

  defp rows(found, source_type, source_id, document_id) do
    Enum.map(found, fn %{reference: reference, label: label, position: position} ->
      Link.changeset(%{
        source_type: source_type,
        source_id: source_id,
        source_document_id: document_id,
        target_type: reference.type,
        target_id: References.id(reference),
        label: label,
        position: position
      })
    end)
  end
end
