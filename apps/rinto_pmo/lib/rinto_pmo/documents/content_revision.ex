defmodule RintoPMO.Documents.ContentRevision do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Actors.Actor
  alias RintoPMO.Documents.{ChunkIndex, Document, DocumentBlock, DocumentRevision, RevisionEvent}
  alias RintoPMO.{EventBus, Links}
  alias RintoPMO.References.Guard

  # The caller owns authorization, the document row lock and the outer
  # transaction. The old write paths deliberately do not use this adapter.
  def append(
        repo,
        %Actor{id: actor_id},
        {%Document{content_format: :blocks_v2} = document, parent},
        blocks,
        source,
        opts \\ []
      )
      when not is_nil(actor_id) do
    true = repo.in_transaction?()

    with :ok <- verify_snapshot(document, parent, blocks, source),
         :ok <- bind_for_append(repo, parent, blocks, actor_id, opts) do
      persist(repo, document, parent, blocks, actor_id, source, opts)
    end
  end

  # The business transaction binds every exact-position reference before it
  # commits. This entry cannot be used for a native document.
  def append_dedicated(
        repo,
        %Actor{id: actor_id},
        {%Document{is_native: false, content_format: :blocks_v2} = document, parent},
        blocks,
        source
      )
      when not is_nil(actor_id) do
    true = repo.in_transaction?()

    with :ok <- verify_snapshot(document, parent, blocks, source) do
      persist(repo, document, parent, blocks, actor_id, source, [])
    end
  end

  defp persist(repo, document, parent, blocks, actor_id, source, opts) do
    with :ok <- mark_parent_superseded(repo, document, parent),
         {:ok, revision} <- insert_revision(repo, document, parent, actor_id, blocks, opts),
         :ok <- index_links(repo, document, revision),
         :ok <- stage_index(repo, document, revision, opts),
         :ok <- record_event(repo, document, revision, source) do
      {:ok, revision}
    end
  end

  defp verify_snapshot(
         document,
         parent,
         [%{role: :title, block_id: title, content: text} | body] = blocks,
         source
       ) do
    if valid_parent?(document, parent, title, source) and
         (is_nil(document.requirement_id) or String.trim(text) != "") and
         Enum.all?(body, &(&1.role == :body)) and
         MapSet.size(MapSet.new(blocks, & &1.block_id)) == length(blocks) do
      :ok
    else
      invalid_snapshot()
    end
  end

  defp verify_snapshot(_document, _parent, _blocks, _source), do: invalid_snapshot()

  defp valid_parent?(_document, nil, _title, :create), do: true

  defp valid_parent?(
         %Document{id: id},
         %DocumentRevision{document_id: id, blocks: [%{role: :title, block_id: title} | _]},
         title,
         source
       ),
       do: source in [:direct, :manual]

  defp valid_parent?(_document, _parent, _title, _source), do: false

  defp invalid_snapshot,
    do: {:error, {:validation_error, %{blocks: ["invalid revision snapshot"]}}}

  defp bind_for_append(repo, parent, blocks, actor_id, opts) do
    changed = changed_references(parent, blocks)
    prose = summary_prose(Keyword.get(opts, :change_summary))

    with :ok <- check_references(repo, changed, opts) do
      case Keyword.fetch(opts, :resolution_attachments) do
        {:ok, snapshot} -> Guard.bind_resolution_and_check(repo, changed, actor_id, snapshot)
        :error -> Guard.bind_and_check(repo, changed, prose)
      end
    end
  end

  defp summary_prose(nil), do: []
  defp summary_prose(summary), do: [summary]

  defp check_references(repo, changed, opts) do
    case Keyword.fetch(opts, :reference_check) do
      {:ok, check} -> check.(repo, changed)
      :error -> :ok
    end
  end

  defp stage_index(repo, %Document{is_native: false}, revision, opts) do
    if Keyword.get(opts, :index, true), do: ChunkIndex.stage(repo, revision), else: :ok
  end

  defp stage_index(repo, _document, revision, _opts), do: ChunkIndex.stage(repo, revision)

  @doc false
  def changed_references(parent, [_title | body]) do
    before = if parent, do: Map.new(parent.blocks, &{&1.block_id, &1.content}), else: %{}

    for %{block_id: id, content: content} <- body, Map.get(before, id) != content do
      {Map.get(before, id), content}
    end
  end

  defp mark_parent_superseded(repo, document, nil) do
    if repo.exists?(from r in DocumentRevision, where: r.document_id == ^document.id) do
      {:error, {:stale_document, %{}}}
    else
      :ok
    end
  end

  defp mark_parent_superseded(repo, document, %DocumentRevision{id: id}) do
    case repo.update_all(
           from(r in DocumentRevision,
             where: r.document_id == ^document.id and r.id == ^id and r.is_latest
           ),
           set: [is_latest: false]
         ) do
      {1, _} -> :ok
      {0, _} -> {:error, {:stale_document, %{}}}
    end
  end

  defp insert_revision(repo, document, parent, actor_id, blocks, opts) do
    id = if parent, do: next_id(parent.id), else: UUIDv7.generate()

    snapshots =
      blocks
      |> Enum.with_index()
      |> Enum.map(fn {block, position} ->
        struct(DocumentBlock, Map.put(block, :position, position))
      end)

    %DocumentRevision{
      id: id,
      document_id: document.id,
      parent_id: parent && parent.id,
      creator_id: actor_id,
      change_summary: Keyword.get(opts, :change_summary)
    }
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.put_assoc(:blocks, snapshots)
    |> repo.insert()
  end

  defp next_id(parent_id) do
    UUIDv7.generate(max(System.system_time(:millisecond), UUIDv7.timestamp(parent_id) + 1))
  end

  defp index_links(
         repo,
         %Document{is_native: true},
         %DocumentRevision{blocks: [_title | body]} = revision
       ),
       do: Links.sync_document(repo, %{revision | blocks: body})

  defp index_links(_repo, _document, _revision), do: :ok

  defp record_event(repo, document, revision, source) do
    event = %RevisionEvent{
      revision_id: revision.id,
      document_id: revision.document_id,
      parent_revision_id: revision.parent_id,
      creator_id: revision.creator_id,
      source: source,
      inserted_at: revision.inserted_at
    }

    with {:ok, _} <- repo.insert(event), do: project_event(document, event)
  end

  defp project_event(%Document{is_native: true, requirement_id: nil}, event) do
    type = if event.source == :create, do: "document.created", else: "document.updated"

    payload = %{
      "document_id" => event.document_id,
      "revision_id" => event.revision_id,
      "parent_revision_id" => event.parent_revision_id,
      "creator_id" => event.creator_id,
      "source" => Atom.to_string(event.source)
    }

    case EventBus.record_document(type, payload) do
      :ok -> :ok
      {:error, _} -> {:error, {:admission_unavailable, %{}}}
    end
  end

  defp project_event(_document, _event), do: :ok
end
