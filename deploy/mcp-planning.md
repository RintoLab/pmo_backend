# RINTO-143 · 估算与校准试行契约

依据《RINTO-143 试行实施计划 v4》。目标基线：`pmo_backend/main@8e7f153`。只供隔离验证，不授权部署或切换排期。

| MCP 入口 | 独立 grant | 用法 |
|---|---|---|
| `prompts/list` / `prompts/get` | `prompt:planning-estimate_requirement` | 按 `name` 取指南 v1，无参数。宿主用自身权限取得并另行提供需求描述、验收范围、层级；本入口不读需求、不调模型、不写数据。 |
| `tools/list` / `tools/call` | `tool:planning-calibration` | 只读已完成未归档的叶子，不导出需求明细，包括重做完成前的有效区间。 |

`GET /api/v1/mcp-tokens/catalog` 分别在 `prompts`（`kind: "prompt"`）及 `tools`（`kind: "tool"`）列出两个条目。签发或 PATCH 全量替换 `capability_keys`；删除一个键不影响保留的键，下一请求即按新授权检查。鉴权沿用系统级工具范围，不引入项目 ACL；项目参数是筛选，不是授权。撤回 `server.ex` 两个发布键并重启即可停用，无需改数据。

## 校准参数与结果

- 可省略全部参数。日期为 UTC `YYYY-MM-DD`（含首尾），`to` 默认今天，`from` 默认往前 83 天（共 84 天）。最长两个日历年。`split_on` 是晚批首日，须晚于 `from` 且不晚于 `to`；默认按日期平分，奇数天多的一天在晚批。单日窗口不可回测。按**最后**完成日期归组，不纳入当前已重开的需求。
- `project_id` 为项目 UUID。`label_ids` 为最多 50 个直接绑定标签 UUID（去重，空集不筛选）；`label_match` 为 `any`（默认）或 `all`。不继承父标签。有效空集是零样本，参数无效明确报错。
- `filters` 回显实际筛选。`overall`、`weeks`（按 UTC 周一）、`difficulty_complexity`（按 D 与 C；缺值为 `null`）均含 `total`、`comparable`、`missing_estimate`、`missing_actual`、`missing_complexity`、`zero_baseline`。各档另有 `median_expected_minutes`、`median_actual_minutes`，取相同可比样本。各缺失计数独立，不保证互斥。
- 仅在正基准、有可靠单项实绩的成对样本上返回 `expected_minutes`、`actual_minutes`、`actual_to_expected_ratio`、`mean_absolute_error_minutes`；无可比样本时这些指标为 `null`。单项实绩来自按序连续的完成日志，累计分析、执行及验收（含返工），排除等待。缺失单项时段不均摊、不当作零；有有效记录但同刻进出处理阶段可为真实零。
- `backtest` 包含 `split_on`、`early_samples`、`late_samples`、`computable`、`minutes_per_point`、`product_mae_minutes`、`pert_mae_minutes`。任一批无合格样本，不返回试算数值。使用早批实际总分钟 ÷ 早批 D×C 总点数，只在同一晚批上比较两法。末次估值不是历史初估；观测比率及回测均不自动成为个人系数或正式排期公式。

**隔离样例**：E=20/40、A=30/30，`actual_to_expected_ratio=1.0`、`mean_absolute_error_minutes=10.0`。乘积纯计算样例：早批 D=2/C=2/A=40，晚批 D=3/C=2/E=75/A=65，得到每点 10 分钟、乘积 MAE 5、PERT MAE 10；改晚批 A=80 不改变早批的 10。

**复杂度依赖**：基线需求 schema、迁移、`Estimates.replace/2` 与 `Estimates.current/1` 只支持 O/L/P/D；未发现可依赖的 C 读版本。本版本 `complexity_available: false`，C 全部未知，日常总体和按周诊断正常，乘积计算仅在纯函数样例验证。需求域提供可空 1–5 整数、原子替换（旧写方省略 C 时清空，而非沿用旧 C）、父项不评分及可读版本后，才能接入真实的 C 并校验含 C、缺 C、越界回滚及完整生命周期。未发布需求写能力，未建校准表、试验表，不改排期，无部署。
