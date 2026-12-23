# RINTO-132 · PMO MCP 暂停发布与恢复手册

## 当前行为

`/mcp` 保留现代 `server/discover`、旧版 `initialize`、会话握手和原 Bearer 校验。RINTO-132 全隐藏后，当前主分支已恢复 [Fact v2 九项工具](mcp-fact-v2.md)与 RINTO-159 的三项标签目录工具，每项需要同名的显式 grant；后续放行见下文。未放行的资源、模板、Prompt 和工具仍不可发现或调用。RINTO-222 移除剩余 84 个隐藏工具定义及兼容名；原清单中的另外两项已由 RINTO-225 移除。相对新主线，发布与签发目录不变，见[逐名对账](mcp-tool-retirement.md)。知道旧名称或 URI（包括缓存的定义）也不能执行。空目录不代表 token 失效；不要自动切换到网页凭据。Rinto 正常网页及非 MCP REST 不受发布策略控制。

凭据管理保留查看、撤销和空授权签发；签发目录只提供已发布能力对应的授权键。未被显式保留的历史键不可签发；既有凭据及存储授权原样保留，历史范围不会自动迁移到新键。

## RINTO-35 知识版本与四源搜索（r8.6）

当前 Fact/Habit 整稿、确版分页和退役规则见 [专属稿件切换](knowledge-cutover.md)；旧章节中的部分字段写与候选列表不再适用。`fact-list_candidates`、`habit-list_candidates` 已退役，无别名，不会因保留历史授权恢复；两类独立讨论的读写分别使用各自 `fact_annotation` / `habit_annotation` 单元。

`business-search` 使用独立的 `tool:business-search`（`business_search/read`），不随原凭据或其他单元补全。接收非空唯一 `sources` 数组，`q` 去首尾空白后 1–4096 UTF-8 B，`limit` 默认为 20、允许 1–50。同源逐项求交：书稿需书模板、列表与正文工具；需求需模板和列表；每类知识均需本类列表及至少一种本类全文工具或模板。交集为空返回 forbidden，不给空结果或计数；`source_counts` 只记实际授权来源。`next_cursor` 仅用于同凭据、同参数的 MCP 续页，不接受 REST 游标；`search_changed` 时丢弃整链，从第一页重读。完整结构见 OpenAPI `BusinessSearchPage`。

## RINTO-24 D2 文档目录（r8.3）

签发目录新增四项独立授权；现存凭据不自动获得任何新项：

| 工具 | 授权格 |
|---|---|
| `document-list_categories` | `document_category/read` |
| `document-set_category` | `document_category/bind` |
| `document-list_revisions` | `document_history/read` |
| `document-search` | `document_search/read` |

新建独立篇用 `document-create` 声明 `scope=native`，分别传 `title` 和原样 Markdown `body`；指定分类另需分类绑定权。旧需求创建保留明确的 `requirement_id`；没有显式独立 scope 或需求目标不会创建。改分类用实读 `scope_binding_id` 与显式 `category_id`，仅 `null` 清空。历史列表只有发布版摘要，取正文仍需正文工具或适用模板的独立授权。当前版、具体版、本人稿是不同投影，不要以标题或需求字段猜格式、归属或稿身份。

检索默认独立范围；需求范围必须传 `scope=requirement` 和一个适用的 `requirement_id`。搜索还需正文读权，批注目标再核批注读权。当前版未完成索引不补用旧版；命中给实际版、逻辑块和适用 UTF-8 字节位置。旧授权不随目录更新增加，参照运行目录而不是缓存旧 schema。

另有授权时，使用 `mix rinto.index.chunks --limit 20` 分批排当前 profile 的索引工作，按输出 `next` 为下一次的 `--after`，直至没有游标；不抹历史、不移动文档头。升级现有 D2 相关默认快捷词可用 `mix rinto.prompt_shortcuts.sync_d2`，只处理现存受影响预设；不要为这一步用全量 seed，后者会复活已删行。此处是运行说明，不是运行或切流授权。

