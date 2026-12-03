# 知识库 v4.2 后端联调（RINTO-106）

依据: RINTO-105 的 `RINTO-105-v4.2.md`。此处记录实现契约与切换步骤，不新增业务规则。Agent 工作流见 `skills/server/habit-lifecycle/MCP.md`。

## Web 只读投影与确认

使用页面现有合法 Bearer。保持原详情书签，旧带 project 的 fact 地址只用 fact UUID 读取，不据此过滤。页面投影请求：

- `GET /api/v1/knowledge-library?tab=habit|fact|skill` → `{tab, records, labels}`。Habit 和 Fact 支持 `label_id`、`confirmed=true|false`、`archived=true|false` 交集；不传为不限。返回标签目录；Fact 以 current revision 是否存在判断确认，与 pending 候选独立。管理页 Skill 同时展示已通过与待审。
- 加 `id=<uuid>` → `{tab, detail, labels, changes}`。此处是直接绑定标签；`changes` 记录 `action, version, performed_at, operator_id, channel, channel_subject`。Skill 候选可能有 `body` 与 `sources`（`habit_id,content_seq,fully_covered,latest_content_seq,review_needed`）；旧无可核实正文时 `body=null`，应提示补交，不视为已通过。
- `POST /api/v1/habits/{id}/confirm` 与 `/skills/{id}/confirm`：`{"expected_content_seq":7}`。 `POST /api/v1/facts/{id}/confirm`：`{"revision_id":"…","expected_current_revision_id":null}`；更正时传所见 current ID。
- 按钮携带渲染时的版本，不先刷成最新版再提交。200 的 `status` 区分 `confirmed` 和 `already_confirmed`；409 表示内容已变更（提示刷新后重审）或遗留制品未核验。不要从 Actor 或 project 推导授权和标签。不放开编辑、归档或标签写。

## Feishu 服务端回调适配

通知规则可选三类各自 `.created/.updated`。只有产生新候选的事件含按钮；确认、标签、归档和来源复核均只发信息卡。卡片 `action.value` 形如：

    {"kind":"knowledge_confirm","operation":"habit_confirm","delivery_id":"<delivery UUID>","params":{"id":"<habit UUID>","expected_content_seq":7}}

由受信的服务端适配器接收并验证 Feishu 该 bot 的 `card.action.trigger`。从 Feishu 已验证的事件上下文取原消息 ID（不能用 `action.value` 自报的 message ID）。只允许静态映射 `habit_confirm → habits`、`fact_confirm → facts`、`skill_confirm → skills`；不接受动态 URL。将 action 的 resource ID 放入相应确认路由、其余 `params` 放入 JSON body，原样保留 null 和旧版本。不要从 PMO 重读并替换版本。

适配器对专用的确认 REST 请求附四个短期头，不用 PMO 长期 Bearer：

- `X-Rinto-Approval-Delivery`：卡片所附 delivery UUID。
- `X-Rinto-Approval-Message`：Feishu 原消息 ID。
- `X-Rinto-Approval-Timestamp`：当前 Unix 秒，十进制字符串。
- `X-Rinto-Approval-Signature`：从该 bot 已有服务端 app secret 派生
  `key = HMAC-SHA256(app_secret, "pmo:feishu:knowledge-approval:v1")`，
  对无空白的 UTF-8 JSON 数组 `[delivery, message, timestamp]` 作
  `HMAC-SHA256(key, encoded_array)` 并以小写十六进制编码。

后端查已成功的同一 bot、当前绑定、投递记录和实际消息 ID，从事件 receipt 重新推导唯一合法的操作/目标/版本。签名最多相差 120 秒，未持久化投递成功则不能确认。只记 bot 通道及 bot ID，不冒记点击者为 PMO Actor。适配器对 200、409 和鉴权失败反馈不同结果；日志、回调响应及卡片不得输出签名、长期凭据、正文或证据。前端既不生成也不接收这些头。

**本阶段仅提供卡片与 PMO 收口**：现有 `priv/notify/listener.cjs` 是短时绑定助手，未监听生产卡片交互。TypeScript 适配须验证真实 Feishu 通道、转发并反馈；隔离测试使用假飞书响应与假适配签名，不配置真实 bot。

## 语义、迁移及联调切换

- `*_skill_read` 无 q 不调用模型；有 q 在生效及直接标签范围内计算。默认服务 `qwen3`（Qwen3-Embedding-0.6B、Reranker-0.6B）使用距离 ≤0.70、重排分 ≥0.50；50 只是重排分批大小。按分降序、同分按稳定 ID。超传输预算失败，不截断；任一批失败或重排期间可见版本变化则整体失败。替换模型须重新校准，完整语义提示不会把已有阈值静默套到其他模型名。阈值由固定隔离响应覆盖；真实推理端点和阈值效果待目标环境验证。
- 只用存量 MCP 创建审计中实际能解析为 Multica 目录 actor 的记录回填。查询各表 `actor_id IS NULL` 区分未核验历史，不能认为无主或填写占位账号。历史 skill 无正文不自动批准。Fact 新记录不写 project，保留历史作用域、修订、标签和请求键。回退迁移不会静默丢弃已落库的 v4.2 历史。
- 本后端为联调基线：旧通用 REST 暂保留以盘点现有消费者（`apps/rinto_pmo_web/lib/rinto_pmo_web/router.ex` 的 KnowledgeController 区段）；它们不是新知识流程的入口。习惯的批准从此必须带版本，旧前端的空 body 不能安全批准，需一起切换。观察页面、适配器、旧客户端和标签引用在隔离环境核实后，再下线旧通用 GET/写，保留此页面投影与三条确认路由。切换后才能停止旧路径的新无归属记录并盘点全表强约束；不以迁移删除证据。
- `mise run check` 使用隔离 pgvector/Postgres 以及假推理和假通知。生产 agent grant、订阅和推理配置不由本变更修改。
