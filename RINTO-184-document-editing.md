## RINTO-184：文档内容、工作稿、提案与批注

设计基线：RINTO-183、RINTO-169，以及 RINTO-184 定稿 `01a24a5f-fb89-7af4-bf5c-0fd1f8aed439` 和命名修正 `01a24a65-eeb2-76b7-bda2-af50ccfefae9`。REST 路径相对 `/api/v1/documents/{document_id}`，使用现有安装所有者 Bearer token。MCP 走真实 `/mcp`，每项须有新的同名 `tool:<name>` grant；不迁移或扩张既有凭据，不提供旧名别名或 formal 发布工具。

### 读取与更新

`document-show` 只返回文档元信息、`current_revision_id`、`revisions[]`（含 `parent_id`）和 `working_copies[]`（`actor_id`、`version`、`pending_count`、`updated_at`），不返回正文。前端可继续用 `GET /revisions` 查版本索引。

`GET /content` 或 `document-get_content`：

| 选择 | 返回 |
| --- | --- |
| 默认 | 已发布最新版，含 `document_id`、`status`、`current_revision_id`、`revision_id`、`parent_id`、`title`、`blocks`、`markdown` |
| `revision_id=UUID` | 指定历史版本，可另外读取其 `parent_id` 对比 |
| `working_copy=true` | `working_copies[]`：当前基版各 actor 的工作稿，含 `base_revision_id`、`version`、`title`、`blocks`、`pending` |
| `working_copy=true&actor_id=UUID` / `actor_id=me` | 筛单个 actor；`me` 尚无稿时返回以当前正文为基础的 `id:null, version:0`。draft 的工作稿列表为空（`me` 可读初始编辑态） |

历史版和工作稿参数互斥。`with_block_ids=true` 在 `markdown` 中加块标签；编辑从结构化 `blocks[].block_id` 取真实 ID。REST 使用 `data` 外壳，MCP 直接返回负载。批注与预览不要用最新基版覆盖历史版本的锚点。

统一更新为 `PUT /content` 或 `document-update_content`，例如（`BASE`、`BLOCK` 为实际 UUID）：

```json
{"base_revision_id":"BASE","working_copy_version":0,"title":"保留期规则","block_ops":[{"op":"update","block_id":"BLOCK","content":"保留 60 天"}]}
```

标题、正文操作至少传一项，未传的部分不变。

- draft：锁内校验基版直接发版，REST `201`，`data` 形如 `{"outcome":"published","revision":{"id":"NEW","parent_id":"BASE","title":"保留期规则","blocks":[...]}}`。基版相同的两次并发写最多成功一次。
- formal：锁内校验基版和工作稿版本，REST `200`，`data` 形如 `{"outcome":"working_copy_saved","working_copy":{"id":"COPY","base_revision_id":"BASE","version":1,"title":"保留期规则","blocks":[...],"pending":[]}}`。首稿的 `working_copy_version` 可省（默认 0）；后续须传实际所读的 `version`。写入只使用调用者身份，不能指定其他 actor；修改不自动发版。
- `applied`、归档：`409 document_read_only`。历史读不受影响。

块操作为 `update/delete/move_after/insert_after`，移动及插入的 `after_block_id:null` 表示开头。插入可提供 UUID 供同一请求后续操作使用，否则由服务端分配。`change_summary` 用于 draft 发版。`document-classify` 只更新 `kind`、`requirement_id`，没有 `document-update`；正文和标题都只走内容接口。

### 提案与发布

`GET /proposals` 或 `document-list_proposals` 计算净差异（可按 `actor_id` 筛）。REST 返回 `data[]`、`meta.current_revision_id`；draft 的 `data` 为 `[]`。条目有 `id`、`actor_id`、`base_revision_id`、`block_id`、`operation`、`before`、`after`、`conflicting_proposal_ids`。标题 `operation:"title"`，`block_id:null`；移动/插入含定位锚点 `after_block_id`，移动含原锚点 `before_after_block_id`。插入、删除有一侧文本为空。预览和勾选发布相互独立。

只有安装所有者可以 `POST /commit`，传 `{"base_revision_id":"BASE","proposal_ids":["ID_TITLE"]}`；可选 `confirm_annotation_ids` 和 `change_summary`。`201` 的 `data` 是新 revision，`meta.accepted_proposal_ids` 回显实际发布的 ID。只选标题则段落留在后继稿；无默认勾选。未选意图基于新版延续；无法定位的改动保存在 `pending`，处理后可在内容更新中传 `resolve_pending_ids`（若没有其他 edits，带 `block_ops: []`）。`POST /api/v1/commits` 支持多个 formal 文档原子发布。发布不自动采纳或同步任务。

| 失败 | REST 错误与处理 |
| --- | --- |
| 基版过期 | `409 stale_document`，`details.current_revision_id` 指向新基版。重读并重做编辑，不只换 UUID 重放。 |
| 工作稿版本过期 | `409 working_copy_conflict`，`details.current_version` 和 `working_copy_id`。读回再改。 |
| 选择变化、UUID 过期 | `409 proposal_expired`，`details.proposal_id`。刷新审阅，再明确选择。 |
| draft 走人工发布 | `409 proposal_publication_requires_formal`；编辑 draft 应用 `PUT /content`。 |
| 两条不同结果冲突或定位依赖不满足 | `422 conflicting_selection` / `unresolved_dependency`。整次不发，修正选择后再提交。 |

### 固定和批注

- `GET /proposals/{proposal_id}` / `document-get_proposal` 先看缓存，能读临时提案，也能从库读固定快照。两处皆无返回 `409 proposal_expired`，不重用 UUID。`POST /proposals/{proposal_id}/pin` / `document-pin_proposal` 用于**复制到 PMO 外部前**显式固定，返回原 UUID、`uri: rinto://proposal/UUID`、`captured_at` 与前后内容，可幂等重试。
- 文档正文、批注正文和回复中的提案链接在写入事务内自动固定；PMO 聊天展开 `refs` 后在转发前固定。不使用缓存未命中的地址替代原差异。已固定链接在缓存重启或驱逐后仍可读。迁移删除已退役的 `block_proposals` 状态表；新的引用和发布证据只使用 `document_change_snapshots`，不保存审批状态。
- `POST /annotations`（`document-create_annotation`，MCP 用 `body` 而不是 `content`）：正文示例 `{"revision_id":"BASE","block_id":"BLOCK","content":"依据是什么？","selection":{"start":0,"end":6}}`；省略 `block_id` 和 `selection` 是整版批注。提案讨论改用 `{"proposal_id":"UUID","side":"after","content":"为何改成 60 天？","selection":{"start":0,"end":6}}`，首条与 pin 同事务。`selection` 是 UTF-8 字节半开区间。讨论整个提案可省略 `side` 和选区。
- `GET /annotations?block_id=BLOCK` 可定位该段讨论；无筛选为整篇。按 `revision_id`、`proposal_id` 区分不同版本，不能只按块合并线程。追评仍走 `POST /annotations/{id}/replies`。历史的无版本批注保留已有摘录，不推断它属于哪版。

### 完整 MCP 工具清单

| 能力 | 工具 |
| --- | --- |
| 文档与元信息 | `document-list`、`document-show`、`document-create`、`document-classify` |
| 正文 | `document-get_content`、`document-update_content` |
| 提案和引用 | `document-list_proposals`、`document-get_proposal`、`document-pin_proposal`、`document-list_backlinks` |
| 批注 | `document-list_annotations`、`document-get_annotation`、`document-create_annotation`、`document-reply_annotation` |
