# RINTO-90 · 网页端 MCP Token HTTP 契约及迁移

依据 RINTO-90 v3（附件 `01a23b39-0732-702e-b1a3-a569959ca3d8`）及 Kenton 确认的 A1、A2。管理接口与现有网页 REST API 使用同一人类 Bearer，不另作来源 IP 限制，也不接收任何业务 MCP Token，即使该 Token 代表本人。前端继续用现有 `apiRequest` / REST Bearer，不新增登录、验证码、cookie 或身份参数。

> 签发和编辑均以当前 `/catalog` 为准。历史凭据仍可查看和撤销；未被编辑的授权记录不变。见 [发布及恢复手册](mcp-publication.md)。

## RINTO-268 目录授权

属性与标签读写均返回入库小写值。删除旧发布项 `tool:label-create`、`tool:label-cleanup`，历史凭据不改写、不映射、无需轮换即可继续使用其余有效 grant。按需在设置中分别显式授予 `tool:property-list`、`tool:property-write`。仅目录写不含目录读或任何绑定权；`tool:label-list` 与四类资源八个绑定授权互相独立。盘点并核对死键时不要套用下文草稿本键迁移。不存在清理权限。

## RINTO-19 · Case 目录升级（`r8.1 -> r8.2`）

`mapping_version` 由 `r8.1` 升级为 `r8.2`，全目录共 **34 格 / 93 键**（新增 `case` 行 3 格共 18 键：`read` 6 / `write` 10 / `bind` 2；UI 显示 `read` / `write` / `bind_label`，无 `special` 格，**无任何 Case 删除工具或权限键**）。`resource_template:rinto://case/{id}` 发布名为 `Case`；`tool:case-unvoid` 独立列于 `write` 格内。存量 Token 零新增授权、不改写原数组、不随 `complete` 开启空 `case` 格。

- **切换前停写窗口碰撞核验**：停管理写并排空、彻底下线并隔离待退出 `r8.1` 节点后，在主库只读核对是否存在存量凭据携带 18 个 Case 键（仅查 `EXISTS` / `count(*)`，不输出整组 `capability_keys`）。首次升级 `matched_count` 必须为 0；回退后再升级时须对照 `mcp_grant_changes` 审计与审批名单，明确区分既往获批保留键与未知碰撞。
- **同代切换与回退红线**：无论 `r8.1 -> r8.2` 升级还是 `r8.2 -> r8.1` 回退，均须彻底隔离并下线退出代次节点、使用**全新从未复用的 `RINTO_MCP_WRITE_GENERATION`**（避免旧浏览器快照重新有效）并保持 `RINTO_MCP_WRITE_MODE=isolated`；逐节点核验一致的 `catalog_version`、`mapping_version`、旧无条件 `PATCH` 返 `409 grant_blocked` 与独立撤销可用后再开放管理写。`unknown_key` 仅阻管理写，不可替代退出节点下线隔离。向已有消费方补授 `tool:case-context` 前须核实其解码器兼容 `fact-show`/`habit-show` 顶层新增 `case_context` 字段。严禁删表回滚 Case 数据、回放原数组、降级放开无条件 `PATCH` 或尝试还原已永久删除记录。

## RINTO-297 · 逐枚条件管理

沿用网页人类认证，MCP Bearer（包括本人）不可管理。先取得同一 catalog_version 的 GET /catalog 与 GET 根清单（complete=true，含撤销记录），按公开 id 定位、actor.id 对照可用目录；不按姓名归并。协议细节见 openapi.yaml。cells 是 r8.1 的界面映射，不是鉴权单元。新增或移动业务含义须升级 mapping_version、界面说明、黄金用例并按下述步骤换代；合法未分格键只读保留。

