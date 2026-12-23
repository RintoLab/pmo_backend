defmodule RintoPMO.Requirements.Discussion do
  @moduledoc false

  import Ecto.Query

  alias RintoPMO.Annotations.{Anchor, Annotation, AnnotationReply}
  alias RintoPMO.Attachments.Dedicated
  alias RintoPMO.Documents.Document
  alias RintoPMO.References.{Guard, Web}
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Body, Lifecycle, Requirement}
  alias RintoPMO.Reviews.Authority

  @current "resource_template:rinto://requirement/{id}"
  @history "tool:requirement-get_revision"
  @list "tool:requirement-list_annotations"
  @create "tool:requirement-create_annotation"
  @reply "tool:requirement-reply_annotation"
  @download "tool:attachment_download_url"

  def list(caller, target, root_id \\ nil) do
    read(caller, target, @list, fn resolved, _auth -> list_notes(resolved, root_id) end)
  end

  defp list_notes(resolved, nil) do
    query = scoped(resolved) |> order_by([a], [a.inserted_at, a.id]) |> preload(:replies)
    {:ok, Enum.map(Repo.all(query), &note(&1, resolved.body_revision_id))}
  end

  defp list_notes(resolved, root_id) do
    with {:ok, root} <- root(Repo, resolved, root_id),
         do: {:ok, note(Repo.preload(root, :replies), resolved.body_revision_id)}
  end

  def create(caller, target, attrs) do
    mutate(caller, target, @create, fn repo, auth, req, d, resolved ->
      with :ok <- check_fields(attrs, ~w(content block_id selection)),
           {:ok, anchor} <-
             Anchor.resolve(
               repo,
               d,
               Map.put(attrs, "revision_id", physical_revision_id(resolved))
             ),
           {:ok, normalized} <- prose(attrs),
           {:ok, root} <- insert_root(repo, auth, d, anchor, normalized),
           :ok <- bind(repo, auth, req, resolved, root.id, nil, root.content) do
        {:ok, {:changed, note(%{root | replies: []}, resolved.body_revision_id)}}
      end
    end)
  end

  def reply(caller, target, root_id, attrs) do
    mutate(caller, target, @reply, fn repo, auth, req, _d, resolved ->
      with :ok <- check_fields(attrs, ["content"]),
           {:ok, root} <- root(repo, resolved, root_id),
           :ok <- open(root),
           {:ok, normalized} <- prose(attrs),
           {:ok, reply} <- insert_reply(repo, auth, root, normalized),
           :ok <- bind(repo, auth, req, resolved, root.id, reply.id, reply.content) do
        {:ok, {:changed, reply_view(reply, root.id, resolved.body_revision_id)}}
      end
    end)
  end

  def check_attachment_upload(repo, auth, %Requirement{} = req, revision_id, root_id \\ nil) do
    with :ok <- Lifecycle.writable(req),
         {:ok, resolved} <- version(repo, auth, req, revision_id),
         do: check_reply_target(repo, resolved, root_id)
  end

  defp check_reply_target(_repo, _resolved, nil), do: :ok

  defp check_reply_target(repo, resolved, root_id) do
    with {:ok, root} <- root(repo, resolved, root_id), do: open(root)
  end

  def confirm({:web, _, _} = caller, target, root_id, ended?) when is_boolean(ended?) do
    mutate(caller, target, @list, fn repo, _auth, _req, _d, resolved ->
      change_confirmation(repo, resolved, root_id, ended?)
    end)
  end

  def confirm(_caller, _target, _root_id, ended?) when is_boolean(ended?),
    do: {:error, :forbidden}

  defp change_confirmation(repo, resolved, root_id, ended?) do
    with {:ok, root} <- root(repo, resolved, root_id),
         changes =
           if(ended?,
             do: Annotation.confirm_changeset(root),
             else: Annotation.unconfirm_changeset(root)
           ),
         {:ok, root} <- repo.update(changes) do
      outcome = if Ecto.Changeset.changed?(changes, :confirmed_at), do: :changed, else: :unchanged
      {:ok, {outcome, note(repo.preload(root, :replies), resolved.body_revision_id)}}
    end
  end

  def locate(caller, target, root_id, reply_id, key) do
    result =
      read(caller, target, @download, fn resolved, auth ->
        with {:ok, root, reply} <- normalize_location_ids(root_id, reply_id),
             :ok <- location_permission(auth, root) do
          location = %{location(resolved) | annotation_id: root, reply_id: reply}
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

  defp read(caller, {requirement_id, revision_id} = target, action, operation) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, action),
         :ok <- check_read_access(auth),
         {:ok, req} <- fetch_requirement(Repo, requirement_id),
         {:ok, resolved} <- version(Repo, auth, req, revision_id),
         {:ok, value} <- operation.(resolved, auth),
         :ok <- authorize_again(caller, target, action) do
      {:ok, value}
    end
  end

  defp authorize_again(caller, {requirement_id, revision_id}, action) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, action),
         :ok <- check_read_access(auth),
         {:ok, now} <- fetch_requirement(Repo, requirement_id),
         {:ok, _} <- version(Repo, auth, now, revision_id),
         do: :ok
  end

  defp mutate(caller, {requirement_id, revision_id}, action, operation) do
    Authority.write(caller, action, fn repo, auth ->
      with :ok <- check_read_access(auth),
           :ok <- Lifecycle.lock_tree(),
           {:ok, locked} <- fetch_requirement(repo, requirement_id, :lock),
           :ok <- Lifecycle.writable(locked),
           {:ok, resolved} <- version(repo, auth, locked, revision_id),
           {:ok, d} <- lock_dedicated_document(repo, resolved.document_id),
           {:ok, resolved} <- version(repo, auth, locked, revision_id),
           :ok <- Authority.need(auth, action),
           {:ok, {outcome, value}} <- operation.(repo, auth, locked, d, resolved) do
        {:ok, {outcome, value, &visible_receipt?(&1, requirement_id, resolved.body_revision_id)}}
      end
    end)
    |> Guard.unwrap_error()
  end

  defp visible_receipt?(auth, requirement_id, body_revision_id) do
    with {:ok, req} <- fetch_requirement(Repo, requirement_id),
         {:ok, resolved} <- Body.resolve(Repo, req, {:revision, body_revision_id}),
         true <- resolved.content_source == :dedicated do
      read_version?(auth, resolved.current?)
    else
      _ -> false
    end
  end

  defp fetch_requirement(repo, id, lock \\ :none) do
    with {:ok, id} <- cast_uuid(id) do
      query = from r in Requirement, where: r.id == ^id
      query = if lock == :lock, do: lock(query, "FOR UPDATE"), else: query

      case repo.one(query) do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end
  end

  defp lock_dedicated_document(repo, document_id) do
    query =
      from d in Document,
        where: d.id == ^document_id and not d.is_native and d.content_format == :blocks_v2,
        lock: "FOR UPDATE"

    case repo.one(query) do
      %Document{} = d -> {:ok, d}
      nil -> {:error, :content_integrity_error}
    end
  end

  defp version(repo, auth, %Requirement{} = req, revision_id) do
    with :ok <- check_read_access(auth),
         {:ok, rid} <- cast_uuid(revision_id),
         {:ok, resolved} <- Body.resolve(repo, req, {:revision, rid}),
         true <- read_version?(auth, resolved.current?) or {:error, :not_found},
         true <- resolved.content_source == :dedicated or {:error, :legacy_content_not_connected},
         true <- valid_dedicated_target?(resolved) or {:error, :content_integrity_error} do
      {:ok, resolved}
    end
  end

  defp valid_dedicated_target?(resolved) do
    is_binary(resolved.document_id) and is_binary(resolved.body_revision_id) and
      is_binary(physical_revision_id(resolved))
  end

  defp check_read_access(auth) do
    if read_version?(auth, true), do: :ok, else: {:error, :forbidden}
  end

  defp read_version?(auth, current?),
    do: Authority.allowed?(auth, @history) or (current? and Authority.allowed?(auth, @current))

  defp origin_read?(auth, head, origin) do
    read_version?(auth, origin.revision_id == head) and
      (is_nil(origin.annotation_id) or Authority.allowed?(auth, @list))
  end

  defp physical_revision_id(%{document_revision_id: rev_id}) when is_binary(rev_id), do: rev_id

  defp physical_revision_id(%{blocks: [%{revision_id: rev_id} | _]}) when is_binary(rev_id),
    do: rev_id

  defp physical_revision_id(%{body_revision_id: rev_id}), do: rev_id

  defp location(resolved) do
    %{
      document_id: resolved.document_id,
      revision_id: physical_revision_id(resolved),
      annotation_id: nil,
      reply_id: nil
    }
  end

  defp scoped(resolved) do
    physical_rev_id = physical_revision_id(resolved)

    from a in Annotation,
      where:
        a.document_id == ^resolved.document_id and
          a.revision_id == ^physical_rev_id
  end

  defp root(repo, resolved, id) do
    with {:ok, id} <- cast_uuid(id),
         %Annotation{} = row <- repo.get(scoped(resolved), id) do
      {:ok, row}
    else
      _ -> {:error, :not_found}
    end
  end

  defp open(%{confirmed_at: nil}), do: :ok
  defp open(_), do: {:error, :requirement_discussion_closed}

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

  defp bind(repo, auth, req, resolved, root, reply, text) do
    location = %{location(resolved) | annotation_id: root, reply_id: reply}

    with {:ok, current} <- Body.resolve(repo, req, :current) do
      head = physical_revision_id(current)

      Dedicated.bind(
        repo,
        location,
        [text],
        auth.actor_id,
        &origin_read?(auth, head, &1)
      )
    end
  end

  defp normalize_location_ids(nil, nil), do: {:ok, nil, nil}

  defp normalize_location_ids(root_id, nil) do
    with {:ok, root} <- cast_uuid(root_id), do: {:ok, root, nil}
  end

  defp normalize_location_ids(root_id, reply_id)
       when not is_nil(root_id) and not is_nil(reply_id) do
    with {:ok, root} <- cast_uuid(root_id),
         {:ok, reply} <- cast_uuid(reply_id) do
      {:ok, root, reply}
    end
  end

  defp normalize_location_ids(nil, _reply_id), do: {:error, :not_found}

  defp cast_uuid(id) when is_binary(id) and byte_size(id) == 36 do
    case UUIDv7.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp cast_uuid(_), do: {:error, :not_found}

  defp check_fields(attrs, keys) when is_map(attrs) do
    if Enum.all?(Map.keys(attrs), &(&1 in keys)),
      do: :ok,
      else: {:error, {:validation_error, %{annotation: ["unknown field"]}}}
  end

  defp check_fields(_attrs, _keys),
    do: {:error, {:validation_error, %{annotation: ["must be an object"]}}}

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

  defp note(root, body_revision_id) do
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
      body_revision_id: body_revision_id,
      replies: Enum.map(root.replies, &reply_view(&1, root.id, body_revision_id))
    })
  end

  defp reply_view(reply, root_id, body_revision_id) do
    reply
    |> Map.take([:actor_id, :inserted_at, :position, :content])
    |> Map.merge(%{
      reply_id: reply.id,
      annotation_id: root_id,
      body_revision_id: body_revision_id
    })
  end
end
