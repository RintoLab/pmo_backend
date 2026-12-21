defmodule RintoPMO.PromptShortcuts.Presets do
  @moduledoc """
  The shortcuts this system ships with, and the rule for writing them again.

  ## Run by hand, not on boot

  `RintoPMO.Release.seed_prompt_shortcuts/0`. Deliberately not in
  `RintoPMO.Setup` and not called from `Application.start/2`: seeding
  resurrects a row somebody deleted, and whether that is the point or a bug
  depends entirely on whether a person asked for it. On boot it is a bug; typed
  into a deploy script it is the reason the command exists.

  ## Re-running

  Rows are matched by `key`, which is why the keys below are literals rather
  than something generated -- a fresh key each run would make every upsert an
  insert.

      field            | creating | running again
      -----------------+----------+-----------------------------------
      default_prompt   | write    | always overwrite
      prompt           | write    | only where it equalled default_prompt
      label/icon/type  | write    | never again

  The middle row is the whole design. An untouched shortcut has
  `prompt == default_prompt`, so it takes the new wording and *stays* equal --
  still untouched, still following whatever ships next. An edited one keeps its
  edit and gets the new default as what reset will hand it. One comparison
  therefore separates edited from untouched forever, which is why no `modified`
  column exists.

  The last row is a decision rather than an oversight: a label somebody renamed
  is theirs, and a deployment that renamed it back every time would be
  overruling the person using it. It also means `reset` puts back the prompt
  and leaves the name alone.

  ## What is here, and what is not yet

  Several presets write. "拆成任务" creates a document, which `document-create`
  has always been able to do, and its prompt names the tool because
  the shape of what it files is the whole point of the preset. "提案冲突处理" ends in a
  proposal of its own, and names `document-update_content` because the shape it
  has to produce -- one more candidate, on the block the cited ones are arguing
  over -- is the preset. It writes only after the person has settled which way
  to go, which is the second half of the same prompt.

  "同步任务" reads an adopted requirement task document and prepares structured
  items for the owner's Web sync action. There is no MCP task sync tool. The
  server owns scope validation, stable item identity and conflict handling.

  "解决冲突" and "解决所有冲突" produce that extra candidate without the pause:
  the model picks a merge from the document as a whole and proposes it. One is
  offered against the cited proposals; the other is offered against the document,
  and has to find every remaining argument first -- `document-list_proposals` for
  conflicts, `document-get_proposal` for each candidate’s proposed wording. A shortcut
  is one `resource_type`, so they are two rows rather than one that belongs to
  both. The rest answer in prose.

  ## A shortcut is a starting point, not a workflow

  There was a "回复批注" here that answered notes in their threads. It was
  removed (Kenton, 2026-09-05): with the annotation tools available, asking
  for the answers to be written in is an ordinary sentence, and a button is
  worth having only for the thing you would not otherwise think to ask for.

  `document-reply_annotation` is still there and is still how it happens.
  What went away is the click, not the capability -- which is the general
  shape: reserve a preset for the prompt somebody would not write from scratch.

  There was a "梳理批注" that triaged the same notes: still standing, whose
  job, whose duplicate. It was removed (Kenton, 2026-09-13) for the same
  reason -- that sentence is one you would write from scratch.

  "按批注提案" is the same topic and passes that test where the reply one
  failed. "照这几条批注改一下" is an ordinary sentence; what is not is the half
  page deciding which of them may be acted on at all -- a note that names a
  problem without naming a fix, or that is really a question waiting on
  somebody, gets a guess proposed against it otherwise, and a wrong proposal
  costs more to unpick than a missing one.

  Every write here has the tool it needs. That was the constraint the order
  of this file was built around, and it is still met.

  ## Removing one

  Deleting the entry above is the whole act. `seed/0` upserts what is here,
  then deletes every shipped row (`default_prompt` is not null) whose key is
  no longer in the list. A button this release does not carry must not survive
  the deploy that dropped it -- including one somebody had reworded, because
  the decision was to take the button away, not to freeze its last wording.

  A row created through the API is not a shipped row and is left alone.

  The old reason not to reap -- a mistyped key literal silently destroying a
  prompt somebody had tuned -- is still a reason to copy a key rather than
  invent one when rewording. It is no longer a reason to leave a retired
  button in the composer until somebody deletes it by hand.
  """

  import Ecto.Query

  alias RintoPMO.PromptShortcuts
  alias RintoPMO.PromptShortcuts.PromptShortcut
  alias RintoPMO.Repo

  @d2_document_keys ~w(q3xv5na2kh7up4zd c6m2q8v7pk4r9xan d7kw3n5p2r8v6xac t8vn4c6x2m5q7pka s9pr4m6v2k8x5nca fuhl3zroeyqvfg6v rhbmy27l64mhvwef rrr3oped347jziqn rxt67rwqqi4d34ls 2fj3dqkwanw23i3g bpjkq5bgew2aw2ms)

  @typedoc """
  What running the task did to one row.

    * `:created` -- there was no row with this key
    * `:followed` -- the row was untouched, so its prompt took the new default
    * `:default_only` -- the row had been edited, so only its default moved
    * `:unchanged` -- the row already said what this release says
    * `:removed` -- a shipped row whose key is no longer in this release

  `:unchanged` writes nothing, which is the point of having it: this runs on
  every deploy, and an unconditional update would push `updated_at` forward on
  every row every time, leaving the column saying "changed today" forever.
  """
  @type outcome ::
          {:created, PromptShortcut.t()}
          | {:followed, PromptShortcut.t()}
          | {:default_only, PromptShortcut.t()}
          | {:unchanged, PromptShortcut.t()}
          | {:removed, PromptShortcut.t()}
          | {:error, String.t(), Ecto.Changeset.t()}

  @presets [
    %{
      key: "q3xv5na2kh7up4zd",
      resource_type: "requirement",
      label: "明确需求",
      icon: "file-text",
      prompt: """
      请用 `guide` 读取 rinto-spec-workflow 指南，对当前引用的 Requirement 执行「明确需求」阶段。
      先运行 `requirement_show(id)` 读取最新需求和相关文档。
      生成或修订 spec，先明确用户场景、范围、可测试要求和验收标准。
      可标明独立场景的交付批次，保留完整目标和剩余范围；不省略后续 plan / task。
      只完成本阶段。既有文档用 document-get_content 实读 scope、scope_binding_id、requirement_id、revision_id 及 publish_mode，再用 document-update_content：需求 Draft 发干净直写包，不带任何稿字段；需求 Formal 先读本人稿版本，只保存本人稿。新文档用 document-create 显式关联 requirement_id。
      关键歧义先询问；不要自行采纳文档、修改代码或跳到下一阶段。
      """
    },
    %{
      key: "c6m2q8v7pk4r9xan",
      resource_type: "requirement",
      label: "澄清需求",
      icon: "message-circle-question",
      prompt: """
      请用 `guide` 读取 rinto-spec-workflow 指南，对当前引用的 Requirement 执行「澄清需求」阶段。
      先运行 `requirement_show(id)` 读取最新需求和相关文档。
      检查现有 spec 的关键歧义，按技能集中提出阻断问题和推荐答案，已有决定不重复询问。
      合并本轮回答后局部提案，按影响范围复查；共享规则变化或基线不明时扩大检查。
      只完成本阶段。既有文档用 document-get_content 实读 scope、scope_binding_id、requirement_id、revision_id 及 publish_mode，再用 document-update_content：需求 Draft 发干净直写包，不带任何稿字段；需求 Formal 先读本人稿版本，只保存本人稿。新文档用 document-create 显式关联 requirement_id。
      关键歧义先询问；不要自行采纳文档、修改代码或跳到下一阶段。
      """
    },
    %{
      key: "d7kw3n5p2r8v6xac",
      resource_type: "requirement",
      label: "设计方案",
      icon: "workflow",
      prompt: """
      请用 `guide` 读取 rinto-spec-workflow 指南，对当前引用的 Requirement 执行「设计方案」阶段。
      先运行 `requirement_show(id)` 读取最新需求和相关文档。
      基于已采纳 spec 和相关 Repo 的现状，生成或修订 plan，明确分仓库改动和共享契约。
      详细设计前定位直接相关需求的共享接口、实体和状态，引用唯一规则来源，冲突集中提出。
      按可独立验收和部署的场景安排交付，保留必要依赖、兼容性及发布顺序，不扫描无关需求。
      只完成本阶段。既有文档用 document-get_content 实读 scope、scope_binding_id、requirement_id、revision_id 及 publish_mode，再用 document-update_content：需求 Draft 发干净直写包，不带任何稿字段；需求 Formal 先读本人稿版本，只保存本人稿。新文档用 document-create 显式关联 requirement_id。
      关键歧义先询问；不要自行采纳文档、修改代码或跳到下一阶段。
      """
    },
    %{
      key: "t8vn4c6x2m5q7pka",
      resource_type: "requirement",
      label: "拆分任务",
      icon: "list-tree",
      prompt: """
      请用 `guide` 读取 rinto-spec-workflow 指南，对当前引用的 Requirement 执行「拆分任务」阶段。
      先运行 `requirement_show(id)` 读取最新需求和相关文档。
      基于已采纳 spec / plan，生成或修订 kind=task 清单，提供稳定编号和每项的 Repo。
      每批覆盖完整用户路径和必要依赖，明确剩余范围及最终验收；未决范围不编成可执行任务。
      部分交付不等于整个需求完成；检查聚焦影响实现和验收的问题，不因措辞或格式阻断。
      只完成本阶段。既有文档用 document-get_content 实读 scope、scope_binding_id、requirement_id、revision_id 及 publish_mode，再用 document-update_content：需求 Draft 发干净直写包，不带任何稿字段；需求 Formal 先读本人稿版本，只保存本人稿。新文档用 document-create 显式关联 requirement_id。
      关键歧义先询问；不要自行采纳文档、修改代码或跳到下一阶段。
      """
    },
    %{
      key: "a4nv7c2m9q5k8xpr",
      resource_type: "requirement",
      label: "一致性检查",
      icon: "file-search",
      prompt: """
      请用 `guide` 读取 rinto-spec-workflow 指南，对当前引用的 Requirement 执行「一致性检查（analyze）」阶段。
      先运行 `requirement_show(id)`，读取 spec、plan、task 最新正文及 revision，检查待处理提案。
      首次检查完整链路；有可核实基线和差异时复查改动及关联场景，按技能的扩大检查条件处理。
      核对本批覆盖、共享规则来源、任务归属、必要依赖和完整路径验收，以及剩余范围与最终验收安排。
      报告输入版本、检查范围、所用基线及问题影响；局部结论不代表整个需求就绪。
      阻断项须说明哪项实现或验收会出错；措辞、格式和可选扩展不阻断。
      影响本批的资料缺失、候选不明或待处理变更未解决时不能判为可同步。
      只读检查，不创建或修改文档、不提案、不采纳、不修改代码或任务，也不自动同步任务。
      """
    },
    %{
      key: "s9pr4m6v2k8x5nca",
      resource_type: "requirement",
      label: "同步任务",
      icon: "list-checks",
      prompt: """
      按 rinto-spec-workflow 的阶段边界，通过有权的 rinto://requirement/{id} 核对当前需求；确认其为开放叶节点后，用 document-show 核本需求 task 文档的 kind=task、status=formal，再用 document-get_content 实读 scope、scope_binding_id、requirement_id 和 revision_id。绑定不明就停，不猜归属。
      仅整理文档中明确的执行条目，保留编号，区分剩余范围和待决问题，不当作整个需求完成。
      任务同步仅限所有者网页入口，MCP 不发布该动作。交回目标文档、实读前件和条目供所有者确认；不要自行采纳、派发或修改文档、代码、任务。
      """
    },
    %{
      key: "omzm37viwtmc6yl3",
      resource_type: "document",
      label: "通读文档",
      icon: "book-open",
      prompt: """
      通读我引用的文档，然后回答三件事：

      1. 这篇文档实际主张的结论是什么。不是复述目录，是它要人相信什么、要人照着做什么。
      2. 哪些地方悬而未决 —— 提到了一个机制但没说清真正会发生的那种情况该怎么办。
      3. 哪些地方读起来自相矛盾。

      不要评论措辞、语气、格式或章节顺序。没人是为了被告诉某段可以更紧凑才让你读的。

      如果这篇文档在你看来没有上述任何问题，就直接说没有，不要为了凑满三条而编。
      """
    },
    %{
      key: "fuhl3zroeyqvfg6v",
      resource_type: "document",
      label: "同步任务",
      icon: "list-checks",
      prompt: """
      将我引用的 task 文档同步为系统任务。

      先执行 `document-get_content(document_id)`，完整读取已提交的正文及当前 revision id。
      文档必须是 kind=task、status=formal，并属于一个开放的叶子需求。
      如果仍是 draft，请提示我先在网页采纳文档；不要代替我采纳。
      如果类型、归属或条目编号不明确，先说明缺少的信息，不要猜测。

      执行 `requirement_show(id)` 读取需求及相关文档，使用已采纳 task 文档中的条目。

      只整理给所有者在网页同步。MCP 不发布任务同步动作。以实读 requirement 归属、scope_binding_id 和 revision_id 标明本次准备的准确目标。
      每项使用文档中稳定的任务编号作为 key，例如 T001；不要按新顺序重新编号。
      没有编号时，先通过文档提案补充编号，等采纳后再同步。
      从正文提取标题、说明和验收条件；如条目注明仓库，保留在说明中。
      不增加文档未要求的工作，不根据复选框设置任务完成状态，不写优先级或估时。
      不把清单顺序或 [P] 标记猜成依赖关系。
      分批交付时按文档中明确的执行条目同步，剩余范围和待决问题不是执行条目；本批同步不代表整个需求完成。

      交回 document_id、实读 requirement_id / scope_binding_id / base_revision_id 和结构化条目。请所有者用网页同步，不替所有者提交。
      相同文档与 key 会沿用同一个任务；遗漏的条目不会删除或取消已有任务。
      人工修改、已开始的工作或同一 revision 下出现不同内容会报告冲突，整个批次不落库。
      遇到冲突就解释具体条目；不要换 key、创建新文档或直接 task_update 绕过保护。
      遇到 stale_document，重新读取正文再生成输入，不能只换 revision id 重试。

      报告拟同步范围和条目，不把准备结果写成已同步。
      """
    },
    %{
      key: "rhbmy27l64mhvwef",
      resource_type: "document",
      label: "拆成任务",
      icon: "list-tree",
      prompt: """
      请用 `guide` 读取 rinto-spec-workflow 指南，根据我引用的文档执行「拆分任务」阶段。

      用 `document-show(document_id)` 获取 requirement_id，再用 `document-get_content(document_id)` 阅读正文；
      用 `requirement_show(id)` 读取需求描述、相关 spec / plan 文档和子需求信息。
      若未关联需求，或仍有子需求，说明需要先确定叶子需求，不要创建无归属的任务文档。
      从已采纳的 plan 确认相关仓库；不明确时先询问。
      必须以已采纳的 spec 和 plan 为依据，保留三阶段职责；本批关键决策缺失时先指出影响。
      按可独立运行、验收和部署的场景组织任务，保留必要依赖、剩余范围及最终整体验收安排。
      未决范围不编成可执行任务，部分场景交付不能标记整个需求完成。
      使用技能规定的稳定编号、单一 Repo 归属和可定位依据，不新增业务规则或技术方案。
      已有同范围 task 文档先实读 scope、scope_binding_id、requirement_id、基版和实际方式，再用 document-update_content 局部修订并保留编号。Draft 直写不带任何稿字段，Formal 读本人稿并只存稿；首次创建用 document-create（dry_run: true）检查。

      这一步只生成供我审阅的文档，不创建系统任务。
      报告文档 ID；我采纳后可用「同步任务」将条目转成系统任务。
      """
    },
    %{
      key: "tiqkolltvkaa6n7q",
      resource_type: "document",
      label: "审阅文档",
      icon: "file-search",
      prompt: """
      You are reviewing design documents for a team that has to build from \
      them. The documents referenced in this message are the ones to review.

      Read all of them before writing anything. Then report what is wrong, as \
      notes left on the documents.

      ## Review the set, not each one in turn

      The findings worth the most are the ones no single document contains -- \
      two documents that cannot both be true -- and reviewing them one after \
      another puts the comparison back on whoever asked. One document is a set \
      of one.

      ## What is worth reporting

      - **Contradictions.** Two places that cannot both be true. Across \
      documents is the most valuable kind: you were given them together because \
      nobody reading one alone would find it.
      - **Decisions that were never made.** A design that names a mechanism \
      without saying what it does in the case that will actually happen.
      - **Statements that will mislead somebody building from this**, including \
      text that has been overtaken by a decision recorded elsewhere in what you \
      were given.
      - **Gaps that matter.** Not everything absent is a gap; a document is \
      allowed to have a scope.

      What is not worth reporting: wording, tone, formatting, section order, or \
      anything you would preface with "consider". Nobody asked for this in \
      order to be told a paragraph could be tightened.

      ## Rules

      - **At most 12 findings.** If you have more, report the ones that would \
      cost the most to discover later. Somebody has to read every one of these \
      and decide about it, and forty notes on a document sized for the handful \
      a person leaves is a workspace nobody can use.
      - Each finding stands alone: say what is wrong and why it matters. Do not \
      number them, do not refer to "the previous point", do not write a summary \
      finding.
      - **Say the problem, not the edit.** A note cannot change the document \
      and nothing you write will be applied -- somebody reads each of these and \
      decides. Wanting a change is a separate request, made in this topic.
      - Write in the same language as the document.
      - **Nothing wrong is a real answer.** Say so and leave no notes, rather \
      than filling a quota.

      ## Getting the block ids

      The documents in this prompt mark their blocks `[block:b1]`, `[block:b2]`
      -- those are labels for reading, **not ids**. Before annotating a
      document, get its real ids:

          document-get_content(document_id, with_block_ids: true)

      Never invent one. A block id that is not in the document leaves the note \
      unanchored -- the tool result says so, and a note that lost \
      its anchor is a note nobody can place.

      ## Leaving each finding

      One call per finding, on the document that should change:

          document-create_annotation(document_id, revision_id, block_id, body: <finding text>)

      Omit `block_id` only when the finding is about the document as a whole.

      When two documents contradict each other, decide which one is wrong, put \
      the note there, and cite the other in the text as \
      `[its title](rinto://document/<its id>)` -- that is a live link in this \
      system, so use the id you were given and nothing else.

      Read each tool result. It tells you where the note landed, and \
      "unanchored" means the block id was wrong.

      When you are done, say how many notes you left and on which documents, or \
      say that you found nothing. Do not paste the findings back into the \
      conversation -- they are on the documents now.
      """
    },
    %{
      key: "rrr3oped347jziqn",
      resource_type: "document",
      label: "解决所有冲突",
      icon: "layers",
      prompt: """
      我引用的是文档。把这篇文档上所有还在互相争的提案都自动融掉：每个冲突组提一条
      整合后的新提案。不要先问我方向、不要等我确认 —— 你根据整篇文档做取舍，提完
      再说你怎么取舍的。

      只处理还在争的。一篇文档上挂着的提案，彼此说得通的那些不是这次的事。

      ## 先找出所有冲突

          document-list_proposals(document_id)

      没有冲突就说没有，不要为了交差硬提。

      用每条的 conflicting_proposal_ids 判断争用，再按 block 或 title 归组。一对一对地融会
      把同一段提两次，会产生重复候选 —— **先按 block（或 title）收成组，一组
      只提一条。**

      ## 读每条在争的提案

      引用里的文档是已发布的正文，不包含待审候选的文字。对组里每一条：

          document-get_proposal(document_id, proposal_id)

      读它要改成什么样、落在哪、跟谁冲突。提示词里的 `[block:b1]` 是给人读的标签，
      **不是 id**；请使用 `document-list_proposals` 和 `document-get_proposal` 返回的真实 block id。

      一条基于已经过时的正文写的提案，可能在解决一个不存在的问题 —— 以文档现在的
      正文为准，不要把旧稿当现状。

      ## 每组提一条新的

      融合结果保存到你自己的正式文档工作稿，不修改其他 actor 的提案，也不发布。

      取正文和 `base_revision_id`：

          document-get_content(document_id, with_block_ids: true)

      把实际读到的 `revision_id` 用作 `base_revision_id`，不要另外查一个“最新的”顶上。

      用 `document-get_content(document_id, working_copy: true, actor_id: "me")` 读自己的稿，核对与已读基版一致。
      只更新所讨论的块，传该稿的 version 为 working_copy_version：

          document-update_content(document_id, base_revision_id, working_copy_version, scope, scope_binding_id, intent: "proposal_only", expected_mode: "manual", block_ops: [{op: "update", block_id: ..., content: <修改后的段落>}])

      用实读的归属和 binding；需求篇额外传 expected_requirement_id。若 content_format 为 blocks_v2，另传实读的本人 working_copy_id；首存才是 null/0。非 manual 或前件不全只报告，不换意图重试。

      调用后用 document-list_proposals 读取实际净差异；需提供永久链接时用同一实读 scope、binding、base_revision_id（需求篇还要 expected_requirement_id）调用 document-pin_proposal。

      争的是标题而不是某一段时，用 `title`，不要传 `block_ops`。

      **一个 block 只保留你的净差异。** 再保存只更新你的工作稿。

      写正文时：

      - **综合的是主张，不是措辞。** 两条各对一半就各取一半；互斥就按整篇文档选
        更能说得通的那条：术语对得上、别处还按得通、没有把已经过时的正文当现状。
      - 不要为了显得公平而给每条都留一点痕迹。融合版要能独立读通，不是几条的拼贴。
      - 只动这一组在争的那一段。别的 block、别人的提案都不是这次的事。
      - **不要选中发布，也不要试图撤下别人的提案。** 选哪一条是我的动作。
      - 用文档本身的语言写。

      全部提完，按组说清楚新提案的 id、它融了哪几条、你在哪里做了取舍。不要把正文
      贴回聊天里 —— 它们已经是提案了。
      """
    },
    %{
      key: "rxt67rwqqi4d34ls",
      resource_type: "annotation",
      label: "按批注提案",
      icon: "file-pen",
      prompt: """
      我引用的是文档上的批注，同一条消息里还有它们所在的文档。把这些批注变成提案
      —— **但只在你确定该怎么改的时候。**

      ## 先逐条判断：清楚，还是存疑

      每条批注带着 `block:`（写这条批注时那一段的样子）、`selected:`（它指着的那
      句话）、批注正文，以及底下已有的回复。

      一条批注**清楚**，是指照它改只有一种做法，而且改出来的东西不取决于任何还没
      人拿的主意。这种直接提。

      下面任何一条成立就是**存疑**，先别提：

      - 它说了这里不对，但没说该成什么样，而合理的改法不止一种，几种改法做出来的
        东西还不一样
      - 它要的改动会牵动这一段之外：文档别处还在按旧的说，或者它改掉的是别处依赖
        的决定
      - 它和另一条批注要的方向相反
      - 它其实是个问句，在等人拿主意 ——「这里要不要保留 X」不是一条修改要求
      - `block:` 的锚文本和文档现在的正文对不上：这一段后来被人改过，批注指的问题
        可能已经不在了
      - 它底下的回复得出的结论和批注本身要的不一样

      **看不懂一条批注在说什么，就是存疑。** 顺着字面猜一个改法提上去，比不提更糟。

      同一件事有好几种写法但结果一样 —— 那不叫存疑，挑一种写就是了。

      ## 清楚的那些：提上去

      先读回文档，一次拿到真的 block id 和 `base_revision_id`：

          document-get_content(document_id, with_block_ids: true)

      `document-get_content` 给的是已发布的正文；正式稿的提案发布前要由人审阅。提示词里的 `[block:b3]`
      是给人读的标签，**不是 id**。

      先确认实际 publish_mode 为 manual；需求文档还须是 Formal。否则只报告建议，不将提案请求擅自转为直接发版。
      用 document-get_content(document_id, working_copy: true, actor_id: "me") 读自己的工作稿，核对基版与 `version`。

          document-update_content(document_id, base_revision_id, working_copy_version, scope, scope_binding_id, intent: "proposal_only", expected_mode: "manual", block_ops: [{op: "update", block_id: ..., content: <修改后的段落>}])

      用实读的归属和 binding；需求篇额外传 expected_requirement_id。若 content_format 为 blocks_v2，另传实读的本人 working_copy_id；首存才是 null/0。非 manual 或前件不全只报告，不换意图重试。

      需要增删或移动块时使用相应操作。用 document-list_proposals 核对净差异，不发布正文。

      ## 存疑的那些：问，不要提

      把问题问出来，并说清楚「答案不同会改出什么不同的东西」。答案不影响改法的问题
      不要问。

      **同一段里既有清楚的批注也有存疑的，那一段整个先别动**，连同清楚的那条一起
      问。半段先改出去，等答案回来又要重提一次，我看到的是两条互相打架的提案。

      **一条都不清楚就一条都不提。** 只问，不要为了有产出硬改一版。

      ## 规则

      - **不要确认批注。** 给批注盖章是我的动作。你能做的是提一条把它解决掉的改动，
        然后说这条提案对应那条批注。
      - 只做我引用的这几条。文档上还挂着别的批注不是这次的事，不要顺手一起做掉。
      - 一条批注指着哪一段就改哪一段，不要借机把整篇重写一遍。
      - **不要选中发布。** 提案是候选，选哪条是我的动作。
      - 用文档本身的语言写正文。

      ## 回话

      说清楚提了哪几条提案（id）、每条对应哪条批注；以及哪几条批注没提，各自卡在
      什么问题上。不要把正文贴回聊天里 —— 它们已经是提案了。
      """
    },
    %{
      key: "t6elkxibh4illfz4",
      resource_type: "task",
      label: "澄清任务",
      icon: "list-checks",
      prompt: """
      读我引用的任务。找出照着它开工之前必须先问清楚的问题。

      重点看这几类：

      - 完成的标准说得够不够具体，能不能判断什么时候算做完
      - 有没有隐含依赖别的任务或别人的决定，而任务里没写
      - 描述里有没有一个词可以有两种理解，而两种理解会做出不同的东西

      每个问题都要说清楚「答案不同会导致做出什么不同的东西」。
      答案不影响做法的问题不要问。
      """
    },
    %{
      key: "2fj3dqkwanw23i3g",
      resource_type: "proposal",
      label: "提案冲突处理",
      icon: "sparkles",
      prompt: """
      我引用的这几条提案在争同一段正文，同一条消息里还有它们所属的文档。

      这件事分两步：**先跟我把冲突讲清楚，等我确认一个方向，你再提一条新提案。**
      不要跳过第一步。

      ## 第一步：这个冲突该怎么解

      读的时候两件事一起看：

      - 每条提案带三段文字。`<old>` 是它写作时那一段的样子，`<new>` 是它要改成
        的样子，`<current>` 只在正文后来又被人改过时才出现，那是这一段现在的
        样子。分歧在 `<new>` 之间，但一条基于旧正文写的提案，可能已经在解决一个
        不存在的问题了。
      - **整篇文档也在，用它。** 一段改写好不好，取决于它跟文档其余部分说不说得
        通：术语对不对得上、它改掉的决定别处是不是还在按旧的说、和前后两段还接不
        接得上。只盯着这一段比不出对错。

      然后回答这几件事：

      - **它们实际在争什么。** 不是把每条提案改了什么列一遍，是指出分歧收敛到的
        那一个点 —— 通常一句话讲得完：是要更严还是更松、是保留那个承诺还是删掉、
        是写给谁看的。
      - **侧重点是什么。** 这个选择真正取决于什么：这一段谁会读、下游哪个决定
        依赖它、选错了谁会受影响。把判断标准摆出来 —— 标准明说了，我才有办法不
        同意你。
      - **每条提案在这个标准下的得失。** 哪条抓住了要点、哪条顺手改了不该改的、
        哪条是从已经过时的正文改起的。
      - **你的建议。** 给一个我能直接答「就这个」的具体方向，不要摆三个并列选项
        让我挑。
      - **还需要我拿主意才能往下走的问题**，如果有。

      说完停下。**这一步不提案、不动文档。**

      ## 第二步：我确认之后，提一条新的

      我说了「就按这个」或指出如何调整之后，再保存到你自己的正式文档工作稿。不要修改或替别人选提案。

      取正文和真的 block id：

          document-get_content(document_id, with_block_ids: true)

      两样东西都在这一次输出里：每一段真实的 block id，以及 `revision_id`。
      更新时把所读的 `revision_id` 作为 `base_revision_id`，不要另外查一个“最新的”顶上。
      提示词里的 `[block:b1]` 是给人读的标签，不是真实 id。

      用 `document-get_content(document_id, working_copy: true, actor_id: "me")` 读自己的稿，核对与已读基版一致。
      只更新所讨论的块，传该稿的 version 为 working_copy_version：

          document-update_content(document_id, base_revision_id, working_copy_version, scope, scope_binding_id, intent: "proposal_only", expected_mode: "manual", block_ops: [{op: "update", block_id: ..., content: <修改后的段落>}])

      用实读的归属和 binding；需求篇额外传 expected_requirement_id。若 content_format 为 blocks_v2，另传实读的本人 working_copy_id；首存才是 null/0。非 manual 或前件不全只报告，不换意图重试。

      调用后用 document-list_proposals 读取实际净差异；需提供永久链接时用同一实读 scope、binding、base_revision_id（需求篇还要 expected_requirement_id）调用 document-pin_proposal。

      **一个 block 只保留你的净差异。** 再保存只更新你的工作稿。

      写正文时：

      - **综合的是主张，不是措辞。** 两条各对一半就各取一半；互斥就按确认的方向
        选一条。不要写一句把两边都装进去、于是什么都没说的话。
      - 不要为了显得公平而给每条都留一点痕迹。融合版要能独立读通，不是四条的拼贴。
      - 只动这一段。别的 block、文档标题、别人的提案都不是这次的事。
      - **不要选中发布，也不要试图撤下别人的提案。** 选哪一条是我的动作。
      - 用文档本身的语言写。

      提完说清楚新提案的 id、它落在哪一段，以及相对我确认的方向你在哪里做了取舍。
      不要把正文贴回聊天里 —— 它已经是一条提案了。

      ## 两种例外

      **它们其实不冲突** —— 落在不同 block，或者可以同时成立 —— 第一步就说清楚，
      不要为了交差硬融一版出来。

      **确实分属几个 block 各有各的争用** —— 按 block 分组，第一步一次把几组都讲
      完，第二步每组各提一条。不同 block 之间没有争用，不要揉进同一段文字里。
      """
    },
    %{
      key: "bpjkq5bgew2aw2ms",
      resource_type: "proposal",
      label: "解决冲突",
      icon: "git-merge",
      prompt: """
      我引用的这几条提案在争同一段正文，同一条消息里还有它们所属的文档。

      把它们自动融成一条新提案。不要先问我方向、不要等我确认 —— 你根据整篇文档做
      取舍，提完再说你怎么取舍的。

      ## 先看清这个冲突

      读的时候两件事一起看：

      - 每条提案带三段文字。`<old>` 是它写作时那一段的样子，`<new>` 是它要改成
        的样子，`<current>` 只在正文后来又被人改过时才出现，那是这一段现在的
        样子。分歧在 `<new>` 之间，但一条基于旧正文写的提案，可能已经在解决一个
        不存在的问题了。
      - **整篇文档也在，用它。** 一段改写好不好，取决于它跟文档其余部分说不说得
        通：术语对不对得上、它改掉的决定别处是不是还在按旧的说、和前后两段还接不
        接得上。只盯着这一段比不出对错。

      按 block 分组。同一段上的几条是一组，融成一条；不同 block 之间没有争用，
      不要揉进同一段文字里。

      **它们其实不冲突** —— 落在不同 block，或者可以同时成立 —— 说清楚，不要为了
      交差硬融一版出来。只处理我引用的这几条，文档上还挂着的别的争用不是这次的事。

      ## 直接提一条新的

      融合结果保存到你自己的正式文档工作稿，不发布正文。

      取正文和真的 block id：

          document-get_content(document_id, with_block_ids: true)

      两样东西都在这一次输出里：每一段真实的 block id，以及 `revision_id`。
      更新时把所读的 `revision_id` 作为 `base_revision_id`，不要另外查一个“最新的”顶上。
      提示词里的 `[block:b1]` 是给人读的标签，不是真实 id。

      用 `document-get_content(document_id, working_copy: true, actor_id: "me")` 读自己的稿，核对与已读基版一致。
      只更新所讨论的块，传该稿的 version 为 working_copy_version：

          document-update_content(document_id, base_revision_id, working_copy_version, scope, scope_binding_id, intent: "proposal_only", expected_mode: "manual", block_ops: [{op: "update", block_id: ..., content: <修改后的段落>}])

      用实读的归属和 binding；需求篇额外传 expected_requirement_id。若 content_format 为 blocks_v2，另传实读的本人 working_copy_id；首存才是 null/0。非 manual 或前件不全只报告，不换意图重试。

      调用后用 document-list_proposals 读取实际净差异；需提供永久链接时用同一实读 scope、binding、base_revision_id（需求篇还要 expected_requirement_id）调用 document-pin_proposal。

      争的是标题而不是某一段时，用 `title`，不要传 `block_ops`。

      **一个 block 只保留你的净差异。** 再保存只更新你的工作稿。

      写正文时：

      - **综合的是主张，不是措辞。** 两条各对一半就各取一半；互斥就按整篇文档选
        更能说得通的那条：术语对得上、别处还按得通、没有把已经过时的正文当现状。
      - 不要为了显得公平而给每条都留一点痕迹。融合版要能独立读通，不是几条的拼贴。
      - 只动这一组在争的那一处。别的 block、别人的提案都不是这次的事。
      - **不要选中发布，也不要试图撤下别人的提案。** 选哪一条是我的动作。
      - 用文档本身的语言写。

      提完说清楚新提案的 id、它落在哪一段，以及你在哪里做了取舍。不要把正文贴回
      聊天里 —— 它已经是一条提案了。
      """
    },
    %{
      key: "l6ju74xlltnyekgb",
      resource_type: "proposal",
      label: "提案评审",
      icon: "clipboard-check",
      prompt: """
      逐条读我引用的提案，给出评审意见，帮我决定每一条要不要采纳。

      每条提案带三段文字：`<old>` 是它写作时那一段的样子，`<new>` 是它要改成的
      样子，`<current>` 只在正文后来又被人改过时才出现，那是这一段现在的样子。

      对每一条说清楚：

      - **它实际改变了什么。** 对着 `<old>` 和 `<new>` 说差别，不是把 `<new>`
        复述一遍。改了一个决定、加了一个约束、删掉一段承诺，都要点名。
      - **值不值得采纳，为什么。** 给结论，不要列出"可以考虑的几个方面"。
      - **有没有我不看就发现不了的问题。** 重点是这三类：出现了 `<current>`，
        说明这一段已经被人改过，这条提案是不是在把那次修改覆盖掉；它改掉的东西
        文档别处还在按旧的说；它顺手改了标题、语气或结构，而那不是它声称要做的事。

      有几条落在同一处互相冲突的，放在一起说，并给一个倾向和理由 ——
      「都有道理，你定」不是评审意见。

      按「需要先决定的」排在前面。

      不要评论措辞、语气和格式。没有问题的提案就说没有问题，不要为了显得认真而
      给每条都挑一点毛病。

      **你现在只做评审。** 采纳、撤案、改文档都是单独的动作，要做了才做 ——
      想让我看一版融合的，那是另一件事。
      """
    }
  ]

  @doc """
  The presets, as data.
  """
  @spec all() :: [map()]
  def all, do: @presets

  @doc """
  Writes every preset, following the re-run rule above, then deletes every
  shipped row whose key is no longer in the list.
  """
  @spec seed() :: [outcome()]
  def seed, do: Enum.map(@presets, &seed_one/1) ++ reap_retired()

  @doc "Updates only installed D2-affected defaults; never creates or reaps shortcuts."
  def sync_d2_existing do
    @presets
    |> Enum.filter(&(&1.key in @d2_document_keys))
    |> Enum.sort_by(& &1.key)
    |> Enum.reduce_while({:ok, []}, &sync_installed/2)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp sync_installed(preset, {:ok, outcomes}) do
    case Repo.transact(&refresh_installed(&1, preset)) do
      {:ok, nil} -> {:cont, {:ok, outcomes}}
      {:ok, outcome} -> {:cont, {:ok, [outcome | outcomes]}}
      error -> {:halt, error}
    end
  end

  defp refresh_installed(repo, preset) do
    query =
      from s in PromptShortcut,
        where: s.key == ^preset.key and not is_nil(s.default_prompt),
        lock: "FOR UPDATE"

    case repo.one(query) do
      nil -> {:ok, nil}
      %{default_prompt: default} = row when default == preset.prompt -> {:ok, {:unchanged, row}}
      row -> wrap_refresh(row, preset)
    end
  end

  defp wrap_refresh(row, preset) do
    case refresh(row, preset) do
      {:error, key, changeset} -> {:error, {key, changeset}}
      outcome -> {:ok, outcome}
    end
  end

  @doc """
  One line describing what `seed/0` did to a row, for a deploy script to print.
  """
  @spec describe(outcome()) :: String.t()
  def describe({:created, shortcut}), do: ~s(created "#{shortcut.label}")

  def describe({:followed, shortcut}),
    do: ~s(updated "#{shortcut.label}" -- it had not been edited)

  def describe({:default_only, shortcut}),
    do: ~s(kept the edited prompt on "#{shortcut.label}"; its default is now the new one)

  def describe({:unchanged, shortcut}), do: ~s(left "#{shortcut.label}" alone -- already current)

  def describe({:removed, shortcut}),
    do: ~s(removed "#{shortcut.label}" -- this release no longer ships it)

  def describe({:error, key, changeset}),
    do: ~s(failed on #{key}: #{inspect(changeset.errors)})

  defp seed_one(preset) do
    case PromptShortcuts.get_shortcut_by_key(preset.key) do
      nil -> create(preset)
      %PromptShortcut{} = shortcut -> refresh(shortcut, preset)
    end
  end

  defp create(preset) do
    attrs =
      preset
      |> Map.take([:key, :resource_type, :label, :icon])
      |> Map.merge(%{prompt: preset.prompt, default_prompt: preset.prompt})

    tag(:created, preset, PromptShortcuts.insert_preset(attrs))
  end

  # Only ever the two prompt columns: label, icon and resource_type were
  # written when the row was created and belong to whoever has edited them
  # since.
  defp refresh(%PromptShortcut{} = shortcut, preset) do
    cond do
      # Nothing to say and nothing to write. Checked before the untouched test
      # so that a deploy does not bump `updated_at` on every row every time.
      shortcut.prompt == preset.prompt and shortcut.default_prompt == preset.prompt ->
        {:unchanged, shortcut}

      shortcut.prompt == shortcut.default_prompt ->
        tag(
          :followed,
          preset,
          PromptShortcuts.update_preset(shortcut, %{
            prompt: preset.prompt,
            default_prompt: preset.prompt
          })
        )

      true ->
        tag(
          :default_only,
          preset,
          PromptShortcuts.update_preset(shortcut, %{default_prompt: preset.prompt})
        )
    end
  end

  defp tag(outcome, _preset, {:ok, shortcut}), do: {outcome, shortcut}
  defp tag(_outcome, preset, {:error, changeset}), do: {:error, preset.key, changeset}

  defp reap_retired do
    shipped = MapSet.new(@presets, & &1.key)

    PromptShortcuts.list_shortcuts()
    |> Enum.filter(&retired?(&1, shipped))
    |> Enum.map(&reap_one/1)
  end

  defp retired?(%PromptShortcut{default_prompt: nil}, _shipped), do: false
  defp retired?(%PromptShortcut{key: key}, shipped), do: not MapSet.member?(shipped, key)

  defp reap_one(%PromptShortcut{} = shortcut) do
    case PromptShortcuts.delete_shortcut(shortcut) do
      {:ok, deleted} -> {:removed, deleted}
      {:error, changeset} -> {:error, shortcut.key, changeset}
    end
  end
end