- capability_keys 是当前规范 B。retired_capability_keys 只含两项已删除的文档查询 Q；unknown_capability_keys 是其他目录外值。write_block 非 null（duplicate_key、unknown_key、restricted）均不可编辑，不得替用户清除。仅 Q 不代表撤销。新 POST 带 actor_id、capability_keys 和 catalog_version，只有 201 一次性返回明文。
- PATCH /{id} 仅传 intent、actor_id、capability_keys（完整现行 S）、catalog_version、baseline、grant_revision。后两者逐枚原样回传；正整数修订是十进制字符串。replace 不补权；complete 仅合格 Agent，逐枚补齐已占格的所有缺项（包括过去有意未授项），不能删、开空格或无变化提交。服务端保留 Q，锁内验证后与修订和受限审计一起提交。mcp_grant_changes 不开放业务查询，严格限制数据库与备份读取，不记录密钥或摘要。
- 不批量重放。确认前重新预览，逐枚 200 后回读同代清单与目录，比对 ID、主体、状态、范围、Q、修订 +1 和回执 baseline。只有新版目标 PATCH 明确收到完整 JSON 业务错误 409 grant_target_unavailable / grant_conflict / grant_blocked 或 422 invalid_completion 才可跳过该枚继续。409 catalog_changed / completion_disabled 停发；失权清屏；通用 404、超时、丢包、回读不符或结果不明即停，先刷新核实，不自动重试、回滚或续跑。

### 切换与回退（须另获授权）

1. 先盘点所有管理写入路径、旧脚本、严格解码器和旧查询消费者。按下方 RINTO-262 的**既有冻结名单和审批**核对未决对象，不能从现行投影或旧键搜索推断已处理。停管理写、排空旧页与在途请求、隔离全部旧 MCP 节点。评估表锁窗口，先迁移（grant_revision 默认 1，正值约束，新增审计表），不回填或替换旧数组。锁超时先核实迁移结果，失败不切流。
2. 启动配置同一主库、同一版本的全部节点：RINTO_MCP_WRITE_GENERATION 为每次切换的新非空代次，RINTO_MCP_RESTRICTED_IDS 是经核实受限凭据公开 UUID 的 JSON 数组（小写；受限保存；确认为空才用 []）。缺失、格式错误或无法界定范围时不启用替换。RINTO_MCP_WRITE_MODE=compat 仅供排他兼容期：关闭补全，旧无条件 PATCH 仅对无 Q 且无阻断项生效，可能覆盖新写，禁止并行。旧 POST/PATCH 即使签发兼容尚未到期也不能提交退役键。
3. 排空并切断旧写、确认无旧进程及并行名单处置后，停写窗口内全节点换代重启为 isolated；旧无条件 PATCH 必须返回 409 grant_blocked，不能因旧脚本失败取消保护。验证同一 V、策略、拒绝旧写、跨节点条件写回读及退役调用，再开放补全。不能确认时维持停用。授权改变仅影响下一次正常鉴权；已协商族内原会话无需重连，旧协议首次进入未协商族须重新初始化。
4. 回退先停写排空；缺省锁定可保留查阅和独立撤销。只切到仍保留修订、审计、历史、退役拒绝与旧写隔离的版本；没有则隔离前滚，不回放原数组、不恢复无条件后写、不做删表回滚。升级不能回收已授予权限。另见 mcp-publication.md 的直接标签与旧调用方变更。

## HTTP（RINTO-297 以前的兼容形状，当前新增字段及限制以上文为准）

前缀 `/api/v1/mcp-tokens`；请求/响应使用 JSON，DELETE 成功无响应体。管理响应带 `Cache-Control: no-store`。

| 方法 | 路径（相对前缀） | 请求 | 成功 |
|---|---|---|---|
| GET | `/catalog` | 无 | `200 {actors, tools, prompts, resources, resource_templates}` |
| GET | `/` | 无 | `200 {tokens: Credential[]}`，新到旧，含撤销记录 |
| POST | `/` | `{actor_id: string, capability_keys: string[]}` | `201 {credential: Credential, token: string}`；唯一返回明文的操作 |
| PATCH | `/{id}` | `{capability_keys: string[]}` | `200 {credential: Credential}`；按公开 ID 替换整组权限，不传或返回 secret |
| DELETE | `/{id}` | 无 | `204`；原生公开 ID，不传 secret；撤销后不可恢复 |