既有正文写和显式 proposal 固定以实际 scope、binding 和 base revision 为前件，需求篇另传实读 requirement ID。独立正文写必须同时声明意图与方式；直写禁止稿字段。切锁、审核发布和采纳仍由 Web 处理，不新增 MCP 工具。普通文档模板不能读取专属存储，模板不会因为可转换地址或授予任一新工具而开放。

独立锁定篇的 `document-update_content` 可按原权限用 `resolve_pending_ids` 明确处理本人稿中的具体项；成功逐项返回 `pending_resolutions`（`saved_by_author`），不换头、不发布。提交时重验当前凭据与稿版本，不可引入他人的未绑定上传。未得到完整逐项回执时不要重发；有权人端可通过该篇「处理记录」核对终局及当前稿。人端单项合并/舍弃和历史只走 REST，不给旧 Token 新动作、历史工具或模板；目录仍为 r8.3。

## RINTO-268 单调属性目录

`property-list` 读目录定义（含空 key、版本、有序选项）；`property-list` 的 name、`label-list` 的 k/v 与写入同样先验原文 ≤4096B、UTF-8、无 NUL，去首尾空白后按 PostgreSQL lower 转换，再验名 1–128B、值 1–256B，精确匹配小写值。`label-list` 要求有 v 必有 k，返回 `{属性名: {选项值: Label UUID}}`，含未绑定选项，不含空属性；单项仍保留两层，无匹配返回 `{}`。UUID 即绑定和 `label_ids` 筛选使用的选项 ID，管理字段与顺序见 `property-list`。`property-write` 只接受 create/update，保守标注 destructiveHint=true 因为改名和调序覆盖所有引用的展示；不能删、不能绑定。update 必带 property_id 和 expected_lock_version；省略 options 仅改名，传 options 时旧 ID 各一次，新项不传 ID。create 或同时传 name/options 返 property；部分更新只返 property_id、value_type、lock_version 及本次提交字段。重名拒绝仅 code；过期仅 code、property_id、current_lock_version，不回传 current。绑定写仅回 id/name/value，解绑只回 unbound，错误不附目录数据。

## RINTO-204 按地址读取 Resources（v1.2）

用 `resources/templates/list` 查获准的类型；`resources/list` 不列业务实例。授权键为 `resource_template:rinto://<type>/{id}`，每类独立、全 PMO 范围，无项目或单条 ACL。既有 tool grant 不赋予资源权限，模板 grant 也不赋予旧工具或 `link-convert` 权限；已退役的 `reference-resolve` 不可调用。

只发一次 `resources/read`、在 `params.uri` 中传规范地址或下列本站页面地址；不先解析、不访问网络。成功响应为一项 `contents`，含规范 URI、`application/json` 和 JSON 对象文本。HTTPS 只认 `RINTO_FRONTEND_ORIGIN` 的 HTTPS 同源地址；变量未配置不影响规范 URI。

| `rinto://<type>/<UUID>` 中的 type | 本站 HTTPS 页面路径 | 内容 |
|---|---|---|
| `requirement` | `/requirements/U` | 完整需求、当前状态、估算/有效用时、绑定 issue 的引用 |
| `draft_book` | `/draft-books/U` | 本的属性与 Markdown 目录，无正文、修订索引或原型文件 |
| `document` | `/documents/U` | 当前已发布修订的 ID、标题、Markdown |
| `block` | `/documents/D?block=U` | 当前已发布版的一个块 |
| `annotation` | `/documents/D?annotation=U` | 一个批注、锚点与回复 |
| `proposal` | `/documents/D/proposals/U` | 一项精确差异或快照，不固定或采纳 |
| `fact` | `/facts?fact=U` | 默认生效 Fact |
| `habit` | `/habits/U` | 默认生效 Habit |
| `skill` | `/skills/U` | 默认当前 Skill，含来源 |

前六类也接受 `/r/<type>/U`。`U` 是目标，`D` 必须匹配实际所属文档。Fact、Habit、Skill 的两种地址都接受 `include_revisions=true`：它选择是否返回修订历史（含顺序与状态）。仅 Fact/Habit 接受 `view=full`：它选择与对应 `*-show` 相同的完整字段，包括直接标签、登记信息及当前或历史修订各自的证据与提议/审核信息。可同时传两项，顺序不限；不传则沿用默认读取。没有生效版时，单独请求 `view=full` 也不可读；请求历史可读到候选修订，但不会把它作为生效版返回。

