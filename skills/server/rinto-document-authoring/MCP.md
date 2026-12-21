> 历史指南（RINTO-222）：原 `guide` 入口已退役，本文不作为当前 MCP 操作指引。

# 在 MCP 中写文档

发版规则由 `status` 决定，与 `kind` 或需求归属无关。获授权的调用者可直接发版 draft；formal 的修改保存到自己的工作稿，只有安装所有者可明确选择改动并发版。发版不等于采纳，也不会同步任务。

## 确定范围与身份

- 用 `requirement_list`、`requirement_show` 找需求及关联文档。已有同范围文档先读再改，不另建“修订版”。
- 身份来自 MCP 连接的 token，不要求用户提供凭据或自行传入作者 ID。需要查找人员时用 `actor_list`，即使只有一个 actor，也使用返回的真实记录。

## 新建文档

先读取已有文档列表。`document-list` 默认只列无需求归属的文档；查需求文档须传 `requirement_id`，跨需求查看可传 `"all"`。

调用 `document-create`，标题传 `title`，Markdown 正文直接传 `body`；不需要临时文件或命令行转义。先用 `dry_run: true` 检查分块，再创建。正文按 `#`、`##`、`###` 划分独立 block，更深标题留在所属块内；一节讲一件可单独评论的事。

需求文档传真实 `requirement_id` 和 `kind`（`general`、`rfc`、`spec`、`plan`、`task`）；独立文档不传 `requirement_id`。创建及批注署名为调用者。

`document-classify` 只调整类型或需求归属，不修改正文、不产生正文修订。已有文档变更归属须带实读 `scope`、`scope_binding_id`、`expected_requirement_id`、`base_revision_id`、`expected_mode`；需求来源另带 `expected_status`。未关联旧格式文档保全只读，不能用无前件的 `document-classify` 挂接；不要用它绕过审阅。

## 修改前读取依据

1. `document-list_annotations` 传 `confirmed: false`，再用 `document-get_annotation` 读相关批注及全部追评。open 只表示未确认，不意味着已决定照做。
2. `document-list_backlinks` 检查谁引用了这篇文档。判断引用文字是否会因本次修改而失实；需要牵动其他文档时先说明影响，请用户决定范围。
3. `document-show` 读取元信息、版本与当前工作稿摘要；`document-get_content` 默认读最新已发版正文，返回 `revision_id` 和稳定 block ID。需要在 Markdown 内看块标签时传 `with_block_ids: true`。

## 更新正文

用 `document-get_content` 实读 `scope`、`scope_binding_id`、当前发布头及 `publish_mode`。更新时原样提交范围、绑定和所读的 `base_revision_id`；需求另传实读关联值 `expected_requirement_id`。缺失与显式 null 不同，旧无前件报文会拒绝，不可用当前值猜旧稿归属。

- **direct**：独立文档必须显式 `intent=publish_now, expected_mode=direct`；需求且实际为 Draft 也可用该组合。写标题和/或正文操作，绝不发送任何稿键（包括 null、0、空数组）。成功返回 published 或 unchanged。
- **manual**：用 `working_copy:true, actor_id:"me"` 实读本人稿；明确 `intent=proposal_only, expected_mode=manual`。blocks_v2 首稿同时提交 `working_copy_id:null` 与 `working_copy_version:0`，续稿使用真实 ID 和版本；旧需求格式仅使用原稿版。成功只存稿，不改变已发布版。
- **处理本人冲突**：独立锁定篇只从 `actor_id:"me"` 的当前稿中取明确的 `resolve_pending_ids`。可以只处理条目而不改正文；成功返回 `saved_by_author` 的 `pending_resolutions` 逐项摘要，不是合并发布，不解锁。无完整逐项回执时保留输入，请有权人端核该篇处理记录，不把条目消失当作本次成功，也不重发。不要提交他人草稿或未绑定的他人附件；合并/舍弃与处理历史没有 MCP 工具。
- **正文操作**：update/delete/insert_after/move_after。blocks_v2 新块使用请求内唯一 `client_ref`，不得自报 `block_id`；引用本批较早插入的前驱使用 `after_client_ref`，不能同时填 `after_block_id`。保留服务器回传的真实块 ID，不自行映射。
- **拒绝或超时**：保留输入，回读归属、发布头、本人稿后重新决定；不切换意图、不盲重放、不自动删除稿字段再发布。
- **审阅**：读全部工作稿用 `working_copy: true`；按 actor 筛另传其 UUID。用 `document-list_proposals` 看净差异和冲突 ID，`document-get_proposal` 看单条。失效的临时 UUID 需要刷新。不要替所有者选中、发版或确认批注。
- **历史**：`document-show` 返回版本索引；单独获授 `document-list_revisions` 时也可只查发布版目录。用 `document-get_content` 带 `revision_id` 读取指定版及其父版。

## 批注与引用

- `document-create_annotation` 批注正文时传实际阅读的 `revision_id`，可选 `block_id` 和 UTF-8 字节选区。批注某条 diff 时改传 `proposal_id`，可选 `side: before|after` 和选区；开线程或在正文、回复、PMO 聊天中引用会自动固定该条提案。仅复制到外部位置前显式调用 `document-pin_proposal`，附实读 `scope`、`scope_binding_id`、`base_revision_id`，需求篇再附 `expected_requirement_id`。
- `document-reply_annotation` 在指定批注下回复，每次一条。回复不改正文，也不关闭批注。用户要求回复时把结论写在线程里，不只写在聊天中。
- 引用使用 Markdown 链接及真实 `rinto://` 地址。`search` 返回的 `uri` 可原样复制；类型一次选一种。需求不在语义搜索类型内，使用 `requirement_list` 和 `requirement_show` 获取真实 ID。
- 地址形状为 `rinto://document/{id}`、`rinto://block/{id}`、`rinto://task/{id}`、`rinto://requirement/{id}`。不编造 ID、不写嵌套路径。新建内容可能尚未入搜索索引，使用创建返回值。

写入失败时报告原始业务错误，不自动重试或换工具绕过约束。结果不明确时先读取状态，避免重复创建。拿不准归属或审阅决定时询问，不把猜测写成决定。