- `actors`：`{id, name, kind: "human" | "agent"}[]`，只列启用且未归档的本人和 Multica agent，排除无来源的历史记录。A1 替换原 `agents` 字段，前后端同步升级。两类归属使用同一个签发表单，不改变 `actor_id`。
- `tools`、`prompts`、`resources`、`resource_templates`：`{key, kind, name, description, aliases: string[]}[]`；`kind` 分别是 `tool`、`prompt`、`resource`、`resource_template`。Prompt 使用独立的 `prompt:<name>` 键，可随其他键一起签发或全量替换，不隐含工具权限。协议别名不能作为签发或编辑输入。两个资源数组当前为空；不是项目、文档或需求目录。将来真实注册的键分别为 `resource:<uri>`、`resource_template:<uri_template>`。
- `Credential`：`{id, actor: {id,name}, capability_keys: string[], status, issued_at, revoked_at}`。`capability_keys` 是规范投影，不代表库里已收敛；见下方 RINTO-262。`status` 为 `active | actor_unavailable | revoked`；时间为 ISO 8601 UTC，未撤销时 `revoked_at` 为 `null`。公开 ID 不是凭据；没有明文详情或重显接口。
- `capability_keys: []` 合法（无业务能力）；缺字段、额外字段（含自带 `token`）、未知键、别名、通配符、重复键都拒绝，不部分写入。撤销前用清单中的 ID、actor 和范围二次确认。签发不要自动重试；若 201 丢失，刷新清单识别记录，撤销后重签。
- RINTO-162：仅 `active` 的凭据可编辑。PATCH 是全量替换而非增量合并；历史范围里已不在目录中的键不能随新范围提交。保存不会更换 actor、签发时间或密钥，也不影响同一 actor 的其他凭据。提交成功后，原 token 的下一次 MCP 请求按新范围鉴权；不影响已开始的请求。若保存结果不明，先刷新清单确认。
- 签发明文只保留在当次复制界面的临时内存；关闭、刷新、离开即丢弃。禁止将其放进 query/cache/localStorage/分析、错误上报、请求回放、日志或模型上下文。请求适配不得将响应正文附进异常。代理禁记 Authorization、请求/响应体，不缓存管理路径；生产仅 HTTPS。不要将 Bandit 原始 `[:bandit, :request, :start]` 的 `conn` 元数据接入追踪或日志导出：它发生在应用去除认证头之前。只采集已清洗的字段及数值指标。应用不订阅或导出该原始事件。

错误遵循 `{error: string, message: string, details: {}}`，按 HTTP 状态及 `error` 分支，不依赖文案。`401 unauthorized`（含 Bearer challenge）：无有效网页凭据、重复头、任何业务 MCP Token；`404 not_found`：PATCH/DELETE 的 ID 无效、不存在或已撤销，或 PATCH 目标的 actor 不可用；`422 invalid_mcp_token_request`：签发请求形状或媒体类型不符；`422 invalid_mcp_token_update_request`：PATCH 未以 JSON 对象仅提交 `capability_keys`；`422 invalid_capability_keys`：范围不合法；`422 ineligible_actor`：actor ID 无效、非目录主体、停用或归档；`503 mcp_token_store_unavailable`：数据库不可用，保持拒绝。畸形 JSON、超长请求和不可接受的响应类型仍由 Phoenix 返回相应 HTTP 错误。不要在 `503` 或网络失败时自动重发 POST。

## RINTO-262 草稿本授权收敛与手工撤权

