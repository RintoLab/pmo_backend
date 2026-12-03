defmodule RintoPMO.EventBus.GiteaDelivery do
  @moduledoc false
  import Ecto.Query
  alias RintoPMO.EventBus.{Attempt, BotChannel, Deliver, Delivery, GiteaAssociation, GiteaLinks}
  alias RintoPMO.Repo

  @started "gitea.workflow_run.started"
  @active_states ~w(available scheduled executing retryable)

  # The delivery row is already locked. Both phases take locks in this order;
  # reading the other phase under the association lock must not lock its delivery.
  def prepare(delivery, job, receipt) do
    card = GiteaAssociation.lock(receipt, delivery)

    if receipt.type == @started do
      prepare_start(card, delivery, job, receipt)
    else
      prepare_completion(card, delivery, job, receipt)
    end
  end

  defp prepare_start(card, delivery, job, receipt) do
    card = save(card, start_delivery_id: delivery.id)

    if card.terminal_mode do
      record_without_io(delivery, job, "succeeded", "superseded_by_completion", "start_post")
    else
      begin_io(card, delivery, job, receipt, "start_post", receipt.card_context)
    end
  end

  defp prepare_completion(card, delivery, job, receipt) do
    cond do
      card.terminal_mode ->
        begin_io(card, delivery, job, receipt, card.terminal_mode, card.terminal_context)

      start_active?(card.start_delivery_id) ->
        # Oban snoozing extends the job budget, not the number of network calls.
        {:ok, {:snooze, 5}}

      true ->
        mode = if card.message_id, do: "patch", else: "terminal_post"
        context = completion_context(receipt.card_context, card)

        card =
          save(card,
            complete_delivery_id: delivery.id,
            terminal_mode: mode,
            terminal_context: context
          )

        begin_io(card, delivery, job, receipt, mode, context)
    end
  end

  defp start_active?(nil), do: false

  defp start_active?(delivery_id) do
    Repo.exists?(
      from d in Delivery,
        join: j in Oban.Job,
        on: j.id == d.job_id,
        where: d.id == ^delivery_id and d.attempts > 0,
        where: d.outcome in ["sending", "retry", "pending"] and j.state in @active_states
    )
  end

  defp completion_context(%{"started_at" => _start} = context, _card), do: context
  defp completion_context(context, %{start_delivery_id: nil}), do: context

  defp completion_context(context, card) do
    start =
      Repo.one!(
        from d in Delivery,
          join: i in RintoPMO.EventBus.Instance,
          on: i.id == d.instance_id,
          join: r in RintoPMO.EventBus.Receipt,
          on: r.id == i.receipt_id,
          where: d.id == ^card.start_delivery_id,
          select: r.card_context["started_at"]
      )

    if start, do: Map.put(context, "started_at", start), else: context
  end

  defp begin_io(card, delivery, job, receipt, operation, context) do
    policy = if receipt.card_version == 3, do: :native, else: receipt.card_browser_base
    context = GiteaLinks.recheck(context, receipt.inbound_webhook_id, policy)

    if operation != "start_post" and context != card.terminal_context do
      save(card, terminal_context: context)
    end

    detail = operation_detail(card, operation, %{})
    log_attempt(delivery, detail, "sending", nil)
    save(delivery, attempt_attrs(delivery, job, "sending", "result_unknown", true))

    {:ok,
     {:gitea,
      %{
        card_id: card.id,
        delivery: delivery,
        operation: operation,
        message_id: card.message_id,
        payload: receipt.payload,
        context: context,
        inbound_id: receipt.inbound_webhook_id,
        browser_base: policy
      }}}
  end

  defp record_without_io(delivery, job, state, reason, operation) do
    log_attempt(delivery, %{"operation" => operation}, state, reason)
    save(delivery, attempt_attrs(delivery, job, state, reason, false))
    {:ok, :skip}
  end

  def run(work, job) do
    {result, detail} = BotChannel.deliver_gitea(work)
    outcome = {work.operation, result, detail}
    Repo.transact(fn -> record_result(work, job, outcome) end) |> unwrap_reply()
  end

  defp record_result(%{delivery: previous, card_id: card_id}, job, outcome) do
    current = Repo.one!(from d in Delivery, where: d.id == ^previous.id, lock: "FOR UPDATE")
    fence = {job.id, job.attempt, previous.attempts + 1, "sending"}

    if {current.job_id, current.job_attempt, current.attempts, current.outcome} == fence do
      card = Repo.one!(from c in GiteaAssociation, where: c.id == ^card_id, lock: "FOR UPDATE")
      finish(card, current, job, outcome, previous.uncertain)
    else
      {:ok, :ok}
    end
  end

  defp unwrap_reply({:ok, reply}), do: reply
  defp unwrap_reply({:error, reason}), do: {:error, reason}

  defp finish(%{terminal_mode: mode}, _delivery, _job, {"start_post", _, _}, _prior)
       when not is_nil(mode),
       do: {:ok, :ok}

  defp finish(card, delivery, job, {operation, result, detail}, prior_uncertain) do
    number_in_operation = delivery.attempts - delivery.attempt_offset
    {state, reason, uncertain, reply} = outcome(result, job, prior_uncertain, number_in_operation)

    if operation == "start_post" and state == "succeeded" do
      save(card, message_id: detail["message_id"])
    end

    close_attempt(delivery, state, reason, operation_detail(card, operation, detail))

    if operation == "patch" and state == "failed" and result != :revoked and
         BotChannel.binding_ready?(delivery.target_id) do
      enqueue_fallback(card, delivery)
    else
      save(delivery, outcome: state, reason: reason, uncertain: uncertain)
      {:ok, reply}
    end
  end

  defp enqueue_fallback(card, delivery) do
    case Oban.insert(Deliver.new(%{delivery_id: delivery.id})) do
      {:ok, new_job} ->
        save(card, terminal_mode: "terminal_post")

        save(delivery,
          job_id: new_job.id,
          job_attempt: nil,
          attempt_offset: delivery.attempts,
          outcome: "pending",
          reason: nil,
          uncertain: false
        )

        {:ok, :ok}

      {:error, _reason} ->
        {:error, :enqueue_failed}
    end
  end

  defp operation_detail(card, "patch", detail),
    do: Map.merge(detail, %{"operation" => "patch", "message_id" => card.message_id})

  defp operation_detail(_card, operation, detail), do: Map.put(detail, "operation", operation)

  defp log_attempt(delivery, detail, state, reason) do
    now = DateTime.utc_now()

    Repo.insert!(%Attempt{
      delivery_id: delivery.id,
      number: delivery.attempts + 1,
      started_at: now,
      finished_at: if(state != "sending", do: now),
      state: state,
      reason: reason,
      detail: detail
    })
  end

  defp close_attempt(delivery, state, reason, detail) do
    number = delivery.attempts

    {1, _} =
      Repo.update_all(
        from(a in Attempt, where: a.delivery_id == ^delivery.id and a.number == ^number),
        set: [
          state: state,
          reason: reason,
          detail: detail,
          finished_at: DateTime.utc_now()
        ]
      )
  end

  defp attempt_attrs(delivery, job, state, reason, uncertain) do
    [
      job_attempt: job.attempt,
      attempts: delivery.attempts + 1,
      outcome: state,
      reason: reason,
      uncertain: uncertain
    ]
  end

  defp outcome(:ok, _job, _prior, _number), do: {"succeeded", nil, false, :ok}

  defp outcome({:retry, reason, wait, unknown?}, job, prior, number) do
    uncertain = prior or unknown?
    state = if job.attempt >= job.max_attempts, do: terminal(uncertain), else: "retry"
    {state, reason, uncertain, {:error, {:gitea_retry, reason, wait, number}}}
  end

  defp outcome({:rejected, reason}, _job, prior, _number),
    do: {terminal(prior), reason, prior, {:cancel, :rejected}}

  defp outcome(:revoked, _job, prior, _number),
    do: {terminal(prior), "target_revoked", prior, {:cancel, :target_revoked}}

  defp terminal(true), do: "unconfirmed"
  defp terminal(false), do: "failed"

  defp save(row, attrs), do: Repo.update!(Ecto.Changeset.change(row, attrs))
end
