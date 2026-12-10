# RINTO-147 · MCP Skill 修订

依据：RINTO-147 描述修订 4、获批方案评论 `01a24ec0-2159-72cf-b56c-b9ad8865961f`。

| MCP 能力 | 显式授权键 | 行为 |
|---|---|---|
| `skill-create` | `tool:skill-create` | 必传 `name`、`summary`、`body`，可传 `sources`（默认空数组）；成功返回稳定 `id`、本版 `revision_id` 与 `content_seq`。不传 `skill_id` 和 `base_revision_id` 新建，允许同名甚至同正文。改版必须同时传两者，旧基准返回 `skill_revision_conflict` 和当前修订 ID。 |
| `skill-show` | `tool:skill-show` | 传稳定 `id`；默认返回当前正文、标签、来源；`include_revisions: true` 另列已保存的各版正文与各版来源，新到旧。 |
| `skill-export` | `tool:skill-export` | 只读导出一个 Skill 当前版的 `SKILL.md`，或含同样内容的 ZIP。详见下节。 |
| `skill-list` | `tool:skill-list` | 每条 Skill 只投影当前版 ID、序号、名称和摘要，不读出正文。可传非空 `label_ids`，重复 ID 按一个算；`label_match` 默认 `all`，也可选 `any`。 |
| `skill-bind_label` / `skill-unbind_label` | `tool:skill-bind_label` / `tool:skill-unbind_label` | 传稳定 `id` 和 `label_id`。只改现有标签绑定，重复调用成功，不产生新修订。 |
| Prompt `skill-prepare` | `prompt:prepare_skill` | `sources` 是 MCP 字符串参数，内容为非空 JSON 引用数组。只返回起草消息，不查库、不保存、不打标；无法核对指定修订须标明缺失，不用最新版代替。 |

写入来源格式为 `{"source_id":"<条目 UUID>","source_revision_id":"<修订 UUID>"}`。详情从条目读取 `type`（`fact` 或 `habit`）；不会返回来源正文。来源修订必须属于该条目；错误时不保留 Skill、修订、来源或当前指针的部分更新。指针在 Skill 行锁下检查、更新。写入沿用旧创建入口的身份条件（已授权且有效的 Multica agent）。新建和改版均直接生效，不发送审批卡。名称、摘要、正文使用非空 UTF-8，分别最多 512、2048、8192 字节。

Prompt 授权通过现有凭据目录/API 单独签发；没有工具或来源读取的附带权限。旧 Skill/Habit 下划线工具已移除；Habit review Prompt 继续隐藏，不映射旧授权。现行连字符 `habit-*` 工具另见 [RINTO-221](mcp-publication.md#rinto-221-习惯修订)。可持独立模板授权通过历史 URI 核对指定来源修订；没有模板授权时可使用仍有效的相应 show 工具授权。其余已发布能力及授权不变。

## RINTO-243 导出 SKILL.md

传稳定 Skill UUID `{"id":"<skill UUID>"}`，不是名称或修订 UUID。可传 `"format":"markdown"`（默认）或 `"format":"archive"`。成功结果均带 `id`、实际读取的 `revision_id` 和 `format`：

- `markdown`：`filename: "SKILL.md"` 和 Markdown 字符串 `content`。
- `archive`：`filename: "skill.zip"` 和 ZIP 的 `content_base64`；解码落盘即可交给导入器。ZIP 字节固定，根目录仅一份 `SKILL.md`，与 Markdown 格式的内容相同。

YAML 的 `name`、`description` 分别来自 Skill 的 `name`、`summary`。仅作必要的 YAML 引号与转义；旧记录的空摘要以 YAML `null` 表示。生成头部后直接拼接原正文，保留 CRLF、文件尾及正文自带的 frontmatter。不改名、不截断或告警；不满足目标导入器限制的数据需由调用方处理。导出不含标签、来源或附件，也不写入 PMO 或目标环境。

参数缺失、类型/格式不符或 UUID 非法返回工具错误 `validation_error`；没有对应的生效修订返回 `not_found`；序列化结果超出 MCP 预算返回 `knowledge_result_too_large`，不返回部分内容。导出授权独立于 `skill-show` 与模板授权。

## 数据迁移

`20261207043407_add_skill_revisions.exs` 只把已审批旧 Skill **仍保存的正文**复制为当前修订。仅为新修订生成 UUIDv7；已有 Skill ID、来源条目 ID、来源修订 ID、原代次及既有标签不变。旧系统没有摘要，迁移后显示 `null`；不从正文猜摘要，也不造遗失的旧版。旧 Habit 来源只有在原代次恰好对应仍可核实的已确认修订时才建立新关联；不匹配的声明原样留在旧表，不拿最新修订补齐。旧待审行和历史收据保留，不进入新 MCP 列表，也不因迁移转正。旧 Habit 覆盖是旧业务语义，版本来源引用不代表覆盖确认。旧管理读接口仍可查看旧记录并投影有效的当前正文。

验证迁移时，在空的隔离数据库迁至 `20261206143648`，执行 `test_support/skill_revisions_migration.before.sql`；再迁至最新并执行 `test_support/skill_revisions_migration.after.sql`（`psql -v ON_ERROR_STOP=1`）。迁移拒绝直接降级以免丢失版本：需隐藏能力时撤回发布条目，不丢弃修订数据。无部署批准，不运行真实库迁移。
