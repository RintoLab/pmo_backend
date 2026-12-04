# 在 MCP 中完善需求

Requirement 的 description 保存背景、目标和验收描述，不另建同内容 PRD。Project 是业务系统；需求可拆成同项目下的子需求。生成 spec、plan、task 时先读 `guide` 的 rinto-spec-workflow。

## 定位与读取

开始完善需求前，按 `guide` 的 habit-lifecycle 筛选适用习惯与正式 skill；复盘时按同一指南处理候选。

用 `project_list` 获取真实项目 slug。`requirement_list` 默认列未归档的根需求；传 `project_slug` 限定项目，`parent_id` 指定直接子需求，`"all"` 查看各层。`requirement_show` 返回描述、层级、文档和工时汇总。

修改前读详情，完善子需求时读取父需求及其约束。语义 `search` 暂不支持 requirement 类型，不尝试不存在的搜索参数。需求链接用 `rinto://requirement/{id}`，ID 来自工具返回；引用链接不能代替文档的 `requirement_id` 归属。

## 创建与修改

`requirement_create` 传 `title` 和可选 Markdown `description`，`project_slug` 与 `parent_id` 二选一。子需求继承项目。`requirement_update` 省略的字段保持不变；description 替换完整描述，要保留未要求删除的内容。

标题、描述仅允许编辑未归档项目中的未归档草稿；优先级可在开放状态调整。优先级为 1–5，1 最高，任务实时继承需求优先级；不能给任务单独设优先级。项目与父需求不可通过编辑改写。

只按用户要求拆子需求。已有任务的叶子需求不能再添加子需求，不能绕过限制。分批交付不要求新增子需求或状态；保留剩余范围，不因部分交付标记整个需求完成。创建结果不明确时先查已有记录，避免重复。

## 登记 Multica issue

用 `bind_requirement_issue(requirement_id, issue_id, workspace_slug)` 显式登记已知关联，也可事后补登。三项必填：`issue_id` 是 Multica issue 的 UUID，不是编号或链接；`workspace_slug` 是该 issue 所在工作区的 slug（小写字母、数字、连字符），不是域名或多段路径。先在 Multica 核对 issue 和工作区。调用需要 `tool:bind_requirement_issue` 能力，旧凭证不会自动获得。相同 ID 对重试返回相同结果，不改写首次登记的 slug；同一需求可登记不同工作区的 issue，同一 issue 也可分别登记到多个需求。不传播给父子需求。需求或项目归档后不能新增，已有绑定可读、可重试。

`requirement_show` 的 `multica_issues` 返回登记的 issue UUID 及网页链接（未配置 Multica 网页 origin 时为 `null`）。登记成功不代表 PMO 已验证 Multica issue 存在或可访问；PMO 不联网校验，也不会创建 Task 或同步 issue 状态。

## 文档归属

从 `requirement_show` 的 documents 中取 ID，再用 `doc_show` 读完整正文。`doc_list` 传 `requirement_id`、可选 `kind` 筛选。父子需求文档不会自动合并，所需约束要显式读取。同类型允许多篇，按范围选择而非只取第一篇。

`doc_create` 传 `requirement_id`、`kind`、`title`、`body`；项目由需求推导，不另传项目。kind 为 general、rfc、spec、plan、task，任务清单类型用单数 task。先 dry_run 检查分块。已有文档走 `doc_propose` 和人工审阅；详细规则读 `guide` 的 rinto-document-authoring，不用需求描述编辑绕过审阅。

## 手动规划字段

用 `task_update` 独立更新或清空任务难度和三点工时，再读取任务核对。需求优先级用 `requirement_update` 手动修改，任务继承。不存在自动排队入口。

## 从已采纳 task 文档同步任务

用 `doc_show` 读完整正文及 `base_revision_id`。文档必须已采纳、未归档、kind=task，归属开放叶子需求。草稿先让用户在网页采纳；同步不能替代采纳。

检查需求现有任务和所有 task 文档，编号在同一需求内跨文档、跨批次唯一，不能每批重从 T001 开始。用 `task_list` 按项目或文档取候选，再核对需求归属。

调用 `task_sync`，参数为 document_id、实际阅读的 base_revision_id 和 tasks 数组。每项含稳定 key、title、可选 description；title 必须保留完整编号前缀，例如 key=T001 对应标题“T001 实现验证码校验”。提交前核对正文编号、key、标题一致。任务按可独立验收的业务范围拆分。

系统不解析 Markdown、复选框或依赖声明。只同步明确的执行条目，不把待决事项和剩余范围变成任务。同一文档的 key 标识同一任务，不能为规避冲突换 key 或文档。没有编号先提案修正文档，采纳后同步。

同步只更新无冲突的未开始任务的标题和说明；不覆盖估时、负责人、排期、状态、依赖。遗漏不删任务，已删除任务不重建。人工修改、已开始工作或版本冲突会拒绝整个批次；报告具体问题，不用 `task_create` 或 `task_update` 绕过。stale_document 必须重读正文，不能只换 revision ID。

## 人员与进度

用户要求分配任务时，先 `actor_list` 查真实人员记录，再由提供该能力的工具集调用 `task_assign`，不猜 actor_id。单 actor 部署同样使用实际返回值；领取自己要执行的工作使用 `task_claim`，不是分配来冒充身份。

`requirement_update` 的 status 可在 draft、analyzed、active、completed 之间标记或改回。状态不是审批，不检查文档或任务完成度，也不批量改变任务。首个任务开始会将符合条件的 draft/analyzed 需求转 active；所有任务完成不自动完成需求。仅按用户明确要求调整。
