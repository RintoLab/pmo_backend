# Unified notifications

`POST /webhooks/:id` is the **only** intranet JSON intake for native Gitea and Multica Agent events. Keep existing names, IDs and URLs. The address selects a channel, not a provider, identity or recipient. Restrict it to the trusted network. Never log request bodies, credentials or complete URLs. The fixed POST route is gone (404, no redirect); conversation events are history only. Historical relay and binding-test receipts remain at `GET /notify/{id}`. See [bot onboarding](../../deploy/notify-relay.md), [OpenAPI](../../openapi.yaml) and the [required maintenance window](../../deploy/inbound-cutover.md).

## What is sent

* `requirement.status_changed` is a PMO-originated event for outbound webhook and persistent targets in `GET /api/v1/notifications/events`. Real transitions (including rework and reopening) write the log, receipt and routing job in one transaction. Creation, rejected commands, replays and metadata edits do not publish a status event. Hierarchy and state are frozen at commit; external consumers may deduplicate by `(source, event_id)` and use `sequence` to check the per-requirement log for gaps. This is a fact, not a trigger to start spec, estimation or implementation.
* `requirement.created`, `requirement.updated` and `requirement.archived` are also PMO-originated, opt-in facts for outbound webhook and persistent targets. A rule selecting any requirement event is rejected if it also selects a Feishu target. REST and MCP create/edit share the same transaction and payload; archive is currently REST-only. The payload contains `requirement_id` and `parent_id` (`null` at the root). An update also includes the sorted `changed_fields` names, not their values. Only an actual metadata change or first archival emits an event; rejected writes, rollbacks and no-ops leave no receipt or routing job. Creation has no client idempotency key: two successful creates are two different requirements and events. Estimates, scheduling and association operations keep their existing behavior.
* A successful document creation, including an empty draft, emits exactly one `document.created`, never a publication. Document events and their routing jobs commit in the document transaction (also for atomic multi-document publication). A publication is an **operation**, not a revision: `result` is `published` or `already_applied`. A new operation gets a new event ID, even at the same `revision_id`. The legacy publication webhook keeps its own rules: none are copied or enabled by this change. Configuring both mechanisms explicitly for the same receiver may notify it twice.
* Each address supports `gitea.workflow_run.started`, `gitea.workflow_run.completed` and `agent.notification`. Explicit subscription is still required. Never send a target, bot or recipient.
* Require an application/json object; do not merge query parameters. Invalid JSON → 400 invalid_json; the Agent byte limit is enforced before address lookup. Unknown or deleted address → 404 even for otherwise ignored events. Non-object, duplicate keys or non-JSON media → 422 invalid_fields.
* A Gitea event header conflicting with a top-level Multica source, Agent/retired type or complete external envelope, mutually different event headers (including comma-joined values), or a Multica declaration mixed with native delivery headers → 422 invalid_fields with `error.details.protocol=conflict`, **before** native ignores. Blank event header or no event header and no source → protocol=missing. Delivery IDs alone never select a parser. Non-conflicting identical repeated event headers and other native event types → 204, no receipt. See Gitea below.
* Without the event header only the Multica declaration below is accepted. Unsupported source (including pmo), missing/extra fields, blank/missing/non-string event ID → 422 invalid_fields. ID over 512 bytes or containing NUL → 422 invalid_event_id. Unknown or retired type (including `conversation.stage_completed`) → 422 unknown_event. Validation precedes replay. Ignored/rejected requests create no new receipt or job.

The selected webhook receives `Content-Type: application/json`, a stable per-target `Idempotency-Key`, and one structured envelope, for example:

```json
{"source":"pmo","event_id":"018e3b16-8720-7d51-98a2-f68a04760a9a","type":"requirement.status_changed","payload":{"requirement_id":"018e3b16-8720-7d51-98a2-f68a04760a9b","parent_id":null,"is_leaf":true,"from_status":"in_design","to_status":"todo","sequence":3,"reported_minutes":25,"occurred_at":"2026-12-04T11:00:00Z"}}
{"source":"pmo","event_id":"018e3b16-8720-7d51-98a2-f68a04760a9c","type":"requirement.updated","payload":{"requirement_id":"018e3b16-8720-7d51-98a2-f68a04760a9b","parent_id":null,"changed_fields":["priority","title"]}}
{"source":"pmo","event_id":"create-op-1","type":"document.created","payload":{"document_id":"doc-1"}}
{"source":"pmo","event_id":"publish-op-2","type":"document.published","payload":{"document_id":"doc-1","revision_id":"rev-7","result":"already_applied"}}
{"source":"external/multica","event_id":"sample-1","type":"agent.notification","payload":{"card":{"schema":"2.0","header":{"title":{"tag":"plain_text","content":"Example"}}}}}
```

