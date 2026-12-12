## RINTO-266 需求生命周期与后端联调

REST 前缀 `/api/v1/requirements/{id}`；结果为 `{"data": ...}`，完整定义见 `openapi.yaml`。

| REST | MCP 业务定义 | 契约 |
|---|---|---|
| POST /transitions | requirement-transition | UUID `command_id`、`expected_sequence`、`to_status`、可选的 `minutes`（只在离开计时态时） |
| GET /status-log | 不发布 | 有序日志、当前状态和序号、有效分钟及 `as_of` |
| GET /tracking | 不发布 | `kind=leaf\|aggregate`；列表和详情也返回同形 `tracking` |
| PUT /estimate | requirement-set_estimate | 必填完整一组：`optimistic, likely, pessimistic, difficulty, complexity`，MCP 另传需求 `id` |

MCP 按 [RINTO-137 发布清单](mcp-publication.md#rinto-137-需求) 逐项授权。流转与估值继续使用 `tool:requirement_transition` 与 `tool:requirement_set_estimate` 授权键，不能使用旧协议名。REST 仍使用已配置的安装 owner token。

### v0.18 全程估时（R41-04、R48-07/08）

- 三点为从开始到交付的整数全程有效分钟，计入已发生和预计发生的分析、执行、验收，不计等待。分析结束是适合初估的时点，不是计量起点；补估或重估仍写全程。约束：`0 ≤ optimistic ≤ likely ≤ pessimistic ≤ 2147483647`；难度为 `1, 2, 3, 5, 8, 13, 21`，独立于时长。复杂度为 `1–5` 的整数，衡量约束相互制约的程度，同一组估值必填。响应另含只读 `expected = round((optimistic + 4 × likely + pessimistic) / 6)`。
- 只记录最后成功写入的整组；旧请求重传如成功，同样可以覆盖。不记录时间截点、来源、运行、版本或历史；无请求、失败、重试、估值 revision 或阶段窗口。缺字段、非法值、父项写入返回 422（分别 `invalid_requirement_estimate` 或 `requirement_not_leaf`）；归档需求/项目拒写 409。元数据编辑不清空估值。单独写估值不发状态事件、不改变 `updated_at`，也不会改变按更新时间排序的位置。
- 叶子 `tracking.estimate` 在结束或归档后保留最后一组，只有未估才为 null；拆分为父项不保留自身估值。父级对开放和 Done 的未归档后代叶子各计一次；以最后一组的三列逐列求和，再算 PERT，不算父节点，不汇总难度或复杂度。不含已归档叶子的约定不变。全缺失的估值是 null；部分已估只显示已知小计。
- 缺估名单与 `missing_estimates` 使用同一范围：从 `parent_id=all` 的真实树定位当前父项后代，选出开放或 Done 的叶子且 `tracking.estimate == null`。聚合的 `completed_leaves` 只计 Done，`cancelled_leaves` 只计 Cancelled。Cancelled 的实际计入父项合计，但估值与缺估不纳入。旧 Task `workload` 不参与。
- 固定同一观察时刻：A 实际 60、估 60，B 实际 0、估 40；A 完成前后父项都为 **60 / 100 分**，完成进度 0/2 → 1/2；若 A 未估，则前后都为**实际 60、已知预估小计 40、缺估 1**，A 仍可打开。插入中间父项不重复累加。
- 可用无 Task 叶子依次写入 `15 / 30 / 60 / 3 / 1`、`30 / 60 / 120 / 5 / 4`；只读到后一组，期望 **65 分钟**。再写缺字段组应拒绝；改标题保持原估值。验收时，若已经分析 15 分钟、预计还需 50 分钟，写入的全程 PERT 是 65，而非 50。完成后期望仍为 65，若独立累计实际为 95，则预算差额为 **−30 分钟**（超出估算 30 分钟），不代表未来工作量。不新增预算差额字段或持久化；返工算例的全程实际仍为 **135 分钟**。
- 对应测试：`requirement_lifecycle_test.exs`、`requirement_estimate_concurrency_test.exs`、`requirement_tracking_tools_test.exs`、`notification_bus_test.exs`。不启用自动估时，不改排期容量模型。

### 状态、工时及恢复

- 创建 `backlog`、序号 1；六态为 `backlog / in_design / todo / in_progress / done / cancelled`。可在任意两种不同状态间显式切换，普通 PATCH/PUT 不接受状态。状态独立于 Multica。
- 只计 `in_design` 与 `in_progress`。离开时可填 `minutes`（0..2147483647 整数），写在关闭行 `reported_minutes`，不调整时间戳。09:00 进设计、10:00 转 To Do：省字段→关闭行 null、计 60 分；填 25→25；填 0→0。输入 null、未知字段（含已移除的 `review_evidence`）及非计时来源带分钟 → 422。当前计时段按服务端 `as_of` 暂计。校准仅取当前 Done 叶子；直达 Done 缺实际，可靠的显式 0 不缺失。
- 命令按鉴权、形状、原命令 ID 的顺序处理。REST 超时可用原封包（原 ID、序号、目标和分钟）重放；成功或重放均返回 `{"data": 原日志行}`，不代表当前状态。不重新入账；相同 ID 携非法目标（含 `failed`）、显式 null 或未知字段仍先返回 422；合法形状改参数 → 409 `request_id_conflict`，新 ID 用过期序号 → 409 `requirement_version_conflict`，已归档的新命令 → 409 `requirement_read_only`。REST 失权按现有 401/403 处理，写成功但读失败只重读。
- MCP 超时先重连刷新 schema，并由有读权限者按**原命令 ID**查 REST 状态日志。找到即以原行为准；查无或无权都停止写入，不换号，不用当前状态或序号推断。另行确证未提交、重读并重新确认意图后才可用新 ID 发新命令。MCP 资源详情不含 `command_id`。
- 未归档结束态仍可编辑元数据；新增子项仍要求父项和全部祖先开放；归档后历史可读但不可写。进入结束态只清本叶子的排期，重开不恢复。已排子项仍占容量；祖先关闭后直接改期或移除返回 `400 bad_request`，`details.id: ["must belong to an open hierarchy"]`；重估不经这个门槛。
- `requirement.status_changed` 继续对真实流转发送，带可空 `reported_minutes`，不提供旧消费者兼容。

### 初始化与发布

RINTO-266 的 schema-only 迁移锁住需求表并要求为空（含归档），非空报错，不删除、不回填、不映射。只在受控同窗部署配对的前后端，旧实例停写后再初始化，新页刷新、MCP 重连；旧专属值及 `failed` 不作映射，REST 切换返回 422、列表过滤返回 400，MCP 参数校验拒绝。已运行同版本号七态草案迁移的测试库不能用于验收，请新建隔离空库。现有需求删除或重录须另行授权。若须回退，停止写入并从切换前备份恢复，成对重部署旧版本；已接收新写须先保全和另行决策，不依赖逆向 schema 迁移，也不保证无损。
