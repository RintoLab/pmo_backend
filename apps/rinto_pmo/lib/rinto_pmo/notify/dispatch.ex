defmodule RintoPMO.Notify.Dispatch do
  @moduledoc false

  import Ecto.Query

  alias RintoPMO.Notify
  alias RintoPMO.Notify.{Bot, Delivery, Feishu, Tokens}
  alias RintoPMO.Repo

  @dispatch_lock 1_958_117_211
  @attempt_limit 5
  @retry_window 45 * 60
  @lease_seconds 60
  @backoff [2, 10, 30, 120]
  @pending ~w(queued retry_wait)
  @terminal ~w(sent failed unknown)

  # Jobs wake the dispatcher. The receipt table, shared across all nodes, chooses
  # the next eligible row and owns the external send lease.
  def send_next do
    case Repo.transact(&claim/0) do
      {:ok, :idle} ->
        :ok

      {:ok, :skipped} ->
        send_next()

      {:ok, {delivery, bot}} ->
        with :ok <- deliver(delivery, bot), do: recover()

      {:error, _reason} ->
        {:error, :dispatch_unavailable}
    end
  end

  defp claim do
    Notify.lock!(@dispatch_lock)
    now = Notify.now()

    active_lease =
      Repo.exists?(from d in Delivery, where: d.status == "sending" and d.lease_until > ^now)

    if active_lease do
      {:ok, :idle}
    else
      case Repo.one(from d in next_due(now), lock: "FOR UPDATE") do
        nil -> {:ok, :idle}
        delivery -> claim(delivery, now)
      end
    end
  end

  defp claim(delivery, now) do
    ambiguous = delivery.ambiguous or delivery.in_flight

    with {:ok, bot} <- Notify.lock_bot(delivery.bot_id),
         :ok <- binding_current(delivery, bot),
         :ok <- budget(delivery, now) do
      with {:ok, claimed} <-
             Notify.update(delivery,
               status: "sending",
               attempts: delivery.attempts + 1,
               lease_id: Ecto.UUID.generate(),
               lease_until: DateTime.add(now, @lease_seconds),
               next_attempt_at: nil,
               ambiguous: ambiguous,
               in_flight: false
             ) do
        {:ok, {claimed, bot}}
      end
    else
      {:stop, code} ->
        with {:ok, _terminal} <- finish(delivery, final_fields(ambiguous, code), now, ambiguous) do
          {:ok, :skipped}
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp deliver(delivery, bot) do
    result =
      case Tokens.get(bot.id) do
        {:ok, token} -> send_message(delivery, bot, token)
        failure -> failure
      end

    case result do
      :lease_lost -> :ok
      _completed -> record_result(delivery, result)
    end
  end

  defp send_message(delivery, bot, token) do
    case start_external_send(delivery, false) do
      {:ok, current} ->
        case Feishu.send_message(bot, current, token) do
          :token_invalid -> refresh_and_send(current, bot, token)
          result -> result
        end

      refusal ->
        refusal
    end
  end

  defp refresh_and_send(delivery, bot, rejected) do
    # Feishu explicitly declined the first call. Record that before fetching a
    # replacement, so loss of this process during refresh carries no ambiguity.
    with {:ok, current} <- clear_in_flight(delivery),
         {:ok, token} <- Tokens.get(bot.id, rejected),
         {:ok, current} <- start_external_send(current, true) do
      case Feishu.send_message(bot, current, token) do
        :token_invalid -> {:failed, "feishu_token_invalid"}
        result -> result
      end
    end
  end

  defp clear_in_flight(delivery) do
    with_lease(delivery, fn stored, now ->
      Notify.update(stored, in_flight: false, updated_at: now)
    end)
  end

  defp start_external_send(delivery, extra_attempt?) do
    with_lease(delivery, fn stored, now ->
      with {:ok, bot} <- Notify.lock_bot(stored.bot_id),
           :ok <- binding_current(stored, bot),
           :ok <- budget(stored, now, extra_attempt?) do
        Notify.update(stored,
          attempts: stored.attempts + if(extra_attempt?, do: 1, else: 0),
          first_attempt_at: stored.first_attempt_at || now,
          in_flight: true,
          updated_at: now
        )
      end
    end)
  end

  defp with_lease(delivery, operation) do
    case Repo.transact(fn -> apply_lease(delivery, operation) end) do
      {:ok, :lease_lost} -> :lease_lost
      {:ok, {:failed, _code} = failure} -> failure
      other -> other
    end
  end

  defp apply_lease(delivery, operation) do
    now = Notify.now()

    query =
      from d in Delivery,
        where:
          d.id == ^delivery.id and d.lease_id == ^delivery.lease_id and
            d.lease_until > ^now and d.status == "sending",
        lock: "FOR UPDATE"

    case Repo.one(query) do
      nil -> {:ok, :lease_lost}
      stored -> apply_active_lease(stored, operation, Notify.now())
    end
  end

  defp apply_active_lease(stored, operation, now) do
    if DateTime.after?(stored.lease_until, now) do
      case operation.(stored, now) do
        {:stop, code} -> {:ok, {:failed, code}}
        result -> result
      end
    else
      {:ok, :lease_lost}
    end
  end

  defp record_result(delivery, result) do
    case with_lease(delivery, fn stored, now -> complete(stored, result, now) end) do
      {:ok, _updated} -> :ok
      :lease_lost -> :ok
      {:error, _reason} -> {:error, :dispatch_unavailable}
    end
  end

  defp complete(delivery, {:sent, message_id}, now) do
    finish(delivery, [status: "sent", message_id: message_id, sent_at: now, error_code: nil], now)
  end

  defp complete(delivery, {:failed, code}, now),
    do: finish(delivery, final_fields(delivery.ambiguous, code), now)

  defp complete(delivery, {:retry, code, wait, ambiguous}, now) do
    ambiguous = delivery.ambiguous or ambiguous
    next = DateTime.add(now, retry_delay(delivery.attempts, wait))

    case budget(delivery, next) do
      :ok ->
        with {:ok, updated} <-
               Notify.update(delivery,
                 status: "retry_wait",
                 next_attempt_at: next,
                 error_code: code,
                 lease_id: nil,
                 lease_until: nil,
                 in_flight: false,
                 ambiguous: ambiguous,
                 updated_at: now
               ),
             {:ok, _job} <- Notify.enqueue(delivery.id, now, next) do
          {:ok, updated}
        end

      {:stop, _budget} ->
        finish(delivery, final_fields(ambiguous, code), now, ambiguous)
    end
  end

  defp complete(_delivery, {:error, _reason}, _now), do: {:error, :dispatch_unavailable}

  defp finish(delivery, fields, now), do: finish(delivery, fields, now, delivery.ambiguous)

  defp finish(delivery, fields, now, ambiguous) do
    attrs =
      fields ++
        [
          next_attempt_at: nil,
          lease_id: nil,
          lease_until: nil,
          in_flight: false,
          ambiguous: ambiguous,
          updated_at: now
        ]

    with {:ok, updated} <- Notify.update(delivery, attrs),
         :ok <- update_test_bot(updated) do
      {:ok, updated}
    end
  end

  defp update_test_bot(%Delivery{kind: "business"}), do: :ok

  defp update_test_bot(delivery) do
    {state, code} =
      case delivery do
        %Delivery{status: "sent"} -> {"ready", nil}
        %Delivery{status: "unknown"} -> {"blocked", "test_delivery_unknown"}
        %Delivery{error_code: code} -> {"blocked", code}
      end

    Repo.update_all(
      from(bot in Bot,
        where:
          bot.id == ^delivery.bot_id and bot.binding_version == ^delivery.binding_version and
            bot.test_id == ^delivery.id
      ),
      set: [state: state, error_code: code, updated_at: Notify.now()]
    )

    :ok
  end

  defp binding_current(%Delivery{binding_version: version}, %{
         binding_version: version,
         open_id: id
       })
       when is_binary(id),
       do: :ok

  defp binding_current(_delivery, _bot), do: {:stop, "binding_revoked"}

  defp budget(delivery, now, requires_attempt? \\ true) do
    cond do
      requires_attempt? and delivery.attempts >= @attempt_limit ->
        {:stop, "attempt_budget_exhausted"}

      delivery.first_attempt_at &&
          DateTime.diff(now, delivery.first_attempt_at, :microsecond) >= @retry_window * 1_000_000 ->
        {:stop, "retry_window_expired"}

      true ->
        :ok
    end
  end

  defp final_fields(true, code), do: [status: "unknown", error_code: code]
  defp final_fields(false, code), do: [status: "failed", error_code: code]

  defp retry_delay(attempt, wait) do
    backoff = Enum.at(@backoff, attempt - 1, List.last(@backoff))
    jitter = Notify.config(:retry_jitter, &:rand.uniform/1)
    max(backoff + jitter.(max(1, div(backoff, 4))), wait)
  end

  def recover do
    now = Notify.now()

    case Repo.one(from d in next_due(now), select: d.id) do
      nil ->
        :ok

      id ->
        case Notify.enqueue(id, now, now) do
          {:ok, _job} -> :ok
          {:error, _reason} -> {:error, :dispatch_unavailable}
        end
    end
  end

  def prune do
    cutoff = DateTime.add(Notify.now(), -30, :day)

    Repo.update_all(
      from(d in Delivery,
        where: d.status in @terminal and d.updated_at < ^cutoff and not is_nil(d.payload)
      ),
      set: [payload: nil, message_id: nil]
    )

    :ok
  end

  defp next_due(now) do
    from d in Delivery,
      where:
        (d.status in @pending and d.next_attempt_at <= ^now) or
          (d.status == "sending" and d.lease_until <= ^now),
      order_by: [desc: d.priority, asc: d.inserted_at, asc: d.id],
      limit: 1
  end
end
