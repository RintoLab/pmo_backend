# 使用知识库：Fact、Habit、Skill

- Fact 陈述可核验的现状（例如某提交的标签查询只返回直接绑定项）。在设计、实现或
  审阅需要该依据时，用 `fact_search({label_id, q})` / `fact_list` 定位条目，再用
  `fact_show({id})` 查适用条件和证据。产物引用 `fact_id + revision_id`。Fact 不归属
  项目、不直接生成 Skill；必须遵守的仓库规则写在 AGENTS.md。
- Habit 说明触发条件和可重复的行动，例如改查询时用命中、排除用例验证。开工用
  `habit_list` / `fact_list` 的 `{view:"effective", label_id?, q?}` 取已确认且未归档
  的 `records`，可按标签和语义收窄，不传 `limit`。按返回顺序拼 Habit 的 `body`，或
  Fact 的 `subject`、非空 `applies_to`、`statement`；把适用内容放进本轮上下文，
  不作为常驻高权限指令。失败或超预算时说明没有完整加载，按标签或问题缩小范围。
  仅持有旧 grant 时暂用 `habit_skill_read` / `fact_skill_read`（兼容接口）。
- Skill 是经批准的确切成品。用 `skill_list`、`skill_show` 加载已确认的内容和来源；
  `include_pending: true` 仅用于核对候审内容。旧 Skill 的来源 Habit 新版获确认只
  请求复核，不停用自身未改的成品。

## 按需读取模板或指南

协调/需求用 `/mcp/pm`，设计/研究用 `/mcp/architect`，开发/测试/审阅用 `/mcp/dev`；
`/mcp/all` 也按凭据 grant 裁剪。调用 `initialize` 与 `tools/list` 核对实际能力。
支持 prompt 时用 `prompts/list` 找模板，例如
`prompts/get {name:"review_habit_candidates",arguments:{source:"<复盘引用>"}}` 或
`prepare_skill` 加 `{habit_ids:"<UUID1>,<UUID2>"}`。
只支持 tools 时用 `guide {name:"habit-lifecycle"}`，再用授权的 list/show 查重和
核实证据。没有 grant 就报告未核验；模板及 guide 都不读业务库、不代理写入或确认。

## 登记与标签

复盘找出可复用做法后，调用 `habit_register` 提交触发条件、做法、可查的来源和稳定
`request_id`；事实用 `fact_register` 并提供适用条件和证据。登记不等于确认。
登记成功或显式重分类后，使用 `label_list` 核对已有 UUID 或唯一匹配的完整
`(name,value)`（去首尾空白，区分大小写），再用 `*_label_bind({id,label_id,request_id})`。
稳定的绑定 request_id 只补同次失败项，不会因重放恢复后来主动解除的关系。只有单独
获授权的治理操作用 `label_create`；歧义、同义词、未知词单列，不猜、不继承来源标签。
确认 Habit 带 `expected_content_seq`，确认 Fact 带 `revision_id` 和显式
`expected_current_revision_id`（首次为 null）。只批准实际读取过的版本。

## 从 Habit 到 Skill

1. 用 `prepare_skill` 或本指南核对来源的正文、适用条件、证据、内容代次与已有成品。
   草稿应逐来源注明完全覆盖、部分覆盖或未覆盖；Fact 仅作有证据的依据。
2. 用 `skill_submit` 登记确切正文和评审来源
   `sources: [{habit_id, content_seq, fully_covered}]`。用 `skill_confirm` 确认所审
   `expected_content_seq`；确认后通过稳定 skill ID 及 `skill_show` 加载核对的成品。
   `skill_update` 改内容或来源会升代并停用，不能用旧批准放行。
3. 经核对仍完整覆盖新版来源时，用 `skill_review_source` 更新该来源的已核实代次。
   若必须改成品，则送审新代。只有确认、完整覆盖且关联的来源才通过
   `habit_archive`（传 `ids` 与 `skill_id`）归档；部分覆盖或登记失败不归档。
