# Address-scoped notification cutover

Migration `20261215104533` requires a separately authorized maintenance window. **Not a rolling upgrade.** Even internal document, requirement and knowledge writes use the receipt index in their business transaction. Old untargeted `ON CONFLICT (source,event_id)` statements will fail after the change. New binaries cannot run on the old schema either.

## Stop and prove quiescence

1. Inventory every instance, release, periodic recovery process, sender and cached UI. Fence admission (including the retired route), management writes, manual retries and all business writers. Prevent old workers from claiming work and prevent restart. Let executing routing transactions commit or roll back; confirm no stale session or worker survives. The two workers share `default`: never drain the whole queue. That could route Gitea work through expired global rules.
2. Capture counts by named/unnamed, parent and child enablement, address (including NULL), source, type, logical target and target version. Verify complete input × target pairs, catalog compatibility, active target bindings and historical references. For existing PMO `fact.created` / `habit.created` selectors check null address, complete active selection rows and the original target set. Count unprocessed receipts under those exact types. Keep their parent switches, selections and jobs; do not translate them into revision events or write the old types back via the current catalog. Verify them in the rule list and compare processing with the original subscriptions before allowing edits. Stop on unexpected Multica configuration; do not guess a new binding. Budget time, locks, free disk and WAL for the old and both new indexes. A five-second lock timeout is **not** a bound on build time.
3. Reconcile both directions, **not** just queue depth. Run read-only against the isolated database; retain counts and IDs privately, never payloads, credentials or job args dumps. Also check attempts, unresolved send leases and downstream evidence. A missing/pruned job is not proof of completion.

```sql
SELECT n.enabled AS parent, b.rule_id, b.enabled, b.inbound_webhook_id,
       b.source, b.type, b.target_id, count(*)
FROM bus_rules b LEFT JOIN notification_rules n ON n.id = b.rule_id
GROUP BY 1,2,3,4,5,6,7;

SELECT r.id, r.type, r.failed, r.job_id, p.state, i.id, i.result,
       d.id, d.job_id, s.state, d.target_id, d.outcome, d.uncertain,
       d.attempts, d.attempt_offset, a.number, a.state, a.finished_at
FROM bus_receipts r LEFT JOIN bus_instances i ON i.receipt_id = r.id
LEFT JOIN bus_deliveries d ON d.instance_id = i.id
LEFT JOIN bus_attempts a ON a.delivery_id = d.id
LEFT JOIN oban_jobs p ON p.id = r.job_id AND p.worker = 'RintoPMO.EventBus.ProcessEvent'
  AND p.args->>'receipt_id' = r.id::text
LEFT JOIN oban_jobs s ON s.id = d.job_id AND s.worker = 'RintoPMO.EventBus.Deliver'
  AND s.args->>'delivery_id' = d.id::text;

SELECT j.id, j.worker, j.state, j.scheduled_at, j.attempt, j.max_attempts,
       r.id AS receipt, d.id AS delivery
FROM oban_jobs j LEFT JOIN bus_receipts r ON r.job_id = j.id
  AND j.worker = 'RintoPMO.EventBus.ProcessEvent' AND j.args->>'receipt_id' = r.id::text
LEFT JOIN bus_deliveries d ON d.job_id = j.id
  AND j.worker = 'RintoPMO.EventBus.Deliver' AND j.args->>'delivery_id' = d.id::text
WHERE j.worker IN ('RintoPMO.EventBus.ProcessEvent','RintoPMO.EventBus.Deliver')
  AND j.state IN ('available','scheduled','retryable','executing');
```

4. Under isolated control settle only unrouted old Agent and conversation work using frozen legal original rules, to a committed instance or proven terminal state. Settle conversation sends across **all** channels, including scheduled and retryable work. Never turn uncertain sends into failures or replay side effects. Terminal unconfirmed evidence stays read-only. Abort for executing, orphaned, unaccounted or not safely isolatable work. Recheck every writer is stopped. Take a consistent backup of all data and the inventory; demonstrate restore **offline with jobs disabled** and compare counts before proceeding.

## Migrate under the fence

Run the release migration once. The same transaction checks for unsafe jobs and inconsistent rules, creates the partial unique indexes, drops the original global index and disables retired selections. Do not override an exception. Compare against the saved inventory, including job IDs, target versions and attempts. Verify `indisvalid` and predicates:

```sql
SELECT indexrelid::regclass, indisunique, indisvalid, pg_get_indexdef(indexrelid)
FROM pg_index WHERE indrelid = 'bus_receipts'::regclass;
```

* `bus_receipts_original_key`: `(source,event_id)` for NULL address or Gitea (including stored hashes). `bus_receipts_address_key`: `(inbound_webhook_id,source,event_id)` for other named inputs. No backfill or changed payload. Old `bus_receipts_source_event_id_index` absent.
* Retired children remain stored and disabled, including unnamed routes. Pure retired parents stop; mixed parents keep their prior state, valid selections and targets. A disabled parent does not require disabled valid children. No new address automatically subscribes. Confirm that inactive references still block deletion. No legacy conversation retry.
* A committed instance, including `no_match`, never rematches. Existing Gitea and Agent deliveries retain the job, target version, attempt budget, uncertainty protection and downstream ID. Only still-runnable, uninstantiated Gitea receipts use new matching: NULL address → no match. A start card does not authorize an unsubscribed completion PATCH. PMO processing is unchanged. Do not resubmit terminals.

## Reopen only on the matched release

Replace all nodes and cached assets, refresh sessions. Check read models under the fence. Bring up only the new processors and writers in controlled stages. Keep old ingress blocked. With separate permission explicitly replace the desired rules using the [management contract](../apps/rinto_pmo/EVENT_BUS.md):

| Old input | Explicit replacement |
|---|---|
| Global Gitea started | Select started on A only, or separately on A **and** B. Never expand to all current or future addresses. |
| Global completed + PMO document.created | Retain `{source_id:null,type:"document.created"}`. Add completed on each intended UUID individually, or omit it. |
| Pure retired | Remain disabled until a valid input is selected and saved. PATCH is not replacement. |

Review all targets before PUT. Verify A/B and a new unselected C in isolation with synthetic events and stub receivers. Compare receipt UUID, entry, original ID, history and actual target counts. Require a separate authorized sender/Skill cutover **after** compatible services and specific rules are ready; copy the entire URL, never append paths or redirect. Do not retry via another address. Resume senders last.

## Stop conditions and recovery

Abort on drift, lock contention, an old process, missing restore proof or unexplained work. Before commit, let the migration transaction roll back; confirm the original index, schema revision and switches. After commit but **before any new write, task progress or external side effect**, only an approved isolated snapshot restore with reconciliation is safe. This never authorizes reopening old routing. After any progress, fence affected writers, preserve receipts, jobs and downstream evidence and repair forward. No down migration, old binary writes, database overwrite, dropping duplicate keys or replaying notifications. Escalate if the boundary cannot be proved.