A selected Feishu bot receives a private interactive card. Document cards identify the document and, for publication, the result. Agent notifications pass the caller's complete card through unchanged. Native Gitea Actions cards can include read-only links under the rules below.

## Agent notification (RINTO-280)

Send a complete Feishu JSON 2.0 display card. No Issue, Chat, agent ID, template or business callback is required. For example, save either body as `event.json` and use `curl -i "$PMO_WEBHOOK_URL" -H 'Content-Type: application/json' --data-binary @event.json` **only on the trusted network**. The declaration is not authentication. Set `PMO_WEBHOOK_URL` to the complete URL copied from Notifications → Input sources. Never append a path or switch addresses during retry.

A cleanup checklist:

```json
{"source":"multica","event_id":"example-cleanup-001","type":"agent.notification","payload":{"card":{"schema":"2.0","header":{"title":{"tag":"plain_text","content":"Sandbox 有待人工清理的资源"},"template":"orange"},"body":{"elements":[{"tag":"markdown","content":"**示例任务**：请核实实例专属对象前缀，保留共享 Bucket。"}]}}}}
```

Jump buttons are direct elements, not children of a legacy action wrapper:

```json
{"source":"multica","event_id":"example-link-001","type":"agent.notification","payload":{"card":{"schema":"2.0","config":{"update_multi":true},"header":{"title":{"tag":"plain_text","content":"环境已交付"},"template":"green"},"body":{"elements":[{"tag":"div","text":{"tag":"lark_md","content":"**示例任务**：实例 i-123 已就绪。"}},{"tag":"button","type":"primary","text":{"tag":"plain_text","content":"打开 Issue"},"behaviors":[{"type":"open_url","default_url":"https://multica.example/issues/01a26e69-e08a-7c2b-bdf3-255c96e14884"}]},{"tag":"button","type":"default","text":{"tag":"plain_text","content":"打开 Sandbox"},"behaviors":[{"type":"open_url","default_url":"https://sandbox.example/i/123","pc_url":"https://sandbox.example/i/123","android_url":"","ios_url":""}]}]}}}}
```

* Use exactly the four keys above. Source must be `multica`; the nonblank event ID is at most 512 UTF-8 bytes. No NULs. Payload contains only `card`, an object. The **complete raw request**, including whitespace and escapes, is limited to 16,384 bytes for Agent notifications. This is not a per-card allowance or a guarantee of Feishu acceptance.
* Require `schema: "2.0"` and at least a valid `header.title` or nonempty `body.elements`. If present, header needs a title with tag `plain_text` or `lark_md` and string content; body needs an elements array. PMO does not validate the full display schema.
* At any depth, reject tags `form`, `interactive_container` (even for navigation; use buttons in columns), `input`, `textarea`, `select`, `select_static`, `select_person`, `select_img`, `multi_select`, `multi_select_static`, `multi_select_person`, `checker`, `picker`, `picker_time`, `picker_datetime`, `date_picker`, `overflow` and legacy `action`. No `name` on tagged components, `form_action_type` anywhere, or behaviors other than `open_url`. Buttons must have a nonempty behaviors array and no `value`, `confirm` (even redundant confirmation), `url` or `multi_url`.
* Each button behavior requires `default_url`; root `card_link`, if present, requires `url`. These must start with HTTP(S), case-insensitively. For either, `pc_url`, `android_url` and `ios_url` may override with HTTP(S); omit or use an empty string for the default, **not** to disable navigation. No `lark://` overrides. Markdown links and arbitrary display fields such as table column `resource_url` are not parsed.
* In Notifications → Rules, select the saved address → Multica → Agent notification and an existing ready bot. Save `inputs:[{"source_id":"<address UUID>","type":"agent.notification"}]` with name, enabled and selected target_ids. No default recipient. A matched Feishu target receives exactly the stored card as interactive content (delivery ID as UUID), without a conversation wrapper, extra buttons or later PATCH. A matched webhook receives the envelope with source `external/multica`. Card links never select delivery targets.

