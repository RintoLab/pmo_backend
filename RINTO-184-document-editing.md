## RINTO-184：文档编辑、审阅与发版接口

设计基线：RINTO-183 与 RINTO-169 最终讨论（按状态而非 `kind`）。REST 以下路径相对 `/api/v1/documents/{document_id}`；使用现有安装所有者 Bearer token。MCP 使用绑定 actor 的凭据，按工具授予 `tool:<name>` 能力；新工具不自动加入已有凭据。没有 MCP formal 发布工具。`applied` 和已归档文档不能写入新正文；历史修订和固定引用继续可读。

### Draft 直接写入

`POST /revisions`（MCP `doc_publish_draft`）示例，`BASE` 和 `BLOCK` 代表实际 UUID：

```json
{"base_revision_id":"BASE","block_ops":[{"op":"update","block_id":"BLOCK","content":"保留 30 天"}],"change_summary":"明确保留期"}
```

REST `201` 返回 `data.id`、`data.parent_id`、`data.blocks` 等修订字段。示例冲突（`409`）：

```json
{"error":"stale_document","message":"Read the current revision and rebase your changes before retrying.","details":{"current_revision_id":"NEW_BASE"}}
```

应读取 `NEW_BASE`、重做改动、再提交；不能只换基版 UUID 重放旧编辑。`GET /revisions`、`GET /revisions/{revision_id}`（MCP `doc_revisions`、`doc_revision`）支持分别取得当前版和 `parent_id` 的正文，按稳定 `block_id` 对比。

### Formal 工作稿与独立勾选

1. `GET /working-copy`（`doc_working_copy`）读本人的 `data.{id,actor_id,base_revision_id,version,title,blocks,pending}`。尚未保存时 `id:null`、`version:0`，`blocks` 来自当前正式版。块按数组顺序排列。
2. `PUT /working-copy`（`doc_save_working_copy`）发送 `{"base_revision_id":"BASE","version":0,"block_ops":[{"op":"update","block_id":"BLOCK","content":"保留 60 天"}]}`。可同时传 `title`。操作支持 `update/delete/move_after/insert_after`，后两项的 `after_block_id:null` 表示开头。插入默认分配块 ID，后续用响应中的 ID；要在同次操作中引用新增块，可以自行提供 UUID。支持把整个工作稿作为一次编辑提交：把从现有工作稿到目标稿的编辑转换为同一组 `block_ops`。
3. `GET /working-changes`（`doc_working_changes`）返回 `data[]` 和 `meta.current_revision_id`。每条包含 `id`、`actor_id`、`base_revision_id`、`block_id`、`operation`、`before`、`after`、`conflicting_proposal_ids`。插入和移动有目标锚点 `after_block_id`，移动还有原锚点 `before_after_block_id`。标题的 `block_id` 为 `null`；插入/删除有一侧文本为 `null`。定位、取同基版上下文、生成段内 diff 均无需切换到作者全文。请求不代表勾选。
4. `POST /working-changes/commit` 仅安装所有者可调用。发送 `{"base_revision_id":"BASE","proposal_ids":["UUID_A","UUID_B"]}`，可选 `confirm_annotation_ids` 和 `change_summary`。`201` 的 `data` 是新修订，`meta.accepted_proposal_ids` 列出实际确认的 ID。不传或传空列表不会自动选任何项。未选改动仍在原作者后继稿；已经进入正文的相同结果不再出提案。待定位项保存在后继稿 `pending`，包含原基版、定位与前后内容。作者在编辑后可用 `resolve_pending_ids` 明确清除已经处理的项。

同一基版上稿本版本落后时返回 `409 working_copy_conflict` 和 `details.current_version`、`details.working_copy_id`。发版时若所选内容已变或临时 UUID 已过期，返回 `409 proposal_expired` 和 `details.proposal_id`；若正式基版本身变了，返回 `409 stale_document` 和 `details.current_revision_id`。这三种情况都应刷新再选择，不自动重试。冲突组合或缺少定位依赖返回 `422`，不会只发布部分选择。

### 引用和批注

- `POST /working-changes/{proposal_id}/pin`（`doc_pin_proposal`）保留原 UUID，返回 `data.uri`（`rinto://proposal/UUID`）、`captured_at`、`before`、`after` 等。创建永久链接前先固定；固定只保存单条 diff。`GET /working-changes/{proposal_id}` 返回原始 diff 或 `409 proposal_expired`；缓存失效后仍能打开已固定的 UUID。原 `/proposals/{id}` 和 `doc_proposal` 也能读取快照、保留老记录格式和链接。
- `POST /annotations`（`doc_annotate`，MCP 把 `content` 写成 `body`）：正文批注 `{"revision_id":"BASE","block_id":"BLOCK","content":"依据是什么？","selection":{"start":0,"end":6}}`。省略 `block_id` 和 `selection` 是整版批注。提案讨论用 `{"proposal_id":"UUID","side":"after","content":"为什么改成 60 天？","selection":{"start":0,"end":6}}`，与 pin 同事务。没有选区可省略 `selection`；讨论整个 diff 可省略 `side`。选区是对应 Markdown 源文的 UTF-8 **字节**半开区间，不能截断字符。服务端从不可变正文或快照提取 `selected_text`，编辑留言不会移动锚点。
- `GET /annotations` 是整篇讨论列表，`?block_id=BLOCK` 是同块讨论入口，均包含不同版本；以 `revision_id`、`proposal_id` 区分历史正文与不同提案，不能靠 `block_id` 把它们合成一个线程。详情和回复仍使用现有 ID 和端点。旧批注的 `revision_id` 可能为 `null`，保留其已有摘录，不推断历史版本。新客户端应总是显式传目标 revision/提案。需求文档、项目归属、文档种类和原查询过滤不变。

旧独立提案的创建/发布接口仍适用于 draft 兼容调用，不用于 formal。更新文档不自动采纳、同步任务或开始部署。
