defmodule RintoPMO.Attachments.ChatImages do
  @moduledoc false

  use RintoPMO, :context

  alias RintoPMO.Attachments
  alias RintoPMO.Attachments.{Attachment, ImageInfo, Key, Storage, Upload}
  alias RintoPMO.References
  alias RintoPMO.References.Reference

  def keys(text) do
    if String.contains?(text, "rinto://attachment/") do
      extract_keys(text)
    else
      {:ok, []}
    end
  end

  defp extract_keys(text) do
    case References.extract(text) do
      {:ok, found} ->
        {:ok,
         Enum.uniq(for %{reference: %Reference{type: "attachment", key: key}} <- found, do: key)}

      {:error, _} ->
        {:error, :invalid_request}
    end
  end

  def lock_uploads(_repo, []), do: %{}

  def lock_uploads(repo, keys) do
    ids = Enum.map(keys, &Key.id/1)

    Upload
    |> where([u], u.id in ^ids and u.purpose == :chat_image)
    |> order_by([u], u.id)
    |> lock("FOR UPDATE")
    |> repo.all()
    |> Map.new(&{Key.from_record(&1), &1})
  end

  def pending(_repo, [], _locked), do: {:ok, []}

  def pending(repo, keys, locked) do
    ids = Enum.map(keys, &Key.id/1)

    # Read after locking: if a concurrent bind has committed, treat that key
    # like any other already bound resource rather than trying to reserve it.
    bound =
      Attachment
      |> where([a], a.id in ^ids)
      |> select([a], map(a, [:id, :extension]))
      |> repo.all()
      |> MapSet.new(&Key.from_record/1)

    pending = Enum.reject(keys, &MapSet.member?(bound, &1))

    if Enum.all?(pending, &Map.has_key?(locked, &1)) do
      {:ok, Enum.map(pending, &Map.fetch!(locked, &1))}
    else
      {:error, :image_not_ready}
    end
  end

  def reserve(repo, uploads, actor_id, submission_id) do
    now = DateTime.utc_now()

    if Enum.all?(uploads, &available?(&1, actor_id, now)) do
      each(uploads, fn upload -> snapshot_upload(repo, upload, submission_id) end)
    else
      {:error, :image_not_ready}
    end
  end

  defp available?(
         %Upload{actor_id: owner, chat_submission_id: nil, bind_expires_at: deadline},
         owner,
         now
       ),
       do: DateTime.after?(deadline, now)

  defp available?(_upload, _actor, _now), do: false

  defp snapshot_upload(repo, upload, submission_id) do
    with {:ok, snapshot} <- snapshot(Key.from_record(upload)),
         :ok <- check_deadline(upload),
         {:ok, _} <-
           repo.update(
             Ecto.Changeset.change(upload,
               chat_submission_id: submission_id,
               chat_snapshot: snapshot
             )
           ) do
      :ok
    end
  end

  defp check_deadline(upload) do
    if DateTime.after?(upload.bind_expires_at, DateTime.utc_now()),
      do: :ok,
      else: {:error, :image_not_ready}
  end

  # The final key is server-only. Stream the browser object into a private
  # spool, then inspect, hash and send that very same file. Only its metadata
  # becomes durable here; the caller still needs an acceptance to publish it.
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
      {:ok,
       %{
         "mime_type" => info.mime_type,
         "width" => info.width,
         "height" => info.height,
         "byte_size" => size,
         "checksum" => checksum(path)
       }}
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

  def bind(repo, submission_id, image_ids) do
    uploads =
      repo.all(
        from u in Upload,
          where: u.chat_submission_id == ^submission_id,
          order_by: u.id,
          lock: "FOR UPDATE"
      )

    if Enum.map(uploads, & &1.id) == Enum.sort(image_ids) and uploads != [] do
      each(uploads, &bind_upload(repo, &1))
    else
      {:error, :image_submission_unavailable}
    end
  end

  defp bind_upload(repo, upload) do
    %{
      "mime_type" => mime,
      "width" => width,
      "height" => height,
      "byte_size" => size,
      "checksum" => checksum
    } =
      upload.chat_snapshot

    row = %Attachment{
      id: upload.id,
      actor_id: upload.actor_id,
      filename: upload.filename,
      mime_type: mime,
      width: width,
      height: height,
      byte_size: size,
      checksum: checksum
    }

    with {:ok, _} <- repo.insert(row),
         {:ok, _} <- repo.update(Ecto.Changeset.change(upload, chat_bound: true)) do
      :ok
    end
  end

  def release(repo, submission_id) do
    repo.update_all(
      from(u in Upload, where: u.chat_submission_id == ^submission_id),
      set: [chat_submission_id: nil, chat_snapshot: nil]
    )

    :ok
  end

  def processing?(key, actor_id) do
    case Key.parse(key) do
      {:ok, {id, nil}} ->
        Repo.exists?(
          from u in Upload,
            where:
              u.id == ^id and u.actor_id == ^actor_id and not is_nil(u.chat_submission_id) and
                not u.chat_bound
        )

      _ ->
        false
    end
  end

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end
end