### Responses and recovery

Store the receipt ID; after acceptance the caller is done. No polling is required. These are example HTTP statuses and bodies. Both successes set `Location: /api/v1/notifications/receipts/6b1f0c2e-7d3a-4c1e-9a5b-2f0d8e4c1a77`.

```text
202 {"receipt_id":"6b1f0c2e-7d3a-4c1e-9a5b-2f0d8e4c1a77","duplicate":false}
200 {"receipt_id":"6b1f0c2e-7d3a-4c1e-9a5b-2f0d8e4c1a77","duplicate":true}
409 {"error":{"code":"idempotency_conflict","message":"This event ID was accepted with different content for this address and source.","request_id":"example"}}
422 {"error":{"code":"invalid_fields","message":"The request fields are invalid.","request_id":"example","details":{"card":"callback_not_supported"}}}
422 {"error":{"code":"invalid_fields","message":"The request fields are invalid.","request_id":"example"}}
```

The key is (address UUID, normalized source, event_id). Changing the type, a button URL, array order or other payload content conflicts; object key order does not. A replay does not enqueue again. On 503 admission_unavailable or a lost response, retain the original request. Only for transient faults retry at most once with the same address, key and bytes; no redirection, new key or fallback. Never retry 409. For card validation, `error.details.card` is one of `missing`, `unexpected_field`, `not_object`, `invalid_json`, `invalid_schema`, `invalid_header`, `invalid_body`, `empty_card`, `legacy_structure`, `callback_not_supported`, `button_without_url`, `url_scheme_unsupported`. Bad source, envelope and oversized bodies have no card details. Malformed JSON is a separate 400.

Use Notifications → Rules → Query by receipt ID, **not** rule history, or:

```sh
curl -i "$PMO/api/v1/notifications/receipts/$RECEIPT_ID" -H "Authorization: Bearer $RINTO_TOKEN"
```

Example 200 (Cache-Control: no-store) for the second card:

```json
{"inbound_webhook_id":"98c85ee8-a04d-49be-b8fc-e39395f093a5","inbound_webhook_name":"Operations","source":"external/multica","type":"agent.notification","event_id":"example-link-001","original_event_id":"example-link-001","receipt_id":"6b1f0c2e-7d3a-4c1e-9a5b-2f0d8e4c1a77","accepted_at":"2026-12-13T08:00:00Z","processing":{"state":"matched","reason":null,"next_attempt_at":null},"deliveries":[{"rule_id":"0d2f4e6a-8b1c-4d3e-9f0a-1b2c3c4d5e6f","delivery_id":"9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d","target_id":"3c4d5e6f-7a8b-4c9d-8e0f-1a2b3c4d5e6f","version_id":"4d5e6f7a-8b9c-4d0e-9f1a-2b3c4d5e6f7a","channel":"feishu","state":"succeeded","attempts":1,"reason":null,"uncertain":false,"next_attempt_at":null}],"approval_sync":null,"accepted_event":{"source":"multica","event_id":"example-link-001","type":"agent.notification","payload":{"card":{"schema":"2.0","config":{"update_multi":true},"header":{"title":{"tag":"plain_text","content":"环境已交付"},"template":"green"},"body":{"elements":[{"tag":"div","text":{"tag":"lark_md","content":"**示例任务**：实例 i-123 已就绪。"}},{"tag":"button","type":"primary","text":{"tag":"plain_text","content":"打开 Issue"},"behaviors":[{"type":"open_url","default_url":"https://multica.example/issues/01a26e69-e08a-7c2b-bdf3-255c96e14884"}]},{"tag":"button","type":"default","text":{"tag":"plain_text","content":"打开 Sandbox"},"behaviors":[{"type":"open_url","default_url":"https://sandbox.example/i/123","pc_url":"https://sandbox.example/i/123","android_url":"","ios_url":""}]}]}}}}}
```

An installation token grants access to all receipts (missing/wrong: 401; invalid/unknown UUID: 404). Only `external/multica` + `agent.notification` exposes a non-null `accepted_event`, reconstructed with declared source `multica`, not original bytes or key order. Do not include secrets. The envelope is available before routing, on `processing.state=no_match` with no deliveries, during retries and after failure. An empty list alone does not mean no match. Matched is not sent or read. Inspect individual deliveries: an explicit first rejection or persistent 429 ends failed; sustained uncertain 5xx/transport failures end unconfirmed. Attempts are counts; only rule history includes `attempt_log`.

