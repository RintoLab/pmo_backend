> 历史指南（RINTO-222）：原 `guide` 入口已退役，本文不作为当前 MCP 操作指引。

# 在 MCP 中完善需求

Requirement 的 description 保存背景、目标和验收描述，不另建同内容 PRD。需求可拆成子需求。按明确指令编写 spec 或 plan 时先读 `guide` 的 rinto-spec-workflow。

## 定位与读取

开始完善需求前，按 `guide` 的 habit-lifecycle 筛选适用习惯与正式 skill；复盘时按同一指南处理候选。

`requirement_list` 默认列未归档的根需求；`parent_id` 指定直接子需求，`"all"` 查看各层。`requirement_show` 返回描述、层级、文档、状态序号和 `tracking`。`workload` 仍是旧 Task 排期口径，不表示需求历时。

修改前读详情，完善子需求时读取父需求及其约束。语义 `search` 暂不支持 requirement 类型，不尝试不存在的搜索参数。需求链接用 `rinto://requirement/{id}`，ID 来自工具返回；引用链接不能代替文档的 `requirement_id` 归属。

## 创建与修改

`requirement_create` 传 `title` 和可选 Markdown `description`；子需求另传 `parent_id`（根需求省略或传 `null`）。`requirement_update` 省略的字段保持不变；description 替换完整描述，要保留未要求删除的内容。

标题、描述和优先级只允许编辑未归档开放需求。标题或描述变更不改状态，也不清空估值。优先级为 1–5，1 最高，任务实时继承需求优先级；不能给任务单独设优先级。父需求不可通过编辑改写。

只按用户要求拆子需求。已有旧 Task 不阻止拆出子需求，也不会被搬到新叶子。分批交付不要求新增子需求或状态；保留剩余范围，不因部分交付标记整个需求完成。创建结果不明确时先查已有记录，避免重复。

## 登记 Multica issue

RINTO-240 将绑定工具改名为 `requirement-bind_multica_issue`，用它显式登记已知关联，也可事后补登。三项必填：`issue_id` 是 Multica issue 的 UUID，不是编号或链接；`workspace_slug` 是该 issue 所在工作区的 slug（小写字母、数字、连字符），不是域名或多段路径。先在 Multica 核对 issue 和工作区。授权键仍为 `tool:bind_requirement_issue`：已获授权的凭据无需重签，未获授权的凭据不会自动获得。相同 ID 对重试返回相同结果，不改写首次登记的 slug；同一需求可登记不同工作区的 issue，同一 issue 也可分别登记到多个需求。不传播给父子需求。需求归档后不能新增，已有绑定可读、可重试。

`requirement_show` 的 `multica_issues` 返回登记的 issue UUID 及网页链接（未配置 Multica 网页 origin 时为 `null`）。登记成功不代表 PMO 已验证 Multica issue 存在或可访问；PMO 不联网校验，也不会创建 Task 或同步 issue 状态。

（注：需求归档后不能新增绑定，已有绑定可读、可重试。）

## 文档归属

从 `requirement_show` 的 documents 中取 ID，再用 `document-get_content` 读完整正文。`document-list` 传 `requirement_id`、可选 `kind` 筛选。父子需求文档不会自动合并，所需约束要显式读取。同类型允许多篇，按范围选择而非只取第一篇。

`document-create` 传 `requirement_id`、`kind`、`title`、`body`。kind 为 general、rfc、spec、plan、task，任务清单类型用单数 task。先 dry_run 检查分块。已有文档先用 `document-get_content` 实读 `scope=requirement`、`scope_binding_id` 及发布头。更新必须回送这些前件（头 ID 放入 `base_revision_id`）和 `expected_requirement_id`：Draft 只发送直发内容，不带稿字段；Formal 先读本人稿再提交稿前件；Applied 只读。详细规则见 rinto-document-authoring 的说明，不用需求描述编辑绕过审阅。

## 状态与估值

