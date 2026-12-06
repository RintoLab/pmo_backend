defmodule RintoPMO.Documents do
  @moduledoc """
  The context for immutable, block-based documents.

  ## Proposals

  Each proposal belongs to one document and records the revision it was written
  against. Submitting never replaces another candidate. The caller names the
  Multica agent that wrote it (`agent_id`, an available entry of the actor
  directory); that attribution comes with the installation token rather than a
  verified agent identity. Review, adoption and publication remain explicit
  human decisions.

  Revisions are produced only by `commit_proposals/2`. That is the one place
  where a new revision, the annotations it settles, and the proposals it
  accepts all move together, and they move in a single transaction because a
  revision that settled nothing -- or confirmations pointing at a revision that
  was never written -- would each be worse than failing.
  """

  use RintoPMO, :context

  alias Ecto.Changeset
  alias RintoPMO.Documents.BlockDiff
  alias RintoPMO.Documents.BlockOps
  alias RintoPMO.Documents.BlockProposal
  alias RintoPMO.Documents.Document
  alias RintoPMO.Documents.DocumentBlock
  alias RintoPMO.Documents.DocumentRevision
  alias RintoPMO.Documents.Markdown
  alias RintoPMO.Documents.ProposalPlan
  alias RintoPMO.Documents.Revisions
  alias RintoPMO.Documents.Scope
  alias RintoPMO.Documents.WorkingCopies
  alias RintoPMO.EventBus
  alias RintoPMO.Links
  alias RintoPMO.PublishWebhooks
  alias RintoPMO.References.{Guard, Web}
  alias RintoPMO.Requirements.Requirement
  alias RintoPMO.Utils

  @behaviour RintoPMO.Documents.Behaviour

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
    Document
    |> from(as: :document)
    |> where([document], is_nil(document.archived_at))
    |> filter_documents(filter)
    |> join(:inner, [document: document], revision in subquery(Revisions.latest()),
      on: revision.document_id == document.id
    )
    |> order_by([document, revision], desc: document.pin, desc: revision.id)
    |> select([document, revision], {document, revision})
    |> Repo.all()
    |> Enum.map(fn {document, revision} ->
      %{document | latest_revision: revision}
    end)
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
  def locked_head(repo, document, mode) do
    query = from d in Document, where: d.id == ^document.id

    locked =
      case mode do
        "FOR SHARE" -> lock(query, "FOR SHARE")
        "FOR UPDATE" -> lock(query, "FOR UPDATE")
      end

    current = repo.one!(locked)
    {current, latest_revision!(repo, current, preload_blocks?: true)}
  end

  @doc false
  def check_base(parent, attrs) do
    case UUIDv7.cast(attr(attrs, :base_revision_id, nil)) do
      {:ok, id} -> ensure_current(parent, id)
      :error -> {:error, {:base_revision_required, %{}}}
    end
  end

  defp require_draft(%Document{archived_at: nil, status: :draft}), do: :ok

  defp require_draft(%Document{archived_at: nil, status: :formal}),
    do: {:error, {:working_copy_required, %{}}}

  defp require_draft(%Document{}), do: {:error, {:document_read_only, %{}}}

  @doc """
  Lists a document's proposals, newest first.

  `filter` accepts `:status` and `:block_id`.
  """
  @impl true
  def list_proposals(%Document{} = document, filter) when is_map(filter) do
    document
    |> Ecto.assoc(:proposals)
    |> filter_proposals(filter)
    |> order_by([proposal], desc: proposal.id)
    |> Repo.all()
  end

  @doc """
  The read a review screen is made of: the proposals, and what each of them
  still means against the document as it now stands.

  One snapshot, under a shared lock, so that the comparison and the revision id
  it was computed against cannot disagree. A client handed last week's diff
  beside this morning's revision id would publish against the wrong thing and
  have no way of knowing.

  Nothing is written here. Reading a proposal does not adopt it, does not
  refresh what an earlier choice was made against, and does not tidy anything
  up -- a read that quietly confirmed a stale decision would be the one way this
  could overwrite somebody's words without anybody choosing to.
  """
  @impl true
  def review_proposals(%Document{} = document, filter) when is_map(filter) do
    Repo.transact(fn repo ->
      locked_document =
        Document
        |> where([candidate], candidate.id == ^document.id)
        |> lock("FOR SHARE")
        |> repo.one!()

      revision = latest_revision!(repo, locked_document, preload_blocks?: true)

      proposals =
        locked_document
        |> Ecto.assoc(:proposals)
        |> filter_proposals(filter)
        |> order_by([proposal], desc: proposal.id)
        |> repo.all()

      {:ok,
       %{
         current_revision_id: revision.id,
         proposals: describe_proposals(repo, locked_document, proposals, revision)
       }}
    end)
    |> unwrap_error()
  end

  @doc """
  Fetches one proposal scoped to its document.
  """
  @impl true
  def get_proposal!(%Document{} = document, id) do
    document
    |> Ecto.assoc(:proposals)
    |> where([proposal], proposal.id == ^id)
    |> Repo.one!()
  end

  @doc """
  Records what a topic wants one block to say.

  `base_revision_id` is the revision whose text the topic actually read. It is
  not a version to be bumped and not a rebase: it says what this proposal is a
  change *from*, so that a later reader can tell an untouched paragraph from a
  contested one. Naming the latest revision without having read it -- looking one
  up at request time to fill the field in -- is the one thing that would make
  every comparison downstream lie.

  Each submission creates a separate review candidate.
  """
  @impl true
  def propose_block(%Document{} = document, attrs) do
    attrs = Web.normalize_fields(attrs, [:content, :change_summary])
    propose(document, attrs, &block_intent/3, &block_prose/2)
  end

  @doc """
  Records what a topic wants a document to be called.

  A title cannot travel inside Markdown: a document's title is a field of the
  revision and is never read out of the body (see
  `RintoPMO.Documents.Markdown`), so it needs a proposal of its own. It is not
  otherwise a special case -- two titles compete like two rewrites of a
  paragraph, either may be adopted, and neither has to be.
  """
  @impl true
  def propose_title(%Document{} = document, attrs) do
    attrs = Web.normalize_fields(attrs, [:change_summary])

    with :ok <- Guard.check(attr(attrs, :content, nil)) do
      propose(document, attrs, &title_intent/3, fn _base, _attrs -> [] end)
    end
  end

  @doc """
  Takes a topic's rewrite of a whole document and records it as the separate
  changes it is made of.

  `content` is Markdown for the entire body. It is compiled against the revision
  the topic read -- `base_revision_id` -- into updates, insertions, deletions and
  moves, and each of those becomes a proposal of its own. Whole-document Markdown
  is therefore an input format and nothing else: there is no row holding it, no
  id naming it, and nothing to adopt or publish that means "all of this".

  That is the point. A rewrite that tightens two paragraphs, adds a section and
  drops a stale note is four things a person will have four opinions about, and
  a single object holding all four offers them no way to say so.

  Submitting a new body does not replace any pending candidate. An unchanged
  body has no proposed changes and is refused.
  """
  @impl true
  def propose_document(%Document{} = document, attrs) do
    attrs = Web.normalize_fields(attrs, [:content, :change_summary])
    propose(document, attrs, &document_intent/3, &document_prose/2)
  end

  defp propose(%Document{} = document, attrs, intent, bodies) do
    Repo.transact(fn repo ->
      locked_document =
        Document
        |> where([candidate], candidate.id == ^document.id)
        |> lock("FOR UPDATE")
        |> repo.one!()

      with :ok <- require_draft(locked_document),
           {:ok, author_id} <- proposal_author(attrs),
           {:ok, base} <- fetch_base_revision(repo, locked_document, attrs),
           :ok <-
             Guard.bind_and_check(
               repo,
               bodies.(base, attrs),
               Guard.prose(attrs, [:change_summary])
             ),
           {:ok, wanted} <- intent.(base, author_id, attrs),
           {:ok, proposals} <- insert_intents(repo, locked_document, base, attrs, wanted) do
        {:ok, proposed_result(repo, locked_document, proposals, [])}
      end
    end)
    |> unwrap_error()
  end

  defp block_prose(base, attrs) do
    id = attr(attrs, :block_id, nil)

    previous =
      Enum.find_value(base.blocks, fn block -> if block.block_id == id, do: block.content end)

    [{previous, attr(attrs, :content, nil)}]
  end

  defp document_prose(base, attrs) do
    [{Enum.map(base.blocks, & &1.content), attr(attrs, :content, nil)}]
  end

  defp block_intent(%DocumentRevision{} = base, actor_id, attrs) do
    block_id = attr(attrs, :block_id, nil)
    content = attr(attrs, :content, nil)
    said = base.blocks |> Enum.find(&(&1.block_id == block_id)) |> then(&(&1 && &1.content))

    cond do
      is_nil(block_id) or is_nil(said) ->
        {:error, {:unknown_block, %{block_id: block_id}}}

      said == content ->
        {:error, {:no_change_proposed, %{block_id: block_id}}}

      true ->
        {:ok,
         [
           %{
             scope: :block,
             operation: :update,
             block_id: block_id,
             content: content,
             actor_id: actor_id
           }
         ]}
    end
  end

  defp title_intent(%DocumentRevision{} = base, actor_id, attrs) do
    content = attr(attrs, :content, nil)

    if base.title == content do
      {:error, {:no_change_proposed, %{scope: :title}}}
    else
      {:ok, [%{scope: :title, operation: :update, content: content, actor_id: actor_id}]}
    end
  end

  defp document_intent(%DocumentRevision{} = base, actor_id, attrs) do
    with {:ok, contents} <- split_proposed_markdown(attrs),
         {:ok, operations} <- compile_operations(base, contents, actor_id) do
      {:ok, Enum.map(operations, &intent_of(&1, actor_id))}
    end
  end

  defp intent_of(%{op: :update} = operation, actor_id) do
    %{
      scope: :block,
      operation: :update,
      block_id: operation.block_id,
      content: operation.content,
      actor_id: actor_id
    }
  end

  defp intent_of(%{op: :insert_after} = operation, actor_id) do
    %{
      scope: :block,
      operation: :insert,
      block_id: operation.block_id,
      after_block_id: operation.after_block_id,
      content: operation.content,
      run_id: Map.get(operation, :run_id),
      run_ordinal: Map.get(operation, :run_ordinal),
      actor_id: actor_id
    }
  end

  defp intent_of(%{op: :delete} = operation, actor_id) do
    %{scope: :block, operation: :delete, block_id: operation.block_id, actor_id: actor_id}
  end

  defp intent_of(%{op: :move_after} = operation, actor_id) do
    %{
      scope: :block,
      operation: :move,
      block_id: operation.block_id,
      after_block_id: operation.after_block_id,
      run_id: Map.get(operation, :run_id),
      run_ordinal: Map.get(operation, :run_ordinal),
      actor_id: actor_id
    }
  end

  @doc """
  Saves the checkbox against one proposal, and nothing else.

  Ticking is not adopting and not publishing: it is a person marking what they
  are thinking of taking, so that closing the screen does not lose it. There is
  no sequence number and no ordering protocol -- a later save wins over an
  earlier one, because that is what saving a checkbox means.

  What it will not do is let a tick stand in for a decision nobody made. A
  proposal cannot be ticked while something else is competing with it and
  nothing has been adopted, and it cannot be ticked when it could not be applied
  at all.
  """
  @impl true
  def stage_proposal(%Document{} = document, proposal_id, staged) when is_boolean(staged) do
    Repo.transact(fn repo ->
      locked_document =
        Document
        |> where([candidate], candidate.id == ^document.id)
        |> lock("FOR UPDATE")
        |> repo.one!()

      revision = latest_revision!(repo, locked_document, preload_blocks?: true)

      with {:ok, proposal} <- fetch_proposal(repo, locked_document, proposal_id, lock?: true),
           {:ok, described} <- ensure_stageable(repo, locked_document, proposal, revision, staged),
           {:ok, updated} <- write_stage(repo, proposal, described, staged) do
        {:ok, describe(repo, locked_document, updated, revision)}
      end
    end)
    |> unwrap_error()
  end

  # Already out of the pending set, and already unticked with it. Saying so again
  # is not an error; there is nothing left to change.
  defp write_stage(_repo, proposal, :settled, _staged), do: {:ok, proposal}

  defp write_stage(repo, proposal, :pending, staged) do
    proposal |> BlockProposal.staged_changeset(staged) |> repo.update()
  end

  defp ensure_stageable(_repo, _document, %BlockProposal{status: status}, _revision, false)
       when status != :live,
       do: {:ok, :settled}

  defp ensure_stageable(
         _repo,
         _document,
         %BlockProposal{status: status} = proposal,
         _revision,
         _staged
       )
       when status != :live,
       do: {:error, {:proposal_not_live, %{proposal_id: proposal.id, status: status}}}

  defp ensure_stageable(_repo, _document, %BlockProposal{}, _revision, false), do: {:ok, :pending}

  defp ensure_stageable(repo, document, %BlockProposal{} = proposal, revision, true) do
    detail = describe(repo, document, proposal, revision)

    cond do
      detail.state == :already_applied ->
        {:error,
         {:proposal_not_applicable, %{proposal_id: proposal.id, reason: :already_applied}}}

      detail.state == :not_applicable ->
        {:error, {:proposal_not_applicable, %{proposal_id: proposal.id, reason: detail.reason}}}

      detail.state == :needs_confirmation and not detail.adopted ->
        {:error, {:needs_reconfirmation, %{proposal_id: proposal.id, reason: detail.reason}}}

      detail.conflicting_proposal_ids != [] and not detail.adopted ->
        {:error,
         {:unresolved_contention,
          %{proposal_id: proposal.id, conflicting_proposal_ids: detail.conflicting_proposal_ids}}}

      true ->
        {:ok, :pending}
    end
  end

  @doc """
  Chooses this candidate over the ones competing with it.

  Adopting settles an argument; it does not publish anything and it does not
  tick anything. What it writes is the revision that was on screen when the
  choice was made, which is what lets a later read tell a choice that still
  means something from one made about words that have since changed.

  The candidates it beats stay `live`. They lose their tick and they cannot be
  ticked while this stands, but nothing about them has been decided: un-adopt
  this one and any of them can be chosen instead. Only publishing ends them, and
  only the ones that actually conflict with what was published.

  Refused while another conflicting candidate is adopted. Switching is
  `unadopt` then `adopt`, in that order, said out loud -- an adopt that silently
  displaced somebody's earlier choice would be a decision nobody made.
  """
  @impl true
  def adopt_proposal(%Document{} = document, proposal_id, base_revision_id, actor_id) do
    Repo.transact(fn repo ->
      locked_document =
        Document
        |> where([candidate], candidate.id == ^document.id)
        |> lock("FOR UPDATE")
        |> repo.one!()

      revision = latest_revision!(repo, locked_document, preload_blocks?: true)

      with :ok <- ensure_current(revision, base_revision_id),
           {:ok, proposal} <- fetch_proposal(repo, locked_document, proposal_id, lock?: true),
           :ok <- ensure_live(proposal),
           competitors = conflicting_live(repo, locked_document, proposal),
           :ok <- ensure_unclaimed(repo, locked_document, proposal, competitors, revision),
           {:ok, adopted} <- write_adoption(repo, proposal, revision.id),
           :ok <- unstage_all(repo, competitors, actor_id) do
        {:ok, describe(repo, locked_document, adopted, revision)}
      end
    end)
    |> unwrap_error()
  end

  @doc """
  Takes back a choice, leaving every candidate available again.

  It clears this proposal's adoption and does no more. It does not restore
  anything: not a rejection somebody made on purpose, not the ticks the losing
  candidates had before, and certainly not a published revision. Publishing is
  the point of no return, and the way back from it is a new proposal.

  This proposal's own tick is left where it is. It cannot be published while the
  argument it is in is open, which the review screen says; putting the tick back
  by hand is a person's business.
  """
  @impl true
  def unadopt_proposal(%Document{} = document, proposal_id) do
    Repo.transact(fn repo ->
      locked_document =
        Document
        |> where([candidate], candidate.id == ^document.id)
        |> lock("FOR UPDATE")
        |> repo.one!()

      revision = latest_revision!(repo, locked_document, preload_blocks?: true)

      with {:ok, proposal} <- fetch_proposal(repo, locked_document, proposal_id, lock?: true),
           :ok <- ensure_live(proposal),
           {:ok, updated} <- write_adoption(repo, proposal, nil) do
        {:ok, describe(repo, locked_document, updated, revision)}
      end
    end)
    |> unwrap_error()
  end

  @doc """
  Says no to a proposal.

  The one way a person turns something down, and it is deliberate rather than
  incidental: there is no withdraw, no delete and no undo beside it. A rejected
  proposal leaves the pending set and keeps everything else -- its text, its
  reason, and every message that ever cited it.

  Not the same thing as `superseded`, which is what happens to a proposal
  overtaken by a newer version of itself or by a competing change that published
  first. Nobody decided those.
  """
  @impl true
  def reject_proposal(%Document{} = document, proposal_id, actor_id, reason \\ nil) do
    Repo.transact(fn repo ->
      locked_document =
        Document
        |> where([candidate], candidate.id == ^document.id)
        |> lock("FOR UPDATE")
        |> repo.one!()

      revision = latest_revision!(repo, locked_document, preload_blocks?: true)

      reason = Web.normalize(reason)

      with {:ok, proposal} <- fetch_proposal(repo, locked_document, proposal_id, lock?: true),
           :ok <- ensure_live(proposal),
           :ok <- Guard.bind_and_check(repo, [], [reason]),
           {:ok, rejected} <-
             decide_one(repo, proposal, :rejected, actor_id, DateTime.utc_now(), reason: reason) do
        {:ok, describe(repo, locked_document, rejected, revision)}
      end
    end)
    |> unwrap_error()
  end

  @doc """
  Lists the pairs of live proposals that cannot both stand.

  Pairs, not groups. Two rewrites of one paragraph are alternatives, and so are
  a rewrite and a deletion of it -- but the rewrite and a move of that same
  paragraph are not, and a group holding all three would ask somebody to give up
  an edit in order to keep a reordering. Nothing here is transitive: what a
  person is asked is always "this one or that one".
  """
  @impl true
  def contentions(%Document{} = document) do
    proposals = Repo |> live_proposals(document) |> Enum.sort_by(& &1.id)

    for left <- proposals,
        right <- proposals,
        left.id < right.id,
        reason = BlockProposal.conflict_reason(left, right) do
      %{
        reason: reason,
        proposal_ids: [left.id, right.id],
        scope: left.scope,
        block_id: left.block_id || right.block_id
      }
    end
  end

  @doc """
  Turns the named proposals into a revision.

  Three things happen here and they happen together, in one transaction: the
  revision is written, the annotations named as settled are confirmed against
  it, and the proposals it applied become `accepted`. Publishing is the only
  natural moment for an annotation to be confirmed *with a revision* -- there is
  no other point at which somebody has both decided and changed the document --
  so a revision written without its confirmations, or confirmations pointing at
  a revision that failed to write, would both leave the record lying.

  ## What lands is what was asked for

  `proposal_ids` is required and is the whole of the selection. Nothing is
  inferred: not the ticks saved on the server, not an uncontested title, not a
  proposal the selected ones happen to depend on. A person who ticked something
  and then published something else published what they published, and a save
  that failed on its way to the server cannot quietly change what a request
  meant.

  `base_revision_id` is the ordinary check that the document has not moved under
  the screen. It is not a review version and not a rebase: when it is stale, the
  answer is to re-read and look at the new comparison, not to send the same
  selection again with a fresher id on it.

  ## What it invalidates

  Only what the applied proposals actually beat. A published change supersedes
  the live proposals that directly conflict with it -- the other rewrites of
  that paragraph, the deletion of it -- and nothing else. A proposal against a
  different paragraph is still true and stays live; the move of a paragraph
  whose text was just settled is still a different question. The set is worked
  out from the document as it stood before the write, so a candidate cannot slip
  through by the body having changed underneath.

  A selection every member of which has already been applied writes no revision.
  It says so -- `already_applied` -- rather than creating one identical to its
  parent, marking anybody as accepted, or superseding the candidates a publish
  that had actually happened would have beaten.
  """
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

  # Proposals

  defp filter_proposals(query, filter) do
    Enum.reduce(filter, query, fn
      {:id, id}, query ->
        where(query, [proposal], proposal.id == ^id)

      {:status, status}, query ->
        where(query, [proposal], proposal.status == ^status)

      {:block_id, block_id}, query ->
        where(query, [proposal], proposal.block_id == ^block_id)

      {_other, _value}, query ->
        query
    end)
  end

  defp live_proposals(repo, %Document{} = document) do
    document
    |> Ecto.assoc(:proposals)
    |> where([proposal], proposal.status == :live)
    |> repo.all()
  end

  defp fetch_proposal(repo, %Document{} = document, proposal_id, options) do
    query = document |> Ecto.assoc(:proposals) |> where([proposal], proposal.id == ^proposal_id)
    query = if Keyword.get(options, :lock?, false), do: lock(query, "FOR UPDATE"), else: query

    case repo.one(query) do
      nil -> {:error, {:proposal_not_found, %{proposal_id: proposal_id}}}
      proposal -> {:ok, proposal}
    end
  end

  defp ensure_live(%BlockProposal{status: :live}), do: :ok

  defp ensure_live(%BlockProposal{} = proposal),
    do: {:error, {:proposal_not_live, %{proposal_id: proposal.id, status: proposal.status}}}

  defp ensure_current(%DocumentRevision{id: id}, id), do: :ok

  defp ensure_current(%DocumentRevision{id: id}, _other),
    do: {:error, {:stale_document, %{current_revision_id: id}}}

  # Conflict is a relation, so the answer for a whole set is the pairs it
  # contains rather than a partition of it. Built once and read many times: a
  # review screen asks this of every row it draws.
  defp conflict_map(proposals) do
    Map.new(proposals, fn proposal ->
      {proposal.id,
       for(other <- proposals, BlockProposal.conflict_reason(proposal, other), do: other.id)}
    end)
  end

  defp conflicting_live(repo, document, %BlockProposal{} = proposal) do
    repo
    |> live_proposals(document)
    |> Enum.filter(&BlockProposal.conflict_reason(proposal, &1))
  end

  # Somebody has already chosen among these candidates, and that choice still
  # refers to what it was made about. Taking it away silently is what `unadopt`
  # exists to make somebody do out loud.
  defp ensure_unclaimed(repo, document, proposal, competitors, revision) do
    snapshots = snapshots(repo, document, adoption_revision_ids(competitors))
    current = ProposalPlan.snapshot(revision)

    case Enum.find(competitors, &adoption_valid?(&1, current, revision, snapshots)) do
      nil ->
        :ok

      claimed ->
        {:error, {:already_adopted, %{proposal_id: proposal.id, adopted_proposal_id: claimed.id}}}
    end
  end

  defp write_adoption(repo, %BlockProposal{} = proposal, revision_id) do
    proposal
    |> BlockProposal.adoption_changeset(revision_id)
    |> repo.update()
  end

  # The candidates a choice just beat lose their tick and keep their life. They
  # are not decided: un-adopting brings all of them back into play, and only a
  # publish ends any of them.
  defp unstage_all(repo, proposals, _actor_id) do
    proposals
    |> Enum.filter(& &1.staged)
    |> Enum.reduce_while(:ok, fn proposal, :ok ->
      case proposal |> BlockProposal.staged_changeset(false) |> repo.update() do
        {:ok, _proposal} -> {:cont, :ok}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
  end

  defp describe(repo, document, %BlockProposal{} = proposal, revision) do
    [detail] = describe_proposals(repo, document, [proposal], revision)
    detail
  end

  defp describe_proposals(repo, document, proposals, revision) do
    current = ProposalPlan.snapshot(revision)
    conflicts = repo |> live_proposals(document) |> conflict_map()

    snapshots =
      snapshots(
        repo,
        document,
        Enum.map(proposals, & &1.base_revision_id) ++ adoption_revision_ids(proposals)
      )

    Enum.map(proposals, fn proposal ->
      state = ProposalPlan.state(proposal, snapshots[proposal.base_revision_id], current)
      adopted = adoption_valid?(proposal, current, revision, snapshots)

      %{
        proposal: proposal,
        state: state_name(state),
        reason: state_reason(state),
        adopted: adopted,
        # Told apart from "never adopted" because they call for different
        # things: one is an argument nobody has settled, the other is a
        # settlement about words that have since changed.
        adoption_stale: not adopted and not is_nil(proposal.adopted_revision_id),
        conflicting_proposal_ids: Map.get(conflicts, proposal.id, []),
        current_revision_id: revision.id
      }
    end)
  end

  defp adoption_revision_ids(proposals) do
    for %BlockProposal{adopted_revision_id: id} <- proposals, not is_nil(id), do: id
  end

  # An adoption is worth something only while what was on screen when it was
  # made still says what it said. Compared at the grain of what this proposal
  # actually argues about, so an edit three sections away does not send somebody
  # back to a decision they already took.
  defp adoption_valid?(%BlockProposal{adopted_revision_id: nil}, _current, _revision, _snapshots),
    do: false

  defp adoption_valid?(%BlockProposal{adopted_revision_id: id}, _current, %{id: id}, _snapshots),
    do: true

  defp adoption_valid?(%BlockProposal{} = proposal, current, _revision, snapshots) do
    case Map.get(snapshots, proposal.adopted_revision_id) do
      nil ->
        false

      adopted ->
        ProposalPlan.relevance(proposal, adopted) == ProposalPlan.relevance(proposal, current)
    end
  end

  defp snapshots(repo, %Document{} = document, revision_ids) do
    case revision_ids |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        document
        |> Ecto.assoc(:revisions)
        |> where([revision], revision.id in ^ids)
        |> repo.all()
        |> repo.preload(:blocks)
        |> Map.new(&{&1.id, ProposalPlan.snapshot(&1)})
    end
  end

  defp state_name(:applicable), do: :applicable
  defp state_name(:already_applied), do: :already_applied
  defp state_name({name, _reason}), do: name

  defp state_reason({_name, reason}), do: reason
  defp state_reason(_state), do: nil

  # Every proposal that belongs to the same written sequence as one of these,
  # whatever has since become of it. A run's order is only recoverable from its
  # members, and the members a publish leaves out are exactly the ones it has to
  # know about.
  defp run_siblings(repo, %Document{} = document, proposals) do
    case for %BlockProposal{run_id: id} <- proposals, not is_nil(id), do: id do
      [] ->
        %{}

      run_ids ->
        document
        |> Ecto.assoc(:proposals)
        |> where([proposal], proposal.run_id in ^run_ids)
        |> repo.all()
        |> Enum.group_by(& &1.run_id)
    end
  end

  # The revision whose text the caller actually read. Checked against this
  # document rather than trusted, and never filled in here: a server that
  # stamped the latest revision onto a body written against an older one would
  # turn every stale rewrite into a silent revert.
  defp fetch_base_revision(repo, %Document{} = document, attrs) do
    case attr(attrs, :base_revision_id, nil) do
      nil ->
        {:error, {:base_revision_required, %{}}}

      value ->
        with {:ok, id} <- cast_revision_id(value) do
          read_revision(repo, document, id, value)
        end
    end
  end

  defp read_revision(repo, document, id, named) do
    document
    |> Ecto.assoc(:revisions)
    |> where([revision], revision.id == ^id)
    |> repo.one()
    |> case do
      nil -> {:error, {:unknown_revision, %{revision_id: named}}}
      revision -> {:ok, repo.preload(revision, :blocks)}
    end
  end

  defp cast_revision_id(value) do
    case UUIDv7.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, {:unknown_revision, %{revision_id: value}}}
    end
  end

  # Each submitted operation stands independently until explicitly reviewed.
  defp insert_intents(repo, document, base, attrs, intents) do
    Enum.reduce_while(intents, {:ok, []}, fn intent, {:ok, acc} ->
      changeset =
        intent
        |> Map.merge(%{
          document_id: document.id,
          base_revision_id: base.id,
          change_summary: Web.normalize(attr(attrs, :change_summary, nil))
        })
        |> BlockProposal.changeset()

      case repo.insert(changeset) do
        {:ok, proposal} -> {:cont, {:ok, [proposal | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, proposals} -> {:ok, Enum.reverse(proposals)}
      error -> error
    end
  end

  defp proposed_result(repo, document, proposals, superseded) do
    conflicts = repo |> live_proposals(document) |> conflict_map()

    %{
      proposals: proposals,
      summary: proposal_summary(proposals),
      superseded: superseded,
      contended: contended_result(proposals, conflicts)
    }
  end

  defp contended_result(proposals, conflicts) do
    for proposal <- proposals,
        competitors = Map.get(conflicts, proposal.id, []),
        competitors != [] do
      %{proposal_id: proposal.id, conflicting_proposal_ids: competitors}
    end
  end

  defp proposal_summary(proposals) do
    Enum.reduce(proposals, %{changed: 0, added: 0, removed: 0, moved: 0}, fn proposal, summary ->
      case proposal.operation do
        :update -> Map.update!(summary, :changed, &(&1 + 1))
        :insert -> Map.update!(summary, :added, &(&1 + 1))
        :delete -> Map.update!(summary, :removed, &(&1 + 1))
        :move -> Map.update!(summary, :moved, &(&1 + 1))
      end
    end)
  end

  defp proposal_author(attrs) do
    id = attr(attrs, :agent_id, nil)

    case RintoPMO.Actors.fetch_proposal_agent(id) do
      {:ok, agent} ->
        {:ok, agent.id}

      {:error, reason} ->
        {:error, {reason, %{"agent_id" => ["must name an available Multica agent"]}}}
    end
  end

  # Cut by the same rules as a new document's body, because the grain is this
  # layer's decision and a proposal choosing its own would drift from every
  # revision around it.
  defp split_proposed_markdown(attrs) do
    case attr(attrs, :content, nil) do
      markdown when is_binary(markdown) ->
        case Markdown.split(markdown) do
          {:ok, contents} -> {:ok, contents}
          {:error, reason} -> {:error, {:invalid_markdown, %{reason: inspect(reason)}}}
        end

      nil ->
        {:error, {:invalid_markdown, %{reason: "content is required"}}}

      _not_a_string ->
        {:error, {:invalid_markdown, %{reason: "content must be a string"}}}
    end
  end

  # Against the revision the topic read, not against the latest one. Compiling
  # against a revision nobody looked at would attribute somebody else's
  # paragraphs to this rewrite and then quietly revert them.
  defp compile_operations(%DocumentRevision{} = base, contents, actor_id) do
    case BlockDiff.compile(ordered_blocks(base), contents, actor_id) do
      [] -> {:error, {:no_change_proposed, %{}}}
      operations -> {:ok, operations}
    end
  end

  defp ordered_blocks(%DocumentRevision{blocks: blocks}) when is_list(blocks) do
    Enum.sort_by(blocks, & &1.position)
  end

  defp base_snapshots(repo, document, proposals) do
    snapshots(repo, document, Enum.map(proposals, & &1.base_revision_id))
  end

  defp decide_each(repo, proposals, status, actor_id, decided_at, options \\ []) do
    Enum.reduce_while(proposals, :ok, fn proposal, :ok ->
      case decide_one(repo, proposal, status, actor_id, decided_at, options) do
        {:ok, _proposal} -> {:cont, :ok}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
  end

  defp decide_one(repo, proposal, status, actor_id, decided_at, options) do
    proposal
    |> BlockProposal.decision_changeset(status, actor_id, decided_at, options)
    |> repo.update()
  end

  # Publishing

  defp commit_within(repo, document, attrs) do
    if attr(attrs, :working_changes, false) do
      commit_working_changes(repo, document, attrs)
    else
      commit_legacy(repo, document, attrs)
    end
  end

  defp commit_working_changes(repo, document, attrs) do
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
    case repo.get_by(RintoPMO.Actors.Actor, source: :human, enabled: true) do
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
         accepted: selected_ids,
         superseded: [],
         already_applied: []
       }}
    end
  end

  defp commit_legacy(repo, %Document{} = document, attrs) do
    locked_document =
      Document
      |> where([candidate], candidate.id == ^document.id)
      |> lock("FOR UPDATE")
      |> repo.one!()

    parent = latest_revision!(repo, locked_document, preload_blocks?: true)
    current = ProposalPlan.snapshot(parent)

    with :ok <- require_draft(locked_document),
         :ok <- ensure_current(parent, attr(attrs, :base_revision_id, nil)),
         {:ok, ids} <- selected_ids(attrs),
         {:ok, selected} <- fetch_selected(repo, locked_document, ids),
         :ok <- ensure_all_live(selected),
         :ok <- ensure_selection_compatible(selected),
         {:ok, applying, satisfied} <-
           partition_selection(repo, locked_document, selected, parent, current),
         :ok <- Guard.bind_and_check(repo, [], [Web.normalize(attr(attrs, :change_summary, nil))]) do
      publish(repo, locked_document, parent, current, attrs, applying, satisfied)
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

  # Scoped to this document, so an id from elsewhere is missing rather than
  # borrowed. The order asked for is kept: it is the order a person read them
  # in, and nothing downstream depends on it being anything else.
  defp fetch_selected(repo, document, ids) do
    found =
      document
      |> Ecto.assoc(:proposals)
      |> where([proposal], proposal.id in ^ids)
      |> lock("FOR UPDATE")
      |> repo.all()
      |> Map.new(&{&1.id, &1})

    case Enum.reject(ids, &Map.has_key?(found, &1)) do
      [] -> {:ok, Enum.map(ids, &Map.fetch!(found, &1))}
      missing -> {:error, {:proposal_not_found, %{proposal_ids: missing}}}
    end
  end

  defp ensure_all_live(selected) do
    case Enum.reject(selected, &(&1.status == :live)) do
      [] ->
        :ok

      settled ->
        {:error,
         {:proposal_not_live,
          %{proposal_ids: Enum.map(settled, & &1.id), statuses: Enum.map(settled, & &1.status)}}}
    end
  end

  # Two things in one publish that cannot both be true. Refused rather than
  # ordered: picking one of them is exactly the decision this system leaves to a
  # person, and doing it here would do it invisibly.
  defp ensure_selection_compatible(selected) do
    conflicts =
      for left <- selected,
          right <- selected,
          left.id < right.id,
          reason = BlockProposal.conflict_reason(left, right) do
        %{proposal_ids: [left.id, right.id], reason: reason}
      end

    if conflicts == [] do
      :ok
    else
      {:error, {:conflicting_selection, %{conflicts: conflicts}}}
    end
  end

  # What each selected proposal still means against the document as it stands.
  # A publish either takes the whole selection or refuses: applying the legal
  # half and reporting success would leave a person believing they had published
  # something they had not.
  defp partition_selection(repo, document, selected, parent, current) do
    bases = base_snapshots(repo, document, selected)
    adopted = snapshots(repo, document, adoption_revision_ids(selected))
    snapshots = Map.merge(bases, adopted)

    Enum.reduce_while(selected, {:ok, [], []}, fn proposal, {:ok, applying, satisfied} ->
      case classify(proposal, snapshots, current, parent) do
        :apply -> {:cont, {:ok, [proposal | applying], satisfied}}
        :satisfied -> {:cont, {:ok, applying, [proposal | satisfied]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, applying, satisfied} -> {:ok, Enum.reverse(applying), Enum.reverse(satisfied)}
      error -> error
    end
  end

  defp classify(proposal, snapshots, current, parent) do
    case ProposalPlan.state(proposal, snapshots[proposal.base_revision_id], current) do
      :applicable ->
        :apply

      :already_applied ->
        :satisfied

      {:needs_confirmation, reason} ->
        if adoption_valid?(proposal, current, parent, snapshots) do
          :apply
        else
          {:error, {:needs_reconfirmation, %{proposal_id: proposal.id, reason: reason}}}
        end

      {:not_applicable, reason} ->
        {:error, {:proposal_not_applicable, %{proposal_id: proposal.id, reason: reason}}}
    end
  end

  # Nothing left to do, and saying so rather than writing a revision identical
  # to its parent. Nobody is accepted -- no publish applied these -- and no
  # competing candidate is superseded, because nothing beat it. What does happen
  # is that the ticks come off: they are waiting for something that has already
  # happened.
  defp publish(repo, document, parent, _current, _attrs, [], satisfied) do
    with :ok <- clear_marks(repo, satisfied),
         :ok <- record_publication(document, parent, "already_applied") do
      {:ok,
       %{
         result: :already_applied,
         revision: nil,
         current_revision_id: parent.id,
         document_id: document.id,
         accepted: [],
         superseded: [],
         already_applied: Enum.map(satisfied, & &1.id)
       }}
    end
  end

  defp publish(repo, document, parent, current, attrs, applying, satisfied) do
    actor_id = attr(attrs, :actor_id, nil)
    body = Enum.filter(applying, &(&1.scope == :block))
    # Worked out before the write, against the document the selection was
    # judged on. Afterwards the body has moved and a candidate that lost would
    # no longer look like one.
    beaten = beaten_by(repo, document, applying)
    accepted_ids = Enum.map(applying, & &1.id)

    with {:ok, operations} <-
           ProposalPlan.operations(body, current, run_siblings(repo, document, body)),
         revision_attrs = publication_attrs(attrs, applying, operations),
         {:ok, revision} <- insert_revision(repo, document, parent, revision_attrs),
         :ok <- accept_all(repo, applying, actor_id, revision.id),
         :ok <- decide_each(repo, beaten, :superseded, actor_id, DateTime.utc_now()),
         :ok <- clear_marks(repo, satisfied),
         :ok <- confirm_annotations(document, revision, attrs),
         :ok <- PublishWebhooks.enqueue_publication(repo, document, revision, accepted_ids),
         :ok <- record_publication(document, revision, "published") do
      {:ok,
       %{
         result: :published,
         revision: revision,
         current_revision_id: revision.id,
         document_id: document.id,
         accepted: accepted_ids,
         superseded: Enum.map(beaten, & &1.id),
         already_applied: Enum.map(satisfied, & &1.id)
       }}
    end
  end

  defp record_publication(document, revision, result) do
    EventBus.record_document("document.published", %{
      "document_id" => document.id,
      "revision_id" => revision.id,
      "result" => result
    })
  end

  # Only what the published changes actually beat: the other answers to the
  # questions they answered. A proposal about a different paragraph is still
  # true, and a move of a paragraph whose text was just settled is still a
  # different question.
  defp beaten_by(repo, document, applying) do
    published = MapSet.new(applying, & &1.id)

    repo
    |> live_proposals(document)
    |> Enum.reject(&MapSet.member?(published, &1.id))
    |> Enum.filter(fn candidate ->
      Enum.any?(applying, &BlockProposal.conflict_reason(&1, candidate))
    end)
  end

  defp publication_attrs(attrs, applying, operations) do
    %{
      block_ops: operations,
      base_revision_id: attr(attrs, :base_revision_id, nil)
    }
    |> maybe_put(:title, published_title(applying))
    |> maybe_put(:change_summary, proposal_change_summary(attrs, applying))
  end

  # A title changes when a title proposal was published, and never otherwise.
  # There is no field on the request that means "and also call it this": typing
  # a title is writing a revision, which is a different thing a person does
  # somewhere else.
  defp published_title(applying) do
    case Enum.find(applying, &(&1.scope == :title)) do
      nil -> nil
      proposal -> proposal.content
    end
  end

  defp proposal_change_summary(attrs, proposals) do
    case Web.normalize(attr(attrs, :change_summary, nil)) do
      summary when is_binary(summary) and summary != "" ->
        summary

      _absent ->
        case proposals
             |> Enum.map(& &1.change_summary)
             |> Enum.filter(&(is_binary(&1) and &1 != ""))
             |> Enum.uniq() do
          [summary] -> summary
          _none_or_ambiguous -> nil
        end
    end
  end

  # `title` is absent rather than nil when unset, because the revision
  # changeset reads its absence as "keep the parent's".
  defp maybe_put(attrs, _key, nil), do: attrs
  defp maybe_put(attrs, key, value), do: Map.put(attrs, key, value)

  defp accept_all(repo, applying, actor_id, revision_id) do
    decide_each(repo, applying, :accepted, actor_id, DateTime.utc_now(),
      accepted_revision_id: revision_id
    )
  end

  # A proposal that got what it wanted without this publish applying it. It is
  # still live and still readable; what it stops being is something waiting to
  # be taken.
  defp clear_marks(repo, proposals) do
    proposals
    |> Enum.filter(&(&1.staged or not is_nil(&1.adopted_revision_id)))
    |> Enum.reduce_while(:ok, fn proposal, :ok ->
      changeset =
        proposal
        |> BlockProposal.staged_changeset(false)
        |> Ecto.Changeset.put_change(:adopted_revision_id, nil)

      case repo.update(changeset) do
        {:ok, _proposal} -> {:cont, :ok}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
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
