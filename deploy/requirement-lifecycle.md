## RINTO-125 后端联调（v0.12 §3–§6）

### HTTP 与 MCP

REST 前缀是 `/api/v1/requirements/{id}`，返回 `{"data": ...}`；静态定义见 `openapi.yaml`。MCP 通过 `/mcp` 授予表中的相应 `tool:<name>`。MCP 除下表参数外都传需求 `id`。

| REST | MCP | 输入或用途 |
|---|---|---|
| POST /transitions | requirement_transition | `command_id`（UUID）、`expected_sequence`、`to_status`、条件必需的 `review_evidence` |
| GET /status-log | requirement_status_log | 有序日志、当前序号、有效分钟、`as_of` |
| GET /tracking | requirement_tracking | 判别字段 `kind=leaf\|aggregate`；同样附在列表和详情的 `tracking` |
| GET /estimate-history | requirement_estimate_history | 成功快照、对应实际（可比时）、按 kind/skill_version 的样本与误差 |
| POST /estimate-requests | requirement_estimate_request | `request_id`（UUID）、`kind`、`expected_sequence`、`expected_scope_revision` |
| GET /estimate-requests/{request_id} | requirement_estimate_request_show | 冻结输入和 pending/failed/succeeded |
| POST /estimate-requests/{request_id}/retry | requirement_estimate_retry | `expected_attempt`；重试同一输入与截点 |
| — | requirement_estimate_resolve | `request_id, attempt, state`，再传 `result` 或 `reason`；只有获授权的 Multica actor 可回填 |

- 创建时状态为 `waiting_analysis`、序号 1。顺向依次为 `analyzing → waiting_execution → executing → waiting_acceptance → accepting → completed`；开放状态可退至更早开放阶段，也可取消。完成后可显式重开为 `waiting_execution` 或 `executing`。不接受无变化状态命令；`PATCH` / `PUT` 不再接收状态。成功重放同一个命令 ID、期望序号、目标、证据和 actor 得到原日志；409 先重读，不换命令 ID 盲重试。
- 叶子 `executing → waiting_acceptance` 要求 `review_evidence: {issue_id, evidence}`。PMO 对已分配 capability 的操作者记录其整项结论，不访问 Multica 核验文本或推断 PR 状态。证据含主 issue、验收范围、可验版本和验证结果。最终完成由人类 owner 显式记录；父级必须先结束未归档的开放后代。
- 初估只在首次 `analyzing → waiting_execution` 后的该状态序号发起；之后的重估由人明确发起。给估时 agent 本次请求 ID，不让 agent 代替人发起请求。获取冻结的标题、描述和状态作为输入；没有历史或 spec 也能运行。若带历史参照，先读参照需求的 estimate history，只选可比案例并说明能否类推。成功回填 `estimated_minutes, difficulty, rationale, uncertainty, skill_version, reference_snapshot_ids`；模型失败显式回填 `state=failed` 及 `reason`。无参照时 IDs 为空。历史快照不能覆盖；延迟提交若状态序号、范围修订或叶子身份已变，只作为历史。说明正文或拆分改变后比较标不可比。规格文档仍独立管理，规格中的范围变更也应同步到需求描述。
- `remaining_minutes` 为选中的剩余估值减去截点之后已用的有效时长，最低 0；开放但没有可用估值的叶子返回 null。父级只累加未结束叶子已知剩余，同时返回 `missing_estimates`。缺失非零时勿展示成完整总数。`workload` 只保留旧排期 Task 语义。
- 复验 §6：全程 135 分钟，初估配对 120 分钟，首次进入等待验收的手动重估配对 60 分钟。见 `requirement_lifecycle_test.exs`、`requirement_tracking_tools_test.exs`、`notification_bus_test.exs`。后端契约测试替估时 agent 写入结果，不冒充真实模型校准。真实 AI skill 和跨端联调另验。

### 首次切换

确认运营方已清空全部旧需求（含归档）后部署。迁移 `20261204154351` 在事务内锁表校验；非空抛错且不删、不映射、不回填，不改 Task、文档、排期或项目。先上后端契约，再切客户端及凭证。迁移已应用后，常规部署不再检查空表。不要回滚该 schema：降级只能使用兼容新状态及日志的应用版本，不能让旧写入者绕开日志；已有日志与估值应留存。

`requirement.status_changed` 需要显式订阅已有 webhook 目标，无自动订阅；JSON 里无 `project_id`。以 `(source,event_id)` 去重，异步重试保持原序号与层级。不启用自动估时消费或派工。
