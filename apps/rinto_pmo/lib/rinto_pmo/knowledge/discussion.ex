defmodule RintoPMO.Knowledge.Discussion do
  @moduledoc false

  import Ecto.Query
  alias RintoPMO.Annotations.{Anchor, Annotation, AnnotationReply}
  alias RintoPMO.Attachments.Dedicated
  alias RintoPMO.Documents.Document
  alias RintoPMO.Knowledge.{Content, Fact, RevisionReads}
  alias RintoPMO.References.{Guard, Web}
  alias RintoPMO.Repo
  alias RintoPMO.Reviews.Authority

  def list(caller, target, root_id \\ nil) do
    read(caller, target, "list_annotations", fn _auth, version ->
      notes(version, root_id, revision_id(target))
    end)
  end

  defp notes(version, nil, rid) do
    query = from a in root_query(version), order_by: [a.inserted_at, a.id], preload: :replies
    {:ok, Enum.map(Repo.all(query), &note(&1, rid))}
  end

  defp notes(version, id, rid) do
    with {:ok, root} <- root(Repo, version, id),
         do: {:ok, note(Repo.preload(root, :replies), rid)}
  end

  def create(caller, target, attrs) do
    mutate(caller, target, "create_annotation", fn repo, auth, doc, version ->
      with {:ok, content} <- prose(attrs, ~w(content block_id selection)),
           {:ok, anchor} <- Anchor.resolve(repo, doc, Map.put(attrs, "revision_id", version.id)),
           {:ok, root} <- insert_root(repo, auth.actor_id, doc, anchor, content),
           :ok <- bind(repo, auth, target, version, root.id, nil, content) do
        {:ok, {:changed, note(%{root | replies: []}, revision_id(target))}}
      end
    end)
  end

  def reply(caller, target, root_id, attrs) do
    mutate(caller, target, "reply_annotation", fn repo, auth, _doc, version ->
      with {:ok, content} <- prose(attrs, ["content"]),
           {:ok, root} <- root(repo, version, root_id),
           :ok <- open(root),
           {:ok, reply} <- insert_reply(repo, auth.actor_id, root, content),
           :ok <- bind(repo, auth, target, version, root.id, reply.id, content) do
        {:ok, {:changed, reply_view(reply, revision_id(target))}}
      end
    end)
  end

  def close({:web, _, _} = caller, target, root_id, closed) when is_boolean(closed) do
    mutate(caller, target, "list_annotations", fn repo, _auth, _doc, version ->
      with {:ok, root} <- root(repo, version, root_id),
           do: change_status(repo, root, closed, revision_id(target))
    end)
  end

  def close(_, _, _, _), do: {:error, :forbidden}

  defp change_status(repo, root, closed, rid) do
    changes =
      if closed,
        do: Annotation.confirm_changeset(root),
        else: Annotation.unconfirm_changeset(root)

    with {:ok, saved} <- repo.update(changes) do
      outcome = if Ecto.Changeset.changed?(changes, :confirmed_at), do: :changed, else: :unchanged
      {:ok, {outcome, note(repo.preload(saved, :replies), rid)}}
    end
  end

  def locate(caller, target, root, reply_id, key) do
    read_attachment(caller, target, root, reply_id, key, &{:ok, &1})
  end

  def download(caller, target, root, reply_id, key) do
    read_attachment(caller, target, root, reply_id, key, fn file ->
      with {:ok, bytes} <- Dedicated.read(file), do: {:ok, file, bytes}
    end)
  end

  defp read_attachment(caller, {type, _, _} = target, root_id, reply_id, key, project) do
    with :ok <- attachment_permission(caller, type, root_id),
         {:ok, _record, physical} <- snapshot(target),
         {:ok, location} <- location(physical, root_id, reply_id),
         {:ok, file} <- Dedicated.locate(Repo, location, key),
         result = project.(file),
         :ok <- attachment_permission(caller, type, root_id) do
      result
    end
  end

  defp attachment_permission(caller, type, root) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- Content.grant(auth, type),
         :ok <- Authority.need(auth, "tool:attachment_download_url"),
         do: location_permission(auth, type, root)
  end

  defp location_permission(_auth, _, nil), do: :ok

  defp location_permission(auth, type, _),
    do: Authority.need(auth, "tool:#{type}-list_annotations")

  defp location(version, nil, nil), do: {:ok, Content.location(version)}
  defp location(_version, nil, _reply), do: {:error, :not_found}

  defp location(version, root_id, reply_id) do
    with {:ok, root} <- root(Repo, version, root_id),
         {:ok, reply} <- reply_location(root, reply_id) do
      {:ok, %{Content.location(version) | annotation_id: root.id, reply_id: reply}}
    end
  end

  defp reply_location(_root, nil), do: {:ok, nil}

  defp reply_location(root, reply_id) do
    with {:ok, id} <- UUIDv7.cast(reply_id),
         %AnnotationReply{} <- Repo.get_by(AnnotationReply, annotation_id: root.id, id: id) do
      {:ok, id}
    else
      _ -> {:error, :not_found}
    end
  end

  defp read(caller, {type, _, _} = target, action, projection) do
    RevisionReads.authorized(caller, type, fn ->
      with {:ok, auth} <- Authority.read(caller),
           :ok <- Authority.need(auth, key(type, action)),
           {:ok, _record, physical} <- snapshot(target),
           {:ok, result} <- projection.(auth, physical),
           {:ok, latest} <- Authority.read(caller),
           :ok <- Authority.need(latest, key(type, action)) do
        {:ok, result}
      end
    end)
  end

  defp mutate(caller, {type, _, _} = target, action, write) do
    Authority.write(caller, key(type, action), fn repo, auth ->
      with :ok <- Content.grant(auth, type),
           {:ok, doc, physical} <- locked_snapshot(repo, target),
           {:ok, {outcome, receipt}} <- write.(repo, auth, doc, physical) do
        {:ok, {outcome, receipt, &(Content.grant(&1, type) == :ok)}}
      end
    end)
    |> Guard.unwrap_error()
  end

  defp locked_snapshot(repo, {type, id, rid}) do
    with {:ok, id} <- cast(id),
         %Fact{} = record <-
           repo.one(from f in Fact.of_type(type), where: f.id == ^id, lock: "FOR UPDATE"),
         :ok <- active(record),
         {:ok, version} <- physical(record, rid),
         %Document{} = doc <-
           repo.one(
             from d in Document,
               where: d.id == ^version.document_id and not d.is_native,
               lock: "FOR UPDATE"
           ) do
      {:ok, doc, version}
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp snapshot({type, id, rid}) do
    with {:ok, record} <- RevisionReads.record(type, id),
         {:ok, version} <- physical(record, rid),
         do: {:ok, record, version}
  end

  defp physical(record, rid) do
    with {:ok, _, snapshot} <- RevisionReads.exact(record, rid) do
      if snapshot.physical,
        do: {:ok, snapshot.physical},
        else: {:error, :legacy_content_not_connected}
    end
  end

  defp active(%{archived_at: nil}), do: :ok
  defp active(%{type: :fact}), do: {:error, :fact_archived}
  defp active(%{type: :habit}), do: {:error, :habit_archived}

  defp root_query(version),
    do:
      from(a in Annotation,
        where: a.document_id == ^version.document_id and a.revision_id == ^version.id
      )

  defp root(repo, version, id) do
    with {:ok, id} <- cast(id),
         %Annotation{} = row <- repo.get(root_query(version), id),
         do: {:ok, row},
         else: (_ -> {:error, :not_found})
  end

  defp open(%{confirmed_at: nil}), do: :ok
  defp open(_), do: {:error, :knowledge_discussion_closed}

  defp cast(value) when is_binary(value) and byte_size(value) == 36 do
    case UUIDv7.cast(value) do
      {:ok, id} -> {:ok, id}
      _ -> {:error, :not_found}
    end
  end

  defp cast(_), do: {:error, :not_found}

  defp prose(%{"content" => content} = attrs, fields) when is_binary(content) do
    cond do
      Map.keys(attrs) -- fields != [] ->
        {:error, {:validation_error, %{comment: ["contains unexpected fields"]}}}

      not String.valid?(content) or :binary.match(content, <<0>>) != :nomatch ->
        invalid_content()

      true ->
        case Web.normalize(content) do
          ^content -> {:ok, content}
          canonical -> {:error, {:content_preview_required, %{content: canonical}}}
        end
    end
  end

  defp prose(_, _), do: invalid_content()

  defp invalid_content,
    do: {:error, {:validation_error, %{content: ["must be UTF-8 text without NUL"]}}}

  defp insert_root(repo, actor, doc, anchor, content) do
    %Annotation{revision_id: anchor.revision_id, selection: anchor.selection}
    |> Annotation.changeset(%{
      document_id: doc.id,
      actor_id: actor,
      block_id: anchor.block_id,
      block_text: anchor.block_text,
      selected_text: anchor.selected_text,
      content: content
    })
    |> repo.insert()
  end

  defp insert_reply(repo, actor, root, content) do
    last =
      repo.one(
        from r in AnnotationReply, where: r.annotation_id == ^root.id, select: max(r.position)
      )

    %AnnotationReply{}
    |> AnnotationReply.changeset(%{
      annotation_id: root.id,
      actor_id: actor,
      content: content,
      position: (last || -1) + 1
    })
    |> repo.insert()
  end

  defp bind(repo, auth, {type, _, _}, version, root, reply, content) do
    location = %{Content.location(version) | annotation_id: root, reply_id: reply}

    Dedicated.bind(
      repo,
      location,
      [content],
      auth.actor_id,
      &Content.origin_read?(auth, type, &1)
    )
  end

  defp note(root, rid) do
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
      revision_id: rid,
      replies: Enum.map(root.replies, &reply_view(&1, rid))
    })
  end

  defp reply_view(reply, rid) do
    reply
    |> Map.take([:actor_id, :inserted_at, :position, :content, :annotation_id])
    |> Map.merge(%{reply_id: reply.id, revision_id: rid})
  end

  defp key(type, action), do: "tool:#{type}-#{action}"
  defp revision_id({_, _, rid}), do: rid
end
