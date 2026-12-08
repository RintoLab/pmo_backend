# RINTO-90 · 网页端 MCP Token HTTP 契约及迁移

依据 RINTO-90 v3（附件 `01a23b39-0732-702e-b1a3-a569959ca3d8`）及 Kenton 确认的 A1、A2。管理接口与现有网页 REST API 使用同一人类 Bearer，不另作来源 IP 限制，也不接收任何业务 MCP Token，即使该 Token 代表本人。前端继续用现有 `apiRequest` / REST Bearer，不新增登录、验证码、cookie 或身份参数。

> 签发和编辑均以当前 `/catalog` 为准。历史凭据仍可查看和撤销；未被编辑的授权记录不变。见 [发布及恢复手册](mcp-publication.md)。

## HTTP

前缀 `/api/v1/mcp-tokens`；请求/响应使用 JSON，DELETE 成功无响应体。管理响应带 `Cache-Control: no-store`。

| 方法 | 路径（相对前缀） | 请求 | 成功 |
|---|---|---|---|
| GET | `/catalog` | 无 | `200 {actors, tools, prompts, resources, resource_templates}` |
| GET | `/` | 无 | `200 {tokens: Credential[]}`，新到旧，含撤销记录 |
| POST | `/` | `{actor_id: string, capability_keys: string[]}` | `201 {credential: Credential, token: string}`；唯一返回明文的操作 |
| PATCH | `/{id}` | `{capability_keys: string[]}` | `200 {credential: Credential}`；按公开 ID 替换整组权限，不传或返回 secret |
| DELETE | `/{id}` | 无 | `204`；原生公开 ID，不传 secret；撤销后不可恢复 |

- `actors`：`{id, name, kind: "human" | "agent"}[]`，只列启用且未归档的本人和 Multica agent，排除无来源的历史记录。A1 替换原 `agents` 字段，前后端同步升级。两类归属使用同一个签发表单，不改变 `actor_id`。
- `tools`、`prompts`、`resources`、`resource_templates`：`{key, kind, name, description, aliases: string[]}[]`；`kind` 分别是 `tool`、`prompt`、`resource`、`resource_template`。Prompt 使用独立的 `prompt:<name>` 键，可随其他键一起签发或全量替换，不隐含工具权限。协议别名不能作为签发或编辑输入。两个资源数组当前为空；不是项目、文档或需求目录。将来真实注册的键分别为 `resource:<uri>`、`resource_template:<uri_template>`。
- `Credential`：`{id, actor: {id,name}, capability_keys: string[], status, issued_at, revoked_at}`。`status` 为 `active | actor_unavailable | revoked`；时间为 ISO 8601 UTC，未撤销时 `revoked_at` 为 `null`。公开 ID 不是凭据；没有明文详情或重显接口。
- `capability_keys: []` 合法（无业务能力）；缺字段、额外字段（含自带 `token`）、未知键、别名、通配符、重复键都拒绝，不部分写入。撤销前用清单中的 ID、actor 和范围二次确认。签发不要自动重试；若 201 丢失，刷新清单识别记录，撤销后重签。
- RINTO-162：仅 `active` 的凭据可编辑。PATCH 是全量替换而非增量合并；历史范围里已不在目录中的键不能随新范围提交。保存不会更换 actor、签发时间或密钥，也不影响同一 actor 的其他凭据。提交成功后，原 token 的下一次 MCP 请求按新范围鉴权；不影响已开始的请求。若保存结果不明，先刷新清单确认。
- 签发明文只保留在当次复制界面的临时内存；关闭、刷新、离开即丢弃。禁止将其放进 query/cache/localStorage/分析、错误上报、请求回放、日志或模型上下文。请求适配不得将响应正文附进异常。代理禁记 Authorization、请求/响应体，不缓存管理路径；生产仅 HTTPS。不要将 Bandit 原始 `[:bandit, :request, :start]` 的 `conn` 元数据接入追踪或日志导出：它发生在应用去除认证头之前。只采集已清洗的字段及数值指标。应用不订阅或导出该原始事件。

