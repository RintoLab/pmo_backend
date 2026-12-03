defmodule RintoPMO.EventBus.Status do
  @moduledoc "Read-only receipt and target evidence for trusted in-process callers."
  import Ecto.Query
  alias RintoPMO.EventBus.{Delivery, Instance, Receipt, Target}
  alias RintoPMO.Repo

  def lookup({source, event_id}),
    do: fetch(from r in Receipt, where: r.source == ^source and r.event_id == ^event_id)

  def lookup(id), do: fetch(from r in Receipt, where: r.id == ^id)

  # Read the entire report from a single snapshot, even while workers commit.
  defp fetch(receipts) do
    rows =
      Repo.all(
        from r in receipts,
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
          order_by: d.id,
          select:
            {struct(r, [:id, :accepted_at, :routing_error, :failed]),
             struct(p, [:state, :scheduled_at]), struct(i, [:result]), d,
             struct(j, [:state, :scheduled_at]), t.logical_id}
      )

    case rows do
      [] ->
        {:error, :not_found}

      [{r, job, instance, _, _, _} | _] ->
        {:ok,
         %{
           receipt_id: r.id,
           accepted_at: r.accepted_at,
           processing: processing(r, instance, job),
           deliveries:
             for({_, _, _, %Delivery{} = d, j, logical} <- rows, do: delivery(d, j, logical))
         }}
    end
  end

  defp processing(r, instance, job) do
    state =
      cond do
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
