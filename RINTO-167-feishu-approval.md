# 飞书审批卡同步（RINTO-167）

PMO 的 Fact/Habit 修订是权威状态。待审通知使用审批身份（类型、资源 ID、修订 ID）和原目标版本去重；同一资源的新修订使用独立消息。决策事件仍按原契约投递给 Webhook；飞书不发送决策通知，只 PATCH 已核验关联的原消息，不要求原目标订阅决策事件。卡内操作继续使用原回调和发送回执。

## 排障

- 用 `GET /api/v1/notifications/receipts/:id` 或 `EventBus.lookup/1` 查询决定回执。`deliveries` 仍只列普通投递；`approval_sync` 独立列出决定、修订及每张原卡的目标版本、消息 ID、PATCH 状态、尝试次数和下次尝试时间。没有已记录的决定时（包括非决定事件），`approval_sync` 为 `null`。
- 路由后，有普通投递时 `processing.state` 仍为 `matched`；仅安排原卡同步时为 `approval_sync`；两者都没有时为 `no_match`。决定找不到可核验原卡时 `approval_sync.reason` 为 `no_original_card`；在途 POST 确认送达并补排同步后，原因清除，下一次查询会反映新状态。决策记录也可按修订 ID 查 `bus_approval_decisions`。
- 仅订阅决定、没有原卡的飞书目标会记录 `no_original_card`；决定修订无法解析时记录 `invalid_decision_revision`，发卡目标缺失绑定时记 `invalid_target_binding`，不与修订不可审混用。
- 按修订 ID 查 `bus_approval_cards`，可定位原 `target_id`/绑定版本、`delivery_id`、`message_id` 及 PATCH 状态、尝试次数和最后原因。无消息 ID 的 `reserved` 不是成功送达，应看原 `bus_deliveries` / `bus_attempts`。PATCH 不修改这些原始回执。
- PATCH 最多五次；暂时失败尊重 `Retry-After`，不确定的请求仍只重放同一消息的终态。绑定失效、明确永久拒绝或重试预算耗尽后不补发，也不重做领域决定。无法确认 POST 结果时不盲发。升级不重放历史；仅在有匹配候选和可信成功回执时惰性补关联。

## 卡片渲染入口

`EventBus.KnowledgeCard.render_approval/3` 接收类型、指定修订的读取快照，以及 `{:pending, event, delivery_id}` 或 `{:terminal, decision}`。后续布局可以在这里调整；不要用资源的当前修订替换输入快照，不要在回调或渲染层自行发送或更新消息。
