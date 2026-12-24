defmodule RintoPMO.Attachments.Dedicated do
  @moduledoc false

  import Ecto.Query

  alias RintoPMO.Attachments.{Attachment, Key, Lifecycle, Storage, Upload}
  alias RintoPMO.References.Guard

  # A location has only server-resolved IDs. The business caller validates and
  # locks its object before invoking this function. Every reference, including
  # unchanged text inherited from the preceding edit, is checked again.
  def bind(repo, location, texts, actor_id, can_read_origin?) do
    true = repo.in_transaction?()

    with :ok <- normalize_error(Guard.check_all(texts, ["attachment"])),
         {:ok, keys} <- Lifecycle.reference_keys(texts) do
      lock_and_bind(repo, location, Enum.sort(keys), actor_id, can_read_origin?)
    end
  end

  def rebind(repo, location, texts, actor_id, can_read_origin?) do
    true = repo.in_transaction?()

    with :ok <- normalize_error(Guard.check_all(texts, ["attachment"])),
         {:ok, keys} <- Lifecycle.reference_keys(texts) do
      rebind_keys(repo, location, Enum.sort(keys), actor_id, can_read_origin?)
    end
  end

  defp rebind_keys(repo, location, [], _actor_id, _can_read_origin?) do
    prune_location(repo, location, [])
    :ok
  end

  defp rebind_keys(repo, location, sorted, actor_id, can_read_origin?) do
    with :ok <- lock_and_bind(repo, location, sorted, actor_id, can_read_origin?) do
      prune_location(repo, location, Enum.map(sorted, &Key.id/1))
      :ok
    end
  end

  def delete_location(repo, %{
        document_id: doc_id,
        revision_id: rev_id,
        annotation_id: aid,
        reply_id: rid
      }) do
    true = repo.in_transaction?()

    query =
      from(x in "dedicated_attachment_references",
        where:
          x.document_id == type(^doc_id, UUIDv7) and
            x.revision_id == type(^rev_id, UUIDv7)
      )

    query =
      cond do
        not is_nil(rid) and not is_nil(aid) ->
          where(
            query,
            [x],
            x.annotation_id == type(^aid, UUIDv7) and x.reply_id == type(^rid, UUIDv7)
          )

        not is_nil(aid) ->
          where(query, [x], x.annotation_id == type(^aid, UUIDv7))

        true ->
          where(query, [x], is_nil(x.annotation_id) and is_nil(x.reply_id))
      end

    repo.delete_all(query)
    :ok
  end

  defp prune_location(repo, location, keep_ids) do
    query =
      from(x in "dedicated_attachment_references",
        where:
          x.document_id == type(^location.document_id, UUIDv7) and
            x.revision_id == type(^location.revision_id, UUIDv7)
      )

    query =
      case location.annotation_id do
        nil -> where(query, [x], is_nil(x.annotation_id))
        aid -> where(query, [x], x.annotation_id == type(^aid, UUIDv7))
      end

    query =
      case location.reply_id do
        nil -> where(query, [x], is_nil(x.reply_id))
        rid -> where(query, [x], x.reply_id == type(^rid, UUIDv7))
      end

    query =
      case keep_ids do
        [] -> query
        ids -> where(query, [x], x.attachment_id not in type(^ids, {:array, UUIDv7}))
      end

    repo.delete_all(query)
    :ok
  end

  defp lock_and_bind(_repo, _location, [], _actor, _read?), do: :ok

  defp lock_and_bind(repo, location, keys, actor, read?) do
    ids = Enum.map(keys, &Key.id/1)

    locked =
      from(u in Upload,
        where: u.id in ^ids and u.purpose == :general,
        order_by: u.id,
        lock: "FOR UPDATE"
      )
      |> repo.all()
      |> Map.new(&{Key.from_record(&1), &1})

    bound =
      from(a in Attachment, where: a.id in ^ids, order_by: a.id, lock: "FOR SHARE")
      |> repo.all()
      |> Map.new(&{Key.from_record(&1), &1})

    Enum.reduce_while(keys, :ok, fn key, :ok ->
      case resolve(repo, location, actor, bound[key], locked[key], read?) do
        {:ok, row} ->
          fields = Map.merge(location, %{id: UUIDv7.generate(), attachment_id: row.id})

          repo.insert_all("dedicated_attachment_references", [dump_location(fields)],
            on_conflict: :nothing
          )

          {:cont, :ok}

        {:error, _} ->
          {:halt,
           {:error,
            {:validation_error, %{attachments: ["reference is not available at this location"]}}}}
      end
    end)
  end

  defp resolve(
         _repo,
         _target,
         actor,
         %Attachment{is_dedicated: false, provenance: :legacy_shared, actor_id: actor} = row,
         _,
         _
       ),
       do: {:ok, row}

  defp resolve(repo, target, _actor, %Attachment{is_dedicated: true} = row, _, read?) do
    origin =
      from(x in "dedicated_attachment_references",
        where:
          x.attachment_id == type(^row.id, UUIDv7) and
            x.document_id == type(^target.document_id, UUIDv7),
        select: %{
          revision_id: type(x.revision_id, UUIDv7),
          annotation_id: type(x.annotation_id, UUIDv7)
        }
      )
      |> repo.all()

    if Enum.any?(origin, &(compatible?(&1, target) and read?.(&1))),
      do: {:ok, row},
      else: {:error, :attachment_not_found}
  end

  defp resolve(repo, _target, actor, nil, upload, _read?),
    do: Lifecycle.promote_dedicated(repo, upload, actor)

  defp resolve(_, _, _, _, _, _), do: {:error, :attachment_not_found}

  defp compatible?(%{annotation_id: nil}, _target), do: true

  defp compatible?(origin, target),
    do: origin.annotation_id == target.annotation_id and origin.revision_id == target.revision_id

  def locate(repo, location, id_or_key) do
    with {:ok, {attachment_id, extension}} <- Key.parse(id_or_key),
         true <- present?(repo, location, attachment_id),
         %Attachment{} = row <- repo.get(Attachment, attachment_id),
         true <- row.is_dedicated or row.provenance == :legacy_shared,
         true <- is_nil(extension) or row.extension == extension do
      {:ok, row}
    else
      _ -> {:error, :not_found}
    end
  end

  defp present?(repo, location, attachment) do
    location
    |> Map.put(:attachment_id, attachment)
    |> Enum.reduce("dedicated_attachment_references", fn
      {field, nil}, query -> where(query, [x], is_nil(field(x, ^field)))
      {field, value}, query -> where(query, [x], field(x, ^field) == type(^value, UUIDv7))
    end)
    |> repo.exists?()
  end

  def read(%Attachment{} = located) do
    case Storage.read(Key.from_record(located)) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, _} -> {:error, :attachment_unreadable}
    end
  end

  defp dump_location(fields) do
    Map.new(fields, fn
      {key, nil} -> {key, nil}
      {key, value} -> {key, Ecto.UUID.dump!(value)}
    end)
  end

  defp normalize_error({:error, code, detail}), do: {:error, {code, detail}}
  defp normalize_error(other), do: other
end
