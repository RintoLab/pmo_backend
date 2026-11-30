defmodule RintoPMO.Notify do
  @moduledoc "Admission, receipts and default-bot selection for the internal notification relay."

  import Ecto.Query, except: [update: 2, update: 3]

  alias RintoPMO.Notify.{Bot, Delivery, DispatchWorker, Payload}
  alias RintoPMO.Repo

  @window_seconds 60
  @admission_lock 1_958_117_210

  def config(key, default \\ nil),
    do: Application.get_env(:rinto_pmo, __MODULE__, []) |> Keyword.get(key, default)

  def now do
    clock = config(:clock, &DateTime.utc_now/0)
    DateTime.truncate(clock.(), :microsecond)
  end

  def submit(params) do
    with {:ok, payload} <- Payload.normalize(params) do
      digest = Payload.digest(payload)

      Repo.transact(fn -> admit_or_replay(payload, digest) end)
    end
  rescue
    _exception in [DBConnection.ConnectionError, Postgrex.Error, Ecto.ConstraintError] ->
      {:error, :admission_unavailable}
  end

  def receipt(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Delivery{} = delivery <- Repo.one(from d in receipts(), where: d.id == ^uuid) do
      {:ok, delivery}
    else
      _missing -> {:error, :not_found}
    end
  end

  def bot(id), do: fetch(Bot, id)
  def bots, do: Repo.all(from bot in Bot, order_by: [asc: bot.inserted_at, asc: bot.id])

  def set_default(id, version) do
    Repo.transact(fn ->
      admission_lock!()

      with {:ok, bot} <- lock_bot(id),
           :ok <- check_default_candidate(bot, version) do
        Repo.update_all(from(other in Bot, where: other.default and other.id != ^bot.id),
          set: [default: false, updated_at: now()]
        )

        update(bot, default: true)
      end
    end)
  end

  defp check_default_candidate(%Bot{state: "ready", binding_version: version}, version), do: :ok
  defp check_default_candidate(_bot, _version), do: {:error, :bot_not_ready}

  def lock_bot(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Bot{} = bot <- Repo.one(from row in Bot, where: row.id == ^uuid, lock: "FOR UPDATE") do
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

  defp admit_or_replay(payload, digest) do
    admission_lock!()

    case Repo.get_by(receipts(), source: payload["source"], event_id: payload["event_id"]) do
      %Delivery{digest: ^digest} = previous -> {:ok, {previous, true}}
      %Delivery{} -> {:error, :idempotency_conflict}
      nil -> admit(payload, digest, now())
    end
  end

  defp admit(payload, digest, now) do
    with true <- Payload.allowed_link?(payload, config(:link_origins, [])),
         %Bot{} = bot <- Repo.one(from bot in Bot, where: bot.default and bot.state == "ready"),
         :ok <- check_rate(now),
         {:ok, delivery} <- insert_delivery(bot, delivery_fields(payload, digest), now) do
      {:ok, {delivery, false}}
    else
      false -> {:error, :invalid_link}
      nil -> {:error, :default_bot_not_ready}
      {:error, {:rate_limited, _seconds}} = error -> error
      {:error, _reason} -> {:error, :admission_unavailable}
    end
  end

  defp delivery_fields(payload, digest) do
    %{
      kind: "business",
      source: payload["source"],
      event_id: payload["event_id"],
      payload: payload,
      digest: digest,
      priority: if(payload["urgency"] == "urgent", do: 1, else: 0)
    }
  end

  defp check_rate(now) do
    cutoff = DateTime.add(now, -@window_seconds)
    max = config(:rate_limit, 5)
    offset = max - 1

    blocking =
      Repo.one(
        from delivery in Delivery,
          where: delivery.kind == "business" and delivery.inserted_at > ^cutoff,
          order_by: [desc: delivery.inserted_at],
          offset: ^offset,
          limit: 1,
          select: delivery.inserted_at
      )

    if blocking do
      release_at = DateTime.add(blocking, @window_seconds)
      remaining_us = DateTime.diff(release_at, now, :microsecond)
      {:error, {:rate_limited, max(1, div(remaining_us + 999_999, 1_000_000))}}
    else
      :ok
    end
  end
end
