# RINTO-146: Typed Fact/Habit revision storage

Design baseline: RINTO-146 description revision 5, including Kenton’s initial approval `01a246f6-2331-7401-bc4c-b83a0ae8b2ff`, the empty-Habit correction `01a2470b-386b-75a7-b97d-d238f595c30a`, S1/S2 `01a2473b-6be9-7678-b107-a8f1740219bd`, and the all-revisions correction `01a24741-568a-73c2-ad2e-11b8eed97d62`. Backend baseline: `main@4eab723`. This does not publish Habit MCP tools, restore the Habit prompt, change grants, or deploy anything.

## Contexts and provenance

- `RintoPMO.Knowledge.Facts` and `RintoPMO.Knowledge.Habits` select their type themselves. Default reads return only current confirmed, unarchived revisions; candidates and exact-revision approvals are separate. Tag lookups and mutations check the target type, and the database enforces the target type on both label tables and on Skill sources. Fact exploration remains Fact-only.
- `Habits.register/2` takes `statement`, `request_id`, optional `subject`, `applies_to` (free text) and `evidence`. `applies_to` can be omitted or cleared with `nil`. The actor is registration/review audit, not an owner. `Habits.propose/2` takes the confirmed `base_revision_id` and a fresh `request_id`; for a rejected initial proposal with no confirmed base, send an explicit `nil` base and the full new preference statement. `Habits.confirm/2` checks the exact `revision_id` and expected current pointer, and `Habits.reject/2` checks the exact live target. Habit read results include `habit_id`, `revision_id` and `content_seq`.
- Pending or rejected preferences do not move the formal pointer. On confirmation, `habit.revision_decided / confirmed` (as of RINTO-186) includes the revision and generation, then a Skill with an older source is flagged for review; the source identity/generation and Skill approval are unchanged. Explicit Skill source review is still required to advance coverage. RINTO-186 applies the same split to Fact and Habit; it preserves payloads. Habit events contain pointers and generation, not preference text.
- The existing Habit management/confirmation surface uses `HabitManagement` to keep its `body`/`content_seq` shapes and delivery-bound approval of that exact generation. All new writes use the typed revision store; no management data is stored separately. Replay of a confirmed target remains harmless. No new Habit HTTP or MCP routes are added.

## Read and edit surfaces

- REST knowledge-library lists include never-approved entries by default. Habit summaries choose the current confirmed revision, then the live pending revision, then the latest revision. The summary’s body, status and generation come from the same revision. REST detail also returns every revision (including the summary revision) and its classification. Fact REST retains its existing `current` / `pending` / `history` format.
- Public `fact-list` remains effective-only. For Fact MCP and both typed Contexts, `show` without `include_revisions`, or with `false`, is effective-only and returns `not_found` if none is effective. With `true`, the result includes `revisions` (all statuses, newest first), revision pointers and archive state. Existing top-level effective fields remain when applicable; if no revision is effective, there is no top-level revision body. The existing `view` selection still governs evidence and audit, and the original show grant still governs access. `fact-list_candidates` remains a distinct library-wide review query.
- Hidden `habit_update` retains the latest-generation conflict check but uses the confirmed snapshot as its edit base. A rejected first proposal is resubmitted on the same Habit with a complete body and without inherited fields. A still-pending first draft can be revised before approval. The management summary never overrides the latest-generation approval check. No REST edit endpoint, public Habit MCP tool, or new grant is introduced.

## Migration

`20261205161137_unify_habit_revisions.exs` defaults existing Facts to `fact`, leaving IDs, revisions, pointers and labels unchanged. It rewires the label and Skill source foreign keys to the typed store and drops the old `habits` table **only if empty**. The emptiness check runs while holding an exclusive lock; an unexpected row aborts the transaction with the original schema and data intact. There is no Habit backfill, backup table, or migration-history report. This does not remove normal revision snapshots of records created on the new store.

Use a coordinated cutover with a DB backup: old binaries still expect the `habits` table. If the emptiness check fails, stop and inspect the data; do not delete it just to make the migration pass. Rollback is a pre-migration restore, not `ecto.rollback`.

## Reproducible validation

Use isolated PostgreSQL/pgvector with `MIX_ENV=test`, a fresh `MIX_TEST_PARTITION`, and test-only DB credentials:

1. `mix ecto.create && mix ecto.migrate --to 20261204190203`; apply `test_support/fact_v2_migration.before.sql` to the test database.
2. `mix ecto.migrate`; apply `test_support/fact_v2_migration.after.sql` and `test_support/habit_revision_migration.after.sql` to check Fact preservation, the removal of the empty Habit store, and typed database constraints.
3. To exercise the refusal path in a separate fixture DB, stop at `20261204200708`, insert one test Habit in `habits`, and migrate. Verify the migration aborts, the row is unchanged, and `facts.type` has not been added.

Contracts are covered by `typed_knowledge_test.exs` (Contexts), `knowledge_read_contract_test.exs` (REST), `knowledge_lifecycle_test.exs` (hidden edit adapter fixture), and `fact_tools_test.exs` (public MCP).
