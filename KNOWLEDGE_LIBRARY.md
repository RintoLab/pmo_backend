# 知识库：读取与确认

此文档区分当前 MCP 与 Web 操作和历史联调记录。MCP 全量发布边界见[发布手册](deploy/mcp-publication.md)，标签规则及调用见[知识标签](HABIT_LABELS.md)。原 `habit-lifecycle` 指南仅作历史材料，不通过 MCP 加载。

属性维护目录，知识库 Web 标签保持只读。接口和通知卡片返回 PostgreSQL 小写值，页面只用 CSS 大写展示。标签按 name、position、value、id 排序；改名或调序不产生知识修订。Fact/Habit 的全文视图（包括资源 URI 的 `view=full`）包含标签，默认 essential 不含。

## 当前 MCP 读法

- `habit-list({})` 和 `fact-list({})` 只列未归档的当前已确认修订，各用同名 `tool:habit-list`、`tool:fact-list` 授权。解码后的工具结果是数组，不是 `{records:[…]}`；无匹配返回 `[]`。默认 `essential` 投影含 `habit_id` 或 `fact_id`、`revision_id`、`subject`、`applies_to`、`statement`，Habit 另有 `content_seq`。`view:"full"` 才带证据、标签与审计；管理态筛选走下文 Web 只读投影。
- 如 `fact-list({"label_ids":["<label UUID>"],"q":"…","limit":10})`：先限定生效状态和直接标签再做语义查询。有 `q` 时默认最多返回 10 条；无 `q` 时按条目 ID 排序且不调用模型，省略 `limit` 不限行数。无论是否传 `q`，显式 `limit` 范围为 1–50。超传输预算不截断；索引未就绪或查询服务失败不当作空匹配。客户端按结果顺序使用明确返回的修订。
- `skill-list({})`（`tool:skill-list`）仅列每条 Skill 的当前摘要，不返回正文或管理态待审记录。读正文、直接标签、来源及同版配套文件 `files` 用 `skill-show({"id":"<skill UUID>"})`（`tool:skill-show`）。
- 分发当前 Skill 时，用独立授权 `tool:skill-export` 调用 `skill-export({"id":"<skill UUID>"})` 获取 `SKILL.md`，或加 `"format":"archive"` 获取含根 `SKILL.md` 与同版全部配套文件的 `skill.zip` Base64，核对返回的 `revision_id`。不含标签、来源或二进制附件，且不会写入或自动导入。详见 [导出契约](deploy/mcp-skill-revisions.md#rinto-243-导出-skillmd)。
- `fact-show` / `habit-show` 有各自的同名工具授权，传 `id`；默认读生效版，可按需传 `view:"full"` 或 `include_revisions:true`。Fact/Habit/Skill 也可凭各自独立的 `resource_template:rinto://<type>/{id}` 授权调用 `resources/read`，传 `rinto://<type>/<UUID>`，显式 `?include_revisions=true` 请求历史。Fact/Habit 资源可加 `?view=full`；工具 grant 不赋予模板权限，反之亦然。
- 原下划线工具和 `*_skill_read` 已退役。旧授权不自动映射到现行知识工具。没有 `view:"management"`、`view:"effective"`、单值 `label_id`、`confirmed`、`archived` 或 `include_pending` 等 MCP 列表兼容参数。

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

## 历史：RINTO-106 v4.2 迁移及联调

以下为历史记录，不是当前 MCP 调用指南。依据 RINTO-105 的 `RINTO-105-v4.2.md` 与 RINTO-106 评论 `01a23d01-9ee2-7b81-aede-d02b54497c19`。

- 当时的生效列表和旧临时提示按生效状态与直接标签限定查询。默认 `qwen3` 的距离与重排阈值由隔离样例验证；真实推理效果须在目标环境验证，替换模型须重新校准。现行列表契约见上文，不沿用旧的“返回全部达标项”语义。
- DDL 移除了 Fact 项目列，保留修订及标签外键，并要求三类记录的创建者、Skill 的确切正文和来源代次非空。若切换前发现旧项目事实或缺字段，拒绝继续；不删除行、不填占位 actor、不推断标签。
- 旧通用知识 REST（项目级 Fact 列表/搜索、临时提示、写入和旧审批路径）已移除。旧项目级列表/搜索书签不迁移；按资源 ID 打开的详情不依赖项目归属。
- `mise run check` 使用隔离 pgvector/Postgres、假推理和假通知。生产授权、订阅和推理配置不由联调修改。
