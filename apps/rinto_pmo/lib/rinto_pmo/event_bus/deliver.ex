defmodule RintoPMO.EventBus.Deliver do
  @moduledoc "Executes just one target, using the scheduling budget of its original job."
  use Oban.Worker, queue: :default, max_attempts: 5
  import Ecto.Query

  alias RintoPMO.EventBus.{
    ApprovalCards,
    ApprovalRevision,
    Attempt,
    BotChannel,
    Delivery,
    GiteaDelivery,
    Instance,
    PersistentQueue,
    Receipt,
    Target
  }

  alias RintoPMO.Repo

  @impl true
  def perform(%Oban.Job{args: %{"delivery_id" => id}} = job) do
    case Repo.transact(fn -> prepare(id, job) end) do
      {:ok, :skip} ->
        :ok

      {:ok, :persistent} ->
        deliver_persistent(id, job)

      {:ok, {:gitea, work}} ->
        GiteaDelivery.run(work, job)

      {:ok, {:snooze, _seconds} = reply} ->
        reply

      {:ok, {delivery, work}} ->
        finish(delivery, job, work, send_work(delivery, work))

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def backoff(
        %Oban.Job{
          unsaved_error: %{
            reason: %Oban.PerformError{reason: {:error, {:gitea_retry, _, wait, number}}}
          }
        } = job
      ) do
    # Snoozes count as Oban executions but must not inflate the network backoff.
    max(wait, super(%{job | attempt: number, max_attempts: 5}))
  end

  def backoff(
        %Oban.Job{
          unsaved_error: %{
            reason: %Oban.PerformError{reason: {:error, {:approval_post_retry, wait}}}
          }
        } = job
      ),
      do: max(wait, super(job))

  def backoff(job), do: super(job)

  defp prepare(id, job) do
    delivery = Repo.one!(from d in Delivery, where: d.id == ^id, lock: "FOR UPDATE")

    cond do
      not current_job?(delivery, job) ->
        {:ok, :skip}

      delivery.channel == "persistent" ->
        # Enter a dedicated transaction so only local failures are recoverable here.
        {:ok, :persistent}

      true ->
        prepare_delivery(delivery, job, receipt(delivery.instance_id))
    end
  end

  defp current_job?(delivery, job),
    do:
      job.id == delivery.job_id and delivery.outcome not in ["succeeded", "failed", "unconfirmed"]

  defp deliver_persistent(id, job) do
    case persistent_transaction(id, job, &enqueue_persistent/3) do
      {:ok, :skip} -> :ok
      {:ok, :recorded} -> :ok
      {:error, :storage} -> record_persistent_failure(id, job)
    end
  end

  defp persistent_transaction(id, job, operation) do
    Repo.transact(
      fn ->
        delivery =
          Repo.one!(from(d in Delivery, where: d.id == ^id, lock: "FOR UPDATE"), log: false)

        attempt = delivery.attempt_offset + job.attempt

        if delivery.channel == "persistent" and current_job?(delivery, job) and
             not delivery.uncertain and delivery.attempts < attempt do
          operation.(delivery, attempt, job)
        else
          {:ok, :skip}
        end
      end,
      log: false
    )
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      if PersistentQueue.unavailable?(error),
        do: {:error, :storage},
        else: reraise("persistent delivery storage invariant failed", __STACKTRACE__)
  end

  defp enqueue_persistent(delivery, attempt, _job) do
    query = receipt_query(delivery.instance_id)

    with false <- Repo.exists?(from(r in query, where: r.type == "conversation.stage_completed")),
         :ok <- PersistentQueue.enqueue_locked(delivery) do
      record_persistent_attempt(delivery, attempt, "succeeded", nil)
    else
      true ->
        {:ok, :skip}

      {:error, :not_found} ->
        record_persistent_attempt(delivery, attempt, "failed", "target_revoked")
    end
  end

  defp record_persistent_failure(id, job) do
    # The original transaction is over. If it committed (including an ambiguous
    # commit), its terminal outcome is now visible under the Delivery lock.
    result =
      persistent_transaction(id, job, fn delivery, attempt, job ->
        state = if job.attempt >= job.max_attempts, do: "failed", else: "retry"
        record_persistent_attempt(delivery, attempt, state, "queue_unavailable")
      end)

    case result do
      {:ok, :skip} -> :ok
      _ -> {:error, :queue_unavailable}
    end
  end

  defp record_persistent_attempt(delivery, attempt, state, reason) do
    log_attempt(delivery, attempt, state, reason)

    Repo.update!(
      Ecto.Changeset.change(delivery,
        attempts: attempt,
        outcome: state,
        uncertain: false,
        reason: reason
      ),
      log: false
    )

    {:ok, :recorded}
  end

  defp prepare_delivery(_, _, %Receipt{type: "conversation.stage_completed"}), do: {:ok, :skip}

  defp prepare_delivery(
         %Delivery{channel: "feishu"} = d,
         job,
         %Receipt{card_version: version} = r
       )
       when version in [2, 3] and not is_nil(r.inbound_webhook_id) do
    if (d.job_attempt || 0) >= job.attempt,
      do: {:ok, :skip},
      else: GiteaDelivery.prepare(d, job, r)
  end

  defp prepare_delivery(d, job, receipt) do
    attempt = d.attempt_offset + job.attempt
    if d.attempts >= attempt, do: {:ok, :skip}, else: authorize(d, attempt, receipt)
  end

  defp receipt(instance_id), do: Repo.one!(receipt_query(instance_id))

  defp receipt_query(instance_id) do
    from r in Receipt,
      join: i in Instance,
      on: r.id == i.receipt_id,
      where: i.id == ^instance_id
  end

  defp authorize(d, attempt, receipt) do
    channels = Keyword.get(Application.get_env(:rinto_pmo, RintoPMO.EventBus, []), :channels, %{})
    target = Repo.get!(Target, d.target_id)

    with true <- target.enabled and target.channel == d.channel,
         {:ok, adapter} <- Map.fetch(channels, d.channel),
         {:ok, work} <- work(d, target, adapter, receipt) do
      log_attempt(d, attempt, "sending", nil)
      # Commit before I/O. A crash before recording the reply is not evidence of refusal.
      Repo.update!(
        Ecto.Changeset.change(d,
          attempts: attempt,
          outcome: "sending",
          uncertain: true,
          reason: "result_unknown"
        )
      )

      {:ok, {d, work}}
    else
      {:skip, reason} ->
        stop(d, attempt, reason, if(d.uncertain, do: "unconfirmed", else: "succeeded"))

      false ->
        stop(d, attempt, "target_revoked", terminal(d.uncertain))

      :error ->
        stop(d, attempt, "channel_unconfigured", terminal(d.uncertain))
    end
  end

  defp work(%Delivery{channel: "feishu"} = d, target, adapter, receipt) do
    case ApprovalRevision.classify(receipt) do
      # A recovered execution cannot prove what the previous POST did. Do not
      # rely on the provider's time-limited UUID dedupe to retry blindly.
      {:candidate, _} when d.uncertain ->
        {:skip, "approval_post_result_unknown"}

      {:candidate, type} ->
        with {:ok, card} <- ApprovalCards.claim(d, target, receipt, type),
             do: {:ok, {:approval, card, receipt, type}}

      _ ->
        work_for_channel(adapter, receipt)
    end
  end

  defp work(_d, _target, adapter, receipt), do: work_for_channel(adapter, receipt)

  defp work_for_channel(adapter, receipt),
    do: {:ok, {:channel, adapter, Map.take(receipt, [:source, :event_id, :type, :payload])}}

  defp send_work(_d, {:approval, card, receipt, type}),
    do: BotChannel.send_approval(card, receipt, type)

  defp send_work(d, {:channel, adapter, envelope}),
    do: adapter.send_event(d.target_id, d.id, envelope)

  defp stop(d, attempt, reason, state) do
    log_attempt(d, attempt, state, reason)
    Repo.update!(Ecto.Changeset.change(d, attempts: attempt, outcome: state, reason: reason))
    {:ok, :skip}
  end

  defp finish(d, job, work, result) do
    {attrs, reply, detail} = result_attrs(work, result, job, d.uncertain)
    number = d.attempt_offset + job.attempt
    # Fence the result by both the job and global attempt number.
    {:ok, _} =
      Repo.transact(fn ->
        {updated, _} =
          Repo.update_all(
            from(row in Delivery,
              where: row.id == ^d.id and row.job_id == ^job.id and row.attempts == ^number
            ),
            set: attrs
          )

        Repo.update_all(from(a in Attempt, where: a.delivery_id == ^d.id and a.number == ^number),
          set: [
            state: attrs[:outcome],
            reason: attrs[:reason],
            detail: detail,
            finished_at: DateTime.utc_now()
          ]
        )

        if updated == 1 do
          record_approval_receipt(work, result)
        end

        {:ok, :recorded}
      end)

    reply
  end

  defp record_approval_receipt({:approval, card, _, _}, {:sent, detail}),
    do: ApprovalCards.record_sent(card, Map.fetch!(detail, "message_id"))

  defp record_approval_receipt(_, _), do: :ok

  defp result_attrs({:approval, _, _, _}, result, job, _prior),
    do: approval_outcome(result, job)

  defp result_attrs(_, result, job, prior) do
    {result, detail} = observation(result)
    {attrs, reply} = outcome(result, job, prior)
    {attrs, reply, detail}
  end

  defp approval_outcome({:sent, detail}, _),
    do: {[outcome: "succeeded", uncertain: false, reason: nil], :ok, detail}

  defp approval_outcome({:retry, reason, wait}, job) do
    state = if job.attempt >= job.max_attempts, do: "failed", else: "retry"

    {[outcome: state, uncertain: false, reason: reason], {:error, {:approval_post_retry, wait}},
     nil}
  end

  defp approval_outcome({:unknown, reason}, _),
    do: {[outcome: "unconfirmed", uncertain: true, reason: reason], :ok, nil}

  defp approval_outcome({:rejected, reason}, _),
    do: {[outcome: "failed", uncertain: false, reason: reason], :ok, nil}

  defp approval_outcome({:skipped, reason}, _),
    do: {[outcome: "succeeded", uncertain: false, reason: reason], :ok, nil}

  defp observation({:observed, result, detail}), do: {result, detail}
  defp observation(result), do: {result, nil}

  defp log_attempt(delivery, number, state, reason) do
    now = DateTime.utc_now()

    Repo.insert!(%Attempt{
      delivery_id: delivery.id,
      number: number,
      started_at: now,
      finished_at: if(state != "sending", do: now),
      state: state,
      reason: reason
    })
  end

  defp outcome(:ok, _, _), do: {[outcome: "succeeded", uncertain: false, reason: nil], :ok}

  defp outcome({:error, reason}, job, prior) when reason in [:temporary, :rejected, :unknown] do
    uncertain = prior or reason == :unknown

    state =
      if reason == :rejected or job.attempt >= job.max_attempts,
        do: terminal(uncertain),
        else: "retry"

    reply = if reason == :rejected, do: {:cancel, :rejected}, else: {:error, reason}
    {[outcome: state, uncertain: uncertain, reason: Atom.to_string(reason)], reply}
  end

  defp terminal(true), do: "unconfirmed"
  defp terminal(false), do: "failed"
end