例如，将下列 URI 作为 `resources/read` 的 `params.uri`（`U` 换成实际 UUID，HTTPS 使用配置的本站源）：

| 读法 | Fact 规范 URI | Habit HTTPS 详情地址 |
|---|---|---|
| 默认 | `rinto://fact/U` | `https://pmo.example.com/habits/U` |
| 完整当前版 | `rinto://fact/U?view=full` | `https://pmo.example.com/habits/U?view=full` |
| 默认字段及历史 | `rinto://fact/U?include_revisions=true` | `https://pmo.example.com/habits/U?include_revisions=true` |
| 完整字段及历史 | `rinto://fact/U?view=full&include_revisions=true` | `https://pmo.example.com/habits/U?view=full&include_revisions=true` |

Fact 的 HTTPS 详情地址用 `/facts?fact=U&view=full&include_revisions=true`；Habit 的规范地址用 `rinto://habit/U?view=full&include_revisions=true`。响应的规范 URI 保留选中的查询项（两项同时存在时先 `view` 后 `include_revisions`）。详情页多余参数、重复或非法选择器、外域、片段或错误地址拒绝，不降级到默认详情。

`view=full` 是显式字段选择，不是独立权限。默认/完整、当前/历史共用该类型的现有模板 grant；已有对应模板授权的凭据可主动读取完整字段，不用换凭据。Fact 和 Habit 仍分别授权，旧 tool grant 不赋予模板权限，也没有新增授权键。

认证失败/凭据撤销为 HTTP 401。非法地址为 JSON-RPC `-32602`；未发布、无 grant、对象不存在或归属不符共用 `not_found` / “Resource unavailable”（旧版协议 `-32002`；FastestMCP 1.0.1 按现代 2026-07-28 协议映射为应用错误 `-31000`）。失效提案不替换为最新条目。

### 过渡、切换与回退（尚未切换）

1. 在隔离环境为每个消费方验证其 MCP 客户端支持 Resources、当前/历史调用、两种地址和撤权。直接调用者、Agent 指令、自动化脚本及工具列表缓存均需盘点；`skill-prepare` 说明如何用独立获权的历史资源核对精确修订，过渡期间仍可使用已授权的 `fact-show` / `habit-show`。旧 `habit-lifecycle` 指南仅作为历史材料，不是迁移路径。服务端仓库无法确认外部消费方已切换。
2. 调用方尚无该类型模板授权时，由凭据管理者经审批显式添加，过渡期保留必要的旧 tool grant。更换读取方法，将历史参数及 Fact/Habit 的完整视图参数迁入 URI，不新增 RPC 业务参数。
3. 三个知识类 `show` 本次均保留。Fact、Habit 退役前分别通过完整性验收并取得实际调用方迁移确认；Skill 无需 `view=full`，其等价读取仍须调用方确认迁移。条件齐备并获批后，再逐项移除对应发布身份、注册及专用 MCP 适配，保留各领域读取实现及其他工具。重启后验证遗留 grant 不能发现或调用旧名且资源仍可读，再由管理者按需回收旧 grant。**保留 `document-show` 与 `document-get_content` 各自的范围**：文档 Resource 不是版本/工作副本索引，也不读历史。
4. 切换测试不通过则停止清退，消费方继续使用仍有效的旧入口。清退后回退需恢复相应定义与发布条目、重启并让消费方重新发现；已经回收的旧 grant 由管理者单独审批恢复。若只回退 Resources 发布，则撤回相应模板发布条目即可拒绝两种地址，不改凭据库、不恢复隐藏工具或关闭认证。

## RINTO-221 习惯修订

