# 在 MCP 中写文档

你写，人审。用户要求整理文档时产出完整草稿；已有文档的修改通过提案交给人审阅，不直接发布、选用提案或确认批注。工具成功只说明创建或提案成功，不代表内容已获采纳。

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

## 提出修改

`doc_propose` 使用文档 ID 和刚才实际阅读的 `base_revision_id` 提交独立候选。待审提案不会因下一次提交被自动替换；按文档和提案 ID 进行人工审阅。不能临提交时仅查新 revision 来替换旧值。传 `agent_id` 为你自己的 Multica agent ID，可用 `actor_list` 查已同步且可用（`source: multica`、`enabled: true`）的记录；无法确认时不要猜测或冒用别人的 ID。

每次只选一种输入：

- `body`：整篇 Markdown，适合增加、删除、移动、拆分、合并章节。
- `body` 加 `block_id`：只改一块，正文只传该块的新内容。
- `title`：只改标题；与正文修改分两次调用。

可用 `change_summary` 告诉审阅者修改了什么。整篇输入会拆成多条独立提案，不存在一个代表整次重写的总提案。未改内容保持原样；不要为局部反馈顺手全文润色。

提案 ID 指向固定修改。再次提案不会撤回其他候选；修改前重读正式正文。

用 `doc_proposals` 查看文档的待处理提案，用 `doc_proposal` 读具体修改，`doc_contentions` 看两两争用。争用不是失败，不反复提交争抢；向用户说明并等待选择，用户要求融合时再提新版本。

正文后来变化时，服务端会重新判断提案是否仍能应用；不自行发布、rebase 或替人确认。报告“已提修改，待审阅”，不是“已修改正式正文”。

## 批注与引用

- `doc_annotate` 留定点意见；`block_id` 必须来自实际读取。无效块 ID 会使批注变成 unanchored，检查返回结果。
- `doc_annotation_reply` 在指定批注下回复，每次一条。回复不改正文，也不关闭批注。用户要求回复时把结论写在线程里，不只写在聊天中。
- 引用使用 Markdown 链接及真实 `rinto://` 地址。`search` 返回的 `uri` 可原样复制；类型一次选一种。需求不在语义搜索类型内，使用 `requirement_list` 和 `requirement_show` 获取真实 ID。
- 地址形状为 `rinto://document/{id}`、`rinto://block/{id}`、`rinto://task/{id}`、`rinto://requirement/{id}`；项目使用 `rinto://project/{slug}`。不编造 ID、不写嵌套路径。新建内容可能尚未入搜索索引，使用创建返回值。

写入失败时报告原始业务错误，不自动重试或换工具绕过约束。结果不明确时先读取状态，避免重复创建。拿不准归属或审阅决定时询问，不把猜测写成决定。
