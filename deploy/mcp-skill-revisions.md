# RINTO-147 · MCP Skill 修订

依据：RINTO-147 描述修订 4、获批方案评论 `01a24ec0-2159-72cf-b56c-b9ad8865961f`。

| MCP 能力 | 显式授权键 | 行为 |
|---|---|---|
| `skill-create` | `tool:skill-create` | 必传 `name`、`summary`、`body`，可传 `sources`（默认空数组）和 `files`（见下）；成功返回稳定 `id`、本版 `revision_id` 与 `content_seq`。不传 `skill_id` 和 `base_revision_id` 新建，允许同名甚至同正文。改版必须同时传两者，旧基准返回 `skill_revision_conflict` 和当前修订 ID。 |
| `skill-show` | `tool:skill-show` | 传稳定 `id`；默认返回当前正文、标签、来源、`files`；`include_revisions: true` 另列各版正文、来源和 `files`，新到旧。 |
| `skill-export` | `tool:skill-export` | 只读导出一个 Skill 当前版的 `SKILL.md`，或含入口和同版配套文件的 ZIP。详见下节。 |
| `skill-list` | `tool:skill-list` | 每条 Skill 只投影当前版 ID、序号、名称和摘要，不读出正文。可传非空 `label_ids`，重复 ID 按一个算；`label_match` 默认 `all`，也可选 `any`。 |
| `skill-bind_label` / `skill-unbind_label` | `tool:skill-bind_label` / `tool:skill-unbind_label` | 传稳定 `id` 和 `label_id`。只改现有标签绑定，重复调用成功，不产生新修订。 |
| Prompt `skill-prepare` | `prompt:prepare_skill` | `sources` 是 MCP 字符串参数，内容为非空 JSON 引用数组。只返回起草消息，不查库、不保存、不打标；无法核对指定修订须标明缺失，不用最新版代替。 |

写入来源格式为 `{"source_id":"<条目 UUID>","source_revision_id":"<修订 UUID>"}`。详情从条目读取 `type`（`fact` 或 `habit`）；不会返回来源正文。来源修订必须属于该条目；错误时不保留 Skill、修订、来源或当前指针的部分更新。指针在 Skill 行锁下检查、更新。写入沿用旧创建入口的身份条件（已授权且有效的 Multica agent）。新建和改版均直接生效，不发送审批卡。名称、摘要、正文使用非空 UTF-8，名称、摘要分别最多 512、2048 字节；正文无应用层长度限制。

