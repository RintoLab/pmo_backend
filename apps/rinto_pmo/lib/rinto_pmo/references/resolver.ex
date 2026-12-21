defmodule RintoPMO.References.Resolver do
  @moduledoc """
  Turns `rinto://` URIs into enough of their targets to render a link.

  `RintoPMO.References` parses an address; this reads what is at it. Both steps
  are needed and only the second one has a database behind it, which is why they
  are separate modules: parsing is used on the write path all over the system
  and must never be mocked, while this is a read a controller test replaces.

  ## Why the client cannot do this itself

  A client holds the body, so it can find its own outbound references without
  asking. What it cannot do is answer **what is there** -- the title to preview,
  whether the target still exists, whether it has been archived. Those are the
  three things a reference needs before it can be rendered as anything other
  than raw text, and all three are here.

  ## Why in bulk

  A body carries as many references as its author wrote. Resolving them one
  request at a time makes rendering a document cost a round trip per link, so
  the entry point takes a list and answers a list.

  **The answer is positional.** Results come back in the order asked, and a URI
  repeated in the request is repeated in the response, because the caller maps
  results onto occurrences in the text and a collapsed list would misalign them.

  ## Four states, and why `broken` is not `invalid`

    * `:ok` -- resolved, and the target is there
    * `:broken` -- a known type, correctly addressed, that is not there any more
    * `:unknown_type` -- well-formed, but naming a type this build has no notion
      of (see `RintoPMO.References` on why that is not an error)
    * `:invalid` -- not a well-formed `rinto://` URI at all

  A caller renders `:broken` and `:invalid` about the same -- degraded, not
  followable -- but it should only *say* something was deleted for the first.
  The second means the address was never good, which is a different thing to
  show a reader and a different thing to fix.

  One bad URI does not fail the batch. A single mistyped reference in a long
  document would otherwise take the other thirty links down with it.

  ## No URLs in the answer

  A result carries a type and identifiers, never a path the client should
  navigate to. Choosing `rinto://` over `/documents/{id}` in the first place was
  a refusal to bind stored content to the web application's routes, and handing
  back routes here would reintroduce exactly that: a route rename would then
  have to rewrite bodies in the database.

  A block result carries `document_id` because a block's document is a fact
  about the resources, not a route -- following a block reference means opening
  that document at that block, and the client should not need a second call to
  learn which document that is.
  """

  use RintoPMO, :context

  alias RintoPMO.Annotations.Annotation
  alias RintoPMO.Attachments.Attachment
  alias RintoPMO.Attachments.Key, as: AttachmentKey
  alias RintoPMO.Documents.Document
  alias RintoPMO.Documents.DocumentBlock
  alias RintoPMO.Documents.DocumentRevision
  alias RintoPMO.Documents.Revisions
  alias RintoPMO.Documents.WorkingCopies
  alias RintoPMO.References
  alias RintoPMO.References.Reference
  alias RintoPMO.Requirements.{Body, Requirement}
  alias RintoPMO.Reviews.Review
  alias RintoPMO.Tasks.Task
  alias RintoPMO.Text

  @type state :: :ok | :broken | :unknown_type | :invalid

  @type resolved :: %{
          uri: String.t(),
          type: String.t() | nil,
          state: state(),
          title: String.t() | nil,
          subtitle: String.t() | nil,
          excerpt: String.t() | nil,
          document_id: UUIDv7.t() | nil,
          document_title: String.t() | nil,
          archived: boolean()
        }

  defmodule Behaviour do
    @moduledoc false

    @callback resolve([String.t()]) ::
                {:ok, [RintoPMO.References.Resolver.resolved()]}
                | {:error, :too_many_references, map()}
                | {:error, :content_integrity_error}
  end

  @behaviour Behaviour

  @doc """
  Resolves `uris`, answering one result per input, in order.

  Refuses a batch over the configured `:max_references` rather than truncating
  it: a caller that silently got half its links back would render the rest as
  broken, which looks like data loss rather than a limit.
  """
  @impl true
  def resolve(uris) when is_list(uris) do
    if length(uris) > max_references() do
      {:error, :too_many_references, %{max: max_references(), given: length(uris)}}
    else
      parsed = Enum.map(uris, &{&1, References.parse(&1)})
      targets = targets(parsed)

      case Enum.find(Map.get(targets, "requirement", %{}), fn {_, target} ->
             is_nil(target.title)
           end) do
        nil -> {:ok, Enum.map(parsed, &render(&1, targets))}
        {id, _} -> Body.broken(id)
      end
    end
  end

  @doc """
  Checks that every `rinto://` reference in `text` points at something.

  Answers the offending URIs rather than a boolean, because the caller's job is
  to tell a model which addresses to fix -- "one of your links is wrong" sends
  it back to re-read a whole document.

  ## What counts as wrong

  A **known type with no such row**. That is a mistyped identifier, and there is
  no legitimate reading of it: an address is a UUID handed out by search or by
  the call that created the thing. So an address that was good when it was
  written stays good, and there is no equivalent of a wiki's link to a page
  nobody has written yet.

  An **unknown type is not wrong** -- see `RintoPMO.References`. Text mentioning
  a kind of thing this build has not learned yet still saves, still renders, and
  simply is not indexed.

  Neither is a **malformed URI**: it is not a reference at all, just a link
  whose destination happens to start with those characters, and refusing a body
  over one would make this a validator of link syntax rather than of references.

  ## Not through the injector

  Called directly rather than through `Utils.module(:reference_resolver)`, for
  the reason `RintoPMO.Links` is: this is part of writing correctly, and a mock
  in its place would let a write test pass over references that were never
  checked.
  """
  @spec validate(term(), [String.t()]) :: :ok | {:error, [String.t()]}
  def validate(text, excluded_types \\ [])
  def validate("", _excluded_types), do: :ok

  # Anything that is not text has no references in it, and is refused further
  # along by whatever was going to store it. Deciding here that a number is an
  # invalid body would move a validation into the wrong module and answer with
  # the wrong error.
  def validate(text, _excluded_types) when not is_binary(text), do: :ok

  def validate(text, excluded_types) do
    case References.extract(text) do
      {:ok, found} -> refuse_absent(found, excluded_types)
      # A body the Markdown parser cannot read has no references to check, and
      # is refused further along by whatever was going to store it.
      {:error, _reason} -> :ok
    end
  end

  defp refuse_absent(found, excluded_types) do
    found
    |> Enum.map(& &1.reference)
    |> Enum.filter(&(References.linkable?(&1) and &1.type not in excluded_types))
    |> Enum.uniq()
    |> missing()
    |> case do
      [] -> :ok
      absent -> {:error, Enum.map(absent, &References.to_uri/1)}
    end
  end

  defp missing([]), do: []

  defp missing(references) do
    present =
      references
      |> Enum.group_by(& &1.type, & &1.key)
      |> Map.new(fn {type, keys} -> {type, load(type, Enum.uniq(keys))} end)

    Enum.reject(references, fn reference ->
      present |> Map.fetch!(reference.type) |> Map.has_key?(reference.key)
    end)
  end

  # One query per type actually asked for, rather than one per reference.
  defp targets(parsed) do
    parsed
    |> Enum.flat_map(fn
      {_uri, {:ok, reference}} -> if References.linkable?(reference), do: [reference], else: []
      {_uri, :error} -> []
    end)
    |> Enum.group_by(& &1.type, & &1.key)
    |> Map.new(fn {type, keys} -> {type, load(type, Enum.uniq(keys))} end)
  end

  defp render({uri, :error}, _targets), do: blank(uri, nil, :invalid)

  defp render({uri, {:ok, %Reference{type: type, key: key} = reference}}, targets) do
    cond do
      not References.linkable?(reference) ->
        blank(uri, type, :unknown_type)

      found = targets |> Map.fetch!(type) |> Map.get(key) ->
        Map.merge(found, %{uri: uri, type: type, state: :ok})

      true ->
        blank(uri, type, :broken)
    end
  end

  defp blank(uri, type, state) do
    %{
      uri: uri,
      type: type,
      state: state,
      title: nil,
      subtitle: nil,
      excerpt: nil,
      document_id: nil,
      document_title: nil,
      archived: false
    }
  end

  defp projection(fields) do
    Map.merge(
      %{
        title: nil,
        subtitle: nil,
        excerpt: nil,
        document_id: nil,
        document_title: nil,
        archived: false
      },
      fields
    )
  end

  # Loading

  defp load("draft_book", ids) do
    Review
    |> where([workset], workset.id in ^ids)
    |> select([workset], map(workset, [:id, :title, :description, :status, :archived_at]))
    |> Repo.all()
    |> Map.new(fn workset ->
      {workset.id,
       projection(%{
         title: workset.title,
         subtitle: to_string(workset.status),
         excerpt: excerpt(workset.description),
         archived: not is_nil(workset.archived_at)
       })}
    end)
  end

  defp load("document", ids) do
    Document
    |> join(:inner, [document], revision in subquery(Revisions.ordinary_latest()),
      on: revision.document_id == document.id
    )
    |> where([document], document.id in ^ids)
    |> join(:left, [_document, revision], title in DocumentBlock,
      on: title.revision_id == revision.id and title.role == :title
    )
    |> select([document, revision, title], {document, coalesce(title.content, revision.title)})
    |> Repo.all()
    |> Map.new(fn {document, title} ->
      {document.id,
       projection(%{
         title: title,
         subtitle: to_string(document.status),
         archived: not is_nil(document.archived_at)
       })}
    end)
  end

  # A block is addressed on its own, but only the copy in its document's latest
  # revision counts as present. Matching any revision would report a block
  # deleted three revisions ago as alive, because block rows are per-revision
  # snapshots and the old ones never go away.
  defp load("block", ids) do
    DocumentBlock
    |> join(:inner, [block], revision in subquery(Revisions.ordinary_latest()),
      on: revision.id == block.revision_id
    )
    |> join(:inner, [_block, revision], document in Document,
      on: document.id == revision.document_id
    )
    |> where([block], block.block_id in ^ids)
    |> join(:left, [_block, revision], title in DocumentBlock,
      on: title.revision_id == revision.id and title.role == :title
    )
    |> select(
      [block, revision, document, title],
      {block, revision, document.archived_at, coalesce(title.content, revision.title)}
    )
    |> Repo.all()
    |> Map.new(fn {block, revision, archived_at, title} ->
      {block.block_id,
       projection(%{
         title: Text.heading(block.content),
         subtitle: title,
         excerpt: excerpt(block.content),
         document_id: revision.document_id,
         document_title: title,
         archived: not is_nil(archived_at)
       })}
    end)
  end

  defp load("annotation", ids) do
    Annotation
    |> join(:inner, [annotation], revision in DocumentRevision,
      on:
        revision.document_id == annotation.document_id and
          (revision.id == annotation.revision_id or
             (is_nil(annotation.revision_id) and revision.is_latest))
    )
    |> join(:inner, [annotation], document in Document,
      on: document.id == annotation.document_id and document.is_native
    )
    |> join(:left, [_annotation, revision], title in DocumentBlock,
      on: title.revision_id == revision.id and title.role == :title
    )
    |> where([annotation], annotation.id in ^ids)
    |> select(
      [annotation, revision, _document, title],
      {annotation, coalesce(title.content, revision.title)}
    )
    |> Repo.all()
    |> Map.new(fn {annotation, document_title} ->
      {annotation.id,
       projection(%{
         title: document_title,
         subtitle: annotation_state(annotation),
         excerpt: excerpt(annotation.content),
         document_id: annotation.document_id,
         document_title: document_title
       })}
    end)
  end

  defp load("proposal", ids) do
    snapshots = WorkingCopies.snapshots(ids)
    base_ids = Enum.map(snapshots, fn {_id, snapshot} -> snapshot.base_revision_id end)

    titles =
      Repo.all(
        from revision in DocumentRevision,
          join: document in Document,
          on: document.id == revision.document_id and document.is_native,
          left_join: title in DocumentBlock,
          on: title.revision_id == revision.id and title.role == :title,
          where: revision.id in ^base_ids,
          select: {revision.id, coalesce(title.content, revision.title)}
      )
      |> Map.new()

    for {id, snapshot} <- snapshots,
        Map.has_key?(titles, snapshot.base_revision_id),
        visible_proposal?(snapshot),
        title = titles[snapshot.base_revision_id] || "",
        into: %{} do
      {id,
       projection(%{
         title: title,
         subtitle: proposal_label(snapshot),
         excerpt: excerpt(snapshot.change["after"] || snapshot.change["before"]),
         document_id: snapshot.document_id,
         document_title: title
       })}
    end
  end

  defp load("requirement", ids) do
    Requirement
    |> where([requirement], requirement.id in ^ids)
    |> Body.locate_current()
    |> Body.project_current()
    |> Repo.all()
    |> Map.new(fn requirement ->
      {requirement.id,
       projection(%{
         title: requirement.title,
         subtitle: to_string(requirement.status),
         excerpt: excerpt(requirement.description),
         archived: not is_nil(requirement.archived_at)
       })}
    end)
  end

  defp load("task", ids) do
    Task
    |> where([task], task.id in ^ids)
    |> Repo.all()
    |> Map.new(fn task ->
      {task.id,
       projection(%{
         title: task.title,
         subtitle: to_string(task.status),
         excerpt: excerpt(task.description)
       })}
    end)
  end

  defp load("attachment", keys) do
    ids = Enum.map(keys, &AttachmentKey.id/1)

    Attachment.ordinary()
    |> where([attachment], attachment.id in ^ids)
    |> Repo.all()
    |> Map.new(fn attachment ->
      {AttachmentKey.from_record(attachment),
       projection(%{title: attachment.filename, subtitle: attachment.mime_type})}
    end)
  end

  defp visible_proposal?(%{source_copy_id: nil}), do: true
  defp visible_proposal?(snapshot), do: match?({:ok, _}, WorkingCopies.show(nil, snapshot.id))

  defp proposal_label(%{published_revision_id: id}) when not is_nil(id), do: "published"
  defp proposal_label(%{inserted_at: nil}), do: "provisional"
  defp proposal_label(_snapshot), do: "snapshot"

  # Projecting

  defp excerpt(text), do: Text.excerpt(text, config(:max_excerpt_chars))

  # The one thing worth saying about an annotation in a one-line preview: is
  # this argument over. There is no third value to report -- how it was settled
  # is a revision pointer, which does not belong in a subtitle.
  defp annotation_state(%Annotation{confirmed_at: nil}), do: "unconfirmed"
  defp annotation_state(%Annotation{}), do: "confirmed"

  defp max_references, do: config(:max_references)

  defp config(key) do
    :rinto_pmo
    |> Application.fetch_env!(__MODULE__)
    |> Keyword.fetch!(key)
  end
end