## Configure, then observe

Management and receipt status use `/api/v1/notifications` with the normal actor bearer token. No targets or subscriptions are seeded. Scan, bind and test bots independently; listing `/api/v1/notify/bots` shows all candidates. Registering a ready binding does not change another bot or any rule.

```sh
api="$PMO/api/v1/notifications"
auth=(-H "Authorization: Bearer $RINTO_TOKEN" -H 'Content-Type: application/json')
hook=$(curl -fsS "${auth[@]}" "$api/targets" -d '{"channel":"webhook","name":"Operations","destination_url":"https://receiver.example/events"}' | jq -r .id)
bot=$(curl -fsS "${auth[@]}" "$api/targets" -d "{\"channel\":\"feishu\",\"bot_id\":\"$READY_BOT_ID\"}" | jq -r .id)
body=$(jq -nc --arg hook "$hook" --arg bot "$bot" --arg address "$ADDRESS_ID" '{name:"Operations",enabled:true,inputs:[{source_id:$address,type:"agent.notification"},{source_id:null,type:"document.published"}],target_ids:[$hook,$bot]}')
rule=$(curl -fsS "${auth[@]}" "$api/rules" -d "$body" | jq -r .id)
curl -fsS "${auth[@]}" "$api/receipts/$RECEIPT_ID"
curl -fsS "${auth[@]}" "$api/rules/$rule/history?offset=0"
```

| Action | Contract (all paths relative to `/api/v1/notifications`) |
|---|---|
| Discover events | `GET /events` → `{events:[{source,type}]}`. PMO documents, requirements and knowledge (Fact and Habit); `external/multica` Agent notification and `external/gitea` workflow runs. Use the event catalog, not a hardcoded subset. |
| Create / list inbound sources | `POST /inbound-webhooks` with `{name:"Frontend CI"}` → 201; `GET /inbound-webhooks` → `{inbound_webhooks:[...]}`. Both return the same source representation `{id,name,path,url,supported_events}` with `Cache-Control: no-store`. `url` is complete and can be copied directly. Supported events are capabilities, not subscriptions. The request header identifies the native provider, not the saved address. |
| List / create targets | `GET /targets` → `{targets:[{id,version_id,channel,name,ready,enabled,host,bot_id,binding_version,last_test,rule_count}]}`. Use logical `id` in rules. `POST /targets`: webhook `{channel,name,destination_url}`, Feishu `{channel,bot_id}`, or persistent `{channel:"persistent",name}` → 201 target. Only the list includes `rule_count`. Registering the same ready bot binding returns the same ID. For a newly tested bot obtain its target ID this way; binding/test details stay under `/api/v1/notify`. |
| Edit / test a webhook | `PUT /targets/{id}` accepts `{name,destination_url?}`; omitting the URL retains it. Only the host is readable. Changing the URL creates a new immutable version, retaining the logical target and rule subscriptions. Already routed sends/retries keep the original version. `POST /targets/{id}/test` sends **only** `{"test":true,"test_id":"<uuid>"}` to its current URL, returning `{at,succeeded,http_status? ,reason?}`; it records the latest probe on that version without creating a business delivery. |
| List / create / edit rules | `GET /rules` → `{rules:[{id,name,enabled,inputs,retired_inputs,events,target_ids,latest}]}`. POST and full PUT take only name, enabled, nonempty inputs of `{source_id,type}` and nonempty target_ids. External: valid UUID required. PMO: null required. Legacy `events` replaces `inputs` only for pure internal rules. On read, inputs include source and retired selections; subtract retired_inputs by exact (source_id,type) and strip source before explicit replacement. events summarizes PMO only. PATCH enabled never restores retired inputs; false preserves references. Invalid writes and inconsistent stored pairs return 422; reload and investigate rather than guessing. |
| Read history | `GET /rules/{id}/history?offset=0` → `{offset,triggers:[...]}`, newest first, 50 per page. Each trigger identifies `instance_id,receipt_id,inbound_webhook_id,inbound_webhook_name,source,type,event_id,original_event_id,triggered_at`, counts `succeeded,total`, aggregate `state`, and `deliveries`. Per target: stable delivery ID, logical target and concrete version, channel, state, attempts, and chronological `attempt_log` with timestamps, result, reason and available HTTP status / message ID. |
| Retry a failure | `POST /rules/{id}/deliveries/{delivery_id}/retry` → 202; same target version and downstream idempotency key. Retired conversation attempts, a second click, a success, an uncertain outcome or an active automatic retry returns 409 `not_retryable`; a different rule returns 404. Histories retain all attempts, including manual retries after Oban prunes an earlier job. |

