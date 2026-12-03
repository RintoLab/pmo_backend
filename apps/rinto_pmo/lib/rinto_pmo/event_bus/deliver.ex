defmodule RintoPMO.EventBus.Deliver do
  @moduledoc "Executes just one target, using the scheduling budget of its original job."
  use Oban.Worker, queue: :default, max_attempts: 5
  import Ecto.Query
  alias RintoPMO.EventBus.{Attempt, Delivery, GiteaDelivery, Instance, Receipt, Target}
  alias RintoPMO.Repo

  @impl true
  def perform(%Oban.Job{args: %{"delivery_id" => id}} = job) do
    case Repo.transact(fn -> prepare(id, job) end) do
      {:ok, :skip} ->
        :ok

      {:ok, {:gitea, work}} ->
        GiteaDelivery.run(work, job)

      {:ok, {:snooze, _seconds} = reply} ->
        reply

      {:ok, {delivery, adapter, envelope, uncertain}} ->
        result = adapter.send_event(delivery.target_id, id, envelope)
        finish(delivery, job, result, uncertain)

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

  def backoff(job), do: super(job)

  defp prepare(id, job) do
    delivery = Repo.one!(from d in Delivery, where: d.id == ^id, lock: "FOR UPDATE")

    if job.id != delivery.job_id or delivery.outcome in ["succeeded", "failed", "unconfirmed"] do
      {:ok, :skip}
    else
      receipt = receipt(delivery.instance_id)
      prepare_delivery(delivery, job, receipt)
    end
  end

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

  defp receipt(instance_id) do
    Repo.one!(
      from i in Instance,
        join: r in Receipt,
        on: r.id == i.receipt_id,
        where: i.id == ^instance_id,
        select: r
    )
  end

  defp authorize(d, attempt, receipt) do
    channels = Keyword.get(Application.get_env(:rinto_pmo, RintoPMO.EventBus, []), :channels, %{})
    target = Repo.get!(Target, d.target_id)

    with true <- target.enabled and target.channel == d.channel,
         {:ok, adapter} <- Map.fetch(channels, d.channel) do
      envelope = Map.take(receipt, [:source, :event_id, :type, :payload])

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

      {:ok, {d, adapter, envelope, d.uncertain}}
    else
      false -> stop(d, attempt, "target_revoked")
      :error -> stop(d, attempt, "channel_unconfigured")
    end
  end

  defp stop(d, attempt, reason) do
    log_attempt(d, attempt, terminal(d.uncertain), reason)

    Repo.update!(
      Ecto.Changeset.change(d, attempts: attempt, outcome: terminal(d.uncertain), reason: reason)
    )

    {:ok, :skip}
  end

  defp finish(d, job, result, previously_uncertain) do
    {result, detail} = observation(result)
    {attrs, reply} = outcome(result, job, previously_uncertain)
    number = d.attempt_offset + job.attempt
    # Fence the result by both the job and global attempt number.
    {:ok, _} =
      Repo.transact(fn ->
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

        {:ok, :recorded}
      end)

    reply
  end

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
