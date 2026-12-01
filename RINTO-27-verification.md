# RINTO-27 习惯库与项目事实库后端验收

实现依据为 PMO [RINTO-22 设计稿](rinto://document/01a225e9-dcc8-72fe-982e-ec94bf7bfd40)，固定修订 `01a225ff-ea33-72ed-98cc-4121b33d4c2d`。后端最初开发基线为 `Rinto/pmo_backend@94aeedc03e761926045a19c7e10d0870bccb197e`；PR #9 当前送验基线为 `Rinto/pmo_backend@24acd95e683156e105b18651bdafe86e917ab0c5`。

## 本地迁移和测试

准备启用了 pgvector 的隔离 PostgreSQL 数据库。按仓库惯例从 `.env.example` 和 `.env.dev.example` 建立本地配置，填入本地数据库连接信息。执行迁移后新增表为空，现有数据无需回填。

```sh
mise install
mise exec -- mix deps.get
MIX_ENV=test mise exec -- mix ecto.create
MIX_ENV=test mise exec -- mix ecto.migrate
mise exec -- mix test apps/rinto_pmo_web/test/rinto_pmo_web/controllers/v1/knowledge_controller_test.exs apps/rinto_pmo_web/test/rinto_pmo_web/mcp/knowledge_tools_test.exs apps/rinto_pmo_web/test/rinto_pmo_web/mcp/server_test.exs
mise run check
```

可在空的隔离库回滚最后一条迁移后再重新应用。本 PR 的 `20261130100305_create_knowledge_library.exs` 排在主干的发布 Webhook 和通知中继迁移之后；回滚一步应只移除习惯库表和其中的数据，保留这两组主干表。

```sh
MIX_ENV=test mise exec -- mix ecto.rollback --step 1
MIX_ENV=test mise exec -- mix ecto.migrate
```

## 界面接入和参数

REST 请求和响应定义见 [openapi.yaml](openapi.yaml)。所有入口继续使用 `Authorization: Bearer`。确认 habit、确认事实修订和归档事实还需人工会话。界面在 HTTPS 下以 JSON POST `/api/v1/confirmation-session`，提交本人输入的 `confirmation_token`。响应设定限 `/api/v1` 的 Secure、HttpOnly、SameSite=Strict cookie，并返回 `csrf_token` 和 `expires_in: 900`。界面将 CSRF 值保存在内存并通过 `X-CSRF-Token` 发送。由浏览器携带 cookie 和 `Origin`。仅收到成功响应后更新状态。事实确认必须提交页面所见的 `expected_current_revision_id`，初次确认明确提交 `null`。409 后重读当前修订再比对。

界面先用普通 Bearer 请求 `GET /api/v1/confirmation-session`。成功仅返回 `{"configured":true}` 或 `{"configured":false}`（`Cache-Control: no-store`），不签发会话。未配置时保持可读，提前禁用三个动作并说明原因；读取失败不可解释为未配置。已配置不等于已验证，原写入校验仍适用。

- `RINTO_CONFIRMATION_ACTOR_ID` 是 Kenton 在**该 PMO 数据库**中的已启用 human actor UUID。`RINTO_CONFIRMATION_ORIGIN` 是浏览器地址的精确 HTTPS origin，省略末尾斜线。由本人持有 32 字节密码学随机值的 64 位十六进制表示，服务器的 `RINTO_CONFIRMATION_TOKEN_SHA256` 保存该表示的 SHA-256 十六进制值。凭据或配置缺失时，三项动作均返回 403。每位配置的本人每 60 秒最多交换 5 次，计数跨进程和节点共享；凭据轮换使已有 cookie 失效。
- HTTPS 由反向代理终止时，可设置 `RINTO_CONFIRMATION_PROXY_IP` 为 Phoenix 看到的代理对端 IP。代理须覆盖来访请求的 `X-Forwarded-Proto` 并在 TLS 请求上设置为 `https`。让浏览器通过界面同源代理访问 REST，保留 `Origin`、cookie 及 CSRF 请求头。
- N-3 默认允许 habit 正文 8192 字节、参考材料 32768 字节，分别由 `RINTO_HABIT_BODY_BYTES` 和 `RINTO_HABIT_REFERENCE_BYTES` 配置。序列化临时 skill 响应预算取 `RINTO_SKILL_SERVER_BYTES` 和 `RINTO_SKILL_CLIENT_BYTES` 的较小值，两者初始均为 65536 字节。MCP 把结构化结果和文本兼容结果都计入预算。客户端应验证响应完整性和 `byte_length` 与 Markdown 的 UTF-8 字节数一致，再将正文用于本次 run。
- N-5 每条修订首次失败退避 30 秒，后续倍增至多 3600 秒。可用 `RINTO_FACT_RETRY_INITIAL_SECONDS` 和 `RINTO_FACT_RETRY_MAX_SECONDS` 调整。事实详情的 `current.index` 提供 `pending`、`ready`、`failed` 状态，失败时附次数和下次可重试时间。使用事实详情当前修订 ID，向 `/api/v1/projects/{project_id}/facts/{id}/revisions/{revision_id}/retry-embedding` 发 POST 清除这条修订的失败退避。后台 Worker 每轮并行处理至多 5 条事实修订，每条最多等待 30 秒。一次搜索默认可同步补算两条，累计推理等待最多 1500 毫秒。可用 `RINTO_FACT_SYNC_ROWS` 和 `RINTO_FACT_SYNC_MS` 调整，条数为 0 时全部交由 Worker 处理。

`registered_via`、`proposed_via`、`recorded_via`、`archived_via` 保存适用动作的来源通道和连接身份。界面显示 `mcp` 或 `http_api` 时，应将 actor ID 解释为共享安装凭证身份。确认人的 ID 取人工会话，事实归档额外记录 `pmo_ui` 通道。

## 八组后端验收

使用一份空的隔离数据集、普通 MCP/共享 Bearer、本人确认会话、两个 PMO 项目 P 和 Q 及一项具备稳定成品引用的测试 skill。HTTP 路径以下均省略 `/api/v1` 前缀。自动化用例执行真实 Phoenix 路由、数据库和向量查询，用可控的推理响应验证候选和排序。验收环境可配置实际模型服务复测中文改写查询。

| 场景 | 复现步骤与预期 |
| --- | --- |
| H1、H2、H6 | 调 `habit_register`，正文填「开 PR 时附验收记录」，参考材料填 `SCENE-42`。用相同参数和 `request_id` 重放，取回原 ID。改正文后重放得到 409。用 `habit_show` 核对正文、参考和来源分别返回。对待确认条目调 `habit_archive`，确认仍为 false。 |
| H3、H4 | 在未归档的待确认条目上运行 `habit_skill_read`，确认空字符串、count 和 byte_length 均为 0。检查 MCP 无确认工具，仅带 Bearer POST `/habits/{id}/confirm` 得到 403。使用有效人工会话重试，再读临时 skill，正文出现一次且无 `SCENE-42`。重确认保留首次时间。 |
| H3、H5 | 按与登记相反的顺序确认两条习惯，读取临时 skill 并核对确认顺序。归档其中一条后重读，再按 ID 查原文。临时调低客户端预算复测，得到 422 `skill_too_large` 和所需/可用字节数。截断一份传输再做 JSON 和 UTF-8 字节数校验，客户端应拒绝该份结果。 |
| S、H5 | 用 `skill_record` 登记同一个成品和两条来源并重放，返回同一 skill ID。带该 ID 和任一未关联 habit 进行批量归档，得到 409 且所有条目保持原状。归档已关联批次后从 `skill_show` 回看来源和参考材料，从 `habit_show` 回查成品。 |
| F1 | 在 P 与 Q 各登记同题事实，分别注明适用版本和证据。先只确认 Q，在 P 检索应为空。确认 P，使用与登记不同的说法「谁给合入放行」调用 `fact_search`。结果只来自 P，并可从 `fact_show` 核对版本和证据。交换 P、Q 的条目 ID 查详情应得到 404。 |
| F2 | 针对 P 的当前 A 用 `fact_propose_correction` 提交 B 和证据。确认前搜索只返回 A，详情列出待审 B。用预期 A 确认 B，详情立刻显示 B，索引就绪后搜索返回 B，历史留有 A 和原证据。若另有不同适用版本的事实，仍可按原 ID 读回。 |
| F2 并发及索引 | 同时为 A 提交 B 和 C。确认 B 后用旧页面上的预期 A 确认 C，得到 409，C 留在历史并标为过时。暂停 Worker、设同步补算条数为 0 后再确认一份纠错，详情立即显示新结论，搜索返回 `fact_index_updating`。恢复 Worker 后搜索返回新修订，无需重新确认。 |
| F1 归档及推理故障 | 检查四个 MCP 工具集均无 `fact_archive`。只用共享 Bearer 请求事实归档应得 403，事实仍可搜。持人工会话归档后，在搜索中消失，详情仍含归档人、历史和证据。停止隔离推理服务，对另一条当前事实搜索，得到 `ai_unavailable`；按 ID 查阅和读取临时 skill 仍可执行。 |

真实 PMO 界面和上线后的 Multica run 属于联调验收。完成联调后由 Kenton 授权添加启动指令，留存 run ID、brief 及 `habit_skill_read`、`fact_search`、`fact_show` 调用证据。