发布九个 `habit-*` 工具：`list`、`show`、`list_candidates`、`register`、`propose_correction`、`confirm`、`reject`、`bind_label`、`unbind_label`。每项使用独立同名 `tool:<name>` 授权；Fact 授权和旧 `habit_*` 授权不迁移、不映射。类型由工具名确定，不接收 `type` 参数，也不开放旧 Habit 工具或 Prompt。

操作与 [Fact v2](mcp-fact-v2.md) 对齐，但沿用 Habit 数据契约：登记和空基准重提必填 `statement`、选填 `subject`；修订读取返回 `habit_id` 和 `content_seq`。登记只产生候选，默认 `list` / `show` 只返回生效版；须确认指定修订后才可见，拒绝后续修订不改变生效版。标签变更只作用于 Habit，使用已存在的目录项。

## RINTO-184 文档能力

发布十四个 `document-*` 工具，见 [文档编辑接口](../RINTO-184-document-editing.md)。每项使用新的同名 `tool:<name>` grant；旧文档 grant 不迁移，不提供协议别名，也不发布 formal 提案发版工具。

### RINTO-297 详情标签及独立文档关系

移除 MCP `document-list_labels`、`document-list_label_candidates`，不保留别名，网页 REST 保留。旧授权不转换，原候选没有等价 MCP 接口。独立未归档文档的 show 和文档地址均附当前直接 labels；其他文档省略该字段并给 labels_status=not_applicable，单取正文和子对象不变。需求地址、Fact/Habit 的 show 与地址（含精简和历史头）、技能详情均带本身的直接标签，无绑定为 []。列表不变。旧凭据已有详情也立即适用，先检查严格解码与响应预算，不能靠改授权切回旧字段。

无需为详情重连。旧协议已协商族内按请求重新鉴权，新增未协商的族要正常重新初始化；重启或换节点后的会话失效不代表授权被撤。

两项工具对应现有文档标签 REST 操作，分别要求同名 `tool:<name>` grant；既有文档或标签目录授权不会自动取得这些授权。

| 工具 | 参数 | 结果 |
|---|---|---|
| `document-bind_label` | `document_id`、`label_id` | 已绑定的 `{id, name, value}`；重复绑定返回相同标签 |
| `document-unbind_label` | `document_id`、`label_id` | `{unbound: true}` 表示移除了绑定，绑定本已不存在时返回 `false` |

ID 使用 UUID。不存在、已归档或属于需求的文档不可操作；绑定只能引用现有目录标签。解绑不会删除目录标签，绑定与解绑都不会修改文档内容、修订或归属。全局目录仍用独立授权的 `label-list`。

## RINTO-141 / RINTO-21 链接格式转换

仅发布纯格式转换工具 `link-convert`，使用全新显式同名授权 `tool:link-convert`（无别名、不映射旧键 `tool:reference-resolve`）。旧 `reference-resolve`、`reference_resolve`、`reference_read`、`reference-read` 均未发布且不可调用；存量 `tool:reference-resolve` 归入管理退役历史，不赋予 `link-convert` 权限。工具仅基于配置的 `RINTO_FRONTEND_ORIGIN` 在六类对象（`draft_book`、`requirement`、`document`、`block`、`annotation`、`proposal`）的内部 `rinto://` URI、稳定 `/r/` HTTPS 地址与精确本站页面之间做纯格式转换，返回精确 4 字段 JSON（`type`、`id`、`uri`、`web_url`，`content` 文本与 `structuredContent` 等价），不查业务库、不返标题、不校验存在性或父属归属，也不依赖或附带任何详情工具或资源模板读权。顺序区分 `503 reference_origin_not_configured`、`422 invalid_link_address` 与 `422 unsupported_link_type`。发布变更不推送 `tools/list_changed`，重启后长驻客户端需刷新或重连重拉 `tools/list`。详见 [稳定引用接口](stable-references.md)。

## RINTO-138 / RINTO-241 草稿本

当前发布十个 [`draft_book-*` 工具](mcp-draft-books.md)：五个本级操作、两个文档写入、一个只读文档详情和两个独立原型写入。RINTO-138 的七项既有操作自 RINTO-262 起使用与协议名相同的授权键签发；存量凭据中的历史授权键由管理员手工清理。原型工具分别使用同名授权键。RINTO-241 新增 `draft_book-show_document`，使用独立授权 `tool:draft_book-show_document`，只读取指定草稿本中文档的当前正文与版本。没有恢复任何旧协议名，也没有新增资源或 Prompt。

