## RINTO-125 后端联调（估时 v0.17，其余 v0.12）

REST 前缀 `/api/v1/requirements/{id}`；结果为 `{"data": ...}`，完整定义见 `openapi.yaml`。

| REST | MCP 业务定义 | 契约 |
|---|---|---|
| POST /transitions | requirement_transition | UUID `command_id`、`expected_sequence`、`to_status`、条件必需的 `review_evidence` |
| GET /status-log | requirement_status_log | 有序日志、当前状态和序号、有效分钟及 `as_of` |
| GET /tracking | requirement_tracking | `kind=leaf\|aggregate`；列表和详情也返回同形 `tracking` |
| PUT /estimate | requirement_set_estimate | 必填完整一组：`optimistic, likely, pessimistic, difficulty`，MCP 另传需求 `id` |

RINTO-132 默认不发布业务 MCP 工具。本变更保留该闸门；隔离测试使用 `FixtureServer`/测试凭证验证业务定义及授权，不在生产扩大 allowlist。经批准发布后，调用方还需相应凭证能力（例如 `tool:requirement_set_estimate`）。REST 仍使用已配置的安装 owner token。

### v0.17 全程估时（R48-07 / R48-08）

- 三点为从开始到交付的整数全程有效分钟，计入已发生和预计发生的分析、执行、验收，不计等待。分析结束是适合初估的时点，不是计量起点；补估或重估仍写全程。约束：`0 ≤ optimistic ≤ likely ≤ pessimistic ≤ 2147483647`；难度为 `1, 2, 3, 5, 8, 13, 21`，独立于时长。响应另含只读 `expected = round((optimistic + 4 × likely + pessimistic) / 6)`。
- 只记录最后成功写入的整组；旧请求重传如成功，同样可以覆盖。不记录时间截点、来源、运行、版本或历史；无请求、失败、重试、估值 revision 或阶段窗口。缺字段、非法值、父项写入返回 422（分别 `invalid_requirement_estimate` 或 `requirement_not_leaf`）；归档需求/项目拒写 409。元数据编辑不清空估值。单独写估值不发状态事件、不改变 `updated_at`，也不会改变按更新时间排序的位置。
- 叶子 `tracking.estimate` 为估值组（含难度与期望）或 null（未估）。拆分为父项时不保留该节点自己的估值。父级 `tracking.estimate` 只对开放未归档后代叶子的三列逐列求和、再算 PERT，不包含难度。无开放叶子为零合计；开放叶子全未估为 null；部分有值时同时显示 `missing_estimates`。叶子完成、取消或归档后仍返回最后一组，只有未估才为空；已结束叶子不贡献开放叶子全程估时合计。不要把父级合计当作父级全部历史总量或剩余量，也不要用旧 Task `workload` 替代。
- 可用无 Task 叶子依次写入 `15 / 30 / 60 / 3`、`30 / 60 / 120 / 5`；只读到后一组，期望 **65 分钟**。再写缺字段组应拒绝；改标题保持原估值。验收时，若已经分析 15 分钟、预计还需 50 分钟，写入的全程 PERT 是 65，而非 50。完成后期望仍为 65，若独立累计实际为 95，则预算差额为 **−30 分钟**（超出估算 30 分钟），不代表未来工作量。不新增预算差额字段或持久化；返工算例的全程实际仍为 **135 分钟**。
- 对应测试：`requirement_lifecycle_test.exs`、`requirement_estimate_concurrency_test.exs`、`requirement_tracking_tools_test.exs`、`notification_bus_test.exs`。本阶段不启用自动估时，也不改 RINTO-131 排期。

### 状态与首切（不变）

创建进入 `waiting_analysis`，序号 1；显式前进、回退和重开按 v0.12。普通 PATCH/PUT 不接受状态。命令重试复用原 UUID 和期望序号；409 后重读。叶子 `executing → waiting_acceptance` 必须提供整项 `review_evidence: {issue_id, evidence}`；单 PR 过审不是整项交验。只有人类 owner 可完成需求，父级不会随子级自动完成。

`requirement.status_changed` 仅对真实转换，经已显式订阅的 webhook 目标发送，不含 `project_id`。用 `(source,event_id)` 去重，重投保持原序号和层级。

迁移 `20261204154351` 只检查首次启用时需求集为空（含已归档），不删除、不映射、不回填。合并前已用 v0.12 草案迁移的**一次性测试库**须用全新隔离库验证当前迁移；不要在有数据的环境重跑或回滚同一迁移。以兼容新 schema 的应用版本处理回滚，保留状态日志与估值。上线前仍由运营方核对切换前提。
