# Unified notifications (RINTO-53 v3 / RINTO-60 backend handoff v1)

`POST /webhook` is the legacy **intranet-only** conversation JSON endpoint. Restrict it at the network boundary before exposing this release. It accepts a declaration, not a verified identity. It needs neither an actor token nor a signature. `POST /notify` and setting a default bot are retired; callers must change **both** URL and payload. Historical relay and binding-test receipts remain at `GET /notify/{id}`. See [bot onboarding](../../deploy/notify-relay.md) and [OpenAPI](../../openapi.yaml).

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
| Discover events | `GET /events` → `{events:[{source,type}]}`. Rule inputs are predefined type keys, each with one source: `pmo` for documents, `external/multica` for stage completion, and `external/gitea` for workflow runs. An accepted declaration from another source does not match this catalog entry. |
| List / create targets | `GET /targets` → `{targets:[{id,version_id,channel,name,ready,enabled,host,bot_id,binding_version,last_test,rule_count}]}`. Use logical `id` in rules. `POST /targets`: webhook `{channel,name,destination_url}` or Feishu `{channel,bot_id}` → 201 target. Registering the same ready bot binding returns the same ID. For a newly tested bot obtain its target ID this way; binding/test details stay under `/api/v1/notify`. |
| Edit / test a webhook | `PUT /targets/{id}` accepts `{name,destination_url?}`; omitting the URL retains it. Only the host is readable. Changing the URL creates a new immutable version, retaining the logical target and rule subscriptions. Already routed sends/retries keep the original version. `POST /targets/{id}/test` sends **only** `{"test":true,"test_id":"<uuid>"}` to its current URL, returning `{at,succeeded,http_status? ,reason?}`; it creates no business history. No Webhook deletion or signing scheme is introduced. |
| List / create / edit rules | `GET /rules` → `{rules:[{id,name,enabled,events,target_ids,latest}]}`; `latest` is null before a trigger, otherwise has trigger summary (no deliveries). `POST /rules` creates, `PUT /rules/{id}` replaces **only this rule**, both with `{name,enabled,events,target_ids}`; both lists must be nonempty. `PATCH /rules/{id}` with `{"enabled":false}` stops new matches without erasing history. |
| Read history | `GET /rules/{id}/history?offset=0` → `{offset,triggers:[...]}`, newest first, 50 per page. Each trigger identifies `instance_id,receipt_id,source,type,event_id,triggered_at`, counts `succeeded,total`, aggregate `state`, and `deliveries`. Per target: stable delivery ID, logical target and concrete version, channel, state, attempts, and chronological `attempt_log` with timestamps, result, reason and available HTTP status / message ID. |
| Retry a failure | `POST /rules/{id}/deliveries/{delivery_id}/retry` → 202; same target version and downstream idempotency key. A second click, a success, an uncertain outcome or an active automatic retry returns 409 `not_retryable`; a different rule returns 404. Histories retain all attempts, including manual retries after Oban prunes an earlier job. |

To remove a bot from PMO, use `DELETE /api/v1/notify/bots/{id}` with its **bot ID** (not a target ID) and the actor token; no body is needed. Success is `204`, and an unknown or already removed bot is `404`. A `409 bot_in_use` lists **all** referencing rules, including disabled ones. A `409 bot_delivery_in_flight` indicates an outstanding business delivery or bot test. Both errors include `error.details: {rules:[{id,name,enabled}],in_flight:boolean}`; when both conditions apply, the code is `bot_in_use` and `in_flight` is true. Remove or replace the target in each referencing rule (this does not change the bot binding), let outstanding work settle, then retry deletion. Removal does not call Feishu or alter any rules, and historical IDs, receipts, states and attempt logs remain readable. Existing failed sends cannot be requeued to a removed bot.

The processor matches **any selected event → all selected targets**. Two named rules selecting the same bot yield two deliveries, distinct downstream UUIDs and two rule histories. Replaying the same inbound event does neither. RINTO-53's existing ungrouped trusted routes retain their original per-target deduplication. Nothing migrates legacy settings automatically.

Webhooks reuse `RINTO_WEBHOOK_SECRET_KEY_BASE`/`SECRET_KEY_BASE` encryption and the `RINTO_WEBHOOK_TRUSTED_HOSTS` private-host allowlist. Redirects are not followed. A revoked or unavailable bot binding does not fall back to another recipient.

An unmatched receipt shows `processing.state: no_match, deliveries: []`. Matched receipts report each target separately; for example, one row may show `state: succeeded, attempts: 1` while another shows `state: retrying, reason: temporary`. Oban retries the latter delivery ID only. A lost confirmation can yield `unconfirmed`; this is not proof the recipient didn't see the message. There is no cross-system exactly-once guarantee. See OpenAPI `BusReport` for fields. The in-process `EventBus.lookup/1` also accepts `{normalized_source, event_id}`. The pre-existing trusted project-created producer and `submit_verified/2` API remain unchanged.

## 接入 Gitea Actions (RINTO-69)