## RINTO-147 / RINTO-243 技能修订与导出

发布六个 `skill-*` 工具和独立授权的只读 Prompt `skill-prepare`，见 [Skill 修订、导出与迁移](mcp-skill-revisions.md)。新增的只读 `skill-export` 使用独立显式授权 `tool:skill-export`；既有 `skill-show` 或资源模板授权均不授予导出。只撤回 `tool:skill-export` 的发布清单项并重启即可下线导出，无需迁移。旧 Skill、Habit 与 review 入口不随本组恢复。

## RINTO-143 计划分析（试行）

新增 `requirement-estimate`（Prompt，指南 v1）和 `planning-calibration`（只读 Tool）。两个精确授权键分别为 `prompt:planning-estimate_requirement`、`tool:planning-calibration`，互不包含。旧 `schedule`、`history`、`calibration` 已移除；`review_habit_candidates` Prompt 仍隐藏；本组不发布需求写工具。接口、样例与 C 依赖见 [估算与校准试行契约](mcp-planning.md)。

## RINTO-137 需求

| 协议工具名 | 签发与校验使用的 grant | 行为 |
|---|---|---|
| `requirement-list` | `tool:requirement_list` | 按层级、名称、状态、优先级、标签和实际排期日查摘要及规范 URI；不接收 `project_slug` |
| `requirement-create` | `tool:requirement_create` | 省略 `parent_id` 创建根需求；指定开放父需求则创建子需求 |
| `requirement-update` | `tool:requirement_update` | 仅编辑标题、描述和优先级；含状态字段的请求整笔拒绝 |
| `requirement-transition` | `tool:requirement_transition` | 六态间显式流转；仅离开计时态可填分钟；超时以原命令 ID 核对 |
| `requirement-schedule` | `tool:requirement-schedule` | 用 RINTO-131 的共享容量为已估开放叶子入排，不建 Task、不推进状态 |
| `requirement-set_estimate` | `tool:requirement_set_estimate` | 最后一次成功提交覆盖整组：乐观、最可能、悲观、难度和复杂度 |
| `requirement-bind_multica_issue` | `tool:bind_requirement_issue` | 沿用 RINTO-129，只登记已知 issue；同一对 ID 重试不新增、不改工作区 |

六态为 `backlog / in_design / todo / in_progress / done / cancelled`，旧专属值和 `failed` 不兼容，禁止映射为取消。流转可选 `minutes`，仅离开 `in_design` 或 `in_progress` 时可带；留空省略，`0` 合法。MCP 超时应重连刷新 schema，并由有权限的调用方按原 `command_id` 查 REST 状态日志。查无或无权核对时停写，不换号、不由当前态推断结果；见[恢复约定](requirement-lifecycle.md)。

清单默认查各层级，`parent_id: "none"` 只查根项，指定父 ID 只查直接子项。`label_ids` 接逗号分隔的标签 UUID；`label_match` 可取 `any` 或 `all`。例如 `{"name":"安全","status":"backlog","sort":"priority","limit":3,"scheduled_from":"2026-10-19","scheduled_to":"2026-10-19"}` 只取该日实际排入且符合条件的前三项。`status` 可传单个状态或非空数组，例如 `["backlog","in_design"]`；数组内任一状态命中即满足状态条件，与其余条件取交集。未知状态或空数组拒绝，不改变 REST 的单值契约。日期范围为闭区间，两端须同时传；跨日分配只列同一需求一次，不传范围则也包含 Backlog。`planned_start_on` 是最早起排日，实际落日看所查询范围内的 `allocations`。

`requirement-schedule` 可传 `planned_start_on`，省略时从 PMO 业务当天（上海日期）找位置。看 `added_count` 和 `skipped` 区分真实新增与已排、未估、无容量；不修改已有排期。估时使用主线五字段契约（含 `complexity` 1–5），详见 [需求生命周期](requirement-lifecycle.md)。

