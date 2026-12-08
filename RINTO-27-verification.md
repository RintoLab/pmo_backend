# RINTO-27 习惯库与项目事实库后端验收

实现依据为 PMO [RINTO-22 设计稿](rinto://document/01a225e9-dcc8-72fe-982e-ec94bf7bfd40)，固定修订 `01a225ff-ea33-72ed-98cc-4121b33d4c2d`。后端最初开发基线为 `Rinto/pmo_backend@94aeedc03e761926045a19c7e10d0870bccb197e`；PR #9 当前送验基线为 `Rinto/pmo_backend@24acd95e683156e105b18651bdafe86e917ab0c5`。

> 历史验证记录（不是现行调用指南）。RINTO-222 后，下列旧下划线 MCP 工具不可发现或直调；参见 [现行发布手册](deploy/mcp-publication.md)。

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

### RINTO-75 限流表清理

迁移 `20261202170515_drop_confirmation_rate_limit.exs` 只删除专用确认会话的短期限流计数，不修改习惯、事实修订、历史归属或飞书数据。回滚会按原结构重建空表，不恢复原限流计数；旧服务会重新计数。

若停服回退到仍使用专用确认会话的旧 release，且已应用此迁移，须在重启旧服务前用**含此迁移的新** release 重建表。仅在确认此迁移是数据库最后一条已应用迁移后执行；如有更晚的迁移，先评估其回退范围，不要盲目执行。

```sh
bin/pmo_backend eval 'RintoPMO.Release.rollback(RintoPMO.Repo, 20261202170515)'
```

这只恢复限流表，不代替[飞书凭据回退](deploy/notify-relay.md#已有飞书凭据升级与回退-rinto-75)。

## 界面接入和参数

REST 契约见 [openapi.yaml](openapi.yaml)。RINTO-75 起，三个动作沿用普通 `Authorization: Bearer`、下列路径和 JSON 业务入参；不打开专用会话，也不发送 cookie、专用 Origin 或 CSRF。只在成功后更新界面。

| POST 路径（加上 `/api/v1`） | JSON 请求体 |
| --- | --- |
| `/habits/{id}/confirm` | `{}` |
| `/projects/{project_id}/facts/{id}/revisions/{revision_id}/confirm` | `{"expected_current_revision_id":null}`（初次确认），否则填当前修订 ID |
| `/projects/{project_id}/facts/archive` | `{"ids":["事实 UUID"]}` |

缺失或错误 Bearer 返回 401。有效 Bearer 无附加会话即返回 200；重放保留首次时间。事实确认缺少预期版本字段返回 422，预期版本落后或确认已归档事实的其他修订返回 409。事实批量归档中的任一 ID 不属于当前项目时，整批返回 404，原状态不变。新记录的 `confirmed_by`、事实 `archived_by` 为 null，事实 `archived_via` 只记录 `{"channel":"http_api"}`。已有来源及操作人保持不变。MCP 不增加这三个工具。

- N-3：habit 正文最多 8192 UTF-8 字节，参考材料最多 32768 字节；临时 skill 的服务端和客户端预算各 65536 字节，适用于完整序列化响应。MCP 把结构化结果和文本兼容结果都计入预算。客户端应校验响应完整性及 Markdown 的 `byte_length`。
- N-5：搜索可同步补算最多 2 条，累计推理等待最多 1500 ms。首次索引失败退避 30 秒，后续倍增至多 3600 秒。详情的 `current.index` 报告 `pending`、`ready`、`failed`；失败时附次数及下次可重试时间。向 `/api/v1/projects/{project_id}/facts/{id}/revisions/{revision_id}/retry-embedding` 发 POST 清除当前修订的失败退避。后台每轮并行处理至多 5 条，每条最多等待 30 秒。不改变向量维度。

## 八组后端验收

使用一份空的隔离数据集、普通 MCP/共享 Bearer、两个 PMO 项目 P 和 Q 及一项具备稳定成品引用的测试 skill。HTTP 路径以下均省略 `/api/v1` 前缀。自动化用例执行真实 Phoenix 路由、数据库和向量查询，用可控的推理响应验证候选和排序。验收环境可配置实际模型服务复测中文改写查询。

| 场景 | 复现步骤与预期 |
| --- | --- |
| H1、H2、H6 | 调 `habit_register`，正文填「开 PR 时附验收记录」，参考材料填 `SCENE-42`。用相同参数和 `request_id` 重放，取回原 ID。改正文后重放得到 409。用 `habit_show` 核对正文、参考和来源分别返回。对待确认条目调 `habit_archive`，确认仍为 false。 |
| H3、H4 | 在未归档的待确认条目上运行 `habit_skill_read`，确认空字符串、count 和 byte_length 均为 0。检查 MCP 无确认工具，不带 Bearer 得到 401；仅带有效 Bearer POST `/habits/{id}/confirm` 返回 200。再读临时 skill，正文出现一次且无 `SCENE-42`。重确认保留首次时间。 |
| H3、H5 | 按与登记相反的顺序确认两条习惯，读取临时 skill 并核对确认顺序。归档其中一条后重读，再按 ID 查原文。登记并确认足够多的习惯，使完整响应超过 65536 字节，得到 422 `skill_too_large` 和所需/可用字节数。截断一份传输再做 JSON 和 UTF-8 字节数校验，客户端应拒绝该份结果。 |
| S、H5 | 用 `skill_record` 登记同一个成品和两条来源并重放，返回同一 skill ID。带该 ID 和任一未关联 habit 进行批量归档，得到 409 且所有条目保持原状。归档已关联批次后从 `skill_show` 回看来源和参考材料，从 `habit_show` 回查成品。 |
| F1 | 在 P 与 Q 各登记同题事实，分别注明适用版本和证据。先只确认 Q，在 P 检索应为空。确认 P，使用与登记不同的说法「谁给合入放行」调用 `fact_search`。结果只来自 P，并可从 `fact_show` 核对版本和证据。交换 P、Q 的条目 ID 查详情应得到 404。 |
| F2 | 针对 P 的当前 A 用 `fact_propose_correction` 提交 B 和证据。确认前搜索只返回 A，详情列出待审 B。用预期 A 确认 B，详情立刻显示 B，索引就绪后搜索返回 B，历史留有 A 和原证据。若另有不同适用版本的事实，仍可按原 ID 读回。 |
| F2 并发及索引 | 同时为 A 提交 B 和 C。确认 B 后用旧页面上的预期 A 确认 C，得到 409，C 留在历史并标为过时。暂停 Worker 并制造至少三条待索引的当前修订，详情立即显示新结论，搜索返回 `fact_index_updating`。恢复 Worker 后搜索返回新修订，无需重新确认。 |
| F1 归档及推理故障 | 检查四个 MCP 工具集均无 `fact_archive`。错误 Bearer 请求归档应得 401，事实仍可搜。仅用有效 Bearer 归档后，在搜索中消失，详情仍含历史和证据。停止隔离推理服务，对另一条当前事实搜索，得到 `ai_unavailable`；按 ID 查阅和读取临时 skill 仍可执行。 |

真实 PMO 界面和上线后的 Multica run 属于联调验收。完成联调后由 Kenton 授权添加启动指令，留存 run ID、brief 及 `habit_skill_read`、`fact_search`、`fact_show` 调用证据。