Prompt 授权通过现有凭据目录/API 单独签发；没有工具或来源读取的附带权限。旧 Skill/Habit 下划线工具已移除；Habit review Prompt 继续隐藏，不映射旧授权。现行连字符 `habit-*` 工具另见 [RINTO-221](mcp-publication.md#rinto-221-习惯修订)。可持独立模板授权通过历史 URI 核对指定来源修订；没有模板授权时可使用仍有效的相应 show 工具授权。其余已发布能力及授权不变。

## RINTO-270 配套文件

`skill-create` 新建示例（名称应另选未占用的测试名）：

```json
{
  "name": "example-bundle",
  "summary": "示例",
  "body": "参见 references/git-worktree.md 和 references/configuration.md。",
  "files": [
    {"path":"references/git-worktree.md","content":"# Worktree"},
    {"path":"references/configuration.md","content":"# Config"},
    {"path":"scripts/cleanup.sh","content":"# example only"}
  ]
}
```

改版在完整请求中加 `skill_id`（上次结果的 `id`）和 `base_revision_id`（上次的 `revision_id`）。`files` 是完整快照，不是增量：

| 输入 | 新建 | 改版 |
|---|---|---|
| 省略 | 空 | 在锁内继承已核对基版的全部文件，兼容旧客户端 |
| `[]` | 空 | 清空本版，历史不变 |
| 非空数组 | 保存全部 | 替换全部，未列出的文件不进入新版 |

- 每项仅含必填字符串 `path`、`content`。数组为 `null`、类型不符、缺键或多键是 JSON-RPC `invalid_params`。内容须 UTF-8、无 NUL，允许空串；不重写链接、换行或空白，不执行脚本。正文仍走原 URL 和引用处理。
- 相对路径 1–512 UTF-8 字节，以 `/` 分隔，每段 1–255 字节；禁绝对路径、盘符、反斜杠、控制字符、空段、首尾空白段、`.`、`..`。以 NFC → 小写 → NFC 比较，拒绝重复、文件与目录冲突、根 `SKILL.md` 及其子路径；`SKILL.md.bak/a` 合法。路径或内容违规返回工具错误 `422 validation_error` 和字段原因。
- 版本、来源、文件、指针、变更和收据同事务，任意批次失败全部回滚。旧基准返回 `409 skill_revision_conflict`，读当前版后重新合并再提交。`sources` 省略仍为空，不继承。
- `skill-show` 与独立模板授权的 `rinto://skill/{id}`（可加 `?include_revisions=true`）按修订返回原路径和内容，按路径 UTF-8 字节升序，无文件或旧版为 `files: []`。列表不读文件。

## RINTO-243 导出 SKILL.md

传稳定 Skill UUID `{"id":"<skill UUID>"}`，不是名称或修订 UUID。可传 `"format":"markdown"`（默认）或 `"format":"archive"`。成功结果均带 `id`、实际读取的 `revision_id` 和 `format`：

- `markdown`：`filename: "SKILL.md"` 和 Markdown 字符串 `content`。
- `archive`：`filename: "skill.zip"` 和 ZIP 的 `content_base64`；解码落盘即可交给导入器。同一修订 ZIP 字节固定，首项根 `SKILL.md` 与 Markdown 导出相同，其后按路径字节序写入所有配套文件，保留相对路径；无文件时仍为旧单文件包。

YAML 的 `name`、`description` 分别来自 Skill 的 `name`、`summary`。仅作必要的 YAML 引号与转义；旧记录的空摘要以 YAML `null` 表示。生成头部后直接拼接原正文，保留 CRLF、文件尾及正文自带的 frontmatter。不改名、不截断或告警；不满足目标导入器限制的数据需由调用方处理。导出不含标签、来源或二进制附件，也不写入 PMO 或目标环境。

参数缺失、类型/格式不符或 UUID 非法返回工具错误 `validation_error`；没有对应的生效修订返回 `not_found`。异常存量路径或打包返回错误时为 `500 internal_server_error`，不返回残包。导出授权独立于 `skill-show` 与模板授权。

### 传输与导入边界

- PMO 对正文、配套文件的内容大小、数量及合计不加限制。`skill-show`、Skill 资源和两种导出不再走 65,536 B 的知识库响应预算；`skill-list`、Fact/Habit 列表和资源预算不变。`POST /mcp` 的 JSON（含转义）超过 30,000,000 B 会在写入前被拒（HTTP 413）。PG text 单值约 1 GiB，NUL 应用层预拒 422；显式文件每批 1,000 行以避开单句 65,535 个绑定参数上限。
- OTP 29.0.4 在内存以 STORE 打包，按需启用 ZIP64。Base64、MCP 结构化结果与文本副本、历史重复当前版都会放大响应。内存不足、超时、代理或客户端限制不保证结构化错误。FastestMCP 1.0.1 的旧协议 SSE 默认每流仅可回放 4 MiB；单次序列化事件超出时可能只收到游标而没有结果，不能视为成功或空内容。优先使用现代协议、默认只读当前版。当前版导出不能替代历史核对。
- Multica 本地 ZIP 导入另限单文件 1 MiB、解压包 8 MiB、配套文件 512 个、上传 16 MiB，可能忽略其他 `SKILL.md`、点文件/目录、`__MACOSX`、许可文件与二进制资产。这些不是 PMO 保存或导出的限制。
- 核对创建、读取与两种导出的 `revision_id` 一致，解码归档后用 Multica CLI `skill import --file skill.zip --output json`，再 `skill get <id> --with-content --output json`。主内容对照 Markdown，`files` 对照全部路径和内容字节。通过改版增、改、删文件后，仅对自己创建且确认未被他人修改的临时对象使用 `--on-conflict overwrite`，复核同一 ID 及完整内容，不能只看 created/updated。验后删除临时项，不绑定 Agent 或运行脚本。

## 数据迁移

`20261212124217_add_skill_revision_files.exs` 新增子表，不回填。先迁移后切应用，排空旧写入端再开放。核对既有修订、指针、来源和标签不变、文件表初始为空。已有配套文件时降表会丢数据，且旧应用不会继承或导出文件；应停写并暂停相关读出、保留表向前修复。仅在新表为空且无依赖时单步回退；恢复有数据的表需一致性备份并核对增量。

`20261207043407_add_skill_revisions.exs` 只把已审批旧 Skill **仍保存的正文**复制为当前修订。仅为新修订生成 UUIDv7；已有 Skill ID、来源条目 ID、来源修订 ID、原代次及既有标签不变。旧系统没有摘要，迁移后显示 `null`；不从正文猜摘要，也不造遗失的旧版。旧 Habit 来源只有在原代次恰好对应仍可核实的已确认修订时才建立新关联；不匹配的声明原样留在旧表，不拿最新修订补齐。旧待审行和历史收据保留，不进入新 MCP 列表，也不因迁移转正。旧 Habit 覆盖是旧业务语义，版本来源引用不代表覆盖确认。旧管理读接口仍可查看旧记录并投影有效的当前正文。

验证迁移时，在空的隔离数据库迁至 `20261206143648`，执行 `test_support/skill_revisions_migration.before.sql`；再迁至最新并执行 `test_support/skill_revisions_migration.after.sql`（`psql -v ON_ERROR_STOP=1`）。迁移拒绝直接降级以免丢失版本：需隐藏能力时撤回发布条目，不丢弃修订数据。无部署批准，不运行真实库迁移。
