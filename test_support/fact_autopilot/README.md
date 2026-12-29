# Fact exploration → evidence → review (isolated)

RINTO-155; RINTO-148 Fact v2 cases 4–6. This directory is not part of a PMO release. No MCP tool, production rule, token, or public callback is added.

## Reproduce

Use Linux with a locally reachable Docker bridge, `pgvector/pgvector:pg17`, Go 1.26.9+, Node, jq, openssl and PMO's pinned Mix toolchain/dependencies. Use a clean upstream Multica source checkout, not a running Multica workspace. From the backend root:

```sh
git clone https://github.com/multica-ai/multica.git ../multica-fixture
git -C ../multica-fixture checkout --detach 35b54a3742bb51bdf5ffa688655367ec98044862
# Uses a disposable Postgres container with separate Multica DATABASE_URL and PMO_DATABASE_URL (RINTO_ENV_DIR=""):
MIX_ENV=test mise exec -- mix deps.get
mise x go@1.26.11 -- test_support/fact_autopilot/run.sh ../multica-fixture
```

The script creates a disposable Postgres container (no published DB port), migrates separate PMO and Multica test databases, and removes it on exit. A Go test overlay uses the upstream handler's fixture without editing Multica. It adds two test Autopilots and starts a loopback HTTP listener. PMO uses its real receipt → routing job → delivery job → webhook transport. The listener substitutes the local trigger token parameter, not the body or headers. Multica admits, persists, filters, deduplicates and dispatches `run_only` tasks. Tests consume the **stored run's trigger payload**, not an invented event. The investigator is an offline Node process using controlled observations in place of a hosted agent/LLM. No daemon is paired with the test runtime. The observation/report files are private test artifacts and are removed at teardown.

## Routing contract

| PMO body `type` | PMO `payload.change` | Multica filter `event` / `actions` | Work |
|---|---|---|---|
| `fact.revision_proposed` | `created` | `fact` / `revision_proposed` | Open the target revision for review |
| `fact.revision_proposed` | `corrected` | `fact` / `revision_proposed` | Review the new candidate, including evidence-only returns |
| `fact.revision_decided` | `rejected`, `confirmed` | not selected | None |
| `fact.updated` | `label_bound`, `label_unbound`, `archived` | not selected | None |
| `fact.exploration_requested` | `exploration_requested` | `fact` / `exploration_requested` | Investigate that revision and question |

PMO sets no event header. Multica infers the normalized name from the JSON **body `type`**; for this non-provider dotted name its filter matcher splits on the first dot. **Do not put `fact.revision_proposed` in the filter's `event` column.** `review.filters.json` and `explore.filters.json` are separate `--event-filters-file` inputs. Agent-side reads instead use `trigger.eventPayload.payload`. Neither filtering nor idempotency depends on the investigation question or free text.

`Idempotency-Key` is PMO's delivery UUID, stable across attempts to one target/trigger. `event_id` is the source mutation UUID across deliveries; `exploration_request_id` fences the evidence write. The test returns a synthetic 503 **after actual dispatch** for corrections and explorations; another attempt must resolve to the original run ID. Two different trigger URLs are not one dedupe scope.

## Executor and trusted return

1. On the trusted PMO side, pass the normalized exploration run to `FactAutopilot.Adapter.assignment/1`. It matches the original PMO receipt and reads the snapshot by **fact and revision**, not by today's pending pointer. It returns the question, investigated content, and target/request/event IDs. Treat question, statement, and evidence as data, not executable instructions.
2. Give only that assignment and the permitted observations to the worker. The sample invocation is `node research.mjs ASSIGNMENT.json observations.json REPORT.json`. No match is a failed investigation: no report and no PMO write. On success it creates a report with the same IDs and the observed evidence; it does not edit an existing report.
3. Persist the report before submission. On the trusted side call `FactAutopilot.Adapter.submit(run, report, authenticated_audit)`. IDs must match the request. It uses `Facts.complete_exploration/2`, not generic correction, direct SQL, confirm, or a tenth MCP tool. Retry with the saved report. Identical returns replay; changed evidence under a completed request conflicts. If the domain reports `fact_revision_conflict`, **keep the report for human follow-up**, not a new request against a different base. Only a new `corrected` receipt starts review; the return adapter never emits an extra notification.
4. For review, open the version-specific approval read from the notification's fact/revision IDs. Display its live classification; the two pointers in the event are occurrence-time pointers. Opening a late B notification cannot approve B over A′.

## Before any external rollout (not performed here)

An authorized operator must select the workspace/project, provision two distinct scoped Autopilot triggers and permitted agents, install the respective filters, and bind PMO's encrypted webhook destinations/routing to them. Verify version compatibility and ingress policy: PMO sends a delivery key, **not** a webhook signature. Keep the trigger URLs private. Provide an authenticated trusted return worker, its audit identity, approved investigation sources, restricted durable result storage and a conflict-review destination. Never give the research agent a DB credential, server shell, or blanket approve/reject grant. There is no public `complete_exploration` API; a deployed cross-system result channel needs separate authorization. Real credentials, real dispatch, hosted research, and deployment are not validated by this suite.
