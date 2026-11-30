# 飞书通知中继

RINTO-24 实现 PMO 设计 R2.2 §1–7，固定修订 `01a225f3-e0c4-7eb6-a911-b5a78a4f9a89`。[设计文档](rinto://document/01a2259c-0d0c-771c-9e3d-6fc010f7c69d)

## 启用与开通

- 先执行常规数据库迁移。将 `RINTO_NOTIFY_KEY_FILE` 指向服务进程可读、权限为 `0600` 的文件。文件内容是 32 个随机字节的 Base64，例如在受保护的部署目录执行 `(umask 077 && openssl rand -base64 32 > notify.key)`。密钥文件随受保护的部署备份保存。更换密钥前需要为已有记录重新加密。
- 在代理层将 `/notify`、`/notify/*` 和 `/api/v1/notify/*` 限在可信内网入口，再设置 `RINTO_NOTIFY_ENABLED=true`。报送和回执沿用内网入口，无专用 token。开通和绑定操作还使用现有 PMO actor token，该 token 是安装级共享凭证。内网外可达性属于部署验收，需从内网外实际验证访问被拒绝。
- `RINTO_NOTIFY_LINK_ORIGINS` 接受以逗号分隔的 HTTPS origin，例如 `https://multica.kenton.wang,https://backup.example:8443`。默认列表为空。域名大小写不敏感，匹配完整域名和端口，拒绝 userinfo。卡片固定以纯文本渲染标题、正文和按钮标签。
- `RINTO_NOTIFY_RATE_LIMIT` 是跨来源、跨 bot 的滚动 60 秒业务额度，默认 5。绑定自检单独入队。可选的 `RINTO_NOTIFY_TENANT_KEY` 与 `RINTO_NOTIFY_OPERATOR_EMAIL` 用于比对服务端可取得的扫码信息。
- 缺少扫码 open_id 时，在飞书应用配置中启用长连接订阅 `im.message.receive_v1` 并授予接收单聊权限。备用监听器需 Node.js 和已锁定的官方 SDK。对应用的 `priv/notify` 目录运行 `npm ci --omit=dev --ignore-scripts`。源代码中的目录为 `apps/rinto_pmo/priv/notify`，release 中为 `lib/rinto_pmo-*/priv/notify`。应用密钥经监听器 stdin 传入。监听器就绪后才签发口令。
- 扫码注册本身失败时保留错误状态，可发起新会话。持续失败、当前租户禁用一键注册或需改用手工配置时，回 RINTO-23 决定后续开通方式。已登记应用的权限或可用范围修正后，直接重试测试私信。

## RINTO-25 界面接入

开通操作以 `/api/v1/notify` 为前缀，并使用现有 actor token。字段详见 [OpenAPI](../openapi.yaml)。

| 方法与路径 | 操作和结果 |
| --- | --- |
| `POST /registrations` | 提交 `{name}`。201 返回会话 ID、`verification_url`、`expires_at` 和 `poll_after`。二维码由界面使用验证链接生成。保存会话 ID，刷新后继续查同一会话。 |
| `GET /registrations/{id}` | 返回 `pending`、`registered`、`denied`、`expired` 或 `failed`。已登记时使用 `bot_id` 查应用。会话终止后验证链接为空。 |
| `GET /bots`、`GET /bots/{id}` | 返回应用状态、`binding_version`、默认标记、测试回执 ID、绑定挑战到期时间和脱敏错误码。状态为 `needs_binding`、`testing`、`blocked` 或 `ready`。 |
| `POST /bots/{id}/binding` | 提交 `{binding_version}`。201 返回一次性 `code` 和 `expires_at`，请 Kenton 在此 bot 的单聊原样发送口令。连接失败返回 503 `binding_helper_unavailable`。已有有效挑战时返回 409。 |
| `POST /bots/{id}/revoke-binding` | 提交 `{binding_version}`，立即撤销当前收件人。旧队列记录继续绑定旧版本，仅用其原版本得出终态。 |
| `POST /bots/{id}/test` | 提交 `{binding_version}`，202 返回包含 `test_id` 的应用状态。用 `GET /notify/{test_id}` 查回执。已有进行中的测试时返回同一个 ID。扫码或成功消费绑定口令后会自动开始首次测试。 |
| `PUT /bots/{id}/default` | Kenton 在手机核对测试私信后提交 `{binding_version}`。只有当前版本已收到飞书成功回执的 bot 才可设为默认。首次与后来切换均为明确操作。 |

飞书注册应答通常提供应用内 open_id。缺少独立身份信息时，由 Kenton 在设为默认前核对手机上的测试私信。绑定状态、回执和二维码响应都不返回应用密钥。没有 `open_id` 时，直接指引操作员去申请口令。默认 bot 进入 `testing` 或 `blocked` 时，新业务通知返回 503 `default_bot_not_ready`。已受理的事件仍可用原键重放。

### 投递重试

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

从内网可用 R2.2 §5 的备份失败 JSON 执行以下调用。

```sh
curl -i -H 'Content-Type: application/json' --data-binary @notify.json "$PMO_RELAY_URL/notify"
curl -i "$PMO_RELAY_URL/notify/$NOTIFY_ID"
```

实机记录本人扫码和拒绝或过期路径、审批阻碍、手机测试私信与许可链接、同 UUID 双发的应答和手机条数、备份失败通知的受理到手机可见时间。健康热路径以 3 秒为目标。429 和 503 使用原事件键重试。409 表示同键已有不同载荷，保留原回执。本地故障夹具模拟的结果不能替代飞书验收。

## 审查意见处置

| 意见 | 本仓处置 |
| --- | --- |
| N-01 | 受理校验完整 HTTPS origin，规范化存储，卡片用纯文本与专用按钮。 |
| N-02 | 比对可取得的身份和租户信息，明确由 Kenton 实机核对后设置默认。飞书成功回执用于可用状态。 |
| N-03、S-11、S-12 | 持久化扫码失败、拒绝和过期状态，提供重新开通与单聊绑定。手填密钥和通讯录查询留待对应契约批准。 |
| N-04 | 独立内网报送入口，现有 actor token 管理入口，部署先验证代理限制再启用。 |
| N-05 | 单投递队列，数据库按优先级领取，用跨节点租约保护外呼。 |
| S-10、S-14 | 部署文件提供加密密钥，Req 替身与可推进时钟支撑本地复验。 |
| S-15 | 按回执 ID 查询，界面可直接跟踪测试回执。近期投递仪表盘不在 R2.2 范围。 |
| R2.2-01–04、S-13、S-20–23 | 通用接口保留 409、urgency 和许可链接。阶段判定、文案、事件键和业务归类由研发调用方按 RINTO-26 验证。 |
