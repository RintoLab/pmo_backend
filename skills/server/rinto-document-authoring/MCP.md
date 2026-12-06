# 在 MCP 中写文档

发版规则由 `status` 决定，与 `kind` 或需求归属无关。获授权的调用者可直接发版 draft；formal 的修改保存到自己的工作稿，只有安装所有者可明确选择改动并发版。发版不等于采纳，也不会同步任务。

## 确定项目

- 用 `project_list`、`project_show` 确认项目，用 `requirement_show` 找需求及关联文档。已有同范围文档先读再改，不另建“修订版”。
- 身份来自 MCP 连接的 token，不要求用户提供凭据或自行传入作者 ID。需要查找人员时用 `actor_list`，即使只有一个 actor，也使用返回的真实记录。

## 新建文档

先读取已有文档列表。`doc_list` 默认只列无需求归属的文档；查需求文档须传 `requirement_id`，跨需求查看可传 `"all"`。

调用 `doc_create`，标题传 `title`，Markdown 正文直接传 `body`；不需要临时文件或命令行转义。先用 `dry_run: true` 检查分块，再创建。正文按 `#`、`##`、`###` 划分独立 block，更深标题留在所属块内；一节讲一件可单独评论的事。

需求文档传真实 `requirement_id` 和 `kind`（`general`、`rfc`、`spec`、`plan`、`task`），项目由需求推导。独立文档显式传 `project_id`；省略会进入默认收容项目，不等于当前讨论的项目。创建及批注署名为调用者。

`doc_classify` 只调整类型或需求归属，不修改正文、不产生正文修订。不要用它绕过审阅。

## 修改前读取依据

1. `doc_annotations` 传 `confirmed: false`，再用 `doc_annotation` 读相关批注及全部追评。open 只表示未确认，不意味着已决定照做。
2. `doc_backlinks` 检查谁引用了这篇文档。判断引用文字是否会因本次修改而失实；需要牵动其他文档时先说明影响，请用户决定范围。
3. `doc_show` 读取正文和 `base_revision_id`。需要定位单块时传 `with_block_ids: true`。

## 修改或提案

- **Draft**：用 `doc_publish_draft`，传读到的 `base_revision_id`、可选的 `title`、`block_ops` 和 `change_summary`。返回 `stale_document` 时读取 `current_revision_id`，自己重做改动，不只换 ID 重放。
- **Formal**：先用 `doc_working_copy` 读自己的完整工作稿和 `version`，再用 `doc_save_working_copy` 以相同基版和工作稿版本保存。操作支持 `update`、`delete`、`insert_after`、`move_after`。没有持久稿时版本为 0。工作稿不会进入正式修订历史。
- **审阅**：用 `doc_working_changes` 看实时差异和冲突 ID；`doc_proposal` 读单条，`doc_pin_proposal` 在分享引用前固定该条及其 UUID。已固定的快照不会随工作稿变化。失效的未固定 UUID 要刷新；不得替人勾选、发版或确认批注。
- **历史**：`doc_revisions` 列出已发布版本；用 `doc_revision` 读取本版和 `parent_id` 对比。旧提案及引用保留可读。

## 批注与引用

- `doc_annotate` 批注正文时传实际阅读的 `revision_id`，可选 `block_id` 和 UTF-8 字节选区。批注某条 diff 时改传 `proposal_id`，可选 `side: before|after` 和选区；开线程会一起固定该条提案。
- `doc_annotation_reply` 在指定批注下回复，每次一条。回复不改正文，也不关闭批注。用户要求回复时把结论写在线程里，不只写在聊天中。
- 引用使用 Markdown 链接及真实 `rinto://` 地址。`search` 返回的 `uri` 可原样复制；类型一次选一种。需求不在语义搜索类型内，使用 `requirement_list` 和 `requirement_show` 获取真实 ID。
- 地址形状为 `rinto://document/{id}`、`rinto://block/{id}`、`rinto://task/{id}`、`rinto://requirement/{id}`；项目使用 `rinto://project/{slug}`。不编造 ID、不写嵌套路径。新建内容可能尚未入搜索索引，使用创建返回值。

写入失败时报告原始业务错误，不自动重试或换工具绕过约束。结果不明确时先读取状态，避免重复创建。拿不准归属或审阅决定时询问，不把猜测写成决定。
