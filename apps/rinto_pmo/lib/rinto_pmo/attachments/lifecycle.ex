defmodule RintoPMO.Attachments.Lifecycle do
  @moduledoc false

  use RintoPMO, :context

  alias RintoPMO.Attachments
  alias RintoPMO.Attachments.{Attachment, ImageInfo, Key, Storage, Upload}
  alias RintoPMO.References
  alias RintoPMO.References.Reference

  @cleanup_page_size 100
  @opaque_content_type "application/octet-stream"

  def prepare_upload(attrs, upload_ttl, bind_ttl) do
    prepare(attrs, :general, upload_ttl, bind_ttl)
  end

  def prepare_chat_image_upload(%{content_type: nil} = attrs, upload_ttl, bind_ttl) do
    prepare_chat_image_upload(%{attrs | content_type: @opaque_content_type}, upload_ttl, bind_ttl)
  end

  def prepare_chat_image_upload(attrs, upload_ttl, bind_ttl) do
    prepare(attrs, :chat_image, upload_ttl, bind_ttl)
  end

  defp prepare(attrs, purpose, upload_ttl, bind_ttl) do
    case Ecto.UUID.cast(attr(attrs, :actor_id)) do
      {:ok, actor_id} -> issue_application(actor_id, attrs, purpose, upload_ttl, bind_ttl)
      :error -> {:error, :bad_request, %{actor_id: ["must be a valid actor UUID"]}}
    end
  end

  defp issue_application(actor_id, attrs, purpose, upload_ttl, bind_ttl) do
    now = DateTime.utc_now()
    upload_deadline = now |> DateTime.add(upload_ttl, :second) |> DateTime.truncate(:second)
    bind_deadline = DateTime.add(now, bind_ttl, :second)

    %Upload{
      id: UUIDv7.generate(),
      actor_id: actor_id,
      purpose: purpose,
      bind_expires_at: bind_deadline
    }
    |> Upload.changeset(%{
      content_type: attr(attrs, :content_type),
      filename: attr(attrs, :filename)
    })
    |> issue(now, upload_deadline)
  end

  defp issue(%Ecto.Changeset{valid?: true} = changeset, now, deadline) do
    type = Ecto.Changeset.get_field(changeset, :content_type)
    # Chat format is unknown until byte inspection. Do not derive the stable
    # resource key from a filename or a declared MIME type.
    changeset =
      case Ecto.Changeset.get_field(changeset, :purpose) do
        :general -> Ecto.Changeset.put_change(changeset, :extension, Key.extension_for_type(type))
        :chat_image -> changeset
      end

    Repo.transact(fn repo ->
      with {:ok, upload} <- repo.insert(changeset),
           key = Key.from_record(upload),
           {:ok, grant} <- upload_grant(upload, key, now, deadline) do
        {:ok,
         %{
           res_key: key,
           uri: uri(key),
           upload: grant,
           upload_expires_at: deadline,
           bind_expires_at: upload.bind_expires_at
         }}
      end
    end)
  end

  defp issue(changeset, _now, _deadline), do: {:error, changeset}

  defp upload_grant(%Upload{purpose: :general, content_type: type}, key, _now, deadline),
    do: direct_upload().prepare_upload(key, type, deadline)

  defp upload_grant(%Upload{purpose: :chat_image, content_type: type}, key, now, deadline) do
    ttl = DateTime.diff(deadline, DateTime.truncate(now, :second), :second)
    Storage.chat_image_upload_grant(key, staging_image_content_type(type), ttl)
  end

  # The validated declaration is only a staging hint. Do not give unverified
  # active content such as SVG a browser-renderable type, or use this value as
  # evidence about the bytes when the message is eventually sent.
  defp staging_image_content_type(declared_type) do
    type =
      declared_type |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()

    if type in ImageInfo.supported_mime_types(), do: type, else: @opaque_content_type
  end

  def download_url(uri) when is_binary(uri) do
    case References.parse(uri) do
      {:ok, %Reference{type: "attachment", key: key}} -> sign(key)
      _invalid -> invalid_uri()
    end
  end

  def download_url(_uri), do: invalid_uri()

  defp sign(key) do
    {:ok, {id, extension}} = Key.parse(key)

    case Repo.get(Attachment.ordinary(), id) do
      %Attachment{extension: ^extension} = attachment -> Attachments.download_url(attachment)
      _missing_or_different_suffix -> {:error, :not_found}
    end
  end

  defp invalid_uri,
    do: {:error, :bad_request, %{uri: ["must be a rinto://attachment/<res_key> URI"]}}

  def bind_references(repo, texts) do
    unless repo.in_transaction?(),
      do: raise(ArgumentError, "attachment binding requires a transaction")

    with {:ok, keys} <- collect(texts, &new_keys/1) do
      bind_keys(repo, Enum.sort(keys))
    end
  end

  @doc false
  def resolution_snapshot(repo, texts, actor_id) do
    with {:ok, keys} <- collect(texts, &new_keys/1) do
      resolution_rows(repo, Enum.sort(keys), actor_id)
    end
  end

  @doc false
  def bind_resolution_references(repo, texts, actor_id, expected) do
    true = repo.in_transaction?()

    with {:ok, initial} <- resolution_snapshot(repo, texts, actor_id),
         :ok <- verify_resolution_snapshot(expected, initial),
         :ok <- lock_resolution_rows(repo, initial),
         {:ok, current} <- resolution_snapshot(repo, texts, actor_id),
         :ok <- verify_resolution_snapshot(initial, current) do
      uploads = for {:staged, _, upload} <- current, do: upload
      bind_uploads(repo, uploads, true)
    end
  end

  defp resolution_rows(repo, keys, actor_id) do
    ids = Enum.map(keys, &Key.id/1)

    uploads =
      repo.all(
        from u in Upload,
          where: u.id in ^ids and u.purpose == :general and u.actor_id == ^actor_id
      )
      |> Map.new(&{Key.from_record(&1), &1})

    bound =
      Attachment.ordinary()
      |> where([a], a.id in ^ids)
      |> select([a], map(a, [:id, :extension]))
      |> repo.all()
      |> MapSet.new(&Key.from_record/1)

    Enum.reduce_while(keys, {:ok, []}, fn key, {:ok, rows} ->
      case resolution_row(key, uploads[key], MapSet.member?(bound, key)) do
        nil -> {:halt, refusal([key], :attachment_not_found)}
        row -> {:cont, {:ok, [row | rows]}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp resolution_row(key, _, true), do: {:bound, key}

  defp resolution_row(key, %Upload{} = upload, false) do
    if check_deadline(upload) == :ok, do: {:staged, key, upload}
  end

  defp resolution_row(_, _, _), do: nil

  defp verify_resolution_snapshot(nil, _actual), do: :ok
  defp verify_resolution_snapshot(expected, expected), do: :ok
  defp verify_resolution_snapshot(_, _), do: changed_resolution_attachment()

  defp lock_resolution_rows(repo, rows) do
    Enum.each(rows, fn
      {:staged, _, upload} ->
        repo.one(
          from(u in Upload, where: u.id == ^upload.id, select: u.id, lock: "FOR UPDATE NOWAIT")
        )

      {:bound, key} ->
        id = Key.id(key)

        repo.one(
          from(a in Attachment.ordinary(),
            where: a.id == ^id,
            select: a.id,
            lock: "FOR SHARE NOWAIT"
          )
        )
    end)

    :ok
  rescue
    e in Postgrex.Error ->
      if match?(%{code: :lock_not_available}, e.postgres),
        do: changed_resolution_attachment(),
        else: reraise(e, __STACKTRACE__)
  end

  defp changed_resolution_attachment, do: {:error, {:publication_preview_changed, %{}}}

  defp collect(items, extract) do
    Enum.reduce_while(items, {:ok, MapSet.new()}, fn item, {:ok, keys} ->
      case extract.(item) do
        {:ok, next} -> {:cont, {:ok, MapSet.union(keys, next)}}
        error -> {:halt, error}
      end
    end)
  end

  defp new_keys({previous, current}) do
    with {:ok, old} <- collect(List.wrap(previous), &attachment_keys/1),
         {:ok, new} <- attachment_keys(current) do
      {:ok, MapSet.difference(new, old)}
    end
  end

  defp new_keys(text), do: attachment_keys(text)

  defp attachment_keys(text) when is_binary(text) and text != "" do
    case References.extract(text) do
      {:ok, found} ->
        {:ok,
         MapSet.new(for %{reference: %Reference{type: "attachment", key: key}} <- found, do: key)}

      {:error, _parse_error} ->
        {:error, {:invalid_markdown, %{markdown: ["is invalid"]}}}
    end
  end

  defp attachment_keys(_text), do: {:ok, MapSet.new()}

  defp bind_keys(_repo, []), do: :ok

  defp bind_keys(repo, keys) do
    ids = Enum.map(keys, &Key.id/1)

    uploads =
      Upload
      |> where([upload], upload.id in ^ids and upload.purpose == :general)
      |> order_by([upload], asc: upload.id)
      |> lock("FOR UPDATE")
      |> repo.all()
      |> Map.new(&{Key.from_record(&1), &1})

    # Read AFTER acquiring the locks. A competing bind may have removed its
    # pending row while we were waiting; its committed permanent row is visible now.
    bound =
      Attachment.ordinary()
      |> where([attachment], attachment.id in ^ids)
      |> select([attachment], map(attachment, [:id, :extension]))
      |> repo.all()
      |> MapSet.new(&Key.from_record/1)

    case Enum.reject(keys, &(Map.has_key?(uploads, &1) or MapSet.member?(bound, &1))) do
      [] -> bind_uploads(repo, Enum.map(keys, &uploads[&1]))
      missing -> refusal(missing, :attachment_not_found)
    end
  end

  @doc false
  def promote_dedicated(repo, %Upload{purpose: :general, actor_id: actor_id} = upload, actor_id) do
    true = repo.in_transaction?()

    with :ok <- check_deadline(upload),
         {:ok, size} <- promote(upload, true),
         :ok <- check_deadline(upload) do
      row =
        repo.insert!(%Attachment{
          id: upload.id,
          actor_id: upload.actor_id,
          filename: upload.filename,
          extension: upload.extension,
          mime_type: upload.content_type,
          byte_size: size,
          provenance: :general,
          is_dedicated: true
        })

      repo.delete!(upload)
      {:ok, row}
    end
  end

  def promote_dedicated(_, _, _), do: {:error, :attachment_not_found}

  @doc false
  def reference_keys(texts), do: collect(texts, &attachment_keys/1)

  defp bind_uploads(repo, uploads, protected? \\ false) do
    uploads
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce_while(:ok, fn upload, :ok ->
      case bind_upload(repo, upload, protected?) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, refusal([Key.from_record(upload)], reason)}
      end
    end)
  end

  defp bind_upload(repo, upload, protected?) do
    with :ok <- check_deadline(upload),
         {:ok, size} <- promote(upload, protected?),
         :ok <- check_deadline(upload) do
      repo.insert!(%Attachment{
        id: upload.id,
        actor_id: upload.actor_id,
        filename: upload.filename,
        extension: upload.extension,
        mime_type: upload.content_type,
        byte_size: size,
        provenance: :general
      })

      repo.delete!(upload)
      :ok
    end
  end

  defp check_deadline(upload) do
    if expired?(upload, DateTime.utc_now()), do: {:error, :binding_expired}, else: :ok
  end

  defp promote(upload, protected?) do
    key = Key.from_record(upload)

    with {:ok, source} <- direct_upload().inspect_upload(key),
         :ok <- validate_metadata(source, upload.content_type),
         :ok <- if(protected?, do: check_deadline(upload), else: :ok),
         :ok <- direct_upload().promote(key, source) do
      {:ok, source.size}
    else
      {:error, :enoent} -> {:error, :object_missing}
      error -> error
    end
  end

  defp validate_metadata(%{size: size, content_type: actual}, expected) do
    cond do
      size <= 0 -> {:error, :invalid_object_metadata}
      actual != expected -> {:error, :content_type_mismatch}
      true -> :ok
    end
  end

  defp direct_upload,
    do: Application.get_env(:rinto_pmo, :attachment_direct_upload, Storage)

  def cleanup_expired(now) do
    case cleanup_page(now, nil, 0) do
      0 -> :ok
      errors -> {:error, {:attachment_cleanup_failed, errors}}
    end
  end

  defp cleanup_page(now, after_key, errors) do
    query =
      from u in Upload,
        where: u.bind_expires_at <= ^now,
        order_by: [u.bind_expires_at, u.id],
        limit: @cleanup_page_size,
        select: {u.bind_expires_at, u.id}

    page = query |> after_cleanup_cursor(after_key) |> Repo.all()

    errors =
      Enum.reduce(page, errors, fn {_deadline, id}, count ->
        case reclaim(id, now) do
          {:ok, :reclaimed_or_skipped} -> count
          {:error, _reason} -> count + 1
        end
      end)

    if length(page) == @cleanup_page_size do
      cleanup_page(now, List.last(page), errors)
    else
      errors
    end
  end

  defp after_cleanup_cursor(query, nil), do: query

  defp after_cleanup_cursor(query, {deadline, id}) do
    where(
      query,
      [u],
      u.bind_expires_at > ^deadline or (u.bind_expires_at == ^deadline and u.id > ^id)
    )
  end

  defp reclaim(id, now) do
    Repo.transact(fn repo ->
      upload = repo.one(from u in Upload, where: u.id == ^id, lock: "FOR UPDATE")

      with %Upload{} <- upload,
           true <- expired?(upload, now) do
        reclaim_upload(repo, upload)
      else
        _skip -> {:ok, :reclaimed_or_skipped}
      end
    end)
  end

  defp reclaim_upload(repo, upload) do
    key = Key.from_record(upload)

    with :ok <- Storage.delete_upload(key),
         :ok <- delete_unbound_copy(repo, upload, key),
         {:ok, _deleted} <- repo.delete(upload) do
      {:ok, :reclaimed_or_skipped}
    end
  end

  # Chat bindings retain the upload record so the staging object can be
  # collected after the PUT grant expires. The permanent row is the binding
  # record. Check it under the same upload lock used by the send path.
  defp delete_unbound_copy(repo, %Upload{purpose: :chat_image, id: id}, key) do
    if repo.exists?(from a in Attachment, where: a.id == ^id),
      do: :ok,
      else: Storage.delete(key)
  end

  defp delete_unbound_copy(_repo, _upload, key), do: Storage.delete(key)

  defp expired?(upload, now), do: DateTime.compare(upload.bind_expires_at, now) != :gt

  defp refusal(ids, reason),
    do: {:error, {:unresolvable_references, %{uris: Enum.map(ids, &uri/1), reason: reason}}}

  defp uri(id), do: References.to_uri(%Reference{type: "attachment", key: id})

  defp attr(attrs, key), do: Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))
end
