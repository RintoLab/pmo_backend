defmodule RintoPMO.Reviews.Discussion do
  @moduledoc false

  import Ecto.Query

  alias RintoPMO.Annotations.{Anchor, Annotation, AnnotationReply}
  alias RintoPMO.Attachments.Dedicated
  alias RintoPMO.Documents.Document
  alias RintoPMO.References.{Guard, Web}
  alias RintoPMO.Repo
  alias RintoPMO.Reviews.{Authority, Content, DocumentRevision, DraftBook}

  @list "tool:draft_book-list_annotations"
  @create "tool:draft_book-create_annotation"
  @reply "tool:draft_book-reply_annotation"
  @download "tool:attachment_download_url"

  def list(caller, target, root_id \\ nil) do
    read(caller, target, @list, fn revision, _auth -> list_notes(revision, root_id) end)
  end

  defp list_notes(revision, nil) do
    query = scoped(revision) |> order_by([a], [a.inserted_at, a.id]) |> preload(:replies)
    {:ok, Enum.map(Repo.all(query), &note(&1, revision.id))}
  end

  defp list_notes(revision, root_id) do
    with {:ok, root} <- root(Repo, revision, root_id),
         do: {:ok, note(Repo.preload(root, :replies), revision.id)}
  end

  def create(caller, target, attrs) do
    mutate(caller, target, @create, fn repo, auth, item, d, revision ->
      with :ok <- check_fields(attrs, ~w(content block_id selection)),
           {:ok, anchor} <-
             Anchor.resolve(repo, d, Map.put(attrs, "revision_id", revision.document_revision_id)),
           {:ok, normalized} <- prose(attrs),
           {:ok, root} <- insert_root(repo, auth, d, anchor, normalized),
           :ok <- bind(repo, auth, item, revision, root.id, nil, root.content) do
        {:ok, {:changed, note(%{root | replies: []}, revision.id)}}
      end
    end)
  end

  def reply(caller, target, root_id, attrs) do
    mutate(caller, target, @reply, fn repo, auth, item, _d, revision ->
      with :ok <- check_fields(attrs, ["content"]),
           {:ok, root} <- root(repo, revision, root_id),
           :ok <- open(root),
           {:ok, normalized} <- prose(attrs),
           {:ok, reply} <- insert_reply(repo, auth, root, normalized),
           :ok <- bind(repo, auth, item, revision, root.id, reply.id, reply.content) do
        {:ok, {:changed, reply_view(reply, root.id, revision.id)}}
      end
    end)
  end

  def check_attachment_upload(repo, auth, item, revision_id, root_id) do
    with {:ok, revision} <- version(repo, auth, item, revision_id),
         do: check_reply_target(repo, revision, root_id)
  end

  defp check_reply_target(_repo, _revision, nil), do: :ok

  defp check_reply_target(repo, revision, root_id) do
    with {:ok, root} <- root(repo, revision, root_id), do: open(root)
  end

  def confirm({:web, _, _} = caller, target, root_id, ended?) do
    mutate(caller, target, @list, fn repo, _auth, _item, _d, revision ->
      change_confirmation(repo, revision, root_id, ended?)
    end)
  end

  defp change_confirmation(repo, revision, root_id, ended?) do
    with {:ok, root} <- root(repo, revision, root_id),
         changes =
           if(ended?,
             do: Annotation.confirm_changeset(root),
             else: Annotation.unconfirm_changeset(root)
           ),
         {:ok, root} <- repo.update(changes) do
      outcome = if Ecto.Changeset.changed?(changes, :confirmed_at), do: :changed, else: :unchanged
      {:ok, {outcome, note(repo.preload(root, :replies), revision.id)}}
    end
  end

  def locate(caller, target, root_id, reply_id, key) do
    result =
      read(caller, target, @download, fn revision, auth ->
        with :ok <- location_permission(auth, root_id) do
          location = %{DraftBook.location(revision) | annotation_id: root_id, reply_id: reply_id}
          Dedicated.locate(Repo, location, key)
        end
      end)

    with {:ok, row} <- result,
         {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, @download),
         :ok <- location_permission(auth, root_id),
         do: {:ok, row}
  end

  def download(caller, target, root_id, reply_id, key) do
    with {:ok, row} <- locate(caller, target, root_id, reply_id, key),
         {:ok, bytes} <- Dedicated.read(row),
         {:ok, ^row} <- locate(caller, target, root_id, reply_id, key),
         do: {:ok, row, bytes}
  end

  defp location_permission(_auth, nil), do: :ok
  defp location_permission(auth, _root), do: Authority.need(auth, @list)

  defp read(caller, {book, item, version} = target, action, operation) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, action),
         {:ok, item} <- DraftBook.fetch_item(Repo, book, item),
         {:ok, revision} <- version(Repo, auth, item, version),
         {:ok, value} <- operation.(revision, auth),
         :ok <- authorize_again(caller, target, action) do
      {:ok, value}
    end
  end

  defp authorize_again(caller, {book, item, version}, action) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, action),
         {:ok, now} <- DraftBook.fetch_item(Repo, book, item),
         {:ok, _} <- version(Repo, auth, now, version),
         do: :ok
  end

  defp mutate(caller, {book, item, version}, action, operation) do
    Authority.write(caller, action, fn repo, auth ->
      with {:ok, _} <- DraftBook.lock_book(repo, book),
           {:ok, locked} <- DraftBook.fetch_item(repo, book, item, :lock),
           {:ok, revision} <- version(repo, auth, locked, version),
           d <-
             repo.one!(from d in Document, where: d.id == ^locked.document_id, lock: "FOR UPDATE"),
           {:ok, {outcome, value}} <- operation.(repo, auth, locked, d, revision) do
        {:ok, {outcome, value, &visible_receipt?(&1, book, item, revision.version)}}
      end
    end)
    |> Guard.unwrap_error()
  end

  defp visible_receipt?(auth, book, item, version) do
    case DraftBook.fetch_item(Repo, book, item) do
      {:ok, now} -> DraftBook.read_version?(auth, now.version == version)
      _ -> false
    end
  end

  defp version(repo, auth, item, id) do
    with true <- DraftBook.read_version?(auth, true) or {:error, :forbidden},
         %DocumentRevision{} = revision <-
           repo.get_by(DocumentRevision, document_id: item.id, id: id),
         true <-
           DraftBook.read_version?(auth, revision.version == item.version) or {:error, :not_found},
         true <- item.content_source == :dedicated or {:error, :draft_book_discussion_unsupported} do
      Content.project(repo, item, revision)
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp scoped(revision) do
    from a in Annotation,
      where:
        a.document_id == ^revision.content_document_id and
          a.revision_id == ^revision.document_revision_id
  end

  defp root(repo, revision, id) do
    case repo.get(scoped(revision), id) do
      nil -> {:error, :not_found}
      row -> {:ok, row}
    end
  end

  defp open(%{confirmed_at: nil}), do: :ok
  defp open(_), do: {:error, :draft_book_discussion_closed}

  defp insert_root(repo, auth, d, anchor, attrs) do
    %Annotation{revision_id: anchor.revision_id, selection: anchor.selection}
    |> Annotation.changeset(%{
      document_id: d.id,
      actor_id: auth.actor_id,
      block_id: anchor.block_id,
      block_text: anchor.block_text,
      selected_text: anchor.selected_text,
      content: attrs["content"]
    })
    |> repo.insert()
  end

  defp insert_reply(repo, auth, root, attrs) do
    last =
      repo.one(
        from r in AnnotationReply, where: r.annotation_id == ^root.id, select: max(r.position)
      )

    %AnnotationReply{}
    |> AnnotationReply.changeset(%{
      annotation_id: root.id,
      actor_id: auth.actor_id,
      content: attrs["content"],
      position: (last || -1) + 1
    })
    |> repo.insert()
  end

  defp bind(repo, auth, item, version, root, reply, text) do
    location = %{DraftBook.location(version) | annotation_id: root, reply_id: reply}

    with {:ok, current} <- Content.resolve(repo, item, :current) do
      Dedicated.bind(
        repo,
        location,
        [text],
        auth.actor_id,
        &DraftBook.origin_read?(auth, current.document_revision_id, &1)
      )
    end
  end

  defp check_fields(attrs, keys) do
    if Enum.all?(Map.keys(attrs), &(&1 in keys)),
      do: :ok,
      else: {:error, {:validation_error, %{annotation: ["unknown field"]}}}
  end

  defp prose(%{"content" => content} = attrs) when is_binary(content) do
    if String.valid?(content) and :binary.match(content, <<0>>) == :nomatch do
      case Web.normalize(content) do
        ^content -> {:ok, attrs}
        normalized -> {:error, {:content_preview_required, %{content: normalized}}}
      end
    else
      {:error, {:validation_error, %{content: ["must be UTF-8 text without NUL"]}}}
    end
  end

  defp prose(attrs), do: {:ok, attrs}

  defp note(root, revision) do
    root
    |> Map.take([
      :actor_id,
      :inserted_at,
      :content,
      :block_id,
      :selection,
      :selected_text,
      :confirmed_at
    ])
    |> Map.merge(%{
      annotation_id: root.id,
      revision_id: revision,
      replies: Enum.map(root.replies, &reply_view(&1, root.id, revision))
    })
  end

  defp reply_view(reply, root, revision) do
    reply
    |> Map.take([:actor_id, :inserted_at, :position, :content])
    |> Map.merge(%{reply_id: reply.id, annotation_id: root, revision_id: revision})
  end
end
