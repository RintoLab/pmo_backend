# RINTO-222 · MCP 工具退役对账

依据 RINTO-222 描述 v1.1（修订 1）和附件《RINTO-222-逐名清单-v1.md》。历史基线为 RINTO-132 在 `edc5a240` 的发布手册索引。原实施基线 `main@1fef5308f085fa715f503b4cbce81b88f57c393b` 确认 86 个待退役名；PR #79 同步后以 `main@02b8c20343cba214355c994aa9481ebfbdfb4984` 重做对账。RINTO-225 已从主线移除 `project_list`、`project_show`，本 PR 删除余下 84 个。以下是代码及隔离环境对账，不代表线上观察。

| 集合 | 清理前 → 清理后 | 实测差集 |
|---|---|---|
| `Server.definition/2` 工具 / `Toolsets.names(:all)` | 144 → 60 | 移除附件 86 项中的 84 项（另 2 项主线已移除），无新增 |
| `Server.build/2` 发布注册 | 60 个 Tools、2 个 Prompts、9 个模板、0 个静态 Resource → 相同 | 增 0／减 0；比较了完整公开工具 schema、描述、注解，以及 Prompt/模板声明；仅更新下文的提示正文，不改 Prompt 参数 |
| 签发目录（`Capabilities.catalog/1`） | 71 项 → 71 项 | 增 0／减 0；完整目录及授权键相等，工具 `aliases` 均为空 |

以下为当时的历史对账：其中七个草稿本历史授权键自 RINTO-262 起不再出现在签发目录，存量凭据中的这些键由管理员手工移除。

保留有效的 **13 个**异名工具键：七个 `tool:workset_*`（list、create、update、archive、restore、document_create、document_update）、五个 `tool:requirement_*`（list、create、update、transition、set_estimate）及 `tool:attachment_download_url`。它们只授权现行协议名，不是旧名别名。不迁移或重写已存授权。

隔离协议用例共 119 个旧名：84 个由 PR 删除、2 个由 RINTO-225 删除、19 个原历史清单里已无及 14 个基线后已无的名称。逐名以其历史同名 grant 校验不能发现、不能直调。以仍有效的旧键签发可访问对应现行工具。版本/工作稿索引、resolver 的目标详情工具授权、资源的规范 URI / 本站 HTTPS、当前/历史和同会话撤权均有回归覆盖。

## 四个公开 show 的结论

| 工具 | 本次结论 | 依据 |
|---|---|---|
| `document-show` | 保留 | 版本及工作稿索引与当前正文资源不同；后端文档快捷指令仍依赖它。 |
| `fact-show` | 本次保留 | 独立实测 `view=full` 的证据、标签、登记审计不在当前或历史 URI 投影内；没有调用方已获 Fact 模板授权且验证切换的证据。原 `skill-prepare` 只举 `fact-show` 为例，现补充独立授权的历史 URI 和按指定修订 ID 核对，保留已有工具授权的路径。 |
| `habit-show` | 本次保留 | 独立实测 `view=full` 的证据、标签、登记审计也不在当前或历史 URI 投影内；没有调用方已获 Habit 模板授权且验证切换的证据。同步移除了提示中“Habit 读取未开放”的旧说法。 |
| `skill-show` | 本次保留 | 隔离测试证明当前/历史正文与来源等价，且模板授权独立；没有调用方已获 Skill 模板授权且验证切换的证据。 |

核对了 RINTO-204 的交付与审查记录、后端内置提示及前端 `main@f1658f108a483b146e5ee7c6065311102c883342`。前端未见这些协议名的直接引用，不代表外部 Agent 或脚本已迁移；没有检查或操作真实 token。非 MCP 网页预设 `apps/rinto_pmo/lib/rinto_pmo/prompt_shortcuts/presets.ex` 的部分旧提示文本不在修改范围内。

## 104 个历史名称

1 项同名公开，21 项旧注册在新主线已无（原 19 项 + RINTO-225 两项），82 项隐藏注册由本 PR 移除；其余 2 个本 PR 删除名在「基线后增加过的非公开名」中。关联公开能力不是兼容别名，也不意味着输入输出等价。

