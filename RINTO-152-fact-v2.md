# RINTO-152: Fact v2 backend handoff

Design: RINTO-148, 《事实契约 v2》, submission `01a242a3-0197-756a-8da7-196c548fdf17`, approved in `01a242a3-d3ae-740c-b161-4ee0f657ea0d`. This stage does not publish MCP tools or change grants, cards, UI, deployment or automation configuration.

## Domain (RINTO-153)

`RintoPMO.Knowledge.Facts` accepts **atom-key maps**; selector values such as `"full"` and `"rejected"` are strings. Successful operations return `{:ok, result}`. Validation errors are `{:error, :validation_error, details}`; a write conflict is `{:error, {:fact_revision_conflict, details}}`, with target classification and both live pointers. Map it to HTTP/MCP conflict at the boundary (existing HTTP mapping unwraps it).

- `register(attrs, audit)` initially returns string keys `fact_id` and `pending_revision_id`. `propose(attrs, audit)` returns `revision_id`; missing business fields inherit the specified current confirmed base, while a supplied `nil` clears optional conditions or evidence. A no-op against the base or identical to the live candidate returns the matching `revision_id` and `status: "unchanged"`, without writing or moving either pointer. A genuinely new request can submit material previously superseded or rejected; replaying an old request returns its original result without making it current. Registration keys are library-wide; correction keys are scoped to the fact. Never reuse a key with changed inputs.
- If an initial candidate was explicitly rejected and this fact still has no confirmed revision, resubmit under the **same** `id` with `base_revision_id: nil`, a new `request_id`, and both `subject` and `statement`. Optional `applies_to` and `evidence` default to `nil`; nothing is inherited from a rejected candidate. This creates a new revision and a `fact.revision_proposed / corrected` event; it neither reopens the rejected revision nor makes the fact visible before confirmation. A `nil` base is not a substitute for an existing confirmed UUID. RINTO-153 should expose this conditional input on the new, explicitly granted MCP contract; the hidden compatibility schemas are not changed.
- `list(%{view: "full", label_ids: ids, label_match: "all", q: query, limit: 10})`: all fields are optional. Without `q`, no implicit limit. With `q`, label eligibility precedes vector recall (≤50) and reranking, followed by the final limit (default 10). Use `"any"` explicitly for union. All/any only use direct fact bindings. There is no query-time vector backfill on this v2 path. A visible confirmed fact missing a vector returns `:fact_index_updating` or `:ai_unavailable` (with stage), not an incomplete or empty success. Unconfirmed revisions do not affect readiness. The old hidden compatibility search is not the v2 list implementation.
- `show(%{id: id})` (or `include_revisions: false`) returns only the effective revision, or `not_found`. As clarified in RINTO-146 description v5, `include_revisions: true` returns every revision with its status and classification, even if there is no effective revision; an archived record carries its archive state and has no top-level effective body. Use `view: "essential"` or omit `view` for no evidence or audit fields. `list_candidates()` and `list_candidates(%{status: "rejected"})` are separate review projections and never silently truncate. V2 projections over the 65,536-byte JSON budget return `knowledge_result_too_large`; the MCP boundary should also enforce its actual encoded-wire budget.
- Existing bind/unbind are `Labels.bind(:fact, id, {:id, label_id}, audit)` and `Labels.unbind(:fact, id, label_id, audit)`. Pass authenticated audit and an existing catalogue ID. The old authenticated management view remains separate and is not a consumer projection.

At the snapshot write boundary, the RINTO-150 attachment guard binds and validates new attachment URIs in `subject`, `applies_to`, `statement` and `evidence` in the same transaction. Registration and no-base resubmission have no previous snapshot; correction compares against the confirmed base, and exploration completion compares against the investigated snapshot. Unchanged inherited attachments are not rechecked. A rejected attachment returns `{:error, :unresolvable_references, details}` without advancing either pointer or enqueuing an event or embedding. This does not add generic existence checks for other kinds of resource references.

Each successful new revision writes its Oban `RintoPMO.Knowledge.FactEmbedding` job and the event outbox in the fact transaction. The job uses `args.revision_id`, pre-embeds even pending revisions, and retries on failure. A completed vector does not approve the revision. The preexisting periodic sweep still covers missing vectors for migrated/current rows.

## Approval (RINTO-154)

With the existing web ActorToken, read `GET /api/v1/facts/{id}/revisions/{revision_id}/approval`. The JSON includes both live pointers, the target snapshot, `reviewable`, and `classification` (`current_confirmed`, `historical_confirmed`, `current_pending`, `superseded`, `rejected`). Archived records are flagged separately. A notification is only an occurrence snapshot; this read and the command, not the card, determine the current state.

- `POST /api/v1/facts/{id}/confirm`: `{ "revision_id": "…", "expected_current_revision_id": null }` for initial approval; use the displayed base UUID otherwise.
- `POST /api/v1/facts/{id}/reject`: `{ "revision_id": "…" }`. Both decisions require the live review pointer and matching base and are serialized on the fact row. For `409` / `fact_revision_conflict`, use the returned pointers or reread the target. Replaying a completed decision preserves review attribution and time and never reapplies a pointer change.
- `POST /api/v1/facts/{id}/explorations`: `{ "revision_id": "…", "request_id": "reviewer-generated-idempotency-key", "question": "What supports this claim?" }`. This creates a request for the live candidate, without changing approval state. All knowledge HTTP routes require the standard ActorToken Bearer credential.