- 授权的 `requirement-transition` 接收 `id`、UUID `command_id`、`expected_sequence`、`to_status`。创建日志始于 `backlog`；任意两种不同状态可直接切换：`backlog / in_design / todo / in_progress / done / cancelled`。不提交交验证据，任务、文档、PR 及子需求的进展不自动推进需求。仅离开 `in_design` 或 `in_progress` 时可传 `minutes`，留空省字段，显式 0 有效。
- MCP 超时先重连刷新 schema，请有权调用 REST 的操作者按原 `command_id` 核对 `GET /api/v1/requirements/{id}/status-log`；命中用原回执，查无或无权就停写，不换号、不靠当前态或序号猜测。另行确证未提交后，才可重读并确认新意图。
- 估时在 Multica 中完成。业务工具经批准发布后，获授 `tool:requirement_set_estimate` 的调用方一次提交叶子 `id` 和 `optimistic / likely / pessimistic / difficulty`。三点是依次不减的非负整数全程有效分钟，包含已经发生及预计发生的分析、执行、验收，不含等待。分析结束后宜做初估，中途补估或重估仍写全程。难度用 Fibonacci 点；不要提交派生的 `expected`。只保留最后成功写入的一组，不设请求、等待、失败、历史或估值版本；单独写估值不更新 `updated_at`。
- REST `/tracking` 及有权读取的需求资源详情包含最后一组全程估时；结束和归档不清零，叶子 `null` 表示未估。父级预算和 `missing_estimates` 包含开放和 Done 的未归档后代叶子，估值逐列相加再算 PERT；有缺估时仅为已知小计。Cancelled 只计实际、不进预算或缺估。实际用时由状态日志独立计算；可比预算减实际是预算差额，不是剩余工作。估值、读取均不启动规格、排期或实施。

## 旧 Task 排期与同步（仅在明确维护旧流程时使用）

新需求的规格、交付和验收不要求 PMO Task 或 task 文档。工作拆分、执行人员及协作留在 Multica。下面的工具仅用于既有排期与明确授权维护的旧流程。

### 手动规划字段

用 `task_update` 独立更新或清空任务难度和三点工时，再读取任务核对。需求优先级用 `requirement_update` 手动修改，任务继承。不存在自动排队入口。

### 从已采纳 task 文档同步任务

用 `document-get_content` 读完整正文及 `base_revision_id`。文档必须已采纳、未归档、kind=task，归属开放叶子需求。草稿先让用户在网页采纳；同步不能替代采纳。

检查需求现有任务和所有 task 文档，编号在同一需求内跨文档、跨批次唯一，不能每批重从 T001 开始。用 `task_list`（可传 `document_id`）取候选，再核对需求归属。

MCP 不发布 `task_sync`，不要重试或猜替代工具。有授权的操作者用既有 Web 或认证 REST 的 `POST /api/v1/documents/:id/tasks/sync`，传实际阅读的 base_revision_id 和 tasks 数组。每项含稳定 key、title、可选 description；title 必须保留完整编号前缀，例如 key=T001 对应标题“T001 实现验证码校验”。提交前核对正文编号、key、标题一致。任务按可独立验收的业务范围拆分。

系统不解析 Markdown、复选框或依赖声明。只同步明确的执行条目，不把待决事项和剩余范围变成任务。同一文档的 key 标识同一任务，不能为规避冲突换 key 或文档。没有编号先提案修正文档，采纳后同步。

同步只更新无冲突的未开始任务的标题和说明；不覆盖估时、负责人、排期、状态、依赖。遗漏不删任务，已删除任务不重建。人工修改、已开始工作或版本冲突会拒绝整个批次；报告具体问题，不用 `task_create` 或 `task_update` 绕过。stale_document 必须重读正文，不能只换 revision ID。

### 既有 Task 分配

用户要求分配任务时，先 `actor_list` 查真实人员记录，再由提供该能力的工具集调用 `task_assign`，不猜 actor_id。单 actor 部署同样使用实际返回值；领取自己要执行的工作使用 `task_claim`，不是分配来冒充身份。
