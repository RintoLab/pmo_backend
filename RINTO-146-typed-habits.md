# RINTO-146: Typed Fact/Habit revision storage

Design baseline: RINTO-146 description revision 2 and Kenton’s approval `01a246f6-2331-7401-bc4c-b83a0ae8b2ff`; backend baseline `main@4eab723`. This changes backend storage and Contexts only. It does not publish Habit MCP tools, restore the Habit prompt, change grants, or deploy anything.

## Contexts and provenance

- `RintoPMO.Knowledge.Facts` and `RintoPMO.Knowledge.Habits` select their type themselves. Formal reads return only current confirmed, unarchived revisions; candidates and exact-revision approvals are separate. Tag lookups and mutations check the target type, and the database enforces the target type on both label tables and on Skill sources. Fact exploration remains Fact-only.
- `Habits.register/2` takes `statement`, `request_id`, optional `subject`, `applies_to` (free text) and `evidence`. `applies_to` can be omitted or cleared with `nil`. The actor is registration/review audit, not an owner. `Habits.propose/2` takes the confirmed `base_revision_id` and a fresh `request_id`; for a rejected initial proposal with no confirmed base, send an explicit `nil` base and the full new preference statement. `Habits.confirm/2` checks the exact `revision_id` and expected current pointer, and `Habits.reject/2` checks the exact live target. Habit read results include `habit_id`, `revision_id` and `content_seq`.
- Pending or rejected preferences do not move the formal pointer. On confirmation, `habit.updated / confirmed` includes the revision and generation, then a Skill with an older source is flagged for review; the source identity/generation and Skill approval are unchanged. Explicit Skill source review is still required to advance coverage. Fact event names and payloads are unchanged. Habit events contain pointers and generation, not preference text.
- The existing Habit management/confirmation surface uses `HabitCompatibility` to keep its `body`/`content_seq` shapes and delivery-bound approval of that exact generation. It writes the same revisions; it no longer edits or approves a new version of an archived habit. Replay of an already confirmed target remains harmless. No new Habit HTTP or MCP routes are added.

## Migration and operator follow-up

`20261205161137_unify_habit_revisions.exs` is transactional. Run only during a coordinated backend cutover with a pre-migration DB backup: old writers still expect a table named `habits`. The migration takes exclusive locks; do not run old and new binaries against the same DB during the cutover. Rollback is a pre-migration restore, not `ecto.rollback`.

- Existing Facts default to `fact`; their IDs, revisions, pointers and bindings stay in place.
- Every Habit keeps its stable ID, the body actually stored at cutover and that body's original sequence. Its confirmation, embedding, registration/reference and archive metadata are preserved. An active/confirmed body becomes current, an active/unconfirmed body becomes pending, and an archived body is never reviewable. A confirmed archived body retains its pointer but does not appear in formal reads. Legacy rows remain intact in `legacy_habits`; the application no longer writes to that table. No migration approvals or events are emitted. Backfilled revision proposal audit uses the corresponding edit journal where available and otherwise carries registration audit, flagged `snapshot_backfilled` rather than asserting a historical proposal time.
- `skill_sources.(habit_id, covered_content_seq)` and coverage audit are unchanged. The new sequence high-water mark includes old references, so a missing old generation can never acquire unrelated new content. Where an old confirmed body was overwritten, there is **no** formal revision until a surviving candidate or a new replacement is explicitly confirmed; the prior known generation is still retained for Skill provenance. Do not point an unresolved source at the latest body. The frozen report lists these cases and source rows whose body is present but not confirmed:

  ```sql
  SELECT habit_id, content_seq, skill_id, reason
  FROM habit_history_migration_review
  ORDER BY habit_id, content_seq, skill_id, reason;
  ```

  Review the report with the data owner before deciding whether to recover text from an authoritative source or submit a replacement for approval. An ID present in both original tables would abort the migration without a rewrite; resolve that preflight collision explicitly rather than automatically reassign an identity.

## Reproducible validation

Use an isolated PostgreSQL/pgvector database with test-only credentials (`DB_HOST`, `DB_USER`, `DB_PASSWORD`). With `MIX_ENV=test` and a fresh `MIX_TEST_PARTITION=_habit_upgrade`:

1. `mix ecto.create && mix ecto.migrate --to 20261204200708`
2. Apply `test_support/habit_revision_migration.before.sql` with `psql` to `rinto_pmo_test_habit_upgrade`.
3. `mix ecto.migrate`; apply `test_support/habit_revision_migration.after.sql` to that database.
4. `mix run test_support/habit_revision_migration.verify.exs` verifies the migrated Context/Skill reads and sequence allocation (the test writes are rolled back).

The mixed-library checks are in `typed_knowledge_test.exs` (both Contexts and Skill provenance) and `fact_tools_test.exs` (actual MCP against test grants). Fact v2's prior upgrade fixtures (`test_support/fact_v2_migration.*.sql`) still apply with this migration in the chain.