## Feishu card actions (RINTO-158, RINTO-165)

At send time, only a proposal whose revision is still reviewable gets the three interactive controls. The status link remains read-only and names the original revision. The callback carries only the kind, delivery ID and action; historical token and resource fields are ignored. The backend owns each eligible bot's SDK listener and exchanges JSON lines over private stdio. It matches the bot, callback-context message ID and delivery ID to a successful delivery and uses the recorded event for all revision pointers. The domain's optimistic checks determine whether the revision can still be acted on; there is no 24-hour card expiry. Legacy confirm-only cards retain their current-binding checks and bot-channel audit.

Actionable cards lead with the exact target revision's statement, then the indented base statement (when there is a base), then the target revision's evidence. Each field is rendered as plain text and limited to a UTF-8 prefix of up to 1,200 bytes, marked `已截断` when shortened. The decision buttons are outside the exploration form. In Card JSON 2.0 the exploration form wraps a collapsed panel containing the question input and submit button; the form is not nested inside the panel. The footer groups a collapsed occurrence-time version record with the unchanged status link for the full revision. Read-only notices remain metadata-only; previews are fetched at render time, not persisted in event payloads or passed in callbacks.

The Feishu account that clicked is not verified as Kenton. Product attribution is to the installation's single human owner (`feishu_card_single_owner`); the change log retains the original message ID, action and target revision. The same card's exploration form submits one question per delivery; retries reuse the same request ID and replay the result, while a different question for that delivery is a conflict. A successful card response means the request and its event were committed, not that investigation completed.

## Events and exploration (RINTO-155)

A receipt and dispatch job are committed with the write. `EventBus.Deliver` passes `{source, event_id, type, payload}` to `EventBus.Webhook`. The body discriminator is **`type`**, the change is **`payload.change`**, and the webhook sends **`Idempotency-Key`** equal to the delivery ID (stable per delivery across retries); **`event_id`** identifies the source mutation across deliveries. Do not assume Multica maps `type` to its trigger name without verifying the actual webhook intake. The code does not add or change Multica rules.

For candidate delivery, e.g.:

```json
{
  "source": "pmo",
  "event_id": "<event UUID>",
  "type": "fact.revision_proposed",
  "payload": {
    "change": "corrected",
    "resource_id": "<fact UUID>",
    "fact_id": "<fact UUID>",
    "revision_id": "<target UUID>",
    "base_revision_id": "<base UUID>",
    "current_revision_id": "<base UUID>",
    "pending_revision_id": "<target UUID>",
    "confirmation": {"revision_id": "<target UUID>", "expected_current_revision_id": "<base UUID>"}
  }
}
```

As of RINTO-186, `fact.revision_proposed` carries candidate submissions (`created`, `corrected`); `fact.revision_decided` carries `confirmed` and `rejected`. `fact.updated` covers metadata changes such as `archived`, `label_bound` and `label_unbound`. The independent `fact.exploration_requested` includes an `exploration_request_id` and `question` alongside target/base and the occurrence pointers. A trusted adapter calls `Facts.complete_exploration(%{exploration_request_id: id, evidence: text}, audit)`. This is not a public HTTP or MCP operation. Completion after the subject of the exploration was confirmed forms a candidate based on that now-confirmed revision; otherwise it can only act while the target is still pending and reviewable with the same base. Repeated identical results replay; different results under the same completed request conflict. If the target is rejected, replaced or no longer eligible, preserve the late result on the **adapter** side for human follow-up; the backend returns a conflict and writes nothing. A successful new candidate emits `fact.revision_proposed / corrected` with the originating `exploration_request_id`, never a new exploration event.

For the isolated PMO → Multica → evidence → re-review integration, including the tested `event`/`actions` split and filter files, see [the RINTO-155 handoff](test_support/fact_autopilot/README.md).

## Migration and verification

`20261204200708_fact_v2_revisions.exs` preserves identities, labels, archive and review audit, formal pointers and evidence. The prior schema stored only one subject/conditions pair per fact. All migrated revisions flag `snapshot_backfilled=true`; those fields are the **legacy stored values**, not reconstructed historical values. The migration selects the latest base-matching, unconfirmed revision by recorded proposal time for active facts; if the latest time ties, no pointer is guessed. Audit these rows with `SELECT * FROM fact_pending_migration_review ORDER BY fact_id, proposed_at, revision_id;`. This is a frozen migration report, not the live approval queue. The migration does not downgrade losslessly; plan rollback as a pre-migration database restore.

Use the isolated PostgreSQL/pgvector test configuration. `test_support/fact_v2_migration.before.sql` seeds old-schema facts after `MIX_ENV=test mix ecto.migrate --to 20261204190203` on a fresh test DB; run the remaining migration, then `test_support/fact_v2_migration.after.sql` to assert preservation, ambiguity reporting and pointer integrity. `fact_v2_test.exs`, `approval_concurrency_test.exs` and `knowledge_controller_test.exs` contain independent domain and HTTP scenarios. Existing MCP-hidden tests exercise the production catalogue separately; the business test fixture catalogue is not a deployment.