### Delete unused notification configuration (RINTO-98)

Use the same bearer token, with no request body. All paths below are relative to `/api/v1/notifications`. Success is `204` with an empty body; a missing, malformed or already deleted ID returns `404 not_found`. If blocked, the API returns `409 notification_in_use` with `error.details.blockers`. Show positive counts only; the response contains no names, IDs, credentials or addresses.

| Action | Blocker counts |
|---|---|
| `DELETE /rules/{id}` | `deliveries`: pending and historical deliveries, including retries. The rule's selectors are its own configuration, not blockers. Deleting the rule does not delete the selected sources or targets. |
| `DELETE /inbound-webhooks/{id}` | `rule_selections` (including disabled) and `receipts` (including unmatched events and events awaiting routing). After deletion the old `POST /webhooks/{id}` returns 404 without admitting an event. Type-level selectors and the built-in event catalog remain unchanged. |
| `DELETE /targets/{id}` | Use the logical `id`, not a distinct `version_id`. `rule_selections` (including disabled and legacy), `deliveries` (pending and historical), and `tests` (versions with saved probe evidence) are counted across all versions. Deletion can wait for an active webhook probe to record its result. An unused target's address versions are removed together; Feishu bot registrations, tests, receipts and external apps are independent and are not removed. |

A `rule_selections` count measures stored input–target selections, not distinct named rules. Disabling a rule does not release any references. A conflict never unlinks references or clears history. A routing job that has only a receipt ID is not yet a reference to a rule or target; once it reserves a delivery, that delivery protects both. Delivery attempts and jobs are protected through that delivery, not counted again. Legacy document publication webhook management is unchanged.

To remove a bot from PMO, use `DELETE /api/v1/notify/bots/{id}` with its **bot ID** (not a target ID) and the actor token; no body is needed. Success is `204`, and an unknown or already removed bot is `404`. A `409 bot_in_use` lists **all** referencing rules, including disabled ones. A `409 bot_delivery_in_flight` indicates an outstanding business delivery or bot test. Both errors include `error.details: {rules:[{id,name,enabled}],in_flight:boolean}`; when both conditions apply, the code is `bot_in_use` and `in_flight` is true. Remove or replace the target in each referencing rule (this does not change the bot binding), let outstanding work settle, then retry deletion. Removal does not call Feishu or alter any rules, and historical IDs, receipts, states and attempt logs remain readable. Existing failed sends cannot be requeued to a removed bot.

The write catalog is not a registry of all historical events. Existing PMO `fact.created`, `habit.created`, `skill.created`, `skill.updated` and `skill.source_review_needed` selections stay in `inputs` and `events` with their original identities. They are not retired external inputs. Listing, parent toggles, routing of accepted receipts and history still work. They are not offered in the catalog and cannot be newly saved (including by echoing an old rule). An explicit replacement uses current selectors only; check outstanding work first. A separately verified adapter can use an internal-looking type such as `document.created`; its exact source and type must both match, without a webhook address. This never authorizes reserved protocols.

The processor matches **any selected (address, event) → all selected targets**. Duplicate inputs and repeated target IDs do not double-send in one rule. Two matching rules to the same target produce independent delivery UUIDs and histories. Ungrouped legacy external selections are subject to the same address requirement. No matching targets still yields an accepted receipt. Do not deduplicate outbound calls by source and event ID alone: the four-field outbound envelope does not include the inbound address.

Receipt, history trigger and non-null latest summary identify the actual receipt via receipt_id, inbound_webhook_id and inbound_webhook_name (nullable), source, type, event_id and original_event_id. Agent IDs are unmodified. Gitea event_id is the lowercase SHA-256 of `address_uuid:run_id:run_attempt:type`; the last three components form original_event_id (attempt defaults to zero on admission). Missing evidence stays null; never infer it from current subscriptions. Latest omits deliveries. Only the authorized no-store receipt endpoint returns accepted_event.

