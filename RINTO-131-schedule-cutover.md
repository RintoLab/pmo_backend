## RINTO-131 schedule cutover — v1.2 / v1.2.2

PR #70 now stores a schedule intent (`requirements.planned_start_on`, the
earliest requested day) and its reserved day/minute rows. Do not release
the requirement planning UI separately from backend #70. Do not interpret
an intent date as the actual allocation date. Changing priority or removing
another leaf does not re-pack existing commitments.

### Existing v1.1 plans

The v1.1 schema stored an earliest day, not assigned slots or insertion
order. The new migration accepts an empty set of intents, but refuses to
migrate any populated v1.1 schedule. It acquires a table lock before checking,
creates no rows on refusal, and does not overwrite or delete existing plans.
Rollback to dynamic packing also refuses when committed rows exist.

If a v1.1 environment has actually been used, freeze scheduling writes for
the export and review before cutover (do not run an unapproved conversion):

1. Inventory the old intents with a read-only query:
   ```sql
   SELECT id, project_id, planned_start_on
   FROM requirements
   WHERE planned_start_on IS NOT NULL
   ORDER BY planned_start_on, id;
   ```
2. From that same v1.1 snapshot, export the week-board day allocations and
   retain the estimates and work calendar. Extend the read windows until
   each estimate is fully accounted for; list excluded or unallocated
   intents separately. Do not treat `planned_start_on` as the old result.
3. In an isolated copy, replay a candidate order agreed with the planner
   against v1.2, preserving its calendar and requested dates. Diff
   `(requirement_id, day, minutes)` in both directions. List removed and
   added day allocations and skips per ID, then get approval for any change
   before preparing a separate data cutover. The ordinary migration must
   not be used to silently re-pack an existing schedule.

Examples of differences, not an inventory of production data:

| Inputs | v1.1 plan | v1.2 plan |
| --- | --- | --- |
| 65 minutes, Friday 20 left, Monday free | Fri 20 + Mon 45 | Mon 65 |
| 70 minutes, Friday 60 left, Monday reserved in full | Fri 60 + Tues 10 | Tues 70; Fri 60 remains available |
| Already assigned Monday after another leaf used Friday | May shift to Friday when the other leaf completes | Stays on Monday |

### Web / MCP contract

- Read the schedule's top-level `today` as an ISO date for the Shanghai
  planning day. Use it for week anchoring, today's highlight and the
  current-week default; never convert an explicit plan date to a UTC
  midnight or to the viewer's local day. Existing timestamp display rules
  do not change.
- `conflict_minutes` on each day reports excess over current calendar
  capacity. The weekly value sums those daily excesses. Do not drop or move
  existing rows when rendering a conflict.
- A write searches at most 52 weeks from the requested date (the existing
  week-board maximum window). No complete fit means `no_capacity` in the
  POST skip list, or HTTP 422 `schedule_no_capacity` on PATCH / re-estimate.
  An unsuccessful move or re-estimate leaves the previous commitment
  intact. Auth and exact-date list reads use the existing endpoints.
- MCP clients should use the same domain commands and date semantics; no
  MCP schedule tools are added here.
