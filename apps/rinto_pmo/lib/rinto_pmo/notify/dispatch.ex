defmodule RintoPMO.Notify.Dispatch do
  @moduledoc false

  import Ecto.Query

  alias RintoPMO.Notify
  alias RintoPMO.Notify.{ApprovalListeners, Bot, Delivery, Feishu, Tokens}
  alias RintoPMO.Repo

  @dispatch_lock 1_958_117_211
  @attempt_limit 5
  @retry_window 45 * 60
  @lease_seconds 60
  @terminal ~w(sent failed unknown)
  @pending_jobs ~w(available scheduled retryable)

  def run(%Oban.Job{args: %{"id" => id}} = job) do
    case Repo.transact(fn -> claim(id, job) end) do
      {:ok, :idle} -> :ok
      {:ok, {:finished, delivery}} -> reconcile_test(delivery)
      # Oban's queue limit is per node. Defer contention without using a retry attempt.
      {:ok, :busy} -> {:snooze, 1}
      {:ok, {delivery, bot}} -> deliver(delivery, bot, job)
      {:error, _reason} -> {:error, :dispatch_unavailable}
    end
  end

  defp claim(id, job) do
    Notify.lock!(@dispatch_lock)

    case Repo.one(from d in Delivery, where: d.id == ^id, lock: "FOR UPDATE") do
      %Delivery{dispatch_job_id: job_id, status: status} = delivery
      when job_id == job.id and status not in @terminal ->
        now = Notify.now()

        if Repo.exists?(from d in Delivery, where: d.status == "sending" and d.lease_until > ^now) do
          {:ok, :busy}
        else
          claim(delivery, now, job.attempt)
        end

      _stale_or_terminal ->
        {:ok, :idle}
    end
  end

  defp claim(delivery, now, attempt) do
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
               lease_attempt: attempt,
               ambiguous: ambiguous,
               in_flight: false
             ) do
        {:ok, {claimed, bot}}
      end
    else
      {:stop, code} ->
        with {:ok, terminal} <- finish(delivery, final_fields(ambiguous, code), now, ambiguous) do
          {:ok, {:finished, terminal}}
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp deliver(delivery, bot, job) do
    result =
      case Tokens.get(bot.id) do
        {:ok, token} -> send_message(delivery, bot, token)
        failure -> failure
      end

    case result do
      :lease_lost -> :ok
      _completed -> record_result(delivery, result, job)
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

  defp record_result(delivery, result, job) do
    last? = job.attempt >= job.max_attempts

    case with_lease(delivery, fn stored, now -> complete(stored, result, now, last?) end) do
      {:ok, %{status: "retry_wait"}} ->
        retry_job(result)

      {:ok, terminal} ->
        reconcile_test(terminal)
        if last? and elem(result, 0) == :retry, do: retry_job(result), else: :ok

      :lease_lost ->
        :ok

      {:error, _reason} ->
        {:error, :dispatch_unavailable}
    end
  end

  defp retry_job({:retry, code, wait, _ambiguous}), do: {:error, {code, wait}}

  defp complete(delivery, {:sent, message_id}, now, _last?) do
    finish(delivery, [status: "sent", message_id: message_id, sent_at: now, error_code: nil], now)
  end

  defp complete(delivery, {:failed, code}, now, _last?),
    do: finish(delivery, final_fields(delivery.ambiguous, code), now)

  defp complete(delivery, {:retry, code, wait, ambiguous}, now, last?) do
    ambiguous = delivery.ambiguous or ambiguous
    # Do not wait for a provider-specified delay that already exceeds our send window.
    earliest = DateTime.add(now, min(wait, @retry_window))

    if not last? and budget(delivery, earliest) == :ok do
      release(delivery, [status: "retry_wait", error_code: code], now, ambiguous)
    else
      finish(delivery, final_fields(ambiguous, code), now, ambiguous)
    end
  end

  defp complete(_delivery, {:error, _reason}, _now, _last?), do: {:error, :dispatch_unavailable}

  defp finish(delivery, fields, now), do: finish(delivery, fields, now, delivery.ambiguous)

  defp finish(delivery, fields, now, ambiguous) do
    with {:ok, updated} <- release(delivery, fields, now, ambiguous),
         :ok <- update_test_bot(updated) do
      {:ok, updated}
    end
  end

  defp release(delivery, fields, now, ambiguous) do
    Notify.update(
      delivery,
      fields ++
        [
          lease_id: nil,
          lease_until: nil,
          lease_attempt: nil,
          in_flight: false,
          ambiguous: ambiguous,
          updated_at: now
        ]
    )
  end

  # The bot state must be committed before the listener manager reads it.
  defp reconcile_test(%Delivery{kind: "test", bot_id: id}), do: ApprovalListeners.reconcile(id)
  defp reconcile_test(_delivery), do: :ok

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

  # This sweep only repairs lost send leases, never deliveries awaiting Oban's backoff.
  def recover do
    now = Notify.now()
    ids = Repo.all(from d in expired_leases(now), select: d.id, limit: 50)

    Enum.reduce_while(ids, :ok, fn id, :ok -> recover_one(id, now) end)
  end

  defp recover_one(id, now) do
    case Repo.transact(fn -> recover_lease(id, now) end) do
      {:ok, result} ->
        reconcile_test(result)
        {:cont, :ok}

      {:error, _reason} ->
        {:halt, {:error, :dispatch_unavailable}}
    end
  end

  defp recover_lease(id, now) do
    case Repo.one(from d in expired_leases(now), where: d.id == ^id, lock: "FOR UPDATE") do
      nil ->
        {:ok, :idle}

      delivery ->
        job =
          Repo.one(
            from j in Oban.Job, where: j.id == ^delivery.dispatch_job_id, lock: "FOR UPDATE"
          )

        recover_job(delivery, job, now)
    end
  end

  defp recover_job(_delivery, %Oban.Job{state: state}, _now) when state in @pending_jobs,
    do: {:ok, :pending}

  defp recover_job(delivery, %Oban.Job{state: "executing", attempt: attempt}, _now)
       when attempt > delivery.lease_attempt,
       do: {:ok, :pending}

  defp recover_job(delivery, job, now) do
    ambiguous = delivery.ambiguous or delivery.in_flight
    remaining = remaining_attempts(job)

    with :ok <- Oban.cancel_job(delivery.dispatch_job_id) do
      case budget(delivery, now) do
        :ok -> replace_or_finish(delivery, remaining, now, ambiguous)
        {:stop, code} -> finish(delivery, final_fields(ambiguous, code), now, ambiguous)
      end
    end
  end

  defp remaining_attempts(%Oban.Job{state: state} = job) when state in ["executing", "completed"],
    do: max(0, job.max_attempts - job.attempt)

  defp remaining_attempts(_job), do: 0

  defp replace_or_finish(delivery, 0, now, ambiguous),
    do: finish(delivery, final_fields(ambiguous, "attempt_budget_exhausted"), now, ambiguous)

  defp replace_or_finish(delivery, remaining, now, ambiguous) do
    # A new job ID fences off late acknowledgements from the orphan attempt.
    with {:ok, replacement} <- Notify.enqueue(delivery, max_attempts: remaining) do
      release(delivery, [status: "retry_wait", dispatch_job_id: replacement.id], now, ambiguous)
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

  defp expired_leases(now) do
    from d in Delivery,
      where: d.status == "sending" and d.lease_until <= ^now,
      order_by: [asc: d.lease_until]
  end
end
