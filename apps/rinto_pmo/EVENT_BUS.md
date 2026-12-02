# Unified notifications (RINTO-53 v3 / RINTO-60 backend handoff v1)

`POST /webhook` is an **intranet-only** JSON endpoint. Restrict it at the network boundary before exposing this release. It accepts a declaration, not a verified identity. It needs neither an actor token nor a signature. `POST /notify` and setting a default bot are retired; callers must change **both** URL and payload. Historical relay and binding-test receipts remain at `GET /notify/{id}`. See [bot onboarding](../../deploy/notify-relay.md) and [OpenAPI](../../openapi.yaml).

## What is sent

* A successful document creation, including an empty draft, emits exactly one `document.created`, never a publication. Document events and their routing jobs commit in the document transaction (also for atomic multi-document publication). A publication is an **operation**, not a revision: `result` is `published` or `already_applied`. A new operation gets a new event ID, even at the same `revision_id`. The legacy publication webhook keeps its own rules: none are copied or enabled by this change. Configuring both mechanisms explicitly for the same receiver may notify it twice.
* An external caller reports a completed conversation turn. Omit `summary` or use a string (including `""`). Nonblank source, event ID, context kind (`issue` or `chat`), context ID and agent ID are required. Do not send destination URLs, bot IDs, card bodies, or link fields. Example:

```sh
curl -i "$PMO/webhook" -H 'Content-Type: application/json' -d '{"source":"multica","event_id":"turn-42","type":"conversation.stage_completed","payload":{"context":{"type":"issue","id":"issue-9"},"agent_id":"agent-2"}}'
```

`202 {"receipt_id":"<uuid>","duplicate":false}` means **accepted**, not delivered. Identical replay within a source returns `200`, the original UUID, and `duplicate:true`; same key with different content returns `409` (`error.code: idempotency_conflict`). Unknown type returns `422 unknown_event`, missing required fields `422 invalid_fields`, malformed JSON `400 invalid_json`. Persisted source is `external/<declaration>` even if the caller declares `pmo`; internal `pmo` is never selected this way.

The selected webhook receives `Content-Type: application/json`, a stable per-target `Idempotency-Key`, and one structured envelope, for example:

```json
{"source":"pmo","event_id":"create-op-1","type":"document.created","payload":{"document_id":"doc-1"}}
{"source":"pmo","event_id":"publish-op-2","type":"document.published","payload":{"document_id":"doc-1","revision_id":"rev-7","result":"already_applied"}}
{"source":"external/multica","event_id":"turn-42","type":"conversation.stage_completed","payload":{"context":{"type":"issue","id":"issue-9"},"agent_id":"agent-2"}}
```

For a selected Feishu bot, the channel renders a private interactive card with plain text and one URL button (no callback/value). Document cards identify the document and, for publication, the result. Conversation cards identify kind, ID and agent, plus summary if present. Configure trusted HTTPS **link prefixes** for this installation; append the encoded ID as a single component. `RINTO_BUS_DOCUMENT_LINK_PREFIX` points to the PMO document page (e.g. `https://pmo.example/documents/`); `RINTO_BUS_ISSUE_LINK_PREFIX` and `RINTO_BUS_CHAT_LINK_PREFIX` point to the respective original Multica workspace pages. Include any required workspace path and delimiter. Verify these prefixes against the installed UIs. Missing/invalid prefixes fail the bot delivery rather than generating a broken or caller-supplied URL. Buttons only navigate; they never post a message, create a session or wake an agent.

## Configure, then observe

Management and receipt status use `/api/v1/notifications` with the normal actor bearer token. No targets or subscriptions are seeded. Scan, bind and test bots independently; listing `/api/v1/notify/bots` shows all candidates. Registering a ready binding does not change another bot or any rule.

```sh
api="$PMO/api/v1/notifications"
auth=(-H "Authorization: Bearer $RINTO_TOKEN" -H 'Content-Type: application/json')
hook=$(curl -fsS "${auth[@]}" "$api/targets" -d '{"channel":"webhook","name":"Operations","destination_url":"https://receiver.example/events"}' | jq -r .id)
bot=$(curl -fsS "${auth[@]}" "$api/targets" -d "{\"channel\":\"feishu\",\"bot_id\":\"$READY_BOT_ID\"}" | jq -r .id)
body=$(jq -nc --arg hook "$hook" --arg bot "$bot" '{name:"Operations",enabled:true,events:["conversation.stage_completed","document.published"],target_ids:[$hook,$bot]}')
rule=$(curl -fsS "${auth[@]}" "$api/rules" -d "$body" | jq -r .id)
curl -fsS "${auth[@]}" "$api/receipts/$RECEIPT_ID"
curl -fsS "${auth[@]}" "$api/rules/$rule/history?offset=0"
```

