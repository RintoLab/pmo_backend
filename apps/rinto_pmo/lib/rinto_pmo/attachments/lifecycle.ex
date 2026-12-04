defmodule RintoPMO.Attachments.Lifecycle do
  @moduledoc false

  use RintoPMO, :context

  alias RintoPMO.Attachments
  alias RintoPMO.Attachments.{Attachment, Storage, Upload}
  alias RintoPMO.References
  alias RintoPMO.References.Reference

  @cleanup_page_size 100

  def prepare_upload(attrs, upload_ttl, bind_ttl) do
    case Ecto.UUID.cast(attr(attrs, :actor_id)) do
      {:ok, actor_id} -> prepare(actor_id, attrs, upload_ttl, bind_ttl)
      :error -> {:error, :bad_request, %{actor_id: ["must be a valid actor UUID"]}}
    end
  end

  defp prepare(actor_id, attrs, upload_ttl, bind_ttl) do
    now = DateTime.utc_now()
    upload_deadline = now |> DateTime.add(upload_ttl, :second) |> DateTime.truncate(:second)
    bind_deadline = DateTime.add(now, bind_ttl, :second)

    %Upload{id: UUIDv7.generate(), actor_id: actor_id, bind_expires_at: bind_deadline}
    |> Upload.changeset(%{
      content_type: attr(attrs, :content_type),
      filename: attr(attrs, :filename)
    })
    |> issue(now, upload_deadline)
  end

  defp issue(changeset, now, deadline) do
    Repo.transact(fn repo ->
      with {:ok, upload} <- repo.insert(changeset),
           {:ok, grant} <-
             Storage.prepare_upload(
               upload.id,
               upload.content_type,
               Attachments.max_bytes(),
               now,
               deadline
             ) do
        {:ok,
         %{
           res_key: upload.id,
           uri: uri(upload.id),
           upload: grant,
           upload_expires_at: deadline,
           bind_expires_at: upload.bind_expires_at
         }}
      end
    end)
  end

  def download_url(uri) when is_binary(uri) do
    case References.parse(uri) do
      {:ok, %Reference{type: "attachment", key: id}} when byte_size(id) == 36 -> sign(id)
      _invalid -> invalid_uri()
    end
  end

  def download_url(_uri), do: invalid_uri()

  defp sign(id) do
    case Repo.get(Attachment, id) do
      nil -> {:error, :not_found}
      attachment -> Attachments.download_url(attachment)
    end
  end

  defp invalid_uri,
    do: {:error, :bad_request, %{uri: ["must be a rinto://attachment/<res_key> URI"]}}

  def bind_references(repo, texts) do
    unless repo.in_transaction?(),
      do: raise(ArgumentError, "attachment binding requires a transaction")

    with {:ok, ids} <- extract_ids(texts) do
      bind_ids(repo, ids)
    end
  end

  defp extract_ids(texts) do
    texts
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.reduce_while({:ok, MapSet.new()}, &collect_ids/2)
    |> case do
      {:ok, ids} -> {:ok, Enum.sort(ids)}
      error -> error
    end
  end

  defp collect_ids(text, {:ok, ids}) do
    case References.extract(text) do
      {:ok, found} ->
        {:cont, {:ok, Enum.reduce(found, ids, &put_attachment_id/2)}}

      {:error, _parse_error} ->
        {:halt, {:error, {:invalid_markdown, %{markdown: ["is invalid"]}}}}
    end
  end

  defp put_attachment_id(%{reference: %Reference{type: "attachment", key: key}}, ids) do
    {:ok, id} = Ecto.UUID.cast(key)
    MapSet.put(ids, id)
  end

  defp put_attachment_id(_not_attachment, ids), do: ids

  defp bind_ids(_repo, []), do: :ok

  defp bind_ids(repo, ids) do
    uploads =
      Upload
      |> where([upload], upload.id in ^ids)
      |> order_by([upload], asc: upload.id)
      |> lock("FOR UPDATE")
      |> repo.all()
      |> Map.new(&{&1.id, &1})

    # Read AFTER acquiring the locks. A competing bind may have removed its
    # pending row while we were waiting; its committed permanent row is visible now.
    bound =
      Attachment
      |> where([attachment], attachment.id in ^ids)
      |> select([attachment], attachment.id)
      |> repo.all()
      |> MapSet.new()

    case Enum.reject(ids, &(Map.has_key?(uploads, &1) or MapSet.member?(bound, &1))) do
      [] -> bind_uploads(repo, Enum.map(ids, &uploads[&1]))
      missing -> refusal(missing, :attachment_not_found)
    end
  end

  defp bind_uploads(repo, uploads) do
    uploads
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce_while(:ok, fn upload, :ok ->
      case bind_upload(repo, upload) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, refusal([upload.id], reason)}
      end
    end)
  end

  defp bind_upload(repo, upload) do
    with :ok <- check_deadline(upload),
         {:ok, size} <- promote(upload),
         :ok <- check_deadline(upload) do
      repo.insert!(%Attachment{
        id: upload.id,
        actor_id: upload.actor_id,
        filename: upload.filename,
        mime_type: upload.content_type,
        byte_size: size
      })

      repo.delete!(upload)
      :ok
    end
  end

  defp check_deadline(upload) do
    if expired?(upload, DateTime.utc_now()), do: {:error, :binding_expired}, else: :ok
  end

  defp promote(upload) do
    with {:ok, source} <- Storage.head_upload(upload.id),
         :ok <- validate_metadata(source, upload.content_type) do
      case Storage.promote(upload.id, source.etag) do
        result when result in [:ok, :precondition_failed] -> validate_copy(upload.id, source)
        error -> error
      end
    else
      {:error, :enoent} -> {:error, :object_missing}
      error -> error
    end
  end

  defp validate_metadata(%{size: size, content_type: actual}, expected) do
    cond do
      size > Attachments.max_bytes() -> {:error, :object_too_large}
      actual != expected -> {:error, :content_type_mismatch}
      true -> :ok
    end
  end

  defp validate_copy(id, %{size: expected_size, etag: source_etag}) do
    marker = Storage.source_marker(source_etag)

    case Storage.head_attachment(id) do
      {:ok,
       %{
         size: ^expected_size,
         content_type: "application/octet-stream",
         source_markers: [^marker]
       }} ->
        {:ok, expected_size}

      {:ok, _other} ->
        {:error, :object_changed}

      {:error, :enoent} ->
        {:error, :object_changed}

      error ->
        error
    end
  end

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

    query =
      case after_key do
        nil ->
          query

        {deadline, id} ->
          where(
            query,
            [u],
            u.bind_expires_at > ^deadline or
              (u.bind_expires_at == ^deadline and u.id > ^id)
          )
      end

    page = Repo.all(query)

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

  defp reclaim(id, now) do
    Repo.transact(fn repo ->
      upload = repo.one(from u in Upload, where: u.id == ^id, lock: "FOR UPDATE")

      with %Upload{} <- upload,
           true <- expired?(upload, now) do
        delete_unbound(repo, upload)
      else
        _skip -> {:ok, :reclaimed_or_skipped}
      end
    end)
  end

  # The private final key may exist after a failed/rolled-back save. It is not
  # readable via PMO until a permanent row exists. Both deletes must succeed
  # before throwing away the only durable record of these keys.
  defp delete_unbound(repo, upload) do
    with :ok <- Storage.delete_upload(upload.id),
         :ok <- Storage.delete(upload.id),
         {:ok, _deleted} <- repo.delete(upload) do
      {:ok, :reclaimed_or_skipped}
    end
  end

  defp expired?(upload, now), do: DateTime.compare(upload.bind_expires_at, now) != :gt

  defp refusal(ids, reason),
    do: {:error, {:unresolvable_references, %{uris: Enum.map(ids, &uri/1), reason: reason}}}

  defp uri(id), do: References.to_uri(%Reference{type: "attachment", key: id})

  defp attr(attrs, key), do: Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))
end
