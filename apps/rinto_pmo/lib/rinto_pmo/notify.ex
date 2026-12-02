defmodule RintoPMO.Notify do
  @moduledoc "Feishu bot management, binding test deliveries and historical relay receipts."

  import Ecto.Query, except: [update: 2, update: 3]

  alias RintoPMO.Notify.{Bot, Delivery, DispatchWorker}
  alias RintoPMO.Repo

  @admission_lock 1_958_117_210

  def config(key, default \\ nil),
    do: Application.get_env(:rinto_pmo, __MODULE__, []) |> Keyword.get(key, default)

  def now do
    clock = config(:clock, &DateTime.utc_now/0)
    DateTime.truncate(clock.(), :microsecond)
  end

  def receipt(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Delivery{} = delivery <- Repo.one(from d in receipts(), where: d.id == ^uuid) do
      {:ok, delivery}
    else
      _missing -> {:error, :not_found}
    end
  end

  def bot(id), do: find_bot(active_bots(), id)
  def bots, do: Repo.all(from bot in active_bots(), order_by: [asc: bot.inserted_at, asc: bot.id])

  def lock_bot(id), do: find_bot(from(b in active_bots(), lock: "FOR UPDATE"), id)

  @doc false
  # Call inside the transaction that reserves a delivery or selects the bot.
  # The row locks serialize those writes against retirement, not each other.
  def lock_active_bot_ids([]), do: []

  def lock_active_bot_ids(ids) do
    Repo.all(
      from b in active_bots(),
        where: b.id in ^ids,
        order_by: b.id,
        lock: "FOR SHARE",
        select: b.id
    )
  end

  defp active_bots, do: from(b in Bot, where: is_nil(b.deleted_at))

  defp find_bot(query, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Bot{} = bot <- Repo.one(from row in query, where: row.id == ^uuid) do
      {:ok, bot}
    else
      _missing -> {:error, :not_found}
    end
  end

  def fetch(schema, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{} = row <- Repo.get(schema, uuid) do
      {:ok, row}
    else
      _missing -> {:error, :not_found}
    end
  end

  def update(row, fields), do: row |> Ecto.Changeset.change(fields) |> Repo.update()

  def lock!(key), do: Repo.query!("SELECT pg_advisory_xact_lock($1)", [key])
  def admission_lock!, do: lock!(@admission_lock)

  def enqueue(%Delivery{id: id, priority: priority}, opts \\ []) do
    Oban.insert(DispatchWorker.new(%{id: id}, Keyword.put(opts, :priority, 1 - priority)))
  end

  def insert_delivery(bot, fields, now) do
    defaults = %{
      id: Ecto.UUID.generate(),
      bot_id: bot.id,
      binding_version: bot.binding_version,
      status: "queued",
      inserted_at: now,
      updated_at: now
    }

    delivery = struct!(Delivery, Map.merge(defaults, fields))

    with {:ok, job} <- enqueue(delivery),
         {:ok, delivery} <- Repo.insert(%{delivery | dispatch_job_id: job.id}) do
      {:ok, %{delivery | next_attempt_at: job.scheduled_at}}
    end
  end

  defp receipts do
    from d in Delivery,
      left_join: j in Oban.Job,
      on: j.id == d.dispatch_job_id,
      select_merge: %{
        next_attempt_at:
          type(
            fragment(
              "CASE WHEN ? IN ('queued', 'retry_wait') AND ? IN ('available', 'scheduled', 'retryable') THEN ? END",
              d.status,
              j.state,
              j.scheduled_at
            ),
            :utc_datetime_usec
          )
      }
  end
end
