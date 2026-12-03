# RINTO-90 · 网页端 MCP Token HTTP 契约及迁移

依据 RINTO-90 v3（附件 `01a23b39-0732-702e-b1a3-a569959ca3d8`）及 Kenton 确认的 A1（提案 `01a23bd9-4b59-7f58-8c26-a3267c2dba5c`）。以下接口只供现有受信网页授权的人调用。它既不是 MCP，也不接收任何业务 MCP Token，即使该 Token 代表本人。前端继续用现有 `apiRequest` / REST Bearer，不新增登录、验证码、cookie 或身份参数。

## HTTP

前缀 `/api/v1/mcp-tokens`；请求/响应使用 JSON，DELETE 成功无响应体。管理响应带 `Cache-Control: no-store`。

| 方法 | 路径（相对前缀） | 请求 | 成功 |
|---|---|---|---|
| GET | `/catalog` | 无 | `200 {actors, tools, resources, resource_templates}` |
| GET | `/` | 无 | `200 {tokens: Credential[]}`，新到旧，含撤销记录 |
| POST | `/` | `{actor_id: string, capability_keys: string[]}` | `201 {credential: Credential, token: string}`；唯一返回明文的操作 |
| DELETE | `/{id}` | 无 | `204`；原生公开 ID，不传 secret；撤销后不可恢复 |

- `actors`：`{id, name, kind: "human" | "agent"}[]`，只列启用且未归档的本人和 Multica agent，排除无来源的历史记录。A1 替换原 `agents` 字段，前后端同步升级。两类归属使用同一个签发表单，不改变 `actor_id`。
- `tools`、`resources`、`resource_templates`：`{key, kind, name, description, aliases: string[]}[]`；`kind` 是 `tool`、`resource` 或 `resource_template`。例如 `tool:workset_list` 的 `aliases` 有 `review_list`；别名只读，不能作为签发输入。两个资源数组当前为空；不是项目、文档或需求目录。将来真实注册的键分别为 `resource:<uri>`、`resource_template:<uri_template>`。
- `Credential`：`{id, actor: {id,name}, capability_keys: string[], status, issued_at, revoked_at}`。`status` 为 `active | actor_unavailable | revoked`；时间为 ISO 8601 UTC，未撤销时 `revoked_at` 为 `null`。公开 ID 不是凭据，也没有明文详情、编辑、重显接口。
- `capability_keys: []` 合法（无业务能力）；缺字段、额外字段（含自带 `token`）、未知键、别名、通配符、重复键都拒绝，不部分签发。撤销前用清单中的 ID、actor 和范围二次确认。签发不要自动重试；若 201 丢失，刷新清单识别记录，撤销后重签。
- 签发明文只保留在当次复制界面的临时内存；关闭、刷新、离开即丢弃。禁止将其放进 query/cache/localStorage/分析、错误上报、请求回放、日志或模型上下文。请求适配不得将响应正文附进异常。代理禁记 Authorization、请求/响应体，不缓存管理路径；生产仅 HTTPS。不要将 Bandit 原始 `[:bandit, :request, :start]` 的 `conn` 元数据接入追踪或日志导出：它发生在应用去除认证头之前。只采集已清洗的字段及数值指标。应用不订阅或导出该原始事件。

错误遵循 `{error: string, message: string, details: {}}`，按 HTTP 状态及 `error` 分支，不依赖文案。`401 unauthorized`（含 Bearer challenge）：无有效网页凭据、重复头、任何业务 MCP Token；`404 not_found`：未开放给该入口，或 DELETE 的 ID 无效/不存在/已撤销；`422 invalid_mcp_token_request`：签发表单形状不符；`422 invalid_capability_keys`：范围不合法；`422 ineligible_actor`：actor ID 无效、非目录主体、停用或归档；`503 mcp_token_store_unavailable`：数据库不可用，保持拒绝。畸形 JSON、超长请求和不可接受的响应类型仍由 Phoenix 返回相应 HTTP 错误。不要在 `503` 或网络失败时自动重发 POST。

## 部署边界、迁移及安全回退（运维另行授权，本任务仅隔离验证）

1. v3 首次上线须先增表；A1 无额外迁移，不修改共享 REST/WS 凭据及历史 actor，已有 agent 凭据不变、无须重签。A1 增加本人 MCP 身份，不授予工具集合之外的权限，也不改变仅限某类 actor 的业务规则。RINTO-91 两个只返回引导文字的 prompt 保留鉴权后可用，不授予数据或写入能力。新 MCP 入口只接受新凭据，并在所有实例读取同一个权威数据库，不通过延迟副本验证撤销。`/mcp/all` 是合并入口；聚焦 URL 只收窄注册范围。授予记录按凭据持久化；新增键默认无权，删除或变更工具语义时不得复用原键授予不同能力。
2. 管理路由默认关闭。`MCP_TOKEN_MANAGEMENT_PEERS` 只配**专供受信网页**且受网络控制的直接 socket 对端 IP（逗号分隔）。与现有网页 REST Bearer 两项都必须满足；后端不信可伪造的 Host、Origin 或转发头。若代理将 IPv4 连接映射为 IPv6 对端，应配置实际观测到的地址。代理前置权限限制必须同样覆盖管理路径及 `/config.json`、`/runtime-config.js`（如存在）；不得让 agent/旧共享凭据持有者访问该 ingress 或直连后端。切勿把代理所有人共享的出口 IP、任何任意客户端可连的代理或整个网络加入允许范围。无法隔离时不要开放管理或切流。
3. 在隔离环境先验新入口：不同凭据连接同一 URL 的目录/执行、旧别名、原会话撤销、网页操作和所有边界拒绝；明确检查代理与应用日志、追踪、审计及浏览器记录均无明文。旧连接仅留在已盘点、不可达管理面的隔离端口/实例。预签发、逐客户端用受保护变量配置新 Bearer、并行验证新会话后排空旧会话、停旧 MCP。不要换头复用旧会话；旧人类持有的任务按原交接流程移交。如果无法隔离、不能盘清或不能重叠切换，请 Kenton 决定维护窗口，不在生产试切。
4. 回退只允许回到仍强制逐请求校验且读取相同撤销状态的版本。若紧急回到 v3（同步退回前端契约），本人 MCP 凭据会被拒绝，原 agent 凭据仍可按其状态使用；再次启用 A1 时仍读取数据库撤销状态。没有兼容版本就停用新入口、前滚修复；不能放开鉴权、挂回旧共享凭据于新入口、回滚数据库撤销状态或下迁移删授权表来恢复服务。遇到权限调整，签新、更换客户端、再撤旧；紧急缩权时先撤旧。管理面的隔离可独立撤掉（清空 `MCP_TOKEN_MANAGEMENT_PEERS`），但不授予任何 MCP 权限。