| Action | Contract (all paths relative to `/api/v1/notifications`) |
|---|---|
| Discover events | `GET /events` → `{events:[{source,type}]}`. Rule inputs are predefined type keys, each with one source: `pmo` for documents, `external/multica` for stage completion. An accepted declaration from another source does not match this catalog entry. |
| List / create targets | `GET /targets` → `{targets:[{id,version_id,channel,name,ready,enabled,host,bot_id,binding_version,last_test,rule_count}]}`. Use logical `id` in rules. `POST /targets`: webhook `{channel,name,destination_url}` or Feishu `{channel,bot_id}` → 201 target. Registering the same ready bot binding returns the same ID. For a newly tested bot obtain its target ID this way; binding/test details stay under `/api/v1/notify`. |
| Edit / test a webhook | `PUT /targets/{id}` accepts `{name,destination_url?}`; omitting the URL retains it. Only the host is readable. Changing the URL creates a new immutable version, retaining the logical target and rule subscriptions. Already routed sends/retries keep the original version. `POST /targets/{id}/test` sends **only** `{"test":true,"test_id":"<uuid>"}` to its current URL, returning `{at,succeeded,http_status? ,reason?}`; it creates no business history. No Webhook deletion or signing scheme is introduced. |
| List / create / edit rules | `GET /rules` → `{rules:[{id,name,enabled,events,target_ids,latest}]}`; `latest` is null before a trigger, otherwise has trigger summary (no deliveries). `POST /rules` creates, `PUT /rules/{id}` replaces **only this rule**, both with `{name,enabled,events,target_ids}`; both lists must be nonempty. `PATCH /rules/{id}` with `{"enabled":false}` stops new matches without erasing history. |
| Read history | `GET /rules/{id}/history?offset=0` → `{offset,triggers:[...]}`, newest first, 50 per page. Each trigger identifies `instance_id,receipt_id,source,type,event_id,triggered_at`, counts `succeeded,total`, aggregate `state`, and `deliveries`. Per target: stable delivery ID, logical target and concrete version, channel, state, attempts, and chronological `attempt_log` with timestamps, result, reason and available HTTP status / message ID. |
| Retry a failure | `POST /rules/{id}/deliveries/{delivery_id}/retry` → 202; same target version and downstream idempotency key. A second click, a success, an uncertain outcome or an active automatic retry returns 409 `not_retryable`; a different rule returns 404. Histories retain all attempts, including manual retries after Oban prunes an earlier job. |

To remove a bot from PMO, use `DELETE /api/v1/notify/bots/{id}` with its **bot ID** (not a target ID) and the actor token; no body is needed. Success is `204`, and an unknown or already removed bot is `404`. A `409 bot_in_use` lists **all** referencing rules, including disabled ones. A `409 bot_delivery_in_flight` indicates an outstanding business delivery or bot test. Both errors include `error.details: {rules:[{id,name,enabled}],in_flight:boolean}`; when both conditions apply, the code is `bot_in_use` and `in_flight` is true. Remove or replace the target in each referencing rule (this does not change the bot binding), let outstanding work settle, then retry deletion. Removal does not call Feishu or alter any rules, and historical IDs, receipts, states and attempt logs remain readable. Existing failed sends cannot be requeued to a removed bot.

The processor matches **any selected event → all selected targets**. Two named rules selecting the same bot yield two deliveries, distinct downstream UUIDs and two rule histories. Replaying the same inbound event does neither. RINTO-53's existing ungrouped trusted routes retain their original per-target deduplication. Nothing migrates legacy settings automatically.

Webhooks reuse `RINTO_WEBHOOK_SECRET_KEY_BASE`/`SECRET_KEY_BASE` encryption and the `RINTO_WEBHOOK_TRUSTED_HOSTS` private-host allowlist. Redirects are not followed. A revoked or unavailable bot binding does not fall back to another recipient.

An unmatched receipt shows `processing.state: no_match, deliveries: []`. Matched receipts report each target separately; for example, one row may show `state: succeeded, attempts: 1` while another shows `state: retrying, reason: temporary`. Oban retries the latter delivery ID only. A lost confirmation can yield `unconfirmed`; this is not proof the recipient didn't see the message. There is no cross-system exactly-once guarantee. See OpenAPI `BusReport` for fields. The in-process `EventBus.lookup/1` also accepts `{normalized_source, event_id}`. The pre-existing trusted project-created producer and `submit_verified/2` API remain unchanged.

## Reproduce locally

Use the repository's Elixir/OTP, disposable PostgreSQL with pgvector, `.env` / `.env.dev` (`DB_HOST`, `DB_USER`, `DB_PASSWORD`), migrations and dependencies. From the umbrella root:

```sh
mise exec -- mix test apps/rinto_pmo_web/test/rinto_pmo_web/controllers/{notification_bus,notify_controller}_test.exs
mise exec -- mix test apps/rinto_pmo/test/rinto_pmo/event_bus{,_concurrency}_test.exs
mise run check
```

For a paired development backend rather than ExUnit, use the repository's [isolated Compose guide](../../deploy/dev/README.md) with this branch, its own database and actor token; apply both new migrations. Do not point a development frontend at production.

The integration test sends JSON over loopback HTTP to the Phoenix endpoint and receives outbound webhook JSON at a separate ephemeral Bandit listener. It configures through the management API, drains real Oban jobs against isolated PostgreSQL, and inspects per-target receipts. Feishu token and message responses (including one bot's 429) are **Req.Test substitutes**; the tests inspect actual generated cards, recipients and UUIDs, not a delivery to a real Feishu account. No production migration, callback or real chat action is part of this verification.
