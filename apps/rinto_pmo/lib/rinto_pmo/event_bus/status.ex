defmodule RintoPMO.EventBus.Status do
  @moduledoc "Read-only receipt and target evidence for trusted in-process callers."
  import Ecto.Query

  alias RintoPMO.EventBus.{
    ApprovalCard,
    ApprovalDecision,
    Delivery,
    Identity,
    InboundWebhook,
    Instance,
    Receipt,
    Target
  }

  alias RintoPMO.Repo

  def lookup({nil, source, event_id}),
    do: fetch(from r in by_event(source, event_id), where: is_nil(r.inbound_webhook_id))

  def lookup({id, source, event_id}),
    do: fetch(from r in by_event(source, event_id), where: r.inbound_webhook_id == ^id)

  def lookup({source, event_id}) do
    # Bound candidate receipts, never the rows joined to their deliveries.
    ids = from r in by_event(source, event_id), limit: 2, select: r.id
    fetch(from r in Receipt, where: r.id in subquery(ids))
  end

  def lookup(id), do: fetch(from r in Receipt, where: r.id == ^id)

  defp by_event(source, event_id),
    do: from(r in Receipt, where: r.source == ^source and r.event_id == ^event_id)

  # Read the entire report from a single snapshot, even while workers commit.
  defp fetch(receipts) do
    rows =
      Repo.all(
        from r in receipts,
          left_join: w in InboundWebhook,
          on: w.id == r.inbound_webhook_id,
          left_join: p in Oban.Job,
          on: p.id == r.job_id,
          left_join: i in Instance,
          on: i.receipt_id == r.id,
          left_join: d in Delivery,
          on: d.instance_id == i.id,
          left_join: t in Target,
          on: t.id == d.target_id,
          left_join: j in Oban.Job,
          on: j.id == d.job_id,
          left_join: decision in ApprovalDecision,
          on: decision.receipt_id == r.id,
          left_join: card in ApprovalCard,
          on: card.decision_revision_id == decision.revision_id,
          left_join: card_target in Target,
          on: card_target.id == card.target_id,
          left_join: card_job in Oban.Job,
          on: card_job.id == card.job_id,
          order_by: [d.id, card.target_id, card.delivery_id],
          select: {
            struct(r, [
              :id,
              :inbound_webhook_id,
              :accepted_at,
              :routing_error,
              :failed,
              :source,
              :type,
              :event_id,
              :payload
            ]),
            {w.name, struct(p, [:state, :scheduled_at])},
            struct(i, [:result]),
            decision,
            {d, struct(j, [:state, :scheduled_at]), t.logical_id},
            {card, struct(card_job, [:state, :scheduled_at]), card_target.logical_id}
          }
      )

    case Enum.uniq_by(rows, fn {r, _, _, _, _, _} -> r.id end) do
      [] ->
        {:error, :not_found}

      [_, _ | _] ->
        {:error, :ambiguous}

      [{r, {name, job}, instance, decision, _, _}] ->
        # The two collections are independent even when both have multiple rows.
        ordinary =
          for {_, _, _, _, {%Delivery{} = d, j, logical}, _} <- rows,
              do: delivery(d, j, logical)

        synced =
          for {_, _, _, _, _, {%ApprovalCard{} = c, j, logical}} <- rows,
              do: approval_card(c, j, logical)

        {:ok,
         %{
           receipt_id: r.id,
           inbound_webhook_id: r.inbound_webhook_id,
           inbound_webhook_name: name,
           source: r.source,
           type: r.type,
           event_id: r.event_id,
           original_event_id: Identity.original(r, r.payload["run_id"], r.payload["run_attempt"]),
           accepted_at: r.accepted_at,
           accepted_event: accepted_event(r),
           processing: processing(r, instance, job, synced),
           deliveries: Enum.uniq_by(ordinary, & &1.delivery_id),
           approval_sync: approval_sync(decision, synced)
         }}
    end
  end

  # Only this declared event exposes its payload, never the normalized routing source.
  defp accepted_event(%Receipt{source: "external/multica", type: "agent.notification"} = r) do
    %{source: "multica", event_id: r.event_id, type: r.type, payload: r.payload}
  end

  defp accepted_event(_), do: nil

  defp approval_sync(nil, _cards), do: nil

  defp approval_sync(decision, cards) do
    %{
      revision_id: decision.revision_id,
      decision: decision.decision,
      reason: decision.reason,
      cards: Enum.uniq_by(cards, & &1.delivery_id)
    }
  end

  defp processing(r, instance, job, synced) do
    state =
      cond do
        match?(%Instance{result: "no_match"}, instance) and synced != [] -> "approval_sync"
        instance -> instance.result
        r.failed -> "failed"
        true -> schedule(job)
      end

    %{
      state: state,
      reason: if(!instance, do: r.routing_error),
      next_attempt_at: if(!instance and !r.failed, do: next_attempt(job))
    }
  end

  def delivery(d, job, logical_id) do
    state = delivery_state(d, job)

    %{
      delivery_id: d.id,
      rule_id: d.rule_id,
      target_id: logical_id || d.target_id,
      version_id: d.target_id,
      channel: d.channel,
      attempts: d.attempts,
      state: state,
      uncertain: d.uncertain,
      reason: d.reason,
      next_attempt_at: if(state in ["pending", "retrying"], do: next_attempt(job))
    }
  end

  defp approval_card(c, job, logical_id) do
    state = approval_card_state(c, job)

    %{
      delivery_id: c.delivery_id,
      target_id: logical_id || c.target_id,
      version_id: c.target_id,
      message_id: c.message_id,
      attempts: c.attempts,
      state: state,
      uncertain: c.uncertain or state == "unconfirmed",
      reason: c.reason,
      next_attempt_at: if(state in ["pending", "retrying"], do: next_attempt(job))
    }
  end

  defp approval_card_state(%ApprovalCard{state: state}, _job)
       when state in ["succeeded", "failed", "unconfirmed"],
       do: state

  defp approval_card_state(card, job) do
    case schedule(job) do
      state when state in ["pending", "retrying"] -> state
      _inactive when card.uncertain or card.state == "patching" -> "unconfirmed"
      _inactive -> "stopped"
    end
  end

  defp delivery_state(%Delivery{outcome: outcome}, _job)
       when outcome in ["succeeded", "failed", "unconfirmed"],
       do: outcome

  # The last worker can crash after the send fence but before storing a reply.
  # Oban may discard/prune that job without invoking another attempt.
  defp delivery_state(%Delivery{uncertain: true, job_attempt: attempt}, job)
       when not is_nil(attempt) do
    case schedule(job) do
      state when state in ["pending", "retrying"] -> state
      _inactive -> "unconfirmed"
    end
  end

  defp delivery_state(_delivery, job), do: schedule(job)

  defp schedule(%{state: state}) when state in ["cancelled", "discarded"], do: "stopped"
  defp schedule(%{state: "retryable"}), do: "retrying"

  defp schedule(%{state: state}) when state in ["available", "scheduled", "executing"],
    do: "pending"

  defp schedule(_), do: "unconfirmed_no_active_job"

  defp next_attempt(%{state: state, scheduled_at: at}) when state in ["scheduled", "retryable"],
    do: at

  defp next_attempt(_), do: nil
end
