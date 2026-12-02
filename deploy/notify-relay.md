# 飞书通知中继

RINTO-24 实现 PMO 设计 R2.2 §1–7，固定修订 `01a225f3-e0c4-7eb6-a911-b5a78a4f9a89`。[设计文档](rinto://document/01a2259c-0d0c-771c-9e3d-6fc010f7c69d)

## 启用与开通

- 先执行常规数据库迁移。将 `RINTO_NOTIFY_KEY_FILE` 指向服务进程可读、权限为 `0600` 的文件。文件内容是 32 个随机字节的 Base64，例如在受保护的部署目录执行 `(umask 077 && openssl rand -base64 32 > notify.key)`。密钥文件随受保护的部署备份保存。更换密钥前需要为已有记录重新加密。
- 在代理层将 `/webhook`、`/webhooks/*`、历史回执 `/notify/*` 和管理 API 限于可信内网；不得从公网直接访问后端或通过代理访问这两个入站路径。`RINTO_NOTIFY_ENABLED=true` 启用飞书渠道（不控制总线入站）；开通和绑定仍须 PMO actor token。
- 业务卡片链接由部署配置生成，不接受发送方 URL，详见[统一通知契约](../apps/rinto_pmo/EVENT_BUS.md)。旧 `POST /notify` 的 `RINTO_NOTIFY_RATE_LIMIT` 和 `RINTO_NOTIFY_LINK_ORIGINS` 已退役；即使仍留在旧环境文件中，也不会生效或阻止启动，可直接删除。
- 可选的 `RINTO_NOTIFY_TENANT_KEY` 与 `RINTO_NOTIFY_OPERATOR_EMAIL` 用于比对服务端可取得的扫码信息。
- 缺少扫码 open_id 时，在飞书应用配置中启用长连接订阅 `im.message.receive_v1` 并授予接收单聊权限。备用监听器需 Node.js 和已锁定的官方 SDK。对应用的 `priv/notify` 目录运行 `npm ci --omit=dev --ignore-scripts`。源代码中的目录为 `apps/rinto_pmo/priv/notify`，release 中为 `lib/rinto_pmo-*/priv/notify`。应用密钥经监听器 stdin 传入。监听器就绪后才签发口令。
- 扫码注册本身失败时保留错误状态，可发起新会话。持续失败、当前租户禁用一键注册或需改用手工配置时，回 RINTO-23 决定后续开通方式。已登记应用的权限或可用范围修正后，直接重试测试私信。

## RINTO-25 界面接入

开通操作以 `/api/v1/notify` 为前缀，并使用现有 actor token。字段详见 [OpenAPI](../openapi.yaml)。

| 方法与路径 | 操作和结果 |
| --- | --- |
| `POST /registrations` | 提交 `{name}`。201 返回会话 ID、`verification_url`、`expires_at` 和 `poll_after`。二维码由界面使用验证链接生成。保存会话 ID，刷新后继续查同一会话。 |
| `GET /registrations/{id}` | 返回 `pending`、`registered`、`denied`、`expired` 或 `failed`。已登记时使用 `bot_id` 查应用。会话终止后验证链接为空。 |
| `GET /bots`、`GET /bots/{id}` | 返回应用状态、`binding_version`、测试回执 ID、绑定挑战到期时间和脱敏错误码。状态为 `needs_binding`、`testing`、`blocked` 或 `ready`。 |
| `POST /bots/{id}/binding` | 提交 `{binding_version}`。201 返回一次性 `code` 和 `expires_at`，请 Kenton 在此 bot 的单聊原样发送口令。连接失败返回 503 `binding_helper_unavailable`。已有有效挑战时返回 409。 |
| `POST /bots/{id}/revoke-binding` | 提交 `{binding_version}`，立即撤销当前收件人。旧队列记录继续绑定旧版本，仅用其原版本得出终态。 |
| `DELETE /bots/{id}` | 无请求体。仅从 PMO 移除 Bot，204；有规则引用（包括停用规则）或在途投递时返回 409，不修改规则或删除飞书应用。历史仍可查，错误字段见 [统一通知契约](../apps/rinto_pmo/EVENT_BUS.md)。 |
| `POST /bots/{id}/test` | 提交 `{binding_version}`，202 返回包含 `test_id` 的应用状态。用 `GET /notify/{test_id}` 查回执。已有进行中的测试时返回同一个 ID。扫码或成功消费绑定口令后会自动开始首次测试。 |

所有 ready bot 地位平等。扫码、绑定或测试不会订阅通知；配置时选择具体 bot。请在手机核对测试私信，不在 API 返回应用密钥。没有 open_id 时请操作员申请口令。

### 测试私信与历史回执的投递重试

每份回执关联一个 Oban 投递任务。可重试错误沿用 Oban 的退避，飞书返回 `Retry-After` 时只把它作为最短等待时间；中继不另设重试定时器。`next_attempt_at` 从当前任务的调度时间读取，Oban 尚未登记下次执行时可能暂为 `null`。恢复器只处理过期的发送租约，不提前唤醒 Oban 已安排的重试。

同一通知最多尝试五次，并在首次外呼起 45 分钟后停止外呼。重试使用原 bot、绑定和飞书 UUID。明确未送达用 `failed`，无法确认是否已送达用 `unknown`；两者均停止自动发送。状态为 `unknown` 时，先核对手机，不要换一个事件键重发。

### 错误码与界面指引

`error_code: null` 表示当前无诊断。前端先用 `state` 或 `status` 渲染进度，再用错误码解释原因。HTTP 失败信封的 `error.code` 与下表的状态字段各自读取。遇到新版本的未知码时，显示通用提示并保留诊断码。

| 注册会话 `error_code` | 指引 |
| --- | --- |
| `registration_denied`、`registration_expired` | 显示拒绝或过期，提供新建扫码会话入口。 |
| `registration_unavailable` | 提供重新开通入口。若持续失败，请部署方检查飞书注册服务。 |
| `app_already_registered` | 提示应用已登记，引导查看已有 bot。 |
| `credentials_unavailable` | 请部署方检查中继密钥文件，再发起新会话。 |

| 投递回执和 bot 的 `error_code` | 指引 |
| --- | --- |
| `feishu_app_unavailable` | 检查飞书应用是否启用机器人能力并已发布。 |
| `feishu_recipient_unavailable` | 检查应用的使用范围是否包含收件人。 |
| `feishu_permission_denied` | 检查消息权限及租户审批，修正后重跑测试私信。 |
| `feishu_rejected` | 查看已知请求或应用配置，核对通道后重跑测试私信。 |
| `credentials_unavailable`、`feishu_token_invalid` | 请部署方检查中继密钥、应用凭据和应用状态。 |
| `feishu_rate_limited`、`feishu_token_unavailable`、`feishu_transport`、`feishu_unavailable`、`feishu_unconfirmed`、`feishu_duplicate_unconfirmed` | 回执为 `retry_wait` 且有 `next_attempt_at` 时显示下次重试时间。终态为 `failed` 时，在通道恢复后可重新测试。终态为 `unknown` 时先在手机核对。 |
| `attempt_budget_exhausted`、`retry_window_expired` | 已停止自动试发。按终态处理，`unknown` 先核对手机。 |
| `binding_revoked` | 收件人绑定已撤销，检查当前绑定后再发新的测试消息。 |
| `test_delivery_unknown`（bot） | 测试回执未能证明投递结果。查看 `test_id` 的回执并在手机核对。 |

## 本地验收

前置为仓库 `mise.toml` 中的 Elixir/OTP、可丢弃的 PostgreSQL 测试库和 pgvector 扩展。设置 `DB_HOST`、`DB_USER`、`DB_PASSWORD`。测试默认连接 PostgreSQL 的 5432 端口。测试使用 Req 替身、可推进的投递时钟和单聊事件夹具，无需配置 Multica 或真实飞书密钥。

```sh
mix deps.get
mix test --only notify
mix check
```

会话事件发送方使用 `POST /webhook`；Gitea Actions 按[统一通知的配置及复跑说明](../apps/rinto_pmo/EVENT_BUS.md#接入-gitea-actions-rinto-69)使用逐条创建的 `POST /webhooks/:id`。原 `POST /notify` 已删除；旧回执、扫码和测试仍可查询。
