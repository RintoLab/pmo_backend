# Fact/Habit 专属稿件切换

Fact/Habit 的新登记和提修使用专属 Document。MCP 登记必传 `title`、`markdown`、`request_id`；空标题显式传 `""`。提修另外必传 `id`、`base_revision_id` 和 `expected_pending_revision_id`；确证指针为空才用 `null`。旧部分字段写请求和新旧字段混传均不接受。旧快照仍可读，原候选仍可按原确版/代次和原通道审定，不把旧快照自动转成新稿。原只回写 evidence 的探索结果不进入稿件；由适配方保留报告，不自动改投。

`facts` / `fact_revisions` 新增写入屏障，旧节点写 legacy 行或正文版会失败。切换前排空旧业务写节点、队列消费者及管理入口；升级不删旧列或改原审计、事件、通知规则。已有专属版或两项候选枚举退役生效后，不得回滚到旧二进制或撤销写入屏障；必要时停受影响入口，通过保留配版、类型、指针和审计的前向补丁恢复。

`fact-show` / `habit-show` 和原同类资源模板可用 `include_revisions=true&page=history` 分页读取目录和双指针；`include_revisions=true&view=full&revision_id=<id>&page=content` 续确版正文。每页都需要同一入口的独立读权，书签不转授权；换指针丢弃整链。旧格式使用不带 `page` 的确版选择器读取原字段，不伪造内容块。

`business-search` 已纳入公开 MCP 注册表及 `r8.6` 的 `business_search/read`，原凭据不会自动增加权限。该键单独只允许发现工具；调用仍按独立的来源读权求交，空交集直接拒绝。REST 与 MCP 的游标不可互用。在本次合成环境验收之外，不以本机阈值代替实际外层 TLS/代理验证：发布前核真实入口的 4,096 B 首/续页均可到达应用，词长校验仍为 422，越请求线仍可返回非 JSON 414。
