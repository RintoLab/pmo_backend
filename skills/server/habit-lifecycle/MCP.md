# 习惯与正式 skill 的使用流程

## 开工：只采用与当前工作相符的规则

- 有可靠的任务上下文标签时，在 `label_list` 查它对应的 PMO 标签 UUID。按同一
  label_id 分别用 `habit_list`（confirmed=true、archived=false）和 `skill_list` 查候选。
  同标签只表示可能相关，既不表示强制执行，也不证明来源关系。
- 不能只靠标签排除旧规则。通过 `habit_skill_read` 读取现有已确认且未归档的习惯；
  需要逐条核对时用 `habit_list` 的确认和归档筛选，不带 label_id。缺少可靠标签时，
  用无筛选的 `skill_list` 找可能相关的正式成品。使用 `habit_show` 核对原文和参考，
  `skill_show` 核对成品及来源，再到成品位置读实际内容。
- 仅采用适用条目，不覆盖本任务的明确要求，不重复执行已被所选正式 skill 覆盖的
  habit。空结果可继续；读取失败或结果不完整不等同空库，说明未加载并暂停依赖的动作。

## 复盘：依据来源登记候选，不代替人工确认

- 用 MCP prompt **review_habit_candidates**（source 为复盘来源引用）做只读复盘，
  区分可复用做法、一次性决定和既有记录。
- 人选择候选后才用 `habit_register`，附同一来源引用、可核对的证据和稳定 request_id。
  如需分类再显式调用 `habit_label_bind`，不把标签当确认。登记不生效；由有权限的
  人通过 PMO 确认，评论同意与 prompt 都不能代替该步骤。

## 发布后：先登记实际成品，再归档已覆盖来源

- 用 MCP prompt **prepare_skill**（habit_ids 为逗号分隔 UUID）准备草稿，逐条比较覆盖、
  遗漏及冲突。建议标签只供选择，不自动继承或绑定。
- 由人审阅并按已有发布流程处理。确认成品已发布且有稳定 artifact_ref 后，显式调用
  `skill_record`，记录真实来源 habit IDs；用 `skill_show` 核对返回的 skill_id 与来源。
  如需打标，显式调用 `skill_label_bind`，标签与来源独立。
- 仅将确已覆盖且已登记来源的条目交给 `habit_archive`，并传入该 skill_id。
  发布或登记失败时保留原 habit；归档失败先核对来源和状态，再重试，不改成无 skill_id
  的独立归档。归档后原条目不再进入临时 skill，但仍可从正式 skill 回查。
