# Knowledge labels (RINTO-106)

Habits, facts and skills share one label catalogue. Each case-sensitive `(name, value)` pair has a stable UUID until it is deleted. Explicit creation trims surrounding whitespace. Inputs must be nonblank and fit within 128 UTF-8 bytes for `name` and 256 for `value`. `project` is an ordinary label name: labels neither imply project ownership nor change permissions, and are not inherited from source records.

## MCP operations

Use a [scoped MCP credential](deploy/mcp-credentials.md) on `/mcp`. Each tool below requires its own `tool:<name>` grant (for example, `tool:habit-bind_label`). `tools/list` shows only the tools granted to that credential. Replace placeholders with actual UUIDs.

| Tool | Example arguments and result |
| --- | --- |
| `label-list` | `{}`, `{"k":"topic"}`, or `{"k":"topic","v":"release"}`. Lists catalogue entries, including unbound labels, ordered by name and value. Filters are exact and case-sensitive. |
| `label-create` | `{"name":"topic","value":"release"}`. Explicit governance; returns the existing entry if the pair already exists. |
| `habit-bind_label` / `fact-bind_label` / `skill-bind_label` | `{"id":"<record_id>","label_id":"<label_id>"}`. Binds the existing label and returns its catalogue entry. |
| `habit-unbind_label` / `fact-unbind_label` / `skill-unbind_label` | `{"id":"<record_id>","label_id":"<label_id>"}`. Returns `{"unbound":true}` only when a binding was removed. |
| `habit-show` / `fact-show` | `{"id":"<record_id>","view":"full"}`. Includes direct `labels` in the effective record; add `"include_revisions":true` when exact revision history is needed. |
| `skill-show` | `{"id":"<record_id>"}`. Includes direct `labels` alongside current content and source references. |
| `skill-export` | `{"id":"<skill_id>"}` exports the current `SKILL.md`; add `"format":"archive"` for a base64 ZIP. Does not export labels, source references, or attachments. Use `skill-show` to read labels. |
| `habit-list` / `fact-list` / `skill-list` | `{"label_ids":["<label_id>"]}`. Returns an array of effective records or Skill summaries. Add `"label_match":"any"` to match any of several labels (default `all`). |
| `label-cleanup` | `{}` to preview, or `{"execute":true}` to delete currently unused labels; add `id` to scope either operation to one UUID. |

MCP list filters take a non-empty `label_ids` array; omit the property to leave the list unfiltered. A single valid but unknown label UUID matches nothing. The old underscore names and separate per-record label-list tools are retired. The current tools do not accept the former list parameters `label_id`, `archived`, `confirmed`, `include_pending` or `view:"effective"`. The Web projection below has its own management filters.

The bearer-authenticated REST equivalents are `GET /api/v1/labels` (same `k`/`v` query filters), `POST /api/v1/labels` (`name`/`value` JSON), and `POST /api/v1/labels/cleanup` (same `id`/`execute` JSON). A used or missing ID matches nothing during cleanup; an invalid ID is rejected, never treated as a bulk request.

Bind by existing label UUID only. If classification finds an unambiguous existing pair, look it up with `label-list` first. Creating an entry for an unknown label requires an explicitly authorized governance action; binding never creates one. Both the legacy REST write routes and the MCP bind-by-pair arguments have been removed.

Binding is additive. Repeating a bind while the relation exists neither duplicates it nor records another binding event. The current MCP bind tools do not accept `request_id`; binding again after an unbind is a new binding. An unknown record or label at bind time returns `not_found`. Unbinding leaves the label in the catalogue.

Cleanup previews do not reserve labels. Execution rechecks all three resource types atomically; a binding on an archived record still protects its label. Removing a binding changes neither the content or confirmation state nor the provenance of the resource.

## Web observation

The former knowledge REST catalogue and binding endpoints are retired. The knowledge-library page uses its authenticated, **read-only** projection:

- `GET /api/v1/knowledge-library?tab=habit&label_id=<label_id>` (also `tab=fact` or `tab=skill`) returns matching `records` and the shared `labels` catalogue. For habits and facts, `confirmed` and `archived` can be combined with the label filter.
- `GET /api/v1/knowledge-library?tab=habit&id=<record_id>` returns `detail`, its directly bound `labels` and `changes`. A record may have no labels.

No project-to-label migration or inference is performed. See [Knowledge Library](KNOWLEDGE_LIBRARY.md) for current reads and confirmation. The former `guide` tool is retired, and `review_habit_candidates` is not published. The independently granted `skill-prepare` prompt only prepares instructions; it does not read or change records or labels.
