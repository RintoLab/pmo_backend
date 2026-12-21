defmodule RintoPMO.EventBus.History do
  @moduledoc "Rule-scoped history and retries; a trigger is a (rule, routed event) pair."
  import Ecto.Query

  alias RintoPMO.EventBus.{
    Attempt,
    BotChannel,
    Deliver,
    Delivery,
    Identity,
    InboundWebhook,
    Instance,
    NotificationRule,
    Receipt,
    Routing,
    Status,
    Target,
    Targets
  }

  alias RintoPMO.Repo

  def latest do
    query =
      from [d, i, r] in triggers(),
        distinct: d.rule_id,
        order_by: [asc: d.rule_id, desc: i.triggered_at, desc: i.id]

    query |> reports(false) |> Map.new(&{&1.rule_id, &1})
  end

  def list(id, offset) when is_integer(offset) and offset >= 0 do
    with {:ok, uuid} <- Routing.cast_id(id),
         true <- Repo.exists?(from n in NotificationRule, where: n.id == ^uuid) do
      query =
        from [d, i, r] in triggers(),
          where: d.rule_id == ^uuid,
          distinct: true,
          order_by: [desc: i.triggered_at, desc: i.id],
          limit: 50,
          offset: ^offset

      {:ok, %{triggers: reports(query, true), offset: offset}}
    else
      _ -> {:error, :not_found}
    end
  end

  def list(_, _), do: {:error, :invalid_fields}

  defp triggers do
    from d in Delivery,
      join: i in Instance,
      on: i.id == d.instance_id,
      join: r in Receipt,
      on: r.id == i.receipt_id,
      left_join: w in InboundWebhook,
      on: w.id == r.inbound_webhook_id,
      where: not is_nil(d.rule_id),
      select: %{
        rule_id: d.rule_id,
        instance_id: i.id,
        triggered_at: i.triggered_at,
        receipt_id: r.id,
        inbound_webhook_id: r.inbound_webhook_id,
        inbound_webhook_name: w.name,
        run_id: r.payload["run_id"],
        run_attempt: r.payload["run_attempt"],
        event_id: r.event_id,
        source: r.source,
        type: r.type
      }
  end

  defp reports(query, details?) do
    rows =
      Repo.all(
        from e in subquery(query),
          join: d in Delivery,
          on: d.rule_id == e.rule_id and d.instance_id == e.instance_id,
          join: t in Target,
          on: d.target_id == t.id,
          left_join: j in Oban.Job,
          on: j.id == d.job_id,
          order_by: [desc: e.triggered_at, desc: e.instance_id, asc: d.id],
          select: {e, d, t.logical_id, j.state, j.scheduled_at}
      )

    attempts = if details?, do: attempts(rows), else: %{}

    rows
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.map(fn {trigger, ds} -> summarize(trigger, ds, attempts, details?) end)
    |> Enum.sort_by(&{DateTime.to_unix(&1.triggered_at, :microsecond), &1.instance_id}, :desc)
  end

  defp attempts(rows) do
    ids = Enum.map(rows, fn {_, d, _, _, _} -> d.id end)

    Repo.all(
      from a in Attempt,
        where: a.delivery_id in ^ids,
        order_by: a.number,
        select:
          map(a, [:delivery_id, :number, :started_at, :finished_at, :state, :reason, :detail])
    )
    |> Enum.group_by(& &1.delivery_id)
  end

  defp summarize(trigger, rows, attempts, details?) do
    ds =
      Enum.map(rows, fn {_, d, logical, state, at} ->
        d
        |> Status.delivery(%{state: state, scheduled_at: at}, logical)
        |> Map.put(:attempt_log, Map.get(attempts, d.id, []))
      end)

    success = Enum.count(ds, &(&1.state == "succeeded"))

    failed =
      Enum.count(
        ds,
        &(&1.state in ["failed", "unconfirmed", "stopped", "unconfirmed_no_active_job"])
      )

    original = Identity.original(trigger, trigger.run_id, trigger.run_attempt)

    report =
      Map.merge(Map.drop(trigger, [:run_id, :run_attempt]), %{
        original_event_id: original,
        state: aggregate(length(ds), success, failed),
        total: length(ds),
        succeeded: success
      })

    if details?, do: Map.put(report, :deliveries, ds), else: report
  end

  defp aggregate(n, n, _), do: "succeeded"
  defp aggregate(n, _, n), do: "failed"
  defp aggregate(n, s, f) when s + f == n, do: "partial_failure"
  defp aggregate(_, _, _), do: "processing"

  def retry(rule_id, id) do
    with {:ok, rule_id} <- Routing.cast_id(rule_id), {:ok, id} <- Routing.cast_id(id) do
      Repo.transact(fn ->
        delivery =
          Repo.one(
            from d in Delivery, where: d.id == ^id and d.rule_id == ^rule_id, lock: "FOR UPDATE"
          )

        retry_failed(delivery)
      end)
    end
  end

  defp retired?(instance_id) do
    Repo.exists?(
      from i in Instance,
        join: r in Receipt,
        on: r.id == i.receipt_id,
        where: i.id == ^instance_id and r.type == "conversation.stage_completed"
    )
  end

  defp retry_failed(nil), do: {:error, :not_found}

  defp retry_failed(%Delivery{outcome: "failed"} = d) do
    with false <- retired?(d.instance_id),
         true <- retry_target?(d),
         {:ok, job} <- Oban.insert(Deliver.new(%{delivery_id: d.id}, max_attempts: 1)) do
      Repo.update!(
        Ecto.Changeset.change(d,
          job_id: job.id,
          job_attempt: nil,
          attempt_offset: d.attempts,
          outcome: "pending",
          reason: nil
        )
      )

      {:ok, %{delivery_id: d.id, state: "pending"}}
    else
      blocked when is_boolean(blocked) -> {:error, :not_retryable}
      error -> error
    end
  end

  defp retry_failed(_), do: {:error, :not_retryable}

  defp retry_target?(%Delivery{channel: "persistent", uncertain: uncertain, target_id: id}),
    do: not uncertain and Repo.exists?(Targets.persistent_query({:id, id}))

  defp retry_target?(%Delivery{channel: "feishu", target_id: id, job_attempt: attempt})
       when not is_nil(attempt),
       do: Targets.lock_selected_bots([id]) != [] and BotChannel.binding_ready?(id)

  defp retry_target?(%Delivery{channel: "feishu", target_id: id}),
    do: Targets.lock_selected_bots([id]) != []

  defp retry_target?(_), do: true
end