Webhooks reuse `RINTO_WEBHOOK_SECRET_KEY_BASE`/`SECRET_KEY_BASE` encryption and the `RINTO_WEBHOOK_TRUSTED_HOSTS` private-host allowlist. Redirects are not followed. A revoked or unavailable bot binding does not fall back to another recipient.

An unmatched receipt shows `processing.state: no_match, deliveries: []`. Matched receipts report each target separately; for example, one row may show `state: succeeded, attempts: 1` while another shows `state: retrying, reason: temporary`. Oban retries the latter delivery ID only. A lost confirmation can yield `unconfirmed`; this is not proof the recipient didn't see the message. There is no cross-system exactly-once guarantee. See OpenAPI `BusReport` for fields. The in-process `EventBus.lookup/1` also accepts exact `{address_or_nil, normalized_source, event_id}` and cross-address `{normalized_source, event_id}` (not_found for zero, ambiguous for multiple distinct receipts). `submit_verified/2` cannot bypass reserved sources or types.

## Persistent channels: take unread and recover after a lost response

Create `POST /targets` with `{"channel":"persistent","name":"Ops"}` and select its ID in an enabled rule. One target is one channel: `channel` remains the adapter type, `name` is the channel name and `id` is the stable channel UUID. Names are valid UTF-8 (1–255 bytes before trimming, no NUL, nonblank after trim); equality is exact and case-sensitive. A duplicate persistent name returns 409 `channel_name_taken`. Existing names in other adapter types do not conflict. There is no edit or probe; deletion is only allowed without selections or delivery history. A recreated name has a new ID. Disabling a rule does not undo deliveries already materialized.

`POST /api/v1/notifications/pull` accepts a JSON object with exactly one of `channel_id` (UUID) and `channel_name` (same name normalization). The installation Bearer token can manage notifications and access all channels: use only with already trusted clients. A channel is **not** a permission boundary; never put the token in a URL. The server ignores query-string fields on this endpoint and sends `Cache-Control: no-store`.

| JSON request | Behavior |
|---|---|
| `{"channel_name":"Ops","mode":"unread","limit":20}` | Take the earliest unread items in ascending seq, atomically set their first `read_at`, then respond. Other clients of the same channel cannot take these as unread. |
| `{"channel_id":"<UUID>","mode":"read","after_seq":"41","limit":20}` | Return retained read items with seq greater than 41, ascending, without modifying any state. Omit the cursor to start at the beginning of the retained read window. The cursor row itself need not still exist. |

Both modes default to 20, with an integer limit 1–100. Only `read` accepts an exclusive `after_seq` (decimal string, 0 through 9223372036854775807). A successful page has `{channel_id,channel_name,messages:[{seq,delivery_id,read_at,source,event_id,type,payload}]}`; an empty page has `messages:[]`. Use the returned decimal **string** for the next cursor, not a JavaScript Number. A message's delivery UUID is its stable identity; use it for deduplication, not event_id. Messages have a non-null UTC read timestamp and the saved outbound envelope. Agent uses source `external/multica` and the original card payload; Gitea exposes only the public outbound payload, not private card context. Invalid auth is 401; missing/non-persistent channels 404 `not_found`; invalid fields 422 `invalid_fields`; temporary storage failure 503 `queue_unavailable`.

If an `unread` response is lost, page through `read` from the last verified seq (or from the beginning), then resume `unread`. Never assume retrying `unread` replays the lost batch. Recovery can return items another device took; it cannot identify the original batch or guarantee exactly-once client processing. Marked read is a server-side result, not client receipt or human confirmation.

Each channel retains the newest 1000 items total, regardless of read state. Enqueue, trimming, attempt and delivery success commit together. Old jobs cannot recover evicted queue entries. A persistent delivery's `succeeded` means **enqueued at the time**, not taken or still available. Definitive failures may use normal delivery retry; indeterminate storage failure is not a confirmed retryable delivery. Audit receipts, deliveries and attempts outlive the queue window; eviction is not storage erasure.

### First cutover and recovery

Use the approved [Compose maintenance procedure](../../infra/release/README.md). The migration adds an empty channel table and an index; it does not enqueue past events. Verify that the application database role uses PostgreSQL `READ COMMITTED` (`SHOW default_transaction_isolation`), so the statement after a channel lock observes the winner's commit. With traffic and old workers stopped, migrate once, then pair the backend (API **and** all routing/delivery workers) with management UI that understands persistent targets. Refresh old UI sessions and keep direct create/pull and rule writes closed until the versions and proxy log policy are verified. An old worker can skip routing or report an unknown channel; an old UI can interpret a persistent target as a webhook. Keep delivery/authorization bodies and query strings out of proxy logs as well as Phoenix logs. If no new-type writes or exposure occurred, retain additive schema when reverting binaries where possible. Once persistent configuration, deliveries or jobs exist, or their absence cannot be proven, do not downgrade to old workers or drop the queue; preserve state and use a compatible forward fix.

