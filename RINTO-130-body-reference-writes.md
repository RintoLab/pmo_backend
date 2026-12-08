# RINTO-130 — 正文引用写入清单

> 历史实施记录。下表的旧 MCP 工具名不是现行调用入口；见[当前发布与退役对账](deploy/mcp-publication.md)。

以 RINTO-130 及 RINTO-127 v1.0（浏览器入口修订至 v1.1）为依据。后端在共享业务入口规范化正文；下面的 REST 入口也供 UI 使用。新增的是**写入位置**，不是可引用的资源类型。地址归属、六类目标与不丢失定位的判定沿用 `RintoPMO.References.Web`；不迁移已有正文。

| 资源 | 正文字段 | 写入入口 | 覆盖用例 |
| --- | --- | --- | --- |
| 正式文档及修订 | `markdown`、块操作的 `content`、`change_summary` | `Documents.create_document`、`create_revision`、`preview_blocks` | `References.WebTest`：新建/修订/预览、标题提示、精确块定位 |
| 正式文档提案 | 全文或块的 `content`、`change_summary`、拒绝理由 | `Documents.propose_document`、`propose_block`、`propose_title`（只规范说明）、`reject_proposal`、`commit_proposals` / 批量发布 | `References.WebTest`：全文/块与预览、修订同口径；等价正文无差异，提案说明及拒绝理由 |
| Fact 候选修订 | `statement`、`evidence` | MCP `fact_register`、`fact_propose_correction` → `Knowledge.Facts` | `BodyReferenceWritesTest`：登记与修订读回、确认不改正文、等价内容不重复提案 |
| Habit | `body` | MCP `habit_register`、`habit_update` → `Knowledge.Habits` | `BodyReferenceWritesTest`：新建、实际更新、等价更新不递增版本、原始 `reference` 不变 |
| Skill | `body` | MCP `skill_submit`、`skill_update` → `Knowledge.Skills` | `BodyReferenceWritesTest`：提交、更新、以规范正文计算 artifact identity |
| 草稿本 | `description` | REST `worksets`、MCP `workset_create` / `workset_update` → `Reviews`（含旧 `reviews` 入口） | `BodyReferenceWritesTest`：跨渠道创建/更新与读回 |
| 草稿本文档 | `markdown`（当前正文和新版本快照） | REST `worksets/:id/documents`、MCP `workset_document_create` / `workset_document_update` → `Reviews`（含旧 `reviews` 入口） | `BodyReferenceWritesTest`：两种入口的新建、更新、读回 v1／v2；原有测试覆盖过期版本拒绝 |
| 需求 | `description` | REST `requirements`、MCP `requirement_create` / `requirement_update` → `Requirements` | `BodyReferenceWritesTest`：两种入口的新建、更新、读回 |
| 批注、回复 | `content`（MCP 参数名 `body`） | REST 批注/回复的新建和编辑，MCP `doc_annotate` / `doc_annotation_reply` → `Annotations` | `BodyReferenceWritesTest`：新建、编辑、读回；原始选区保持原样 |
| 任务（仍有写入入口的基线） | `description` | `Tasks.create_task`、`update_task`、文档批量同步/分解入库 | `TaskDocumentSyncTest`：同步写入及同修订等价重试、后续修订、手动编辑 |
| 项目、操作者（仍有写入入口的基线） | 作者提供的 `description` | `Projects.create_project` / `update_project`、`Actors.create_actor` / `update_actor` | `References.WebTest`：新建和编辑；头像 URL 保留原样 |
| 自定义提示快捷方式 | `prompt` | `PromptShortcuts.create_shortcut` / `update_shortcut` | `References.WebTest`：新建和编辑；部署预设及其复位快照不是用户正文 |

显式 Markdown 链接保留作者标签和标题。裸粘贴和尖括号自动链接没有作者标签：统一保存为 `[rinto://…](rinto://…)`，以规范 URI 作为默认标签，不把会变动的资源标题写进正文。稳定地址、地址栏地址的等价粘贴得到相同正文；共享文档渲染器仍可用资源标题展示默认标签。共享引用定义不修改，正文链接的使用处转换成行内链接；代码、图片本身和未识别 URL 不改。原有权限、并发校验、确认及链接校验/索引策略均保留，未给其他资源新增 Guard 或反链约束。知识注册的请求指纹仍使用原始请求，内容比较则用规范正文。

不规范化标题、标签、ID、机器元数据、选区/块原文快照、同步接收的外部记录、Habit `reference`、Webhook URL/投递报文、附件链接字段、原型源码（包括草稿中用于原型的 HTML 围栏）。`References.WebTest` 和 `BodyReferenceWritesTest` 覆盖混入外站、不能表达的页面定位、代码、图片及共享定义的输入。
