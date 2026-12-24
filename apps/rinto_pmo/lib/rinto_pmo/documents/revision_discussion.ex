defmodule RintoPMO.Documents.RevisionDiscussion do
  @moduledoc false

  import Ecto.Query

  alias Ecto.Changeset
  alias RintoPMO.{Attachments, Links, References, Repo}
  alias RintoPMO.Annotations.{Anchor, Annotation, AnnotationReply}
  alias RintoPMO.Attachments.{Attachment, Dedicated, Key}
  alias RintoPMO.Documents.{DocumentRevision, OwnerPolicy}
  alias RintoPMO.References.{Guard, Web}

  @spec read_revision(term(), binary(), binary()) ::
          {:ok, %{document: RintoPMO.Documents.Document.t(), revision: DocumentRevision.t()}}
          | {:error, atom()}
  def read_revision(caller, document_id, revision_id) do
    with {:ok, ctx} <-
           OwnerPolicy.authorize_read(caller, document_id, revision_id, :read_revision),
         :ok <- OwnerPolicy.recheck_read(caller, document_id, revision_id, :read_revision) do
      {:ok, %{document: ctx.owner.document, revision: ctx.revision}}
    end
  end

  @spec list_annotations(term(), binary(), binary(), map()) ::
          {:ok, [Annotation.t()]} | {:error, atom()}
  def list_annotations(caller, document_id, revision_id, filter \\ %{}) when is_map(filter) do
    with {:ok, ctx} <-
           OwnerPolicy.authorize_read(caller, document_id, revision_id, :list_annotations),
         annotations = fetch_annotations(ctx.owner.document.id, ctx.revision.id, filter),
         :ok <- OwnerPolicy.recheck_read(caller, document_id, revision_id, :list_annotations) do
      {:ok, annotations}
    end
  end

  @spec get_annotation(term(), binary(), binary(), binary()) ::
          {:ok, Annotation.t()} | {:error, atom()}
  def get_annotation(caller, document_id, revision_id, annotation_id) do
    with {:ok, ctx} <-
           OwnerPolicy.authorize_read(caller, document_id, revision_id, :get_annotation),
         {:ok, annotation} <-
           fetch_annotation(Repo, ctx.owner.document.id, ctx.revision.id, annotation_id),
         :ok <- OwnerPolicy.recheck_read(caller, document_id, revision_id, :get_annotation) do
      {:ok, Repo.preload(annotation, replies: ordered_replies_query())}
    end
  end

  @spec create_annotation(term(), binary(), binary(), map(), keyword()) ::
          {:ok, Annotation.t() | :committed} | {:error, term()} | {:error, atom(), map()}
  def create_annotation(caller, document_id, revision_id, attrs, opts \\ []) when is_map(attrs) do
    OwnerPolicy.transact_write(
      caller,
      document_id,
      revision_id,
      :create_annotation,
      fn repo, ctx ->
        with :ok <- check_fields(attrs, ~w(content block_id selection)),
             {:ok, normalized} <- normalize_prose(attrs),
             {:ok, anchor} <-
               Anchor.resolve(
                 repo,
                 ctx.owner.document,
                 Map.put(normalized, "revision_id", ctx.revision.id)
               ),
             {:ok, root} <-
               insert_root(repo, ctx.auth.actor_id, ctx.owner.document, anchor, normalized),
             :ok <- bind_created(repo, ctx, root, nil, nil, root.content) do
          {:ok, {:changed, %{root | replies: []}}}
        end
      end,
      opts
    )
  end

  @spec update_annotation(term(), binary(), binary(), binary(), map(), keyword()) ::
          {:ok, Annotation.t() | :committed} | {:error, term()} | {:error, atom(), map()}
  def update_annotation(caller, document_id, revision_id, annotation_id, attrs, opts \\ [])
      when is_map(attrs) do
    OwnerPolicy.transact_write(
      caller,
      document_id,
      revision_id,
      :update_annotation,
      fn repo, ctx ->
        with :ok <- check_fields(attrs, ["content"]),
             {:ok, root} <-
               fetch_annotation(
                 repo,
                 ctx.owner.document.id,
                 ctx.revision.id,
                 annotation_id,
                 :lock
               ),
             {:ok, normalized} <- normalize_prose(attrs),
             changes = Annotation.update_changeset(root, %{"content" => normalized["content"]}),
             {:ok, updated} <- repo.update(changes),
             :ok <- rebind_updated(repo, ctx, updated, nil, root.content, updated.content) do
          outcome = if Changeset.changed?(changes, :content), do: :changed, else: :unchanged
          {:ok, {outcome, repo.preload(updated, replies: ordered_replies_query())}}
        end
      end,
      opts
    )
  end

  @spec delete_annotation(term(), binary(), binary(), binary(), keyword()) ::
          {:ok, :deleted} | {:error, term()} | {:error, atom(), map()}
  def delete_annotation(caller, document_id, revision_id, annotation_id, opts \\ []) do
    OwnerPolicy.transact_write(
      caller,
      document_id,
      revision_id,
      :delete_annotation,
      fn repo, ctx ->
        with {:ok, root} <-
               fetch_annotation(
                 repo,
                 ctx.owner.document.id,
                 ctx.revision.id,
                 annotation_id,
                 :lock
               ) do
          if OwnerPolicy.native_kind?(ctx.owner.kind) do
            Links.purge_annotation(repo, root)
          else
            :ok =
              Dedicated.delete_location(repo, %{
                document_id: ctx.owner.document.id,
                revision_id: ctx.revision.id,
                annotation_id: root.id,
                reply_id: nil
              })
          end

          with {:ok, _} <- repo.delete(root) do
            {:ok, {:changed, :deleted}}
          end
        end
      end,
      opts
    )
  end

  @spec create_reply(term(), binary(), binary(), binary(), map(), keyword()) ::
          {:ok, AnnotationReply.t() | :committed} | {:error, term()} | {:error, atom(), map()}
  def create_reply(caller, document_id, revision_id, annotation_id, attrs, opts \\ [])
      when is_map(attrs) do
    OwnerPolicy.transact_write(
      caller,
      document_id,
      revision_id,
      :create_reply,
      fn repo, ctx ->
        with :ok <- check_fields(attrs, ["content"]),
             {:ok, root} <-
               fetch_annotation(
                 repo,
                 ctx.owner.document.id,
                 ctx.revision.id,
                 annotation_id,
                 :lock
               ),
             {:ok, normalized} <- normalize_prose(attrs),
             {:ok, reply} <- insert_reply(repo, ctx.auth.actor_id, root, normalized),
             :ok <- bind_created(repo, ctx, root, reply, nil, reply.content) do
          {:ok, {:changed, reply}}
        end
      end,
      opts
    )
  end

  @spec update_reply(term(), binary(), binary(), binary(), binary(), map(), keyword()) ::
          {:ok, AnnotationReply.t() | :committed} | {:error, term()} | {:error, atom(), map()}
  def update_reply(caller, document_id, revision_id, annotation_id, reply_id, attrs, opts \\ [])
      when is_map(attrs) do
    OwnerPolicy.transact_write(
      caller,
      document_id,
      revision_id,
      :update_reply,
      fn repo, ctx ->
        with :ok <- check_fields(attrs, ["content"]),
             {:ok, root} <-
               fetch_annotation(
                 repo,
                 ctx.owner.document.id,
                 ctx.revision.id,
                 annotation_id,
                 :lock
               ),
             {:ok, reply} <- fetch_reply(repo, root.id, reply_id),
             {:ok, normalized} <- normalize_prose(attrs),
             changes =
               AnnotationReply.update_changeset(reply, %{"content" => normalized["content"]}),
             {:ok, updated} <- repo.update(changes),
             :ok <- rebind_updated(repo, ctx, root, updated, reply.content, updated.content) do
          outcome = if Changeset.changed?(changes, :content), do: :changed, else: :unchanged
          {:ok, {outcome, updated}}
        end
      end,
      opts
    )
  end

  @spec delete_reply(term(), binary(), binary(), binary(), binary(), keyword()) ::
          {:ok, :deleted} | {:error, term()} | {:error, atom(), map()}
  def delete_reply(caller, document_id, revision_id, annotation_id, reply_id, opts \\ []) do
    OwnerPolicy.transact_write(
      caller,
      document_id,
      revision_id,
      :delete_reply,
      fn repo, ctx ->
        with {:ok, root} <-
               fetch_annotation(
                 repo,
                 ctx.owner.document.id,
                 ctx.revision.id,
                 annotation_id,
                 :lock
               ),
             {:ok, reply} <- fetch_reply(repo, root.id, reply_id) do
          if OwnerPolicy.native_kind?(ctx.owner.kind) do
            Links.purge(repo, "annotation_reply", reply.id)
          else
            :ok =
              Dedicated.delete_location(repo, %{
                document_id: ctx.owner.document.id,
                revision_id: ctx.revision.id,
                annotation_id: root.id,
                reply_id: reply.id
              })
          end

          with {:ok, _} <- repo.delete(reply) do
            {:ok, {:changed, :deleted}}
          end
        end
      end,
      opts
    )
  end

  @spec confirm_annotation(term(), binary(), binary(), binary(), map(), keyword()) ::
          {:ok, Annotation.t() | :committed} | {:error, term()} | {:error, atom(), map()}
  def confirm_annotation(
        caller,
        document_id,
        revision_id,
        annotation_id,
        attrs \\ %{},
        opts \\ []
      )
      when is_map(attrs) do
    OwnerPolicy.transact_write(
      caller,
      document_id,
      revision_id,
      :confirm_annotation,
      fn repo, ctx ->
        with :ok <- check_fields(attrs, ["confirmed_by_revision_id"]),
             {:ok, root} <-
               fetch_annotation(
                 repo,
                 ctx.owner.document.id,
                 ctx.revision.id,
                 annotation_id,
                 :lock
               ),
             changes =
               root
               |> Annotation.confirm_changeset(attrs)
               |> check_confirmation_revision(repo, ctx.owner.document.id),
             {:ok, saved} <- repo.update(changes) do
          outcome =
            if Changeset.changed?(changes, :confirmed_at) or
                 Changeset.changed?(changes, :confirmed_by_revision_id),
               do: :changed,
               else: :unchanged

          {:ok, {outcome, repo.preload(saved, replies: ordered_replies_query())}}
        end
      end,
      opts
    )
  end

  @spec unconfirm_annotation(term(), binary(), binary(), binary(), keyword()) ::
          {:ok, Annotation.t() | :committed} | {:error, term()} | {:error, atom(), map()}
  def unconfirm_annotation(caller, document_id, revision_id, annotation_id, opts \\ []) do
    OwnerPolicy.transact_write(
      caller,
      document_id,
      revision_id,
      :unconfirm_annotation,
      fn repo, ctx ->
        with {:ok, root} <-
               fetch_annotation(
                 repo,
                 ctx.owner.document.id,
                 ctx.revision.id,
                 annotation_id,
                 :lock
               ),
             changes = Annotation.unconfirm_changeset(root),
             {:ok, saved} <- repo.update(changes) do
          outcome =
            if Changeset.changed?(changes, :confirmed_at) or
                 Changeset.changed?(changes, :confirmed_by_revision_id),
               do: :changed,
               else: :unchanged

          {:ok, {outcome, repo.preload(saved, replies: ordered_replies_query())}}
        end
      end,
      opts
    )
  end

  @spec prepare_upload(term(), binary(), binary(), map(), keyword()) ::
          {:ok, map()} | {:error, term()} | {:error, atom(), map()}
  def prepare_upload(caller, document_id, revision_id, attrs, opts \\ []) when is_map(attrs) do
    with {:ok, parsed} <- parse_upload_params(attrs) do
      OwnerPolicy.transact_write(
        caller,
        document_id,
        revision_id,
        :prepare_upload,
        fn repo, ctx ->
          with :ok <- verify_upload_target(repo, ctx, parsed.annotation_id, parsed.reply_id),
               {:ok, grant} <-
                 prepare_general_upload(%{
                   actor_id: ctx.auth.actor_id,
                   content_type: parsed.content_type,
                   filename: parsed.filename
                 }) do
            {:ok, {:changed, grant}}
          end
        end,
        opts
      )
    end
  end

  @spec locate_attachment(term(), binary(), binary(), binary() | nil, binary() | nil, binary()) ::
          {:ok, Attachment.t()} | {:error, atom()}
  def locate_attachment(caller, document_id, revision_id, annotation_id, reply_id, key) do
    action =
      if is_nil(annotation_id),
        do: :download_revision_attachment,
        else: :download_annotation_attachment

    with :ok <- check_attachment_location_pair(annotation_id, reply_id),
         {:ok, ctx} <- OwnerPolicy.authorize_read(caller, document_id, revision_id, action),
         {:ok, row} <- do_locate_attachment(ctx, annotation_id, reply_id, key),
         :ok <- OwnerPolicy.recheck_read(caller, document_id, revision_id, action) do
      {:ok, row}
    end
  end

  @spec download_attachment(term(), binary(), binary(), binary() | nil, binary() | nil, binary()) ::
          {:ok, Attachment.t(), binary()} | {:error, atom()}
  def download_attachment(caller, document_id, revision_id, annotation_id, reply_id, key) do
    with {:ok, row} <-
           locate_attachment(caller, document_id, revision_id, annotation_id, reply_id, key),
         {:ok, bytes} <- Dedicated.read(row),
         {:ok, ^row} <-
           locate_attachment(caller, document_id, revision_id, annotation_id, reply_id, key) do
      {:ok, row, bytes}
    end
  end

  # ---------------------------------------------------------------------------
  # Queries & Helpers
  # ---------------------------------------------------------------------------

  defp fetch_annotations(document_id, revision_id, filter) do
    from(a in Annotation,
      where:
        a.document_id == ^document_id and
          a.revision_id == ^revision_id and
          is_nil(a.change_snapshot_id)
    )
    |> apply_filter(filter)
    |> order_by([a], asc: a.inserted_at, asc: a.id)
    |> preload([a], replies: ^ordered_replies_query())
    |> Repo.all()
  end

  defp ordered_replies_query do
    from(r in AnnotationReply, order_by: [asc: r.position, asc: r.id])
  end

  defp apply_filter(query, filter) do
    query
    |> filter_block(filter)
    |> filter_confirmed(filter)
  end

  defp filter_block(query, %{block_id: nil}), do: where(query, [a], is_nil(a.block_id))

  defp filter_block(query, %{block_id: block_id}) when is_binary(block_id),
    do: where(query, [a], a.block_id == ^block_id)

  defp filter_block(query, _), do: query

  defp filter_confirmed(query, %{confirmed: true}),
    do: where(query, [a], not is_nil(a.confirmed_at))

  defp filter_confirmed(query, %{confirmed: false}), do: where(query, [a], is_nil(a.confirmed_at))
  defp filter_confirmed(query, _), do: query

  defp fetch_annotation(repo, document_id, revision_id, annotation_id, lock_mode \\ :none) do
    with {:ok, aid} <- cast_uuid(annotation_id) do
      query =
        from(a in Annotation,
          where:
            a.document_id == ^document_id and
              a.revision_id == ^revision_id and
              a.id == ^aid and
              is_nil(a.change_snapshot_id)
        )

      query = if lock_mode == :lock, do: lock(query, "FOR UPDATE"), else: query

      case repo.one(query) do
        %Annotation{} = row -> {:ok, row}
        nil -> {:error, :not_found}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  defp fetch_reply(repo, annotation_id, reply_id) do
    with {:ok, rid} <- cast_uuid(reply_id),
         %AnnotationReply{} = row <-
           repo.get_by(AnnotationReply, annotation_id: annotation_id, id: rid) do
      {:ok, row}
    else
      _ -> {:error, :not_found}
    end
  end

  defp insert_root(repo, actor_id, document, anchor, attrs) do
    %Annotation{revision_id: anchor.revision_id, selection: anchor.selection}
    |> Annotation.changeset(%{
      document_id: document.id,
      actor_id: actor_id,
      block_id: anchor.block_id,
      block_text: anchor.block_text,
      selected_text: anchor.selected_text,
      content: attrs["content"]
    })
    |> repo.insert()
  end

  defp insert_reply(repo, actor_id, root, attrs) do
    last =
      repo.one(
        from(r in AnnotationReply, where: r.annotation_id == ^root.id, select: max(r.position))
      )

    %AnnotationReply{}
    |> AnnotationReply.changeset(%{
      annotation_id: root.id,
      actor_id: actor_id,
      content: attrs["content"],
      position: (last || -1) + 1
    })
    |> repo.insert()
  end

  defp bind_created(repo, ctx, root, reply, _old, new_content) do
    if OwnerPolicy.native_kind?(ctx.owner.kind) do
      with :ok <- Guard.bind_and_check(repo, [new_content]) do
        if is_nil(reply),
          do: Links.sync_annotation(repo, root),
          else: Links.sync_reply(repo, reply)

        :ok
      end
    else
      location = %{
        document_id: ctx.owner.document.id,
        revision_id: ctx.revision.id,
        annotation_id: root.id,
        reply_id: reply && reply.id
      }

      Dedicated.bind(
        repo,
        location,
        [new_content],
        ctx.auth.actor_id,
        OwnerPolicy.origin_reader(repo, ctx.auth, ctx.owner)
      )
    end
  end

  defp rebind_updated(repo, ctx, root, reply, old_content, new_content) do
    if OwnerPolicy.native_kind?(ctx.owner.kind) do
      with :ok <- Guard.bind_and_check(repo, [{old_content, new_content}]) do
        if is_nil(reply),
          do: Links.sync_annotation(repo, root),
          else: Links.sync_reply(repo, reply)

        :ok
      end
    else
      location = %{
        document_id: ctx.owner.document.id,
        revision_id: ctx.revision.id,
        annotation_id: root.id,
        reply_id: reply && reply.id
      }

      Dedicated.rebind(
        repo,
        location,
        [new_content],
        ctx.auth.actor_id,
        OwnerPolicy.origin_reader(repo, ctx.auth, ctx.owner)
      )
    end
  end

  defp check_confirmation_revision(changeset, repo, document_id) do
    id = Changeset.get_change(changeset, :confirmed_by_revision_id)

    if is_nil(id) or
         repo.exists?(
           from(r in DocumentRevision, where: r.id == ^id and r.document_id == ^document_id)
         ),
       do: changeset,
       else: Changeset.add_error(changeset, :confirmed_by_revision_id, "does not exist")
  end

  defp parse_upload_params(attrs) do
    allowed = ~w(content_type filename annotation_id reply_id)
    content_type = Map.get(attrs, "content_type")
    filename = Map.get(attrs, "filename")
    annotation_id = Map.get(attrs, "annotation_id")
    reply_id = Map.get(attrs, "reply_id")

    cond do
      Map.keys(attrs) -- allowed != [] ->
        invalid_upload("send only content_type and optional filename, annotation_id, reply_id")

      not is_binary(content_type) or String.trim(content_type) == "" ->
        invalid_upload("content_type must be a non-empty string")

      not is_nil(filename) and not is_binary(filename) ->
        invalid_upload("filename must be a string")

      not is_nil(reply_id) and is_nil(annotation_id) ->
        invalid_upload("reply_id requires annotation_id")

      true ->
        with {:ok, aid} <- optional_uuid(annotation_id),
             {:ok, rid} <- optional_uuid(reply_id) do
          {:ok,
           %{
             content_type: content_type,
             filename: filename,
             annotation_id: aid,
             reply_id: rid
           }}
        else
          :error -> invalid_upload("annotation_id and reply_id must be valid UUIDs")
        end
    end
  end

  defp verify_upload_target(_repo, _ctx, nil, nil), do: :ok

  defp verify_upload_target(repo, ctx, aid, nil) do
    with {:ok, _root} <- fetch_annotation(repo, ctx.owner.document.id, ctx.revision.id, aid),
         do: :ok
  end

  defp verify_upload_target(repo, ctx, aid, rid) do
    with {:ok, root} <- fetch_annotation(repo, ctx.owner.document.id, ctx.revision.id, aid),
         {:ok, _reply} <- fetch_reply(repo, root.id, rid) do
      :ok
    end
  end

  defp prepare_general_upload(attrs) do
    case Attachments.prepare_upload(attrs) do
      {:error, reason} when is_atom(reason) -> {:error, :storage_unavailable}
      {:error, {:unsupported_capability, _reason}} -> {:error, :storage_unavailable}
      result -> result
    end
  end

  defp check_attachment_location_pair(nil, rid) when not is_nil(rid), do: {:error, :not_found}
  defp check_attachment_location_pair(_, _), do: :ok

  defp do_locate_attachment(ctx, annotation_id, reply_id, key) do
    if OwnerPolicy.native_kind?(ctx.owner.kind) do
      locate_native_attachment(ctx, annotation_id, reply_id, key)
    else
      locate_dedicated_attachment(ctx, annotation_id, reply_id, key)
    end
  end

  defp locate_dedicated_attachment(ctx, nil, nil, key) do
    Dedicated.locate(
      Repo,
      %{
        document_id: ctx.owner.document.id,
        revision_id: ctx.revision.id,
        annotation_id: nil,
        reply_id: nil
      },
      key
    )
  end

  defp locate_dedicated_attachment(ctx, aid, rid, key) do
    with {:ok, root} <- fetch_annotation(Repo, ctx.owner.document.id, ctx.revision.id, aid),
         {:ok, verified_rid} <- verify_optional_reply(Repo, root.id, rid) do
      Dedicated.locate(
        Repo,
        %{
          document_id: ctx.owner.document.id,
          revision_id: ctx.revision.id,
          annotation_id: root.id,
          reply_id: verified_rid
        },
        key
      )
    end
  end

  defp locate_native_attachment(ctx, annotation_id, reply_id, key) do
    with {:ok, {attachment_id, extension}} <- Key.parse(key),
         {:ok, texts} <- native_location_texts(ctx, annotation_id, reply_id),
         true <- attachment_referenced_in_texts?(texts, attachment_id),
         %Attachment{} = row <-
           Repo.one(from(a in Attachment.ordinary(), where: a.id == ^attachment_id)),
         true <- is_nil(extension) or row.extension == extension do
      {:ok, row}
    else
      _ -> {:error, :not_found}
    end
  end

  defp native_location_texts(ctx, nil, nil) do
    {:ok, Enum.map(ctx.revision.blocks, & &1.content)}
  end

  defp native_location_texts(ctx, aid, nil) do
    with {:ok, root} <- fetch_annotation(Repo, ctx.owner.document.id, ctx.revision.id, aid) do
      {:ok, [root.content]}
    end
  end

  defp native_location_texts(ctx, aid, rid) do
    with {:ok, root} <- fetch_annotation(Repo, ctx.owner.document.id, ctx.revision.id, aid),
         {:ok, reply} <- fetch_reply(Repo, root.id, rid) do
      {:ok, [reply.content]}
    end
  end

  defp attachment_referenced_in_texts?(texts, attachment_id) do
    Enum.any?(texts, fn text ->
      case is_binary(text) and References.extract(text) do
        {:ok, refs} ->
          Enum.any?(refs, fn %{reference: ref} ->
            ref.type == "attachment" and
              case Key.parse(ref.key) do
                {:ok, {^attachment_id, _ext}} -> true
                _ -> false
              end
          end)

        _ ->
          false
      end
    end)
  end

  defp verify_optional_reply(_repo, _aid, nil), do: {:ok, nil}

  defp verify_optional_reply(repo, aid, rid) do
    with {:ok, reply} <- fetch_reply(repo, aid, rid), do: {:ok, reply.id}
  end

  defp check_fields(attrs, allowed_keys) do
    if Enum.all?(Map.keys(attrs), &(&1 in allowed_keys)),
      do: :ok,
      else: {:error, {:validation_error, %{annotation: ["unknown field"]}}}
  end

  defp normalize_prose(%{"content" => content} = attrs) when is_binary(content) do
    if String.valid?(content) and :binary.match(content, <<0>>) == :nomatch do
      {:ok, %{attrs | "content" => Web.normalize(content)}}
    else
      {:error, {:validation_error, %{content: ["must be UTF-8 text without NUL"]}}}
    end
  end

  defp normalize_prose(%{"content" => nil} = attrs), do: {:ok, attrs}
  defp normalize_prose(attrs) when not is_map_key(attrs, "content"), do: {:ok, attrs}

  defp normalize_prose(_attrs),
    do: {:error, {:validation_error, %{content: ["must be UTF-8 text without NUL"]}}}

  defp invalid_upload(reason), do: {:error, :validation_error, %{upload: [reason]}}

  defp optional_uuid(nil), do: {:ok, nil}
  defp optional_uuid(value), do: cast_uuid(value)

  defp cast_uuid(value) when is_binary(value) and byte_size(value) == 36, do: UUIDv7.cast(value)
  defp cast_uuid(_), do: :error
end