错误遵循 `{error: string, message: string, details: {}}`，按 HTTP 状态及 `error` 分支，不依赖文案。`401 unauthorized`（含 Bearer challenge）：无有效网页凭据、重复头、任何业务 MCP Token；`404 not_found`：PATCH/DELETE 的 ID 无效、不存在或已撤销，或 PATCH 目标的 actor 不可用；`422 invalid_mcp_token_request`：签发请求形状或媒体类型不符；`422 invalid_mcp_token_update_request`：PATCH 未以 JSON 对象仅提交 `capability_keys`；`422 invalid_capability_keys`：范围不合法；`422 ineligible_actor`：actor ID 无效、非目录主体、停用或归档；`503 mcp_token_store_unavailable`：数据库不可用，保持拒绝。畸形 JSON、超长请求和不可接受的响应类型仍由 Phoenix 返回相应 HTTP 错误。不要在 `503` 或网络失败时自动重发 POST。

## 部署边界、迁移及安全回退（运维另行授权，本任务仅隔离验证）

1. v3 首次上线须先增表；A1 无额外迁移，不修改共享 REST/WS 凭据及历史 actor，已有 agent 凭据不变、无须重签。A1 增加本人 MCP 身份，不授予工具集合之外的权限，也不改变仅限某类 actor 的业务规则。RINTO-91 原引导 Prompt 随 RINTO-132 隐藏；RINTO-147 单独恢复了独立授权的 `skill-prepare`。新 MCP 入口只接受新凭据，并在所有实例读取同一个权威数据库，不通过延迟副本验证撤销。自 RINTO-119 起仅提供合并入口 `/mcp`；旧 `/mcp/all`、`/mcp/architect`、`/mcp/pm`、`/mcp/dev` 均返回 404，不重定向。客户端需更新 URL 并重新连接，已有凭据无需重签；实际可用工具仍取决于其 grant。授予记录按凭据持久化；新增键默认无权，删除或变更工具语义时不得复用原键授予不同能力。
2. A2 取消 `MCP_TOKEN_MANAGEMENT_PEERS`；升级可删除该变量，不必配置 IP 白名单、专用代理或额外的管理入口。**任何持有现有网页 Bearer（前端 `API_TOKEN`、后端 `RINTO_TOKEN`）的人都能管理 MCP Token**，不要将网页凭据或可读取该值的网页配置提供给 agent。继续保护内网页面及 `/config.json`、`/runtime-config.js`（如存在）。如果旧 MCP 客户端持有与网页相同的共享值，不能直接沿用该值上线 A2：运维应先通过另行批准的迁移安排，将旧客户端切到各自的业务 MCP Token，或在独立的旧入口继续使用原值并为新入口配置未分发给 agent 的网页凭据。未能确认新入口的网页凭据仅供网页使用时，暂停切流。
3. 在隔离环境先验新入口：不同凭据连接同一 URL 的目录/执行、旧别名、原会话撤销、网页操作和所有边界拒绝；明确检查代理与应用日志、追踪、审计及浏览器记录均无明文。确需保留的旧连接仅留在已盘点、独立隔离且不提供新管理面的端口/实例。预签发、逐客户端用受保护变量配置新 Bearer、并行验证新会话后排空旧会话、停旧 MCP。不要换头复用旧会话；旧人类持有的任务按原交接流程移交。如果无法隔离、不能盘清或不能重叠切换，请 Kenton 决定维护窗口，不在生产试切。
4. 回退只允许回到仍强制逐请求校验且读取相同撤销状态的版本。若紧急回到 v3（同步退回前端契约），本人 MCP 凭据会被拒绝，原 agent 凭据仍可按其状态使用；恢复 A1 或 A2 时仍读取数据库撤销状态。回到 A2 之前的版本也会重新采用该版本的管理来源限制；不要为恢复网页功能临时放宽鉴权。没有兼容版本就停用新入口、前滚修复；不能放开鉴权、挂回旧共享凭据于新入口、回滚数据库撤销状态或下迁移删授权表来恢复服务。回退到不支持 PATCH 的版本不恢复旧范围；此时如须调整权限，签新、更换客户端、再撤旧。若密钥泄露，始终撤销凭据，而不是仅清空权限。