## 接入 Gitea Actions（RINTO-69 / RINTO-88 / RINTO-103）

1. 应用数据库迁移，按[开通指南](../../deploy/notify-relay.md)准备一个已就绪的飞书绑定。按钮直接使用内网 Gitea webhook 提供的 `html_url`，无需配置浏览基址。
2. 用已有 PMO actor token 创建并命名入站来源，复制返回的完整 `url`。再次复制时调用 GET；规则编辑或读取不会重建地址。每次 POST 会创建一个新实例。这不是出站通知目标。默认 URL 使用 Phoenix endpoint 的配置（生产为 `https://${PHX_HOST}`）；若 Gitea 经独立内网域名、代理或端口访问，服务启动时设置 `RINTO_INBOUND_WEBHOOK_ORIGIN` 为 Gitea 可达且已限制在可信内网的 HTTP(S) origin，不带路径。不会从当前浏览器、请求 Host 或转发头猜测 origin：

   ```sh
   PMO=https://pmo.internal.example
   api="$PMO/api/v1/notifications"
   auth=(-H "Authorization: Bearer $RINTO_TOKEN" -H 'Content-Type: application/json')

   source=$(curl -fsS "${auth[@]}" "$api/inbound-webhooks" -d '{"name":"前端 CI"}')
   source_id=$(jq -er .id <<<"$source")
   url=$(jq -er .url <<<"$source")
   # Keep the URL private; never print the list to a shared log.
   curl -fsS "${auth[@]}" "$api/inbound-webhooks" | jq '.inbound_webhooks[] | {id,name,supported_events}'
   ```

3. 在获准的测试仓库 **Settings → Webhooks → Add Webhook → Gitea** 中填入上一步的地址，选择 `POST` 和 `application/json`。在自定义触发事件里只选 **Workflow Run** 并启用。若 Gitea 拒绝向私网地址发送，请让 Gitea 管理员在 `[webhook] ALLOWED_HOST_LIST` 的现有值中仅追加该 PMO 主机，不要放开整个私网。无需配置验签密钥、自定义请求头或编辑正文。Gitea 的 **Test Delivery** 是示例事件，不替代该仓库的一次真实工作流运行。
4. 订阅开始和完成事件。使用准备好的测试绑定 ID；不要把通知指向真实群：

   ```sh
   target=$(curl -fsS "${auth[@]}" "$api/targets" \
     -d "$(jq -nc --arg id "$READY_BOT_ID" '{channel:"feishu",bot_id:$id}')" | jq -er .id)
   rule=$(curl -fsS "${auth[@]}" "$api/rules" \
     -d "$(jq -nc --arg id "$target" --arg source_id "$source_id" '{name:"Gitea Actions (test)",enabled:true,inputs:[{source_id:$source_id,type:"gitea.workflow_run.started"},{source_id:$source_id,type:"gitea.workflow_run.completed"}],target_ids:[$id]}')" | jq -er .id)
   curl -fsS "${auth[@]}" "$api/rules/$rule/history"
   ```

仅在可信内网放行 `POST /webhooks/:id`。同址也可收 Agent；Gitea 保留原生头和正文，冲突信号先于忽略拒绝。每项必须显式指定地址，旧全局选择不会触发，新地址也不会自动订阅。

