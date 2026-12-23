# Fact/Habit 专属稿件切换

Fact/Habit 的新登记和提修使用专属 Document。MCP 登记必传 `title`、`markdown`、`request_id`；空标题显式传 `""`。提修另外必传 `id`、`base_revision_id` 和 `expected_pending_revision_id`；确证指针为空才用 `null`。旧部分字段写请求和新旧字段混传均不接受。旧快照仍可读，原候选仍可按原确版/代次和原通道审定，不把旧快照自动转成新稿。原只回写 evidence 的探索结果不进入稿件；由适配方保留报告，不自动改投。

`facts` / `fact_revisions` 新增写入屏障，旧节点写 legacy 行或正文版会失败。切换前排空旧业务写节点、队列消费者及管理入口；升级不删旧列或改原审计、事件、通知规则。已有专属版或两项候选枚举退役生效后，不得回滚到旧二进制或撤销写入屏障；必要时停受影响入口，通过保留配版、类型、指针和审计的前向补丁恢复。

专属 Fact/Habit 的默认 `essential` 列表、详情与模板仅返回有界可见文本 `summary`（最多 160 个 Unicode 码点），不附整稿，legacy 投影不变。`fact-show` / `habit-show` 和原同类资源模板可用 `include_revisions=true&page=history` 分页读取目录和双指针；`include_revisions=true&view=full&revision_id=<id>&page=content` 续确版正文。每页都需要同一入口的独立读权，书签不转授权；换指针丢弃整链。旧格式使用不带 `page` 的确版选择器读取原字段，不伪造内容块。

专属知识附件使用 `attachment-get_download_url` 的 `target: {source: "fact" | "habit", id, revision_id}`。根帖传 `annotation_id`，回复另传 `reply_id`。结果 `requires_auth: true`，用原 MCP bearer GET 受限地址，不可拿该地址匿名访问。签发和取件都需要下载键、对应知识全文读键与实际引用位置；讨论位置还需 `tool:<type>-list_annotations`。不要记录地址或 bearer。

## 当前知识索引恢复

当 embedding profile 切换或任务耗尽时，先核对运行节点和 embeddings worker 的 profile 一致。在获批的维护环境，用以下命令分别遍历 Fact 与 Habit 当前已确认、未归档的专属业务版；`next` 属于本次 type 和 profile：

```sh
mix rinto.index.knowledge_chunks --type fact --limit 20
mix rinto.index.knowledge_chunks --type fact --limit 20 --after <next>
mix rinto.index.knowledge_chunks --type habit --limit 20
```

完成一页再推进 cursor；失败时修复原因后用原 cursor 重跑，完成后等队列正常处理再验语义查询。ready 组和旧 profile 不改；缺组按锁内当前业务版生成，building/failed 组复用现有窗口并重新排队（未完成的任务去重；废弃任务可再排）。不是人工跳过坏数据或改状态；不重提、重审或写正文，不从当前物理尾部猜版本，也不扩大普通 `rinto.index.chunks` 的原生文档范围。字面搜索不依赖 embedding 就绪。

## 四源字面搜索

`business-search` 已纳入公开 MCP 注册表及 `r8.6` 的 `business_search/read`，原凭据不会自动增加权限。该键单独只允许发现工具；调用仍按独立的来源读权求交，空交集直接拒绝。REST 与 MCP 的游标不可互用。在本次合成环境验收之外，不以本机阈值代替实际外层 TLS/代理验证：发布前核真实入口的 4,096 B 首/续页均可到达应用，词长校验仍为 422，越请求线仍可返回非 JSON 414。
