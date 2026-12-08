# 飞书审批卡同步（RINTO-167）

PMO 的 Fact/Habit 修订是权威状态。待审通知使用审批身份（类型、资源 ID、修订 ID）和原目标版本去重；同一资源的新修订使用独立消息。RINTO-186 将首次与后续提案统一为 `{fact,habit}.revision_proposed`，将通过和拒绝统一为 `{fact,habit}.revision_decided`。飞书按决定订阅独立发送只读结果卡（无审批动作），有无原卡不影响投递；结果卡展示事件所指修订的正文摘录，Habit 同时显示该修订的代次。已核验关联的原卡仍会 PATCH，不要求原目标订阅决定。两项都订阅时两项效果都会发生，分别重试。Webhook 也可以只订阅决定。卡内操作继续使用原回调和发送回执。

## 排障

- 用 `GET /api/v1/notifications/receipts/:id` 或 `EventBus.lookup/1` 查询决定回执。`deliveries` 仍只列普通投递；`approval_sync` 独立列出决定、修订及每张原卡的目标版本、消息 ID、PATCH 状态、尝试次数和下次尝试时间。没有已记录的决定时（包括非决定事件），`approval_sync` 为 `null`。
- 路由后，有普通投递时 `processing.state` 仍为 `matched`；仅安排原卡同步时为 `approval_sync`；两者都没有时为 `no_match`。决定找不到可核验原卡时 `approval_sync.reason` 为 `no_original_card`；在途 POST 确认送达并补排同步后，原因清除，下一次查询会反映新状态。决策记录也可按修订 ID 查 `bus_approval_decisions`。
- `no_original_card` 只描述原卡同步分支，不影响结果通知的 `deliveries`。决定修订无法解析时同步分支记录 `invalid_decision_revision`，发审批卡目标缺失绑定时记 `invalid_target_binding`，不与修订不可审混用。
- 按修订 ID 查 `bus_approval_cards`，可定位原 `target_id`/绑定版本、`delivery_id`、`message_id` 及 PATCH 状态、尝试次数和最后原因。无消息 ID 的 `reserved` 不是成功送达，应看原 `bus_deliveries` / `bus_attempts`。PATCH 不修改这些原始回执。
- PATCH 最多五次；暂时失败尊重 `Retry-After`，不确定的请求仍只重放同一消息的终态。绑定失效、明确永久拒绝或重试预算耗尽后不补发，也不重做领域决定。无法确认 POST 结果时不盲发。升级不重放历史；仅在有匹配候选和可信成功回执时惰性补关联。

## 卡片渲染入口

`EventBus.KnowledgeCard.render_approval/3` 接收类型、指定修订的读取快照，以及 `{:pending, event, delivery_id, kind}` 或 `{:terminal, decision, kind}`。重试按已预留的 `kind` 渲染。不要用资源的当前修订替换输入快照，也不要在回调或渲染层自行发卡或更新消息。

## RINTO-168：Habit 三动作、同卡多题及标签

- 新 Habit 卡的关联 `kind` 为 `habit_review`。它使用 `habit_card_action`、`delivery_id` 和 `action: confirm | reject | explorations`，问题只从 `form_value.question` 读。成功投递、当前 bot 绑定、原消息关联及候选回执共同锁定修订；审计为 `feishu_card_single_owner`，channel subject 是消息 ID。旧 `habit_confirm` 单按钮卡仍走 `knowledge_confirm`、原代次和 `feishu_bot` 审计。新卡不能降级到旧回调。
- 两种待审卡允许接连提交不同问题，不改变修订状态，也不为探索成功 PATCH 原消息。同一投递、相同问题原文重放认原请求，已成功的 Fact 旧首问也不补发事件。终结、归档或被取代后，不受理新问题。探索受理不表示执行者已接单。
- 待审和终态显示该资源渲染时实际绑定的标签（键、值、按 name/value/id 排序），无绑定不显示；超过预算保留完整项并标剩余数量。正文、范围和代次仍来自被审修订；换标不会主动更新消息。

`pmo / habit.exploration_requested` 是普通可订阅通知，不是审批候选或决定。payload 含 `resource_id`、`habit_id`、`change=exploration_requested`、`revision_id`、`base_revision_id`、`current_revision_id`、`pending_revision_id`、`content_seq`、`exploration_request_id` 及 `question` 原文。修订指针是事件发生时的快照，可为合法的 null；不含审批令牌、规则正文或执行 Actor。问题只走获授权的结构化路由，飞书通知和回调提示不展示问题。请求、审计、回执和入队同事务；没有独立任务表、回填接口或生产订阅。Fact 的专用回填与 `{fact,habit}.resource_exploration_requested` 网页资源级探索均保持原契约。

切换时先协调回调处理节点升级：不要让 Fact 旧键和新键处理器同时受理同一投递，也不要在仍有仅识别旧 Habit 回调的节点时发送新卡。无需迁移旧请求或历史卡片。
