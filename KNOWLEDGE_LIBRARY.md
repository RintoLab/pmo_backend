# 知识库 v4.2 后端联调（RINTO-106）

依据：RINTO-105 的 `RINTO-105-v4.2.md`，以及 RINTO-106 评论 `01a23d01-9ee2-7b81-aede-d02b54497c19` 批准的 MCP 读取收敛。Agent 工作流见 `skills/server/habit-lifecycle/MCP.md`。

## MCP 生效内容列表

- 常规 `habit_list` / `fact_list` 不传 `q` 或 `view`，仍返回原管理列表，按 `label_id`、`confirmed`、`archived` 组合筛选。Web 投影与 REST 不变。
- 客户端要组装提示时，使用 `habit_list({view:"effective", label_id:L})` 或 `fact_list({view:"effective", label_id:L, q:"…"})`。传 `q` 不指定 `view` 也选生效视图；`view:"management"` 不能带 `q`。生效视图强制已确认、未归档，不接受 `limit`，拒绝 `confirmed:false` 或 `archived:true`；不传标签则包含无标签项。
- 生效视图返回 `{records:[…]}`。Habit 仅 `id, content_seq, body`；Fact 仅 `id, revision_id, subject, applies_to, statement`，来自当前确认修订，不返回候选、历史、证据或审计。无 `q` 按确认时间、ID 排序，不调模型；有 `q` 先按标签和状态限定，再做向量召回与分批重排，返回全部达标项。客户端按结果顺序拼装，可略过空的 `applies_to`；不让模型重选版本或挑字段。
- 超预算返回 `knowledge_result_too_large` 和所需/可用字节。没有匹配返回 `{records:[]}`；索引未就绪、读取期间生效集合变化或推理失败不会当作无匹配。
- 新客户端需要对应的 `tool:habit_list` / `tool:fact_list` grant，它们也授权管理列表。不要为仍只需消费权限的旧凭据批量加广授权；本阶段 `*_skill_read` 标为弃用但保留原 grant 和响应。给已有 list grant 的调用方替换工具及入参，客户端读取 `records` 并确定性拼接。仅持有旧 grant 的调用方在明确批准授权变化前继续使用旧接口。确认联调脚本及 token 消费者切换后再移除旧名。

## Web 只读投影与确认

使用页面现有合法 Bearer。保持原详情书签，旧带 project 的 fact 地址只用 fact UUID 读取，不据此过滤。页面投影请求：

- `GET /api/v1/knowledge-library?tab=habit|fact|skill` → `{tab, records, labels}`。Habit 和 Fact 支持 `label_id`、`confirmed=true|false`、`archived=true|false` 交集；不传为不限。返回标签目录；Fact 以 current revision 是否存在判断确认，与 pending 候选独立。管理页 Skill 同时展示已通过与待审。
- 三个列表均支持 `label_ids=<uuid>,<uuid>` 与 `label_match=any|all`（默认 `any`）。最多传 50 个 UUID，重复值不影响结果；不选标签就省略 `label_ids`。旧版 `label_id` 保留，与 `label_ids` 互斥。Skill 只匹配自身直接绑定的标签，不匹配来源习惯的标签。
- 加 `id=<uuid>` → `{tab, detail, labels, changes}`。此处是直接绑定标签；`changes` 记录 `action, version, performed_at, operator_id, channel, channel_subject`。Skill 候选返回确切 `body` 与 `sources`（`habit_id,content_seq,fully_covered,latest_content_seq,review_needed`）。
- `POST /api/v1/habits/{id}/confirm` 与 `/skills/{id}/confirm`：`{"expected_content_seq":7}`。 `POST /api/v1/facts/{id}/confirm`：`{"revision_id":"…","expected_current_revision_id":null}`；更正时传所见 current ID。
- 按钮携带渲染时的版本，不先刷成最新版再提交。200 的 `status` 区分 `confirmed` 和 `already_confirmed`；409 表示所见版本已失效或事实已归档；重读状态后再决定是否确认。不要从 Actor 或 project 推导授权和标签。不放开编辑、归档或标签写。