| 基线协议名 | 对账结果 | 相关公开能力（非授权映射） | 保留边界 |
|---|---|---|---|
| `guide` | 本次移除隐藏注册 | — | 仅 Guides 工具和专用 MCP 引导 |
| `actor_list` | 本次移除隐藏注册 | — | 保留 actor 身份与认证 |
| `attachment_download_url` | 旧注册已无 | attachment-get_download_url | 保留 `tool:attachment_download_url` → `attachment-get_download_url` |
| `attachment_upload` | 旧注册已无 | attachment-prepare_upload | 不恢复旧入口；不动现行领域 |
| `project_list` | 新主线已无（RINTO-225） | — | 不恢复 Project 领域或接口 |
| `project_show` | 新主线已无（RINTO-225） | — | 不恢复 Project 领域或接口 |
| `bind_requirement_issue` | RINTO-222 时公开保留；RINTO-240 后旧协议名不可调用 | requirement-bind_multica_issue | 保留 `tool:bind_requirement_issue` → `requirement-bind_multica_issue` |
| `requirement_create` | 旧注册已无 | requirement-create | 保留 `tool:requirement_create` → `requirement-create` |
| `requirement_list` | 旧注册已无 | requirement-list | 保留 `tool:requirement_list` → `requirement-list` |
| `requirement_show` | 本次移除隐藏注册 | — | 保留 Requirements、Tracking 等在用逻辑 |
| `requirement_update` | 旧注册已无 | requirement-update | 保留 `tool:requirement_update` → `requirement-update` |
| `review_archive` | 本次移除隐藏注册 | — | 移除兼容名及参数/响应翻译 |
| `review_create` | 本次移除隐藏注册 | — | 移除兼容名及参数/响应翻译 |
| `review_document_create` | 本次移除隐藏注册 | — | 移除兼容名及参数/响应翻译 |
| `review_document_list` | 本次移除隐藏注册 | — | 移除兼容名及参数/响应翻译 |
| `review_document_revision` | 本次移除隐藏注册 | — | 移除兼容名及参数/响应翻译 |
| `review_document_revisions` | 本次移除隐藏注册 | — | 移除兼容名及参数/响应翻译 |
| `review_document_show` | 本次移除隐藏注册 | — | 移除兼容名及参数/响应翻译 |
| `review_document_update` | 本次移除隐藏注册 | — | 移除兼容名及参数/响应翻译 |
| `review_list` | 本次移除隐藏注册 | — | 移除兼容名及参数/响应翻译 |
| `review_restore` | 本次移除隐藏注册 | — | 移除兼容名及参数/响应翻译 |
| `review_show` | 本次移除隐藏注册 | — | 移除兼容名及参数/响应翻译 |
| `review_update` | 本次移除隐藏注册 | — | 移除兼容名及参数/响应翻译 |
| `workset_archive` | 本次移除隐藏注册 | draft_book-archive | 保留 `tool:workset_archive` → `draft_book-archive` |
| `workset_create` | 本次移除隐藏注册 | draft_book-create | 保留 `tool:workset_create` → `draft_book-create` |
| `workset_document_create` | 本次移除隐藏注册 | draft_book-document_create | 保留 `tool:workset_document_create` → `draft_book-document_create` |
| `workset_document_list` | 本次移除隐藏注册 | — | 保留 Reviews 与草稿本领域 |
| `workset_document_revision` | 本次移除隐藏注册 | — | 保留 Reviews 与草稿本领域 |
| `workset_document_revisions` | 本次移除隐藏注册 | — | 保留 Reviews 与草稿本领域 |
| `workset_document_show` | 本次移除隐藏注册 | — | 保留 Reviews 与草稿本领域 |
| `workset_document_update` | 本次移除隐藏注册 | draft_book-document_update | 保留 `tool:workset_document_update` → `draft_book-document_update` |
| `workset_list` | 本次移除隐藏注册 | draft_book-list | 保留 `tool:workset_list` → `draft_book-list` |
| `workset_restore` | 本次移除隐藏注册 | draft_book-restore | 保留 `tool:workset_restore` → `draft_book-restore` |
| `workset_show` | 本次移除隐藏注册 | — | 保留 Reviews 与草稿本领域 |
| `workset_update` | 本次移除隐藏注册 | draft_book-update | 保留 `tool:workset_update` → `draft_book-update` |
| `task_assign` | 本次移除隐藏注册 | — | 不动 Task context、REST/JSON |
| `task_cancel` | 本次移除隐藏注册 | — | 不动 Task context、REST/JSON |
| `task_claim` | 本次移除隐藏注册 | — | 不动 Task context、REST/JSON |
| `task_complete` | 本次移除隐藏注册 | — | 不动 Task context、REST/JSON |
| `task_create` | 本次移除隐藏注册 | — | 不动 Task context、REST/JSON |
| `task_delete` | 本次移除隐藏注册 | — | 不动 Task context、REST/JSON |
| `task_list` | 本次移除隐藏注册 | — | 不动 Task context、REST/JSON |
| `task_release` | 本次移除隐藏注册 | — | 不动 Task context、REST/JSON |
| `task_reopen` | 本次移除隐藏注册 | — | 不动 Task context、REST/JSON |
| `task_show` | 本次移除隐藏注册 | — | 不动 Task context、REST/JSON |
| `task_start` | 本次移除隐藏注册 | — | 不动 Task context、REST/JSON |
| `task_stats` | 本次移除隐藏注册 | — | 不动 Task context、REST/JSON |
| `task_sync` | 本次移除隐藏注册 | — | 不动 Task context、REST/JSON |
| `task_update` | 本次移除隐藏注册 | — | 不动 Task context、REST/JSON |
| `doc_annotate` | 旧注册已无 | document-create_annotation | 不恢复旧入口；不动现行领域 |
| `doc_annotation` | 旧注册已无 | document-get_annotation | 不恢复旧入口；不动现行领域 |
| `doc_annotation_reply` | 旧注册已无 | document-reply_annotation | 不恢复旧入口；不动现行领域 |
| `doc_annotations` | 旧注册已无 | document-list_annotations | 不恢复旧入口；不动现行领域 |
| `doc_backlinks` | 旧注册已无 | document-list_backlinks | 不恢复旧入口；不动现行领域 |
| `doc_classify` | 旧注册已无 | document-classify | 不恢复旧入口；不动现行领域 |
| `doc_contentions` | 旧注册已无 | 旧冲突提案流程不恢复 | 不恢复旧入口；不动现行领域 |
| `doc_create` | 旧注册已无 | document-create | 不恢复旧入口；不动现行领域 |
| `doc_list` | 旧注册已无 | document-list | 不恢复旧入口；不动现行领域 |
| `doc_proposal` | 旧注册已无 | document-get_proposal | 不恢复旧入口；不动现行领域 |
| `doc_proposals` | 旧注册已无 | document-list_proposals | 不恢复旧入口；不动现行领域 |
| `doc_propose` | 旧注册已无 | 新文档写入流程；不恢复旧提案 | 不恢复旧入口；不动现行领域 |
| `doc_show` | 旧注册已无 | document-show / document-get_content | 不恢复旧入口；不动现行领域 |
| `reference_read` | 本次移除隐藏注册 | — | 保留 resolver 与目标授权判断 |
| `reference_resolve` | 旧注册已无 | reference-resolve | 保留 resolver 与目标授权判断 |
| `search` | 本次移除隐藏注册 | — | 保留 Search、Web 查询 |
| `calibration` | 本次移除隐藏注册 | planning-calibration（新契约） | 保留校准领域 |
| `history` | 本次移除隐藏注册 | — | 保留计划/历史查询领域 |
| `schedule` | 本次移除隐藏注册 | — | 保留 Calendar / Schedule |
| `job_show` | 本次移除隐藏注册 | — | 保留 Jobs/Oban 与 JSON |
| `label_cleanup` / `label-cleanup` | RINTO-268 完全移除 | 无 | 无清理或删除能力 |
| `label_create` / `label-create` | RINTO-268 完全移除 | property-write | 新授权，不映射；名称与选项持久化为小写 |
| `label_list` | 本次移除隐藏注册 | label-list | 保留同一 KnowledgeAPI operation |
| `habit_archive` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、Habits |
| `habit_confirm` | 本次移除隐藏注册 | habit-confirm | 保留 KnowledgeAPI、Habits |
| `habit_label_bind` | 本次移除隐藏注册 | habit-bind_label | 保留 KnowledgeAPI、Habits |
| `habit_label_list` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、Habits |
| `habit_label_unbind` | 本次移除隐藏注册 | habit-unbind_label | 保留 KnowledgeAPI、Habits |
| `habit_list` | 本次移除隐藏注册 | habit-list | 保留 KnowledgeAPI、Habits |
| `habit_register` | 本次移除隐藏注册 | habit-register | 保留 KnowledgeAPI、Habits |
| `habit_search` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、Habits |
| `habit_show` | 本次移除隐藏注册 | habit-show | 保留 KnowledgeAPI、Habits |
| `habit_skill_read` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、Habits |
| `habit_update` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、Habits |
| `skill_confirm` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、SkillRevisions |
| `skill_label_bind` | 本次移除隐藏注册 | skill-bind_label | 保留 KnowledgeAPI、SkillRevisions |
| `skill_label_list` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、SkillRevisions |
| `skill_label_unbind` | 本次移除隐藏注册 | skill-unbind_label | 保留 KnowledgeAPI、SkillRevisions |
| `skill_list` | 本次移除隐藏注册 | skill-list | 保留 KnowledgeAPI、SkillRevisions |
| `skill_review_source` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、SkillRevisions |
| `skill_show` | 本次移除隐藏注册 | skill-show | 保留 KnowledgeAPI、SkillRevisions |
| `skill_submit` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、SkillRevisions |
| `skill_update` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、SkillRevisions |
| `fact_archive` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、Facts |
| `fact_confirm` | 本次移除隐藏注册 | fact-confirm | 保留 KnowledgeAPI、Facts |
| `fact_label_bind` | 本次移除隐藏注册 | fact-bind_label | 保留 KnowledgeAPI、Facts |
| `fact_label_list` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、Facts |
| `fact_label_unbind` | 本次移除隐藏注册 | fact-unbind_label | 保留 KnowledgeAPI、Facts |
| `fact_list` | 本次移除隐藏注册 | fact-list | 保留 KnowledgeAPI、Facts |
| `fact_propose_correction` | 本次移除隐藏注册 | fact-propose_correction | 保留 KnowledgeAPI、Facts |
| `fact_register` | 本次移除隐藏注册 | fact-register | 保留 KnowledgeAPI、Facts |
| `fact_retry_embedding` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、Facts |
| `fact_search` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、Facts |
| `fact_show` | 本次移除隐藏注册 | fact-show | 保留 KnowledgeAPI、Facts |
| `fact_skill_read` | 本次移除隐藏注册 | — | 保留 KnowledgeAPI、Facts |
## 基线后增加过的非公开名
| 协议名 | 处置 |
|---|---|
| `requirement_tracking` | 本次移除隐藏注册；ResourceDetails 仍调用 Tracking.summary。 |
| `requirement_status_log` | 本次移除隐藏注册；保留状态日志领域。 |
| `requirement_transition` | main 历史名，旧注册已无；保留新协议和原 grant。 |
| `requirement_set_estimate` | main 历史名，旧注册已无；保留新协议和原 grant。 |
| `doc_pin_proposal` | 合入的开发分支历史曾定义，未见于此区间 main 第一父链的工具表；现无注册，不再删。 |
| `doc_publish_draft` | 合入的开发分支历史曾定义，未见于此区间 main 第一父链的工具表；现无注册，不再删。 |
| `doc_revision` | 合入的开发分支历史曾定义，未见于此区间 main 第一父链的工具表；现无注册，不再删。 |
| `doc_revisions` | 合入的开发分支历史曾定义，未见于此区间 main 第一父链的工具表；现无注册，不再删。 |
| `doc_save_working_copy` | 合入的开发分支历史曾定义，未见于此区间 main 第一父链的工具表；现无注册，不再删。 |
| `doc_working_changes` | 合入的开发分支历史曾定义，未见于此区间 main 第一父链的工具表；现无注册，不再删。 |
| `doc_working_copy` | 合入的开发分支历史曾定义，未见于此区间 main 第一父链的工具表；现无注册，不再删。 |
| `requirement_estimate_history` | 合入的开发分支历史曾定义，未见于此区间 main 第一父链的工具表；现无注册，不再删。 |
| `requirement_estimate_request` | 合入的开发分支历史曾定义，未见于此区间 main 第一父链的工具表；现无注册，不再删。 |
| `requirement_estimate_request_show` | 合入的开发分支历史曾定义，未见于此区间 main 第一父链的工具表；现无注册，不再删。 |
| `requirement_estimate_resolve` | 合入的开发分支历史曾定义，未见于此区间 main 第一父链的工具表；现无注册，不再删。 |
| `requirement_estimate_retry` | 合入的开发分支历史曾定义，未见于此区间 main 第一父链的工具表；现无注册，不再删。 |

## 保留的实现边界

- 同步保留 RINTO-225 移除 Project 后的契约：需求、文档和校准不再按 Project 筛选或写入，需求资源不再输出 `project_id`。RINTO-186 拆分的 Fact/Habit 修订提案与审批结果事件保持新主线行为。

- `ReferenceTools` 只保留 resolver；`Resources` / `ResourceDetails` 仍由各领域读取并单独授权，不通过旧 read 或 resolver 借权。需求与草稿本模板 grant 仍不授权 resolver。
- `KnowledgeAPI` 留下 REST 操作及现行工具/模板仍使用的 schema、标签目录与响应预算。Fact、Habit、Skill、标签、索引和审计领域实现保持原样。
- `RequirementTools` 的写入响应仍使用完整详情；跟踪、状态日志、计划/校准、Reviews、任务、作业及其他非 MCP 调用链不变。旧指南仅作历史材料，不再嵌入或注册。