以 [Gitea 1.27.1 载荷](https://github.com/go-gitea/gitea/blob/v1.27.1/modules/structs/hook.go)为准：只有单个 `X-Gitea-Event: workflow_run` 才会进入运行事件解析。明确为 job/step 等非订阅事件时，即使正文看起来是运行事件，也返回 204。排队 `requested`（也接受 `queued` / `waiting`）同样返回 204；这两类情况均不建回执、不发通知。`in_progress` 通知开始，`completed` 按 `success`、`failure`、`cancelled`、`skipped` 通知结果。以地址、Gitea 运行 ID、重跑序号和阶段去重，不依赖投递头；漏掉开始不拦截完成。相同规范化事件重放返回 200 和原回执；同一阶段出现冲突内容返回 409，不重发。首次持久接收返回 202，随后通过 `Location` 查回执。支持的通知事件缺少必需字段或结论不受支持时返回 422。

飞书卡片 v2 在原有五字段 `repository, workflow, run_id, run_attempt, status` 之外，单独保存规范化的变更标题、SHA/分支、PR、触发事件/人、运行序号、时间与可信链接。出站 webhook 仍只发送五字段及既有信封、幂等键。新回执以五字段 **和** 私有上下文判重；同一 PR 集合的乱序和等价时间偏移不算冲突，有效标题或结论变化返回 409。新回执（v3）直接保留 `repository.html_url`、`workflow_run.html_url` 和根 PR 的 `html_url`，不检查域名或路径，不根据运行编号、仓库名或 SHA 拼接地址。缺少链接的详情行保留纯文本，相应按钮不显示；两项都缺失时卡底显示说明。相同事件重放时比较首次接收的内容，包括链接。v2 历史回执沿用旧的基址配置和判重规则，不回填链接。

对于同一入口、仓库、运行 ID、重跑序号、规则（包括 legacy 桶）和目标绑定版本，开始卡的飞书 `message_id` 随成功记录一起持久化；正常完成 PATCH 原卡而不重发。各阶段仍各自匹配规则，不跨规则或绑定更新；完成先到时独立建终态并抑制后来匹配的开始卡。在途开始结算后再决定更新或新建。没有可用开始卡，或已确认更新未执行（确定拒绝或明确临时失败的预算耗尽）且原绑定仍允许发送，才用同一完成 delivery UUID 独立发送一次终态投递意图。超时、连接中断、5xx 等未知结果只重试原 ID；最后仍未知为 `unconfirmed`，不补发、不准手动重试。PATCH 和独立 POST 各最多五次自动尝试，使用连续的同一投递历史；只允许确定失败沿持久模式在原绑定重试。普通 webhook 和其他卡片不调用 PATCH。

切换必须先隔离全部旧写者和 worker，再换索引；见[切换手册](../../deploy/inbound-cutover.md)。不得新旧混跑。

不接真实 Gitea/飞书也可验证：[构造样本](../rinto_pmo_web/test/fixtures/gitea_workflow_run.json)发到本地地址：

```sh
curl -i "$url" -H 'Content-Type: application/json' \
  -H 'X-Gitea-Event: workflow_run' \
  --data-binary @apps/rinto_pmo_web/test/fixtures/gitea_workflow_run.json
```

`notification_bus_test.exs` 用隔离接收端覆盖同类型 A/B 不串发、开始/结束分流、多输入多目标、旧规则与历史、重放及旧会话入口，并覆盖原生事件头（`workflow_run` → 202、`workflow_job` → 204、缺头 → 422）与漏收开始。不要对生产仓库或真实群执行试验。RINTO-88 迁移保留旧地址；已保存具体来源规则后不能直接回退该迁移，否则会扩大这些规则的匹配范围。

## Reproduce locally

Use the repository's Elixir/OTP, disposable PostgreSQL with pgvector, `envs/.env.test` / `envs/.env.test.local` (or explicit `DATABASE_URL`), migrations and dependencies. From the umbrella root:

```sh
mise exec -- mix test apps/rinto_pmo_web/test/rinto_pmo_web/controllers/{notification_bus,inbound_race,notify_controller}_test.exs
mise exec -- mix test apps/rinto_pmo/test/rinto_pmo/event_bus{,_concurrency}_test.exs
mise exec -- mix test apps/rinto_pmo/test/rinto_pmo/gitea{_context,_delivery}_test.exs
mise run check
```

For a paired development backend rather than ExUnit, use the repository's [isolated Compose guide](../../deploy/dev/README.md) with this branch, its own database and actor token; apply the migrations. Do not point a development frontend at production.

The integration test sends JSON over loopback HTTP to the Phoenix endpoint and receives outbound webhook JSON at a separate ephemeral Bandit listener. It configures through the management API, drains real Oban jobs against isolated PostgreSQL, and inspects per-target receipts. Feishu token and message responses (including one bot's 429) are **Req.Test substitutes**; the tests inspect actual generated cards, recipients and UUIDs, not a delivery to a real Feishu account. No production migration, callback or real chat action is part of this verification.
