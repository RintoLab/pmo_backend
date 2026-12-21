defmodule RintoPMO.EventBus.PersistentQueue do
  @moduledoc "A bounded channel window with a shared, monotonic read prefix."
  import Ecto.Query

  alias RintoPMO.EventBus.{ChannelMessage, Delivery, Instance, Receipt, Routing, Targets}
  alias RintoPMO.Repo

  @capacity 1_000
  @max_seq 9_223_372_036_854_775_807
  # Ecto query events include params and raw result rows, not only timings.
  @private_query [log: false, telemetry_event: nil]

  # Called only inside Deliver's transaction, with the original Delivery locked.
  @doc false
  def enqueue_locked(%Delivery{channel: "persistent", target_id: id, id: delivery_id}) do
    with {:ok, _target} <- lock_channel({:id, id}) do
      rows = channel_rows(id)
      seq = (Repo.aggregate(rows, :max, :seq, log: false) || 0) + 1

      Repo.insert!(%ChannelMessage{channel_id: id, seq: seq, delivery_id: delivery_id},
        log: false
      )

      Repo.delete_all(from(m in rows, where: m.seq <= ^(seq - @capacity)), log: false)
      :ok
    end
  end

  def pull(body) do
    with {:ok, selector, mode, limit, after_seq} <- parse(body) do
      fetch(selector, mode, limit, after_seq)
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      if unavailable?(error),
        do: {:error, :queue_unavailable},
        else: reraise("channel query failed", __STACKTRACE__)
  end

  @doc false
  def unavailable?(%DBConnection.ConnectionError{}), do: true

  def unavailable?(%Postgrex.Error{postgres: %{pg_code: "08" <> _}}), do: true

  def unavailable?(%Postgrex.Error{postgres: %{code: code}}),
    do:
      code in [
        :serialization_failure,
        :deadlock_detected,
        :lock_not_available,
        :query_canceled,
        :admin_shutdown,
        :crash_shutdown,
        :cannot_connect_now,
        :too_many_connections,
        :disk_full
      ]

  def unavailable?(_), do: false

  defp lock_channel(selector) do
    query = Targets.persistent_query(selector)

    case Repo.one(
           from(t in query, lock: "FOR NO KEY UPDATE", select: {t.id, t.name}),
           @private_query
         ) do
      nil -> {:error, :not_found}
      target -> {:ok, target}
    end
  end

  defp channel_rows(id), do: from(m in ChannelMessage, where: m.channel_id == ^id)

  defp envelope(query) do
    from m in query,
      join: d in Delivery,
      on: d.id == m.delivery_id,
      join: i in Instance,
      on: i.id == d.instance_id,
      join: r in Receipt,
      on: r.id == i.receipt_id,
      select: %{
        seq: m.seq,
        delivery_id: m.delivery_id,
        read_at: m.read_at,
        source: r.source,
        event_id: r.event_id,
        type: r.type,
        payload: r.payload
      }
  end

  defp fetch(selector, "read", limit, after_seq) do
    targets = Targets.persistent_query(selector)

    page =
      from(m in ChannelMessage,
        where: m.channel_id == parent_as(:channel).id and m.seq > ^after_seq,
        where: not is_nil(m.read_at),
        order_by: [asc: m.seq],
        limit: ^limit
      )
      |> envelope()

    # No lock and no second snapshot. A channel with no rows still has a target row.
    query =
      from t in targets,
        as: :channel,
        left_lateral_join: m in subquery(page),
        on: true,
        order_by: [asc: m.seq],
        select: {t.id, t.name, m}

    case Repo.all(query, @private_query) do
      [] ->
        {:error, :not_found}

      [{id, name, _} | _] = rows ->
        response({id, name}, for({_, _, %{seq: seq} = m} <- rows, is_integer(seq), do: m))
    end
  end

  defp fetch(selector, "unread", limit, _after_seq) do
    Repo.transact(
      fn ->
        with {:ok, {id, _name} = target} <- lock_channel(selector) do
          response(target, mark_unread(id, limit))
        end
      end,
      @private_query
    )
  end

  defp mark_unread(id, limit) do
    # This statement takes a fresh snapshot after the target lock has been acquired.
    rows = channel_rows(id)
    unread = from m in rows, where: is_nil(m.read_at)
    seqs = Repo.all(from(m in unread, order_by: m.seq, limit: ^limit, select: m.seq), log: false)

    case seqs do
      [] -> []
      _ -> mark_and_load(rows, unread, seqs)
    end
  end

  defp mark_and_load(rows, unread, seqs) do
    {count, marked} =
      Repo.update_all(
        from(m in unread, where: m.seq in ^seqs, select: m.seq),
        [set: [read_at: DateTime.utc_now()]],
        log: false
      )

    items =
      from(m in rows, where: m.seq in ^marked, order_by: m.seq)
      |> envelope()
      |> Repo.all(@private_query)

    if count != length(seqs) or count != length(items), do: raise("channel batch was incomplete")
    items
  end

  defp response({id, name}, rows) do
    messages = Enum.map(rows, fn row -> %{row | seq: Integer.to_string(row.seq)} end)
    {:ok, %{channel_id: id, channel_name: name, messages: messages}}
  end

  defp parse(%{"mode" => mode} = params) when mode in ["unread", "read"] do
    keys =
      ~w(channel_id channel_name mode limit) ++ if(mode == "read", do: ~w(after_seq), else: [])

    limit = Map.get(params, "limit", 20)

    with true <- Map.keys(params) -- keys == [] and is_integer(limit) and limit in 1..100,
         {:ok, selector} <- selector(Map.take(params, ~w(channel_id channel_name))),
         {:ok, after_seq} <- cursor(Map.get(params, "after_seq", "0")) do
      {:ok, selector, mode, limit, after_seq}
    else
      _ -> {:error, :invalid_fields}
    end
  end

  defp parse(_), do: {:error, :invalid_fields}

  defp selector(%{"channel_id" => raw} = fields) when map_size(fields) == 1 do
    with {:ok, id} <- Routing.cast_id(raw), do: {:ok, {:id, id}}
  end

  defp selector(%{"channel_name" => raw} = fields) when map_size(fields) == 1 do
    with {:ok, name} <- Targets.channel_name(raw), do: {:ok, {:name, name}}
  end

  defp selector(_), do: :error

  defp cursor(value) when is_binary(value) and byte_size(value) > 0 do
    with significant <- trim_zeroes(value),
         true <- byte_size(significant) <= 19,
         true <- digits?(significant),
         {seq, ""} when seq <= @max_seq <-
           Integer.parse(if(significant == "", do: "0", else: significant)) do
      {:ok, seq}
    else
      _ -> :error
    end
  end

  defp cursor(_), do: :error

  defp trim_zeroes(<<?0, rest::binary>>), do: trim_zeroes(rest)
  defp trim_zeroes(value), do: value

  defp digits?(<<d, rest::binary>>) when d in ?0..?9, do: digits?(rest)
  defp digits?(value), do: value == ""
end