## Feishu 服务端回调适配

通知规则可选三类各自 `.created/.updated`。只有产生新候选的事件含审批按钮；Fact/Habit 的决定更新对应原卡，见 `RINTO-167-feishu-approval.md`（亦含 RINTO-168 三动作和探索事件契约）。以下是旧 Habit 单按钮卡的 `action.value`：

    {"kind":"knowledge_confirm","operation":"habit_confirm","delivery_id":"<delivery UUID>","params":{"id":"<habit UUID>","expected_content_seq":7}}

后端为每个凭据可用、空闲且处于 `ready` 的 bot 自动托管 SDK 长连接。重测、重绑、撤销绑定或退役时停止监听；恢复就绪后重新拉起，断线按有界退避重连。每个节点检查本机绑定监听互斥；多个 PMO 实例共享数据库并可接收飞书分流的回调，不设分布式选主锁。

后端通过私有 stdin 将凭据交给 `priv/notify/approval-listener.cjs`。SDK 从已认证的事件上下文取原消息 ID，双向 JSON 行把点击和反馈交给 PMO 处理，不使用 HTTP 回调或卡片临时凭证。后端用 bot、delivery UUID 和实际消息 ID 检查已成功投递的回执，再从回执还原操作目标。旧 `knowledge_confirm` 仍检查目标启用状态和当前绑定，审计为 `feishu_bot`，不冒记点击者为 PMO Actor。Fact 待审卡按修订指针判断是否可操作，无 24 小时硬过期；详见 `RINTO-152-fact-v2.md`。飞书收到超时提示时结果未确认，应先核对知识库状态；接收器不会自动重试该点击。

**飞书侧配置**：在参与审批的飞书自建应用启用长连接回调 `card.action.trigger`（新版卡片回传交互）并发布应用配置。不需要额外启动监听进程或配置入站 HTTP 地址。知识库 REST 只接受标准 ActorToken Bearer 鉴权。

隔离验证：先运行 `npm --prefix apps/rinto_pmo/priv/notify ci --omit=dev --ignore-scripts`，再运行 `node --test test_support/knowledge_approval.test.cjs`（官方 SDK 事件分发和 JSON 行协议）。`mise run check` 使用假飞书投递、受控 Node 子进程和隔离数据库验证真实确认事务；不连接真实飞书。

## 语义、迁移及联调切换

- 生效内容列表及兼容的 `*_skill_read` 无 q 不调用模型；有 q 在生效及直接标签范围内计算。默认服务 `qwen3`（Qwen3-Embedding-0.6B、Reranker-0.6B）使用距离 ≤0.70、重排分 ≥0.50；50 只是重排分批大小。按分降序、同分按稳定 ID。超传输预算失败，不截断；任一批失败或重排期间可见版本变化则整体失败。替换模型须重新校准，完整语义提示不会把已有阈值静默套到其他模型名。阈值由固定隔离响应覆盖；真实推理端点和阈值效果待目标环境验证。
- 按 RINTO-106 评论 `01a23d16-3050-7d2f-885b-b171f7bf2a0f`，无需旧知识数据迁移。DDL 移除 Fact 项目列、保留修订及标签 FK，并要求三类记录的创建者、Skill 的确切正文和来源代次非空。切换前若发现旧项目事实或缺少新字段的记录，DDL 拒绝继续：不删除行、不填占位 actor、不推断标签。
- 移除旧通用知识 REST（包括项目级 Fact 列表/搜索、临时提示、写入和旧审批路径）。Web 只使用页面投影和三条公开确认 REST；常规写入、归档及标签治理走 MCP。旧项目级列表/搜索书签不迁移；以资源 ID 打开的详情不依赖项目归属。旧 MCP 提示工具的兼容期独立于旧 REST。
- `mise run check` 使用隔离 pgvector/Postgres 以及假推理和假通知。生产 agent grant、订阅和推理配置不由本变更修改。