改名工具保留历史授权键，不发布旧协议名或兼容别名。RINTO-240 将 RINTO-129 的绑定工具改名为 `requirement-bind_multica_issue`，调用时仍须提供 `requirement_id`、`issue_id`、`workspace_slug`，已有 `tool:bind_requirement_issue` 的凭据无需重签。本组不恢复详情、跟踪、状态日志或 `reference_read` 工具。清单的 `rinto://requirement/<UUID>` 可在另有 RINTO-204 需求模板 grant 时读详情。

## RINTO-135 附件

RINTO-135 发布以下两项附件工具；两项均须独立授权。

| 工具协议名 | 签发与校验使用的 grant | 当前行为 |
|---|---|---|
| `attachment-prepare_upload` | `tool:attachment-prepare_upload` | 旧 Base64 grant 不获权；签发单 key、仅创建的暂存 PUT，不设开关。新直传不执行 PMO 单文件大小上限 |
| `attachment-get_download_url` | `tool:attachment_download_url` | 仅签发已绑定附件的临时下载 URL；旧协议名不作为别名发布 |

附件组只定义表中的两项。旧名 `attachment_upload`、`attachment_download_url` 已从工具注册和清单移除，不留隐藏注册或别名；`tool:attachment_download_url` 仅作为授权键保留。撤销 token 拒绝后续 MCP 请求，不会撤销已签发的下载 URL。目标桶部署前须验证直传、条件复制与暂存过期规则，见 [Private attachment storage](direct-attachments.md)。

## 逐 scope 恢复流程

1. 在对应工单核对业务语义、既有作用域与风险；选定允许公开的**确切协议身份**，才在 `server.ex` 的 `@published` 加入 `tool:<name>`、`resource:<uri>`、`resource_template:<uri_template>` 或 `prompt:<name>`。放回规范工具不恢复历史别名。仅更换协议名时，可显式映射经批准保留的旧 grant，但不发布旧协议名。发布目录来自筛选后的注册表。
2. 放回不是授权。RPC 只向已发布且受当前 token 逐项授权的组件分发。已撤销、不可用的 actor 或原未授予该 action 的 token 不会获权；已空授权签发的 token 不会自动升权。历史 guidance Prompt 不再有“只要认证即可取”的旁路；Prompt 签发目录只列已发布项。发布新提示内容前，核查它是否引用不可调用的行为；不要把历史指南摘要放回握手。
3. 在隔离环境对同一 scope 分别测已授权、未授权和已撤销的凭据，包括直接旧名调用、URI 读取和业务不变量；重新启动服务后用新会话重新发现，通过审批再上线。

如某一 scope 的恢复需要回退，撤回对应发布条目并重新启动所有实例，客户端重新连线；不修改授权记录，不下迁移。若要回退整次暂停并恢复本次以前的对外可见性，需 Kenton 明确批准（包括旧 guidance Prompt 行为），再回退本变更并重新启动所有实例；不要回退 RINTO-90 的逐请求认证或撤销记录，也不要在只想保持全隐藏时回退到旧全量注册版本。

## 隐藏前源码索引

附件的静态快照为后端 `origin/main@562bb110a6a5a9751a27aadfbd0fcbe253a6ce4b`。当前实施基线为 `origin/main@fa65a1a542c5e2eafc7c4e7377afe088719b456f`：RINTO-129（PR #45）增加 `bind_requirement_issue`，同样不发布；RINTO-130（PR #46）更新正文引用处理，不改变注册。本索引以当前基线为准，可据该提交还原签名、说明、处理逻辑与测试，不代表线上探测结果。

历史组合入口 `/mcp`。下列文件均相对 `apps/rinto_pmo_web/lib/rinto_pmo_web/mcp/`。以 `server.ex` 的注册链和 `toolsets.ex` 名称并集取证：104 个工具名（含 12 个 review 兼容名），另有 2 个 Prompt；注册链未发现协议 Resource / Resource Template。指南是工具，不是第三个 Prompt。权限过滤与签发目录在 `capabilities.ex`；历史上认证后的 guidance Prompt 有独立路径（本次暂停不保留该旁路）。集成测试在 `apps/rinto_pmo_web/test/rinto_pmo_web/mcp/`。这里的 scope 是逐组审议的工作单元，不改变 token 的既有 action key。