七项草稿本授权以 `/catalog` 的 `tool:draft_book-*` 为准。列表、POST、PATCH 的响应投影为新键，不写库；只有签发或编辑写入规范键。到 `RINTO_MCP_LEGACY_KEY_ISSUANCE_UNTIL`（T）前，管理 POST/PATCH 兼容旧输入但只存新键；同一工具的新旧键一起提交仍拒绝。T 未设或已到即拒收旧键输入（422），不影响未清理凭据的鉴权。部署不改存量或自动撤权；首次启用须先按 [Compose 顺序](compose/README.md#rinto-262-首次启用与兼容修复发布) 冻结名单。

### 名单与只读核验

用受限管理员 `psql` 客户端（`-X -v ON_ERROR_STOP=1`），从仓库根目录在同一会话运行以下 SQL。`session.sql` 按批准的 Spec v14 §2.1 固定七对精确键，冻结和对账使用同一份映射，不接收手填前缀。它只建会话临时对象，不写凭据。主机侧先建仅操作者可访问的目录，`umask 077`，每次选择不同的尚不存在的路径，不在工单或日志存原始名单。

```sql
\i deploy/mcp-grant-cleanup/session.sql
SELECT old_key, new_key FROM draft_book_grant_pairs ORDER BY old_key COLLATE "C";
SELECT status, count(*) FROM draft_book_grant_inventory WHERE cardinality(target_old) > 0 GROUP BY status;
\copy (SELECT * FROM draft_book_grant_inventory WHERE cardinality(target_old) > 0 ORDER BY id) TO 'frozen.csv' WITH (FORMAT csv, HEADER true)
SELECT count(*) FROM draft_book_grant_inventory
WHERE capability_keys && ARRAY(SELECT new_key FROM draft_book_grant_pairs);
```

`frozen.csv` 一行含 `id`、`actor_id`、actor、冻结状态、键数组、`target_old`，不含明文或 digest。确认 0600，记录三类计数（未出现记 0）、mtime 与校验和。启新后在任何写入前重复同一导出到另一个文件，用 `cmp` 逐行核对；不一致即停，原文件不覆盖。永远用冻结名单对账，不从上线后的旧键查询重建名单。

### 每批手工处置（历史 RINTO-262 流程；不适用于新版简化页面）

下方逐项选择、无条件写及 deploy/compose/smoke-mcp-grants.sh 的旧 PATCH 200 断言只属原演练，不作为新版验证。新版受限枚只读；另案批准的处置须单独核定工具、范围、停写和复核步骤，不借补全代办。

1. 操作者 Kenton 关闭所有旧页并重新载入 MCP Tokens 页面，打开前核对冻结 ID、actor 与当前状态。不能与另一个操作员同时编辑同一枚凭据。旧页可能静默撤权（没有服务端守卫）。
2. `active`：保存前核对「已退役键」及拟提交差集。提示非空或差集超范围就不保存，把 ID 和额外将被删除的键列入受限例外清单，等 Kenton 逐行书面决定是否一并删除；无决定保持待处理。只调整该行冻结时 `target_old` 对应的新键，域外当前权限（含后来获批新增的草稿本权限）不动。默认取消全部目标项；若有明确逐项批准，则只勾选批准的目标子集。只改无关项会收敛为新键但不会撤权。提交前刷新校对；发现权限或状态漂移就重新核对。库已满足目标等式无需保存；若只是弹窗投影一致、库仍存目标旧键，使用现有管理 API 一次规范键全量 PATCH，而非先撤再加。
3. `actor_unavailable`：单列阻塞，不计完成，不为清理而启用；目前 PATCH 404，启用到清理之间旧 token 会恢复访问。若另有恢复决定，先向 Kenton 明示风险并记录批准方案。`revoked`：区分冻结前历史撤销和经决定在本批整枚 DELETE，后二者均无鉴权、不经编辑擦库；历史存储彻底删除是另行决定。整枚撤销会失去全部权限。
4. 每批留受限审批记录（ID、逐项 `approved_new`、是否获准暂缓、操作人与批准证据、例外）。对账用同一个冻结文件，另制 `decisions.csv`，列顺序为 `id,approved_new,deferred`，`approved_new` 是 PostgreSQL 文本数组（无批准填 `{}`、未暂缓填 `false`；CSV 多值数组须加引号）。打开新会话，加载同一版本的 `session.sql` 后执行：

   ```sql
   \copy draft_book_grant_roster FROM 'frozen.csv' WITH (FORMAT csv, HEADER true)
   \copy draft_book_grant_decisions FROM 'decisions.csv' WITH (FORMAT csv, HEADER true)
   \i deploy/mcp-grant-cleanup/reconcile.sql
   ```

   查 `rows` 逐枚核对当前状态、实际目标新旧键、已批准子集；`counts` 分类计数，缺项记 0。若出现 `roster_error`，先调查 ID/actor、批准子集与目标域。单行 `target_old` 为空、含无法映射的键，或与该行冻结键数组中应处理的七键交集不一致，均为名单错误，不能结案；不要覆盖或重建冻结文件。只有 `can_close = true` 才能结案：全库 `active` 含这七旧键的行数为零，**且**名单中仍为 `active` 的每枚目标旧键为空、实际目标新键集合与批准子集相等。暂缓另记，改标签不改变条件；不满足就报「本批结束，整体未结」。每次发布与 T 到达时记录对账和阻塞数。命中日志只用规范键；T 前由签发人核对脚本依赖，零命中仅表示未观察到。兼容代码退役另行判断。
5. 复核同一 token 不再发现/调用撤掉的操作，批准及域外有效授权仍可用。删除不可逆，不回放快照或还原全库备份。恢复访问只在**当前**权限上加获批准的新键，可用同一 token；整枚撤销只能重签。

## 部署边界、迁移及安全回退（运维另行授权，本任务仅隔离验证）

1. v3 首次上线须先增表；A1 无额外迁移，不修改共享 REST/WS 凭据及历史 actor，已有 agent 凭据不变、无须重签。A1 增加本人 MCP 身份，不授予工具集合之外的权限，也不改变仅限某类 actor 的业务规则。RINTO-91 原引导 Prompt 随 RINTO-132 隐藏；RINTO-147 单独恢复了独立授权的 `skill-prepare`。新 MCP 入口只接受新凭据，并在所有实例读取同一个权威数据库，不通过延迟副本验证撤销。自 RINTO-119 起仅提供合并入口 `/mcp`；旧 `/mcp/all`、`/mcp/architect`、`/mcp/pm`、`/mcp/dev` 均返回 404，不重定向。客户端需更新 URL 并重新连接，已有凭据无需重签；实际可用工具仍取决于其 grant。授予记录按凭据持久化；新增键默认无权，删除或变更工具语义时不得复用原键授予不同能力。
2. A2 取消 `MCP_TOKEN_MANAGEMENT_PEERS`；升级可删除该变量，不必配置 IP 白名单、专用代理或额外的管理入口。**任何持有现有网页 Bearer（前端 `API_TOKEN`、后端 `RINTO_TOKEN`）的人都能管理 MCP Token**，不要将网页凭据或可读取该值的网页配置提供给 agent。继续保护内网页面及 `/config.json`、`/runtime-config.js`（如存在）。如果旧 MCP 客户端持有与网页相同的共享值，不能直接沿用该值上线 A2：运维应先通过另行批准的迁移安排，将旧客户端切到各自的业务 MCP Token，或在独立的旧入口继续使用原值并为新入口配置未分发给 agent 的网页凭据。未能确认新入口的网页凭据仅供网页使用时，暂停切流。
3. 在隔离环境先验新入口：不同凭据连接同一 URL 的目录/执行、旧别名、原会话撤销、网页操作和所有边界拒绝；明确检查代理与应用日志、追踪、审计及浏览器记录均无明文。确需保留的旧连接仅留在已盘点、独立隔离且不提供新管理面的端口/实例。预签发、逐客户端用受保护变量配置新 Bearer、并行验证新会话后排空旧会话、停旧 MCP。不要换头复用旧会话；旧人类持有的任务按原交接流程移交。如果无法隔离、不能盘清或不能重叠切换，请 Kenton 决定维护窗口，不在生产试切。
4. 回退只允许回到仍强制逐请求校验且读取相同撤销状态的版本。若紧急回到 v3（同步退回前端契约），本人 MCP 凭据会被拒绝，原 agent 凭据仍可按其状态使用；恢复 A1 或 A2 时仍读取数据库撤销状态。回到 A2 之前的版本也会重新采用该版本的管理来源限制；不要为恢复网页功能临时放宽鉴权。没有兼容版本就停用新入口、前滚修复；不能放开鉴权、挂回旧共享凭据于新入口、回滚数据库撤销状态或下迁移删授权表来恢复服务。回退到不支持 PATCH 的版本不恢复旧范围；此时如须调整权限，签新、更换客户端、再撤旧。若密钥泄露，始终撤销凭据，而不是仅清空权限。
