> 历史指南（RINTO-222）：原 `guide` 入口已退役，本文不作为当前 MCP 操作指引。

# 执行 Rinto 任务与查阅依据

流程是：找任务 → 领取 → 读依据 → 开始 → 实现并验证 → 完成。MCP 连接已携带身份，不索取 token、不重新配置连接，也不传 actor_id 冒充执行者。`actor_list` 可以查人员，但领取身份仍由 token 决定。

开工读取、完成时复盘以及正式 skill 发布后的来源登记，按 `guide` 的 habit-lifecycle 处理。

## 找到正确工作

已有任务 ID 就直接 `task_show`。否则用 `project_list`、`project_show` 确认项目，再用 `task_list` 找工作：

- `assignee_id: "none"`、`live: true` 找未领取工作。
- `mine: true`、`live: true` 恢复自己的工作，不与 assignee_id 同传。
- 不传 project_slug 表示跨项目任务池；`sort: "plan"` 按排期板顺序。
- `scheduled: false` 是 backlog。用 `schedule` 看周计划，overflow 是本周放不下的工作，blocked 是等待未装入计划的前置，两者不能混淆。

用户点名的任务不必先查计划；自主挑活时明确它是否在计划内。在 Multica 确认授权的源码位置。

## 领取与读取

先 `task_claim`，成功后 `task_show` 核对描述、document_id、requirement_id、负责人、期限、估时和排期。claim 冲突说明别人先领了，换任务，不重试抢占。`task_start`、`task_complete`、`task_release` 只允许持有人操作；task_not_yours 不通过重新分配或别的工具绕过。

用 `document-get_content` 读取关联文档全文。`document-list_annotations` 传 `confirmed: false` 检查相关异议，用 `document-get_annotation` 读全部追评。批注不是已采纳规范，不能自行按批注改实现；依据冲突影响正确性时先向用户说明，不悄悄偏离正文。

不知道文档名字时用 `search` 按一种类型语义查找；按项目或需求查全量用 `document-list`。列表默认无需求归属，查需求文档要传 requirement_id 或 "all"。搜索索引有延迟，新建内容优先用返回 ID。

遇到引用必须跟进：document 用 `document-get_content`，task 用 `task_show`，requirement 用 `requirement_show`，project 用 `project_show`。block 需要确认所属文档后读相应块，不把 block ID 当 document ID；没有通用 URI 解析或块读取工具时，不假装能直接解析任何链接。拿不到归属、附件或链接目标就报告缺失依据，请用户提供，不编造替代内容。

## 开始与完成

已领取且实际准备动手时 `task_start`，记录带时区的开始、暂停、恢复和实际完成时间。通过客户端另外提供的开发工具实施；Rinto MCP 不提供本地代码编辑、检出或测试运行。缺少开发能力时说明限制，不标已实现。

遵循工作仓库的约定，逐项验证任务目标、运行测试和静态检查、检查最终 diff。测试失败或实现不完整不能 complete。每项任务独立记录耗时，不能批量套用相同结束时间或整批总用时。

完成时 `task_complete` 显式传 actual_minutes：按记录计算，扣除明确暂停，不足一分钟向上取整。不要用 0、预估值或猜测占位。服务端虽支持从 started_at 推算，但补报时间和已有值可能失真；记录缺失先核实任务和日志，仍不确定就询问。

完成后读取返回结果或 `task_show`，确认 status=done、completed_at 非空、actual_minutes 正确，再报告改动及验证证据。

无法继续而需交接时用 `task_release`，说明剩余问题。release 保留工作和已开始状态，不是取消；之后想完成须重新领取。任务取消需要明确的放弃决定，先读 `guide` 的 rinto-task-cancellation。

开发执行不改需求标题、描述和优先级；只有用户要求时用 `requirement_update` 标记进度，任务全部完成不自动表示整个需求完成。工具失败时报告错误，不绕过归属或审阅限制，也不声称本地已改好等于系统状态已同步。
