# 飞书通知中继

RINTO-24 实现 PMO 设计 R2.2 §1–7，固定修订 `01a225f3-e0c4-7eb6-a911-b5a78a4f9a89`。[设计文档](rinto://document/01a2259c-0d0c-771c-9e3d-6fc010f7c69d)

## 启用与开通

- 新库只需常规数据库迁移。不用挂载密钥文件，不用预设租户或操作人；扫码得到的应用和收件人信息保存在 PG，绑定测试成功后即可在规则里选该 bot。
- 在代理层将 `/webhooks/*`、历史回执 `/notify/*` 和管理 API 限于可信内网；不得从公网直接访问后端或通过代理访问入站路径。开通和绑定仍须 PMO actor token。
- 业务卡片不带跳转按钮，也不接受发送方 URL，详见[统一通知契约](../apps/rinto_pmo/EVENT_BUS.md)。原 `POST /notify` 及其配置已退役。
- 缺少扫码 open_id 时，在飞书应用配置中启用长连接订阅 `im.message.receive_v1` 并授予接收单聊权限。备用监听器需 Node.js 和已锁定的官方 SDK。对应用的 `priv/notify` 目录运行 `npm ci --omit=dev --ignore-scripts`。源代码中的目录为 `apps/rinto_pmo/priv/notify`，release 中为 `lib/rinto_pmo-*/priv/notify`。应用密钥经监听器 stdin 传入。监听器就绪后才签发口令。
- 扫码注册本身失败时保留错误状态，可发起新会话。持续失败、当前租户禁用一键注册或需改用手工配置时，回 RINTO-23 决定后续开通方式。已登记应用的权限或可用范围修正后，直接重试测试私信。

## 已有飞书凭据升级与回退 (RINTO-75)

只有飞书 bot 的应用密钥和扫码期间的短期设备码改为明文写入 PG；设备码在注册结束后清除。应用密钥和设备码不会经管理 API 返回。扫码需用的验证链接仍只发给已认证的调用者。不要打印数据库绑定参数、导出凭据列、启用请求正文/凭据的跟踪或向工单上传密钥、备份。授权读取数据库、备份或实际存储介质的用户能读取明文，须限制相应访问。出站 webhook 的加密不变。

1. 只在授权的维护窗口操作：先停旧/新 PMO API、注册轮询和所有 worker 并保持停写。备份 PG、原 0600 Base64 飞书密钥和旧 release/配置；先在隔离副本验证可恢复。不要改动、轮换或删除原密钥。
2. 在停写时使用**新** release 执行常规迁移，增加格式标记；这一步不解密数据。然后仍在停写窗口执行以下一次性命令，参数是原文件**路径**，不是密钥。容器部署只给该命令临时只读挂载，服务运行不挂载。以 Compose 为例（`dc` 为部署指南中的 Compose 命令；确保容器运行 UID 可读文件）：

   ```sh
   dc run --rm --no-deps -T -v /secure/path/to/original.key:/run/legacy-feishu.key:ro api \
     bin/pmo_backend eval 'RintoPMO.Release.convert_feishu_credentials(:to_plaintext, "/run/legacy-feishu.key")'
   ```

   不使用 Compose 时直接运行同一个 release `eval` 命令，传本地文件路径。新库可以跳过转换；也可传 `nil` 验证没有待转换记录。命令只输出转换计数，不输出任何凭据。缺文件、权限错误、错误钥匙或密文校验失败时必须停止；凭据转换全事务回滚。不要将旧密文当作明文或手工标记已转换。
3. 保持停写、第二次运行同一转换（可传 `nil`），应显示 `0 bots, 0 sessions converted`。核对已有 bot ID、绑定版本、规则目标及规则引用，与迁移前一致。启动新 release 后、对外开放前，沿用一个已有绑定和规则，用获准测试事件核对消息和回执，无需重绑；检查用户在途扫码是否仍有效。无密钥挂载的新安装另行测试首次扫码、测试私信和规则投递。
4. 回退时先停新旧 API/worker，另存当前快照。在停写窗口用**新** release 和**同一份原密钥**执行上面的命令，将 `:to_plaintext` 换成 `:to_legacy`；该操作也会加密切换后新建的 bot 和未完成的设备码。完成并复跑确认剩余转换数为 0 后，按需恢复旧版所用的知识库确认限流表：仅当迁移 `20261202170515_drop_confirmation_rate_limit` 是数据库最后一条已应用迁移时，用含该迁移的新 release 执行 `bin/pmo_backend eval 'RintoPMO.Release.rollback(RintoPMO.Repo, 20261202170515)'` 重建空表（不恢复原限流计数，旧服务重新计数）；再恢复旧 release、它原来的密钥挂载和全部旧配置。通常保留格式标记列即可，旧版忽略新增列；切勿只换镜像或先删标记列。无法找回原钥或转换失败时不要启动旧版，按预先验证的停写快照和旧配置恢复；恢复前由数据负责人处理切换后的增量写入。保留原钥至回退期结束并经管理员确认。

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
| `credentials_unavailable` | 历史会话可能保留此诊断；请先确认旧凭据已完成离线转换，再发起新会话。 |

| 投递回执和 bot 的 `error_code` | 指引 |
| --- | --- |
| `feishu_app_unavailable` | 检查飞书应用是否启用机器人能力并已发布。 |
| `feishu_recipient_unavailable` | 检查应用的使用范围是否包含收件人。 |
| `feishu_permission_denied` | 检查消息权限及租户审批，修正后重跑测试私信。 |
| `feishu_rejected` | 查看已知请求或应用配置，核对通道后重跑测试私信。 |
| `credentials_unavailable`、`feishu_token_invalid` | 请部署方检查凭据转换是否完成、应用凭据及应用状态。 |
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

旧会话仅保留历史，不可重试。Multica Agent 和 Gitea Actions 均按[统一通知的配置及复跑说明](../apps/rinto_pmo/EVENT_BUS.md#接入-gitea-actions-rinto-69)使用管理端复制的完整 `POST /webhooks/:id` 地址，按具体地址和事件选择目标。[切换手册](inbound-cutover.md)要求隔离旧写者。原 `POST /notify` 已删除；旧回执、扫码和测试仍可查询。