1. 应用数据库迁移，按[开通指南](../../deploy/notify-relay.md)准备一个已就绪的飞书绑定。为 PMO 设置 `RINTO_BUS_GITEA_BASE_URL=https://gitea.example/git`（可信 Gitea Web 基地址，允许其子路径），使飞书卡片生成可点击的运行链接；请求里的 `html_url` 不作为卡片链接。一期每个 PMO 部署配置一个 Gitea Web 基地址。
2. 用已有 PMO actor token 创建入站地址，再把返回的 `path` 拼到 **内网 PMO** 基地址。重复创建会给同一个 `source` 分配不同的地址。这不是出站通知目标：

   ```sh
   PMO=https://pmo.internal.example
   api="$PMO/api/v1/notifications"
   auth=(-H "Authorization: Bearer $RINTO_TOKEN" -H 'Content-Type: application/json')

   path=$(curl -fsS "${auth[@]}" "$api/inbound-webhooks" -d '{"source":"gitea"}' | jq -er .path)
   printf '%s\n' "$PMO$path"
   ```

3. 在获准的测试仓库 **Settings → Webhooks → Add Webhook → Gitea** 中填入上一步的地址，选择 `POST` 和 `application/json`。在自定义触发事件里只选 **Workflow Run** 并启用。若 Gitea 拒绝向私网地址发送，请让 Gitea 管理员在 `[webhook] ALLOWED_HOST_LIST` 的现有值中仅追加该 PMO 主机，不要放开整个私网。无需配置验签密钥、自定义请求头或编辑正文。Gitea 的 **Test Delivery** 是示例事件，不替代该仓库的一次真实工作流运行。
4. 订阅开始和完成事件。使用准备好的测试绑定 ID；不要把通知指向真实群：

   ```sh
   target=$(curl -fsS "${auth[@]}" "$api/targets" \
     -d "$(jq -nc --arg id "$READY_BOT_ID" '{channel:"feishu",bot_id:$id}')" | jq -er .id)
   rule=$(curl -fsS "${auth[@]}" "$api/rules" \
     -d "$(jq -nc --arg id "$target" '{name:"Gitea Actions (test)",enabled:true,events:["gitea.workflow_run.started","gitea.workflow_run.completed"],target_ids:[$id]}')" | jq -er .id)
   curl -fsS "${auth[@]}" "$api/rules/$rule/history"
   ```

仅在可信内网放行 `POST /webhooks/:id`；地址用于选择配置，**不是身份证明**。未知地址返回 404，不会发通知。配置的 `source` 决定解析方式，正文里的 `source` 不参与。Gitea 自带的 `X-Gitea-Event` 仅区分事件类型，不需要配置自定义头。如果代理丢掉这个头，PMO 返回 422，不会按正文猜事件类型，也不会建回执或发通知。不同地址独立去重；现有规则按事件类型订阅所有此来源的入站配置，不按地址隔离。不要给同一事件源重复订阅两条地址。

以 [Gitea 1.27.1 载荷](https://github.com/go-gitea/gitea/blob/v1.27.1/modules/structs/hook.go)为准：只有单个 `X-Gitea-Event: workflow_run` 才会进入运行事件解析。明确为 job/step 等非订阅事件时，即使正文看起来是运行事件，也返回 204。排队 `requested`（也接受 `queued` / `waiting`）同样返回 204；这两类情况均不建回执、不发通知。`in_progress` 通知开始，`completed` 按 `success`、`failure`、`cancelled`、`skipped` 通知结果。以地址、Gitea 运行 ID、重跑序号和阶段去重，不依赖投递头；漏掉开始不拦截完成。相同规范化事件重放返回 200 和原回执；同一阶段出现冲突内容返回 409，不重发。首次持久接收返回 202，随后通过 `Location` 查回执。支持的通知事件缺少必需字段或结论不受支持时返回 422。

不接真实 Gitea/飞书也可验证：[构造样本](../rinto_pmo_web/test/fixtures/gitea_workflow_run.json)发到本地地址：

```sh
curl -i "$PMO$path" -H 'Content-Type: application/json' \
  -H 'X-Gitea-Event: workflow_run' \
  --data-binary @apps/rinto_pmo_web/test/fixtures/gitea_workflow_run.json
```

下方的 `notification_bus_test.exs` 会用测试接收端覆盖同一份开始正文的三种事件头情形（`workflow_run` → 202、`workflow_job` → 204、缺头 → 422），以及结果、重投、两条地址、未收开始、规则转发和旧会话入口。不要对生产仓库或真实群执行试验。

## Reproduce locally

Use the repository's Elixir/OTP, disposable PostgreSQL with pgvector, `.env` / `.env.dev` (`DB_HOST`, `DB_USER`, `DB_PASSWORD`), migrations and dependencies. From the umbrella root:

```sh
mise exec -- mix test apps/rinto_pmo_web/test/rinto_pmo_web/controllers/{notification_bus,notify_controller}_test.exs
mise exec -- mix test apps/rinto_pmo/test/rinto_pmo/event_bus{,_concurrency}_test.exs
mise run check
```

For a paired development backend rather than ExUnit, use the repository's [isolated Compose guide](../../deploy/dev/README.md) with this branch, its own database and actor token; apply both new migrations. Do not point a development frontend at production.

The integration test sends JSON over loopback HTTP to the Phoenix endpoint and receives outbound webhook JSON at a separate ephemeral Bandit listener. It configures through the management API, drains real Oban jobs against isolated PostgreSQL, and inspects per-target receipts. Feishu token and message responses (including one bot's 429) are **Req.Test substitutes**; the tests inspect actual generated cards, recipients and UUIDs, not a delivery to a real Feishu account. No production migration, callback or real chat action is part of this verification.
