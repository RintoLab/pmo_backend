# RINTO-143 · 估算与校准试行契约

依据《RINTO-143 试行实施计划 v4》及工单确认的 v4.1 修订。只供隔离验证，不授权部署或切换排期。

| MCP 入口 | 独立 grant | 用法 |
|---|---|---|
| `prompts/list` / `prompts/get` | `prompt:planning-estimate_requirement` | 按协议名 `requirement-estimate` 取指南 v1，无参数。宿主用自身权限取得并另行提供需求描述、验收范围、层级；本入口不读需求、不调模型、不写数据。 |
| `tools/list` / `tools/call` | `tool:planning-calibration` | 只读已完成未归档的叶子，不导出需求明细，包括重做完成前的有效区间。 |

`GET /api/v1/mcp-tokens/catalog` 分别在 `prompts`（`kind: "prompt"`）及 `tools`（`kind: "tool"`）列出两个条目。签发或 PATCH 全量替换 `capability_keys`；删除一个键不影响保留的键，下一请求即按新授权检查。鉴权沿用系统级工具范围，不引入项目 ACL；项目参数是筛选，不是授权。撤回 `server.ex` 两个发布键并重启即可停用，无需改数据。

## 校准参数与结果

- 可省略全部参数。日期为 UTC `YYYY-MM-DD`（含首尾），`to` 默认今天，`from` 默认往前 83 天（共 84 天）。最长两个日历年。`split_on` 是晚批首日，须晚于 `from` 且不晚于 `to`；默认按日期平分，奇数天多的一天在晚批。单日窗口不可回测。按**最后**完成日期归组，不纳入当前已重开的需求。
- `project_id` 为项目 UUID。`label_ids` 为最多 50 个直接绑定标签 UUID（去重，空集不筛选）；`label_match` 为 `any`（默认）或 `all`。不继承父标签。有效空集是零样本，参数无效明确报错。
- `filters` 回显实际筛选。`overall`、`weeks`（按 UTC 周一）、`difficulty_complexity`（按 D 与 C；未估时两者为 `null`）均含 `total`、`comparable`、`missing_estimate`、`missing_actual`、`missing_complexity`、`zero_baseline`。各档另有 `median_expected_minutes`、`median_actual_minutes`，取相同可比样本。各缺失计数独立，不保证互斥。
- 仅在正基准、有可靠单项实绩的成对样本上返回 `expected_minutes`、`actual_minutes`、`actual_to_expected_ratio`、`mean_absolute_error_minutes`；无可比样本时这些指标为 `null`。单项实绩来自按序连续的完成日志，累计分析、执行及验收（含返工），排除等待。缺失单项时段不均摊、不当作零；有有效记录但同刻进出处理阶段可为真实零。
- `backtest` 包含 `split_on`、`early_samples`、`late_samples`、`computable`、`minutes_per_point`、`product_mae_minutes`、`pert_mae_minutes`。任一批无合格样本，不返回试算数值。使用早批实际总分钟 ÷ 早批 D×C 总点数，只在同一晚批上比较两法。回测要求完整估值和可靠实绩，允许有效的零基准；日常可比样本仍要求正基准。末次估值不是历史初估；观测比率及回测均不自动成为个人系数或正式排期公式。

**隔离样例**：E=20/40、A=30/30，`actual_to_expected_ratio=1.0`、`mean_absolute_error_minutes=10.0`。乘积纯计算样例：早批 D=2/C=2/A=40，晚批 D=3/C=2/E=75/A=65，得到每点 10 分钟、乘积 MAE 5、PERT MAE 10；改晚批 A=80 不改变早批的 10。

**复杂度存取（v4.1）**：需求域完整估值包含 O/L/P、D 和整数 `complexity`（1–5）；已有 REST 估值接口使用五字段一次替换，不兼容省略 C 的旧写方。缺失或非法整组拒绝，原值不变。未估叶子的整个估值为 `null`，报表直接读存值，不提供 `complexity_available`。父项不计独立估值，也不汇总 C。迁移只在原有数据满足首发前提（无未带 C 的完整估值）时成功，不回填或丢弃已有评分。RINTO-143 不发布需求写工具；需求工具见 [RINTO-137](mcp-publication.md#rinto-137-需求)。本试行不建校准表、试验表，不改排期。
