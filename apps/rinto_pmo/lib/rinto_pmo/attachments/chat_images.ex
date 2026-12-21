defmodule RintoPMO.Attachments.ChatImages do
  @moduledoc false

  use RintoPMO, :context

  require Logger

  alias RintoPMO.Attachments
  alias RintoPMO.Attachments.{Attachment, ImageInfo, Key, Storage, Upload}
  alias RintoPMO.References
  alias RintoPMO.References.Reference

  @spec bind_for_send(String.t(), String.t()) ::
          :ok
          | {:error,
             :invalid_request
             | :image_invalid
             | :image_not_ready
             | :image_snapshot_unavailable
             | :image_binding_unavailable}
  def bind_for_send(actor_id, text) do
    case keys(text) do
      {:ok, []} -> :ok
      {:ok, keys} -> bind_images(actor_id, keys)
      error -> error
    end
  end

  defp keys(text) do
    if String.contains?(text, "rinto://attachment/") do
      case References.extract(text) do
        {:ok, found} ->
          {:ok,
           Enum.uniq(for %{reference: %Reference{type: "attachment", key: key}} <- found, do: key)}

        {:error, _} ->
          {:error, :invalid_request}
      end
    else
      {:ok, []}
    end
  end

  defp bind_images(actor_id, keys) do
    # Locks serialize binding with expiry cleanup and concurrent sends. Do
    # not hold a DB transaction or row locks across the Multica request.
    case Repo.transact(&bind_locked(&1, actor_id, keys), timeout: :infinity) do
      {:ok, :bound} -> :ok
      {:error, %Ecto.Changeset{}} -> {:error, :image_binding_unavailable}
      {:error, _} = error -> error
    end
  rescue
    error in [DBConnection.ConnectionError, Ecto.ConstraintError, Postgrex.Error] ->
      Logger.warning("Chat image binding failed (#{inspect(error.__struct__)})")
      {:error, :image_binding_unavailable}
  end

  defp bind_locked(repo, actor_id, keys) do
    ids = Enum.map(keys, &Key.id/1)
    uploads = lock_uploads(repo, ids)

    # Look up permanent rows AFTER taking the locks. Another send may have
    # bound this image already; its original key can be reused without S3 IO.
    bound = bound_keys(repo, ids)
    pending = Enum.reject(keys, &MapSet.member?(bound, &1))
    candidates = Enum.map(pending, &Map.get(uploads, &1))
    now = DateTime.utc_now()

    if Enum.all?(candidates, &available?(&1, actor_id, now)) do
      bind_uploads(repo, candidates)
    else
      {:error, :image_not_ready}
    end
  end

  defp lock_uploads(repo, ids) do
    Upload
    |> where([u], u.id in ^ids and u.purpose == :chat_image)
    |> order_by([u], u.id)
    |> lock("FOR UPDATE")
    |> repo.all()
    |> Map.new(&{Key.from_record(&1), &1})
  end

  defp bound_keys(repo, ids) do
    Attachment.ordinary()
    |> where([a], a.id in ^ids)
    |> select([a], map(a, [:id, :extension]))
    |> repo.all()
    |> MapSet.new(&Key.from_record/1)
  end

  defp available?(%Upload{actor_id: owner, bind_expires_at: deadline}, owner, now),
    do: DateTime.after?(deadline, now)

  defp available?(_upload, _actor, _now), do: false

  defp bind_uploads(repo, uploads) do
    Enum.reduce_while(uploads, {:ok, :bound}, fn upload, done ->
      case bind_upload(repo, upload) do
        {:ok, _attachment} -> {:cont, done}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp bind_upload(repo, upload) do
    with {:ok, metadata} <- snapshot(Key.from_record(upload)),
         :ok <- check_deadline(upload) do
      # Retain the application until cleanup: a live PUT grant can still
      # recreate its staging object. The Attachment row protects the final key.
      metadata
      |> Map.merge(%{
        id: upload.id,
        actor_id: upload.actor_id,
        filename: upload.filename,
        provenance: :chat_image
      })
      |> then(&struct!(Attachment, &1))
      |> repo.insert()
    end
  end

  defp check_deadline(upload) do
    if DateTime.after?(upload.bind_expires_at, DateTime.utc_now()),
      do: :ok,
      else: {:error, :image_not_ready}
  end

  # The final key is server-only. Spool the staged bytes once and send
  # exactly that checked file. A failed transaction can leave a private
  # copy, but it stays unreadable and the upload row still tracks cleanup.
  defp snapshot(key) do
    dir = Path.join(System.tmp_dir!(), "rinto-chat-image-#{Ecto.UUID.generate()}")

    case File.mkdir(dir) do
      :ok ->
        try do
          case File.chmod(dir, 0o700) do
            :ok -> snapshot_file(key, Path.join(dir, "image"))
            {:error, _} -> {:error, :image_snapshot_unavailable}
          end
        after
          File.rm_rf(dir)
        end

      {:error, _} ->
        {:error, :image_snapshot_unavailable}
    end
  rescue
    File.Error -> {:error, :image_snapshot_unavailable}
  end

  defp snapshot_file(key, path) do
    with :ok <- Storage.stage_chat_image(key, path),
         {:ok, info} <- inspect_image(path),
         {:ok, %{size: size}} <- File.stat(path),
         :ok <- Storage.write_chat_snapshot(key, path, size, info.mime_type) do
      {:ok, Map.merge(info, %{byte_size: size, checksum: checksum(path)})}
    else
      {:error, :enoent} -> {:error, :image_not_ready}
      {:error, :image_invalid} -> {:error, :image_invalid}
      {:error, _} -> {:error, :image_snapshot_unavailable}
    end
  end

  defp inspect_image(path) do
    limit = Attachments.max_dimension()

    case ImageInfo.inspect_file(path) do
      {:ok, %{width: width, height: height} = info} when width <= limit and height <= limit ->
        {:ok, info}

      {:error, {:file, _}} ->
        {:error, :image_snapshot_unavailable}

      _ ->
        {:error, :image_invalid}
    end
  end

  defp checksum(path) do
    path
    |> File.stream!(128 * 1024)
    |> Enum.reduce(:crypto.hash_init(:sha256), fn bytes, state ->
      :crypto.hash_update(state, bytes)
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end
end
