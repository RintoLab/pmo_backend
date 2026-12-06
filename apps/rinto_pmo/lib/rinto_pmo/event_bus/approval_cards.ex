defmodule RintoPMO.EventBus.ApprovalCards do
  @moduledoc "Associates delivered Feishu review cards with one immutable knowledge revision."

  import Ecto.Query
  require Logger

  alias RintoPMO.EventBus.{
    ApprovalCard,
    ApprovalDecision,
    ApprovalRevision,
    Attempt,
    Delivery,
    Instance,
    Receipt,
    SyncApprovalCard,
    Target
  }

  alias RintoPMO.Repo

  # The delivery is already locked by Deliver. Decision processing never locks
  # deliveries. All three paths serialize on the revision, not the resource.
  def claim(delivery, target, event, type) do
    with {:ok, id, revision} <- ApprovalRevision.candidate(event, type),
         true <- ApprovalRevision.reviewable?(revision),
         :ok <- check_binding(target) do
      reserve(delivery, target, type, id, revision)
    else
      false -> {:skip, "approval_not_reviewable"}
      {:error, reason} -> {:skip, reason}
    end
  end

  defp check_binding(%Target{bot_id: id, binding_version: version})
       when is_binary(id) and is_integer(version),
       do: :ok

  defp check_binding(_target), do: {:error, "invalid_target_binding"}

  defp reserve(delivery, target, type, id, revision) do
    lock(revision.revision_id)
    query = from c in cards(revision.revision_id), where: c.target_id == ^target.id

    case Repo.get_by(ApprovalCard, delivery_id: delivery.id) do
      %ApprovalCard{} = card ->
        {:ok, card}

      nil ->
        if Repo.exists?(query) or legacy_cards(type, id, revision, target.id) != [] do
          {:skip, "approval_card_already_reserved"}
        else
          {:ok,
           Repo.insert!(
             association(
               delivery.id,
               target,
               type,
               id,
               revision.revision_id,
               ApprovalRevision.kind(type)
             )
           )}
        end
    end
  end

  def record_sent(%ApprovalCard{} = card, message) do
    lock(card.revision_id)
    card = save(card, message_id: message, state: "delivered")

    if decision = Repo.get(ApprovalDecision, card.revision_id) do
      queue_sync(card, decision, &Oban.insert/1)
      save(decision, reason: nil)
    end
  end

  # Runs in the routing transaction independently of the Feishu subscriptions.
  def record_decision(receipt, subscribed_target_ids, insert_job) do
    case ApprovalRevision.decision(receipt) do
      {:ok, type, id, revision} ->
        delivered = reconcile(receipt, type, id, revision, insert_job)
        log_missing_targets(receipt, revision.revision_id, subscribed_target_ids, delivered)

      {:error, reason} ->
        Logger.warning("Feishu approval sync ignored receipt_id=#{receipt.id} reason=#{reason}")
    end
  end

  defp log_missing_targets(receipt, revision_id, subscribed, delivered) do
    originals = MapSet.new(delivered, & &1.target_id)

    for target <- subscribed, not MapSet.member?(originals, target) do
      Logger.info(
        "Feishu approval sync receipt_id=#{receipt.id} revision_id=#{revision_id} " <>
          "target_id=#{target} reason=no_original_card"
      )
    end
  end

  def valid_message?(message) when is_binary(message) and byte_size(message) in 1..256,
    do: Regex.match?(~r/\A[\x21-\x7e]+\z/, message)

  def valid_message?(_), do: false

  defp reconcile(receipt, type, id, revision, insert_job) do
    rid = revision.revision_id
    lock(rid)

    decision =
      Repo.get(ApprovalDecision, rid) ||
        Repo.insert!(%ApprovalDecision{
          revision_id: rid,
          receipt_id: receipt.id,
          decision: revision.status
        })

    for association <- legacy_cards(type, id, revision, nil) do
      Repo.insert!(association, on_conflict: :nothing)
    end

    delivered = Repo.all(from c in cards(rid), where: not is_nil(c.message_id))
    Enum.each(delivered, &queue_sync(&1, decision, insert_job))
    save(decision, reason: if(delivered == [], do: "no_original_card"))
    delivered
  end

  defp queue_sync(%ApprovalCard{state: "delivered"} = card, decision, insert_job) do
    case insert_job.(SyncApprovalCard.new(%{card_id: card.id})) do
      {:ok, job} ->
        save(card, decision_revision_id: decision.revision_id, job_id: job.id, state: "pending")

      {:error, _} ->
        Repo.rollback(:enqueue_failed)
    end
  end

  defp queue_sync(_card, _decision, _insert_job), do: :ok

  defp legacy_cards(type, id, revision, target_id) do
    for {receipt, delivery, target, message} <- Repo.all(legacy_query(id, revision, target_id)),
        valid_message?(message),
        ApprovalRevision.matches?(receipt, type, revision) do
      card =
        association(
          delivery,
          target,
          type,
          id,
          revision.revision_id,
          ApprovalRevision.legacy_kind(type)
        )

      %ApprovalCard{card | legacy: true, message_id: message, state: "delivered"}
    end
  end

  defp legacy_query(id, revision, target_id) do
    # Before the association existed, a successful attempt could record a
    # read-only Fact notice. A successful attempt predating review, with the
    # exact same candidate/base, proves the revision was still reviewable.
    # Superseded or archived candidates cannot return to pending in the domain.
    cutoff = revision.reviewed_at || DateTime.utc_now()

    query =
      from [r, _i, d, a, t] in unassociated_sends(),
        where: r.source == "pmo" and is_nil(r.inbound_webhook_id) and is_nil(r.card_version),
        where: r.type in ["fact.created", "fact.updated", "habit.created", "habit.updated"],
        where: fragment("?->>'resource_id'", r.payload) == ^id,
        where: a.started_at >= ^revision.proposed_at and a.started_at >= r.accepted_at,
        where: a.finished_at >= a.started_at and a.finished_at < ^cutoff,
        select: {r, d.id, t, a.detail["message_id"]}

    limit_legacy_query(query, target_id)
  end

  defp unassociated_sends do
    from r in Receipt,
      join: i in Instance,
      on: i.receipt_id == r.id,
      join: d in Delivery,
      on: d.instance_id == i.id,
      join: a in Attempt,
      on: a.delivery_id == d.id and a.number == d.attempts,
      join: t in Target,
      on: t.id == d.target_id,
      left_join: c in ApprovalCard,
      on: c.delivery_id == d.id,
      where: d.channel == "feishu" and d.outcome == "succeeded" and a.state == "succeeded",
      where: t.channel == "feishu" and not is_nil(t.bot_id) and not is_nil(t.binding_version),
      where: is_nil(c.id)
  end

  defp limit_legacy_query(query, nil), do: query
  defp limit_legacy_query(query, id), do: where(query, [_r, _i, d], d.target_id == ^id)

  defp association(delivery, target, type, id, revision, kind) do
    %ApprovalCard{
      resource_type: Atom.to_string(type),
      resource_id: id,
      revision_id: revision,
      target_id: target.id,
      delivery_id: delivery,
      bot_id: target.bot_id,
      binding_version: target.binding_version,
      kind: kind
    }
  end

  defp cards(revision_id), do: from(c in ApprovalCard, where: c.revision_id == ^revision_id)

  defp lock(id) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", ["approval-card:" <> id])
  end

  defp save(row, attrs), do: Repo.update!(Ecto.Changeset.change(row, attrs))
end
