# Knowledge labels (RINTO-106)

Habits, facts and skills share one label catalogue. Each case-sensitive `(name, value)` pair has a stable UUID until it is deleted. Explicit creation trims surrounding whitespace. Inputs must be nonblank and fit within 128 UTF-8 bytes for `name` and 256 for `value`. `project` is an ordinary label name: labels neither imply project ownership nor change permissions, and are not inherited from source records.

## MCP operations

Use an MCP credential with the specific tool grants on `/mcp`. Discover the available tools with `tools/list`. Replace angle-bracket placeholders with the actual UUIDs.

| Tool | Example arguments |
| --- | --- |
| `label-list` | `{}`, `{"k":"topic"}`, or `{"k":"topic","v":"release"}` (exact, case-sensitive filters; includes unbound labels, ordered by name and value) |
| `label-create` | `{"name":"topic","value":"release"}` (explicit governance; returns the existing entry if the pair already exists) |
| `habit_label_list` / `fact_label_list` / `skill_label_list` | `{"id":"<record_id>"}` |
| `habit_label_bind` / `fact_label_bind` / `skill_label_bind` | `{"id":"<record_id>","label_id":"<label_id>","request_id":"<stable_binding_request_id>"}` |
| `habit_label_unbind` / `fact_label_unbind` / `skill_label_unbind` | `{"id":"<record_id>","label_id":"<label_id>"}` |
| `habit_list` / `fact_list` | `{"label_id":"<label_id>","archived":false}` (management list, regardless of confirmation) |
| `habit_list` / `fact_list` | `{"label_id":"<label_id>","view":"effective"}` (confirmed, unarchived content only) |
| `skill_list` | `{"label_id":"<label_id>"}` (approved by default; use `include_pending:true` to include candidates) |
| `label-cleanup` | `{}` to preview, or `{"execute":true}` to delete currently unused labels; add `id` to scope either operation to one UUID |

The bearer-authenticated REST equivalents are `GET /api/v1/labels` (same `k`/`v` query filters), `POST /api/v1/labels` (`name`/`value` JSON), and `POST /api/v1/labels/cleanup` (same `id`/`execute` JSON). A used or missing ID matches nothing during cleanup; an invalid ID is rejected, never treated as a bulk request.

Bind by existing label UUID only. If classification finds an unambiguous existing pair, look it up with `label-list` first. Creating an entry for an unknown label requires an explicitly authorized governance action; binding never creates one. Both the legacy REST write routes and the MCP bind-by-pair arguments have been removed.

Binding is additive and does not duplicate an existing relation. For a retried bind, reuse the optional `request_id`; replay does not restore a relation subsequently unbound. An unknown record or label at bind time returns `not_found`. An unknown but valid label UUID in a filtered list matches nothing, whereas omitting the label or setting it to `null` leaves the list unfiltered by label. Unbinding returns `{"unbound":true}` only when it removes a relation; the label remains in the catalogue.

Cleanup previews do not reserve labels. Execution rechecks all three resource types atomically; a binding on an archived record still protects its label. Removing a binding changes neither the content or confirmation state nor the provenance of the resource.

## Web observation

The former knowledge REST catalogue and binding endpoints are retired. The knowledge-library page uses its authenticated, **read-only** projection:

- `GET /api/v1/knowledge-library?tab=habit&label_id=<label_id>` (also `tab=fact` or `tab=skill`) returns matching `records` and the shared `labels` catalogue. For habits and facts, `confirmed` and `archived` can be combined with the label filter.
- `GET /api/v1/knowledge-library?tab=habit&id=<record_id>` returns `detail`, its directly bound `labels` and `changes`. A record may have no labels.

No project-to-label migration or inference is performed. See [Knowledge Library](KNOWLEDGE_LIBRARY.md) for confirmation and consumption, and fetch the MCP `guide` with `{"name":"habit-lifecycle"}` for the operator workflow. The `review_habit_candidates` and `skill-prepare` prompts can suggest existing labels; they do not query, create, bind or confirm records themselves.
