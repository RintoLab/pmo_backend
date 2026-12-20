defmodule RintoPMO.EventBus.ProcessEvent do
  @moduledoc "Materializes one immutable routing decision and its ID-only delivery jobs."
  use Oban.Worker, queue: :default, max_attempts: 5
  import Ecto.Query

  alias RintoPMO.EventBus.{
    ApprovalCards,
    ApprovalRevision,
    Deliver,
    Delivery,
    Instance,
    NotificationRule,
    Receipt,
    Routing,
    Rule,
    Target
  }

  alias RintoPMO.{EventBus, Notify, Repo}

  @requirement_types EventBus.requirement_types()

  @impl true
  def perform(job), do: process(job, &Oban.insert/1)

  @doc false
  def process(%Oban.Job{args: %{"receipt_id" => id}} = job, insert_job) do
    case route(id, insert_job) do
      {:ok, :ok} ->
        :ok

      {:error, reason} ->
        Repo.update_all(from(r in Receipt, where: r.id == ^id),
          set: [routing_error: Atom.to_string(reason), failed: job.attempt >= job.max_attempts]
        )

        {:error, reason}
    end
  end

  defp route(id, insert_job) do
    Repo.transact(fn ->
      receipt = Repo.one!(from r in Receipt, where: r.id == ^id, lock: "FOR UPDATE")

      unless receipt.failed or receipt.type == "conversation.stage_completed" or
               Repo.exists?(from i in Instance, where: i.receipt_id == ^id) do
        materialize(receipt, insert_job)
      end

      {:ok, :ok}
    end)
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :routing_unavailable}
  end

  defp materialize(receipt, insert_job) do
    if ApprovalRevision.classify(receipt) == :decision do
      ApprovalCards.record_decision(receipt, insert_job)
    end

    targets =
      receipt
      |> targets()
      |> keep_active_bots()
      |> reserve_targets()

    instance =
      Repo.insert!(%Instance{
        receipt_id: receipt.id,
        triggered_at: DateTime.utc_now(),
        result: if(targets == [], do: "no_match", else: "matched")
      })

    Enum.each(targets, &enqueue(instance.id, &1, insert_job))
  end

  # One statement: the rules and registered targets share an MVCC snapshot.
  defp targets(receipt) do
    Repo.all(
      from r in Rule,
        join: t in Target,
        on: fragment("coalesce(?, ?)", t.logical_id, t.id) == r.target_id and t.current,
        left_join: g in NotificationRule,
        on: g.id == r.rule_id,
        where:
          r.source == ^receipt.source and r.type == ^receipt.type and r.enabled and t.enabled and
            (is_nil(r.rule_id) or g.enabled),
        where: ^matching_ingress(receipt),
        where: ^matching_channel(receipt.type),
        distinct: true,
        select: {r.rule_id, t}
    )
  end

  defp matching_channel(type) when type in @requirement_types,
    do: dynamic([_, t], t.channel in ["webhook", "persistent"])

  defp matching_channel(_), do: true

  @address_sources ["external/gitea", "external/multica"]

  defp matching_ingress(%{source: source, type: type, inbound_webhook_id: id})
       when source in @address_sources do
    if not is_nil(id) and Routing.source(type) == source,
      do: dynamic([r], r.inbound_webhook_id == ^id),
      else: false
  end

  # The query already compares both source and type. PMO work and trusted
  # adapters do not depend on the current management catalog for admission.
  defp matching_ingress(%{inbound_webhook_id: nil, type: type}) do
    if Routing.source(type) in @address_sources,
      do: false,
      else: dynamic([r], is_nil(r.inbound_webhook_id))
  end

  defp matching_ingress(_), do: false

  # A route can have read the old rule just before the user removed its bot.
  # Keep the routing snapshot, but fence delivery reservation against deletion.
  defp keep_active_bots(targets) do
    ids = for {_, %Target{channel: "feishu", bot_id: id}} <- targets, not is_nil(id), do: id
    active = ids |> Notify.lock_active_bot_ids() |> MapSet.new()

    Enum.filter(targets, fn
      {_, %Target{channel: "feishu", bot_id: id}} when not is_nil(id) ->
        MapSet.member?(active, id)

      _ ->
        true
    end)
  end

  # A snapshot can contain a rule or version concurrently deleted before it is
  # referenced by a delivery. Reserve the actual FK parents, in order, before
  # materializing jobs. Once reserved, deletion must see the committed delivery.
  defp reserve_targets([]), do: []

  defp reserve_targets(targets) do
    rule_ids = for {id, _} <- targets, not is_nil(id), do: id
    rules = lock_existing(NotificationRule, rule_ids)
    versions = lock_existing(Target, Enum.map(targets, fn {_, target} -> target.id end))

    Enum.filter(targets, fn {rule_id, target} ->
      (is_nil(rule_id) or MapSet.member?(rules, rule_id)) and MapSet.member?(versions, target.id)
    end)
  end

  defp lock_existing(_schema, []), do: MapSet.new()

  defp lock_existing(schema, ids) do
    Repo.all(
      from row in schema,
        where: row.id in ^ids,
        order_by: row.id,
        lock: "FOR KEY SHARE",
        select: row.id
    )
    |> MapSet.new()
  end

  defp enqueue(instance_id, {rule_id, target}, insert_job) do
    delivery =
      Repo.insert!(%Delivery{
        instance_id: instance_id,
        rule_id: rule_id,
        target_id: target.id,
        channel: target.channel
      })

    case insert_job.(Deliver.new(%{delivery_id: delivery.id})) do
      {:ok, job} -> Repo.update!(Ecto.Changeset.change(delivery, job_id: job.id))
      {:error, _} -> Repo.rollback(:enqueue_failed)
    end
  end
end
