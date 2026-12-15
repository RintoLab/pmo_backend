defmodule RintoPMO.Repo.Migrations.ScopeInboundNotifications do
  use Ecto.Migration

  @retired """
  type = 'conversation.stage_completed' OR
  (inbound_webhook_id IS NULL AND (
    (source = 'external/gitea' AND type IN ('gitea.workflow_run.started', 'gitea.workflow_run.completed'))
    OR (source = 'external/multica' AND type = 'agent.notification')))
  """

  def up do
    # Maintenance window only. Do not allow workers to observe a half-cutover.
    execute "SET LOCAL lock_timeout = '5s'"
    execute "LOCK TABLE bus_receipts, notification_rules, bus_rules IN SHARE ROW EXCLUSIVE MODE"

    execute """
    DO $$ BEGIN
      IF EXISTS (
        SELECT 1 FROM bus_receipts r
        LEFT JOIN bus_instances i ON i.receipt_id = r.id
        LEFT JOIN bus_deliveries d ON d.instance_id = i.id
        WHERE (r.type IN ('conversation.stage_completed', 'agent.notification')
               AND i.id IS NULL AND NOT r.failed)
           OR (r.type = 'conversation.stage_completed'
               AND d.outcome NOT IN ('succeeded', 'failed', 'unconfirmed'))
      ) THEN
        RAISE EXCEPTION 'Settle pending legacy notifications before migrating';
      END IF;

      IF EXISTS (
        SELECT 1 FROM oban_jobs j
        LEFT JOIN bus_deliveries d ON j.worker = 'RintoPMO.EventBus.Deliver'
          AND d.id = (j.args->>'delivery_id')::uuid
        LEFT JOIN bus_instances i ON i.id = d.instance_id
        LEFT JOIN bus_receipts r ON r.id = CASE WHEN j.worker = 'RintoPMO.EventBus.ProcessEvent'
          THEN (j.args->>'receipt_id')::uuid ELSE i.receipt_id END
        WHERE j.worker IN ('RintoPMO.EventBus.Deliver', 'RintoPMO.EventBus.ProcessEvent')
          AND j.state IN ('available','scheduled','executing','retryable')
          AND (j.state = 'executing' OR r.id IS NULL OR r.type = 'conversation.stage_completed'
            OR (j.worker = 'RintoPMO.EventBus.ProcessEvent'
                AND (r.type = 'agent.notification' OR r.job_id IS DISTINCT FROM j.id))
            OR (j.worker = 'RintoPMO.EventBus.Deliver' AND d.job_id IS DISTINCT FROM j.id))
      ) THEN
        RAISE EXCEPTION 'Reconcile executing, orphaned or unsettled legacy jobs before migrating';
      END IF;

      IF EXISTS (
        SELECT 1 FROM bus_rules
        WHERE type <> 'conversation.stage_completed' AND (
          (type IN ('gitea.workflow_run.started', 'gitea.workflow_run.completed')) <> (source = 'external/gitea')
          OR (type = 'agent.notification') <> (source = 'external/multica')
          OR (source = 'pmo' AND inbound_webhook_id IS NOT NULL))
      ) OR EXISTS (
        SELECT 1 FROM notification_rules n WHERE NOT EXISTS (SELECT 1 FROM bus_rules b WHERE b.rule_id = n.id)
      ) OR EXISTS (
        SELECT 1 FROM bus_rules WHERE rule_id IS NOT NULL
        GROUP BY rule_id
        HAVING count(DISTINCT (source, type, inbound_webhook_id, target_id))
               <> count(DISTINCT (source, type, inbound_webhook_id)) * count(DISTINCT target_id)
           OR bool_or(NOT enabled AND NOT (#{@retired}))
      ) THEN
        RAISE EXCEPTION 'Review inconsistent notification selections before migrating';
      END IF;
    END $$
    """

    create unique_index(:bus_receipts, [:source, :event_id],
             name: :bus_receipts_original_key,
             where: "inbound_webhook_id IS NULL OR source = 'external/gitea'"
           )

    create unique_index(:bus_receipts, [:inbound_webhook_id, :source, :event_id],
             name: :bus_receipts_address_key,
             where: "inbound_webhook_id IS NOT NULL AND source <> 'external/gitea'"
           )

    drop unique_index(:bus_receipts, [:source, :event_id])

    execute "UPDATE bus_rules SET enabled = false WHERE #{@retired}"

    execute """
    UPDATE notification_rules SET enabled = false
    WHERE id IN (SELECT rule_id FROM bus_rules WHERE rule_id IS NOT NULL
                 GROUP BY rule_id HAVING bool_and(#{@retired}))
    """
  end

  def down do
    raise "Address-scoped receipts and retired inputs cannot safely be collapsed; see EVENT_BUS.md"
  end
end
