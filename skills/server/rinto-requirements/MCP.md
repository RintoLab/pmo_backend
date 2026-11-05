# 在 MCP 中完善需求

Requirement 的 description 保存背景、目标和验收描述，不另建同内容 PRD。Project 是业务系统，Repo 是代码仓库；需求可拆成同项目下的子需求。生成 spec、plan、task 时先读 `guide` 的 rinto-spec-workflow。

## 定位与读取

用 `project_list` 获取真实项目 slug。`requirement_list` 默认列未归档的根需求；传 `project_slug` 限定项目，`parent_id` 指定直接子需求，`"all"` 查看各层。`requirement_show` 返回描述、层级、文档和工时汇总。

修改前读详情，完善子需求时读取父需求及其约束。语义 `search` 暂不支持 requirement 类型，不尝试不存在的搜索参数。需求链接用 `rinto://requirement/{id}`，ID 来自工具返回；引用链接不能代替文档的 `requirement_id` 归属。

## 创建与修改

`requirement_create` 传 `title` 和可选 Markdown `description`，`project_slug` 与 `parent_id` 二选一。子需求继承项目。`requirement_update` 省略的字段保持不变；description 替换完整描述，要保留未要求删除的内容。

标题、描述仅允许编辑未归档项目中的未归档草稿；优先级可在开放状态调整。优先级为 1–5，1 最高，任务实时继承需求优先级；不能给任务单独设优先级。项目与父需求不可通过编辑改写。

只按用户要求拆子需求。已有任务的叶子需求不能再添加子需求，不能绕过限制。分批交付不要求新增子需求或状态；保留剩余范围，不因部分交付标记整个需求完成。创建结果不明确时先查已有记录，避免重复。

## 文档归属

从 `requirement_show` 的 documents 中取 ID，再用 `doc_show` 读完整正文。`doc_list` 传 `requirement_id`、可选 `kind` 筛选。父子需求文档不会自动合并，所需约束要显式读取。同类型允许多篇，按范围选择而非只取第一篇。

`doc_create` 传 `requirement_id`、`kind`、`title`、`body`；项目由需求推导，不另传项目。kind 为 general、rfc、spec、plan、task，任务清单类型用单数 task。先 dry_run 检查分块。已有文档走 `doc_propose` 和人工审阅；详细规则读 `guide` 的 rinto-document-authoring，不用需求描述编辑绕过审阅。

## 估算与优先级作业

用户要求估算时调用 `requirement_estimate`，传 `requirement_ids` 数组。父需求会展开开放叶子需求，重复项去重；只补未完成任务缺失的难度或三点估时，不覆盖已有值。没有任务的叶子需求返回待拆解，不能用需求粗估替代。

每个返回的 job ID 用 `job_show` 查询，可传最多 30 秒的 `wait_seconds`；终态失败时读 error，不自动再次排队。ID 是作业 ID，不是需求 ID。已清理作业按返回提示停止等待，重读需求。结束后用 `requirement_show` 查看汇总；null 是未知不是零，工时不等于交付日期，失败前已完成批次可能保留。

`requirement_prioritize` 按当前需求及上下文直接更新优先级，不是等待审阅的提案；仅在用户要求时启动。它同样返回 job ID，人工并发修改优先，不用旧模型结果覆盖。该工具仅部分工具集提供，以本连接工具清单为准；缺失时不尝试绕过。

## 从已采纳 task 文档同步任务

用 `doc_show` 读完整正文及 `base_revision_id`。文档必须已采纳、未归档、kind=task，归属开放叶子需求。草稿先让用户在网页采纳；同步不能替代采纳。

`project_show` 获取已登记的 Repo ID。检查需求现有任务和所有 task 文档，编号在同一需求内跨文档、跨批次唯一，不能每批重从 T001 开始。用 `task_list` 按项目或文档取候选，再核对需求归属。

调用 `task_sync`，参数为 document_id、实际阅读的 base_revision_id 和 tasks 数组。每项含稳定 key、title、repo_id、可选 description；title 必须保留完整编号前缀，例如 key=T001 对应标题“T001 实现验证码校验”。提交前核对正文编号、key、标题一致。每个任务只属于一个 Repo；跨 Repo 工作拆成独立条目。

系统不解析 Markdown、复选框或依赖声明。只同步明确的执行条目，不把待决事项和剩余范围变成任务。同一文档的 key 标识同一任务，不能为规避冲突换 key 或文档。没有编号先提案修正文档，采纳后同步。

同步只更新无冲突的未开始任务的标题、说明和 Repo；不覆盖估时、负责人、排期、状态、依赖。遗漏不删任务，已删除任务不重建。人工修改、已开始工作或版本冲突会拒绝整个批次；报告具体问题，不用 `task_create` 或 `task_update` 绕过。stale_document 必须重读正文，不能只换 revision ID。

## 人员与进度

用户要求分配任务时，先 `actor_list` 查真实人员记录，再由提供该能力的工具集调用 `task_assign`，不猜 actor_id。单 actor 部署同样使用实际返回值；领取自己要执行的工作使用 `task_claim`，不是分配来冒充身份。

`requirement_update` 的 status 可在 draft、analyzed、active、completed 之间标记或改回。状态不是审批，不检查文档或任务完成度，也不批量改变任务。首个任务开始会将符合条件的 draft/analyzed 需求转 active；所有任务完成不自动完成需求。仅按用户明确要求调整。