### 指南 · guide

实现：`guides.ex`。

`guide`

### 执行者 · actor

实现：`actor_tools.ex`。

`actor_list`

### 附件 · attachment

实现：`attachment_tools.ex`。

`attachment_download_url`、`attachment_upload`

### 项目 · project

实现：`project_tools.ex`。

`project_list`、`project_show`

### 需求 · requirement

实现：`requirement_tools.ex`。RINTO-129 新增需求与 Multica issue 绑定。

`bind_requirement_issue`、`requirement_create`、`requirement_list`、`requirement_show`、`requirement_update`

### 草稿本 · workset

下列为历史协议名；RINTO-222 已移除其注册，RINTO-241 不恢复旧名。现行工具实现位于 `draft_book_tools.ex`。

`review_archive`、`review_create`、`review_document_create`、`review_document_list`、`review_document_revision`、`review_document_revisions`、`review_document_show`、`review_document_update`、`review_list`、`review_restore`、`review_show`、`review_update`、`workset_archive`、`workset_create`、`workset_document_create`、`workset_document_list`、`workset_document_revision`、`workset_document_revisions`、`workset_document_show`、`workset_document_update`、`workset_list`、`workset_restore`、`workset_show`、`workset_update`

### 任务 · task

实现：`task_tools.ex`。

`task_assign`、`task_cancel`、`task_claim`、`task_complete`、`task_create`、`task_delete`、`task_list`、`task_release`、`task_reopen`、`task_show`、`task_start`、`task_stats`、`task_sync`、`task_update`

### 正式文档 · document

实现：`document_tools.ex`。包含正文、提案及批注。

`doc_annotate`、`doc_annotation`、`doc_annotation_reply`、`doc_annotations`、`doc_backlinks`、`doc_classify`、`doc_contentions`、`doc_create`、`doc_list`、`doc_proposal`、`doc_proposals`、`doc_propose`、`doc_show`

### 资源引用 · reference

实现：`reference_tools.ex`。检查跨类型读取与目标资源未放回时的边界。

`reference_read`、`reference_resolve`

### 语义搜索 · search

实现：`search_tools.ex`。明确目标类型及结果可见性。

`search`

### 计划分析 · schedule

实现：`schedule_tools.ex`。

`calibration`、`history`、`schedule`

### 后台作业 · job

实现：`job_tools.ex`。

`job_show`

### 标签目录 · label

实现：`knowledge_tools.ex`。资源到标签的绑定归相应资源工单。

历史下划线名已退役；当前只读 `label-list`，目录定义见 RINTO-268。

### 习惯 · habit

实现：`knowledge_tools.ex`、`habit_prompts.ex`。包括 Prompt `review_habit_candidates`。

`habit_archive`、`habit_confirm`、`habit_label_bind`、`habit_label_list`、`habit_label_unbind`、`habit_list`、`habit_register`、`habit_search`、`habit_show`、`habit_skill_read`、`habit_update`

### 技能 · skill

实现：`knowledge_tools.ex`、`habit_prompts.ex`。包括 Prompt `skill-prepare`。

`skill_confirm`、`skill_label_bind`、`skill_label_list`、`skill_label_unbind`、`skill_list`、`skill_review_source`、`skill_show`、`skill_submit`、`skill_update`

### 事实 · fact

实现：`knowledge_tools.ex`。

`fact_archive`、`fact_confirm`、`fact_label_bind`、`fact_label_list`、`fact_label_unbind`、`fact_list`、`fact_propose_correction`、`fact_register`、`fact_retry_embedding`、`fact_search`、`fact_show`、`fact_skill_read`

后续每次放回须在子单记录旧名/实现 → 保留、修订或继续隐藏 → 新契约、测试、放行决定和交付版本。索引记录“已实现”，不等于“已开放”。
