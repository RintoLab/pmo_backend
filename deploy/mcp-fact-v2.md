# RINTO-153 · Fact v2 MCP 发布及授权差异

设计：[RINTO-148]《事实契约 v2》（`01a242a3-014c-74aa-9263-172a1375c9cf`；Kenton 通过评论 `01a242a3-d3ae-740c-b161-4ee0f657ea0d`）及 N1 修订（`01a24586-cbf1-7d93-9881-7254cdb00080`）。实现基线为合入 RINTO-152 的 `main@372028a5bd79`，隐藏前对照为 `562bb110a6a5` 的 `KnowledgeTools`、`KnowledgeAPI` 和 Fact 领域行为。

## 逐项变化

下表左栏为隐藏前的**存储授权键**；右栏为签发目录目前接受的**新授权键**。右栏以 `tool:` 后的名称调用；**所有新键均须显式授权**，不做旧键映射（包括可等价或收窄的项）。没有 Fact 组权限或通配符。旧凭据及授权记录原样保留，不迁移、不重签、不扩大。

| 隐藏前 grant | 新 grant | 差异 |
|---|---|---|
| `tool:fact_list` | `tool:fact-list` | 旧管理过滤和 `management/effective` 改为只读未归档的当前已确认版。`essential` 默认，`full` 加证据、标签与审计。多标签 any/all、可选语义查询与 limit；不支持历史展开。 |
| `tool:fact_show` | `tool:fact-show` | 省略 `include_revisions` 或传 `false` 时只读生效版，无生效版返回 `not_found`。按 RINTO-146 描述 v5，传 `true` 按 ID 返回所有修订与状态（含待审、被拒与被取代），不要求已有生效版，不增加授权项。 |
| 无 | `tool:fact-list_candidates` | 单独授权查看候选；默认只列每个 fact 唯一的应审目标，可改查明确拒绝的版本，不分页。正式读 grant 不包含这个跨条目候选查询；`fact-show` 的全修订读取仅限指定的 Fact ID。 |
| `tool:fact_register` | `tool:fact-register` | 延续主题、陈述、可选条件/证据和请求键；返回稳定 fact 与应审修订 ID。登记不即生效。 |
| `tool:fact_propose_correction` | `tool:fact-propose_correction` | 旧必填 `statement/evidence`；v2 可改主题、适用条件及陈述、证据，省略继承、显式 null 清除可选内容。N1 空基准为原 ID 重提，必须重新给主题和陈述。可写范围扩大，不复用旧 grant。 |
| `tool:fact_confirm` | `tool:fact-confirm` | 同样显式指定事实、目标、预期正式版；v2 还校验目标是唯一应审修订，旧目标冲突，不触发另一种审批。 |
| 无 | `tool:fact-reject` | 新的独立审批权限。指定目标修订，不移动正式指针；不能凭 confirm grant 拒绝，反之亦然。 |
| `tool:fact_label_bind` | `tool:fact-bind_label` | 只接 `id, label_id`，不接旧可选 `request_id`，不创建目录项。重复绑定同一项不重复写事件。 |
| `tool:fact_label_unbind` | `tool:fact-unbind_label` | 只移除这条绑定，不删目录项，重复解绑不重复写事件。 |
| `tool:fact_label_list` | 不发布 | 无独立标签列表入口；已确认事实的标签可从 `full` 读取；共享目录另见[知识标签](../HABIT_LABELS.md)。 |
| `tool:fact_search` | 不发布 | 语义查询仅走 `fact-list(q: …)`；先筛标签，再召回最多 50 条，重排后默认取 10 条。不继承独立 search grant。 |
| `tool:fact_skill_read` | 不发布 | 不恢复 Markdown 拼装兼容入口。 |
| `tool:fact_archive` | 不发布 | 不开放归档。 |
| `tool:fact_retry_embedding` | 不发布 | 不开放索引运维；写入事务内交给 Oban，查询不补建索引。 |

本次 Fact v2 发布不包含探索、旧 Fact 协议名、其他 scope、指南、Prompt、资源和资源模板。后续标签目录等能力及 Fact Resource 的当前状态见[发布手册](mcp-publication.md)。消费者两种视图匹配顺序相同；有匹配资格但索引未就绪、查询服务失败、超返回预算都不是空列表。过时审批冲突包含实时指针（可为 `null`）。

## 验证与回退

`fact_tools_test.exs` 经生产路由 `/mcp` 验证九项调用、v2/N1 输入形状、状态隔离、授权隔离、重试、历史、标签、语义查询和线传结果预算。`credential_http_test.exs` 通过隔离监听器和数据库凭据验证签发目录、握手、旧 token、越权直调及撤销；领域用例 `fact_v2_test.exs` 验证召回上限/默认重排截断，`approval_concurrency_test.exs` 验证并发审批不变量。

不部署，不改真实凭据或自动化配置，无新增迁移。日后如经批准启用，需要通过管理接口单独签发已批准的新键并新建客户端会话；本次未代办。回退到 RINTO-132 的全隐藏只需撤下这九项发布并重启服务，不删授权、不回滚撤销状态。
