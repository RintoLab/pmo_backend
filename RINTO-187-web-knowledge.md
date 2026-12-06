# RINTO-187 · Web 修订审批与资源探索

基线：RINTO-166 的 `RINTO-166-decisions-v2.md`（替换 v1 的 Habit 字段和探索规则）、`knowledge-four-views-v2.html`，后端 `746bd6d`。以下路径均以 `/api/v1` 为前缀，使用已有 Web Bearer token。

## 精确审阅

| 操作 | Fact（不变） | Habit |
|---|---|---|
| 指定版本读取 | `GET /facts/:id/revisions/:rid/approval` | `GET /habits/:id/revisions/:rid/approval` |
| 确认 | `POST /facts/:id/confirm`，JSON 含 `revision_id` 和 `expected_current_revision_id` | `POST /habits/:id/revisions/:rid/confirm`，JSON 只含 `expected_current_revision_id` |
| 拒绝 | `POST /facts/:id/reject`，JSON 含 `revision_id` | `POST /habits/:id/revisions/:rid/reject`，无请求体（也接受 `{}`） |

以 `GET /habits/:id/revisions/:rid/approval` 为例（UUID 简写，省略审计字段）：

```json
{
  "habit_id": "…",
  "revision_id": "…候选…",
  "base_revision_id": "…前一版…",
  "current_revision_id": "…正式版…",
  "pending_revision_id": "…候选…",
  "status": "pending",
  "classification": "current_pending",
  "reviewable": true,
  "body": "先写用户能感知的变化。",
  "content_seq": 2,
  "subject": "",
  "applies_to": "桌面端",
  "evidence": "发布说明约定",
  "archived_at": null,
  "snapshot_backfilled": false
}
```

前一版用 `base_revision_id` 再读，不能从相邻列表项推算。Habit 的 `body` 是该修订的 `statement`；`subject/applies_to/evidence` 都来自该修订。`GET /knowledge-library?tab=habit&id=:id` 在 `detail` 提供两指针、`revisions` 与记录级 `reference`，没有逐版 `reference`。

确认示例：`POST /habits/:id/revisions/:rid/confirm`，JSON `{"expected_current_revision_id": null}`（没有正式版时显式传 null；否则传读取的 UUID）。成功例如 `{"habit_id":"…","revision_id":"…","current_revision_id":"…","pending_revision_id":null,"status":"confirmed","content_seq":1,…}`。拒绝返回 `status: "rejected"`，保留正式指针。重放同一决定不重记时间；确认重放为 `already_confirmed`。

`409 habit_revision_conflict` / `fact_revision_conflict` 形如：

```json
{
  "error": "habit_revision_conflict",
  "message": "The habit no longer has the expected current revision.",
  "details": {
    "revision_id": "…原目标…",
    "current_revision_id": "…现在的正式版…",
    "pending_revision_id": "…新候选…",
    "classification": "superseded"
  }
}
```

归档时新决定返回 `409 habit_archived` / `fact_archived`；无法匹配记录及修订返回 `404`。冲突后重读，不能改用新候选 ID 自动重试。旧 `POST /habits/:id/confirm`（`expected_content_seq`）及飞书卡片不变。

## 资源探索

`POST /facts/:id/exploration-requests` 或 `POST /habits/:id/exploration-requests`：

```json
{
  "request_id": "7eb8bb6b-04ba-477b-b847-ae6c2f4dfcd3",
  "target_actor_id": "bcea1737-9b69-46ce-b0a2-a366178c0ce2",
  "guidance": "请探索这条记录的最新提案和已确认内容。"
}
```

- 通过现有 `GET /actors` 取 `data`，选择 `source === "multica" && enabled`。Multica Actor 在目录中归档即停用，写入事务重新校验。Actor ID 即同步自 Multica 的 ID，不是发起人。
- 草拟默认指导时让 Actor 经 PMO MCP 读取最新提案及已确认内容。从历史页打开也不要附上当前所看修订，只有用户明确填写的文字才原样传递。取消不发请求。
- 每次确认生成一个请求 ID（非空，最多 128 UTF-8 字节）；超时按相同参数和 ID 重试。指导必填且最多 8192 UTF-8 字节，验证不改变原文。不接受修订 UUID、指针或正文等额外字段。
- `200 {"receipt_id":"…","status":"submitted"}` 仅表示通知已持久化并排队。相同资源、请求 ID、Actor、指导重放返回同一回执，不再发事件；同键更换 Actor 或指导返回 `409 request_id_conflict`。归档拒绝新请求；Actor 无效为 `422 ineligible_exploration_actor`，其他输入校验为 `422 validation_error`。
- Fact 事件为 `fact.resource_exploration_requested`，Habit 事件为 `habit.resource_exploration_requested`。现有通知规则可将事件发往 webhook 和/或飞书。webhook 获得下方结构化信封；飞书只发送含资源类型及 ID 的「探索请求已提交」卡片，不展示指导、Actor 或审批按钮，也不承担派发。未配置接收方不会自动发送。

```json
{
  "source": "pmo",
  "event_id": "…",
  "type": "habit.resource_exploration_requested",
  "payload": {
    "resource_id": "…",
    "target_actor_id": "…",
    "guidance": "请探索这条记录的最新提案和已确认内容。"
  }
}
```

这两个事件与旧 `fact.exploration_requested` / `POST /facts/:id/explorations` 分离，不创建 RINTO-155 探索记录、回传接口或任务状态。Agent 如需写入，用自己的 MCP 凭据和普通知识写入命令；本请求本身不改变任何修订。
