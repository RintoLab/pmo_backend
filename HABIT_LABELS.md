# Knowledge labels (RINTO-106)

Properties define one shared multi-select label catalogue for requirements, standalone documents, facts, habits and skills. Each option's stable UUID is its label ID. Names (globally) and values (within a key) are unique after trimming and applying the target PostgreSQL database's `lower`. Clients must not impose an additional Unicode case-folding rule. Renaming updates all references. Persisted keys and options cannot be deleted or archived. REST and MCP writes and text filters accept up to 4096 raw UTF-8 bytes per field (no NUL). After trimming and PostgreSQL `lower`, names must fit 1–128 bytes and values 1–256 bytes. Stored and returned values are lowercase. `project` is an ordinary label name: labels neither imply project ownership nor change permissions, and are not inherited from source records.

## MCP operations

Use a [scoped MCP credential](deploy/mcp-credentials.md) on `/mcp`. Each tool below requires its own `tool:<name>` grant (for example, `tool:habit-bind_label`). `tools/list` shows only the tools granted to that credential. Replace placeholders with actual UUIDs.

| Tool | Example arguments and result |
| --- | --- |
| `label-list` | `{}`, `{"k":"topic"}`, or `{"k":"topic","v":"release"}`. Returns `{property name: {option value: label UUID}}`, e.g. `{"topic":{"release":"<label_id>"}}`. Includes unbound options, omits empty properties, and returns `{}` for no matches. No key order is guaranteed. Exact match after normalization; v requires k. Omit a filter to skip it; blank is invalid. |
| `property-list` | `{}` or filter by `property_id` or `name`. Includes empty keys, versions and ordered options. When both filters are provided, a missing ID returns `not_found`; an existing ID with a different normalized name returns `{"properties":[]}`. |
| `property-write` | `{"action":"create","name":"topic","options":[{"value":"release"}]}`. For update include `property_id` and `expected_lock_version`, and send a name and/or ordered options. Include every existing option ID exactly once; omit ID for additions. |
| `habit-bind_label` / `fact-bind_label` / `skill-bind_label` | `{"id":"<record_id>","label_id":"<label_id>"}`. Binds the existing label and returns only its id, name and value. |
| `habit-unbind_label` / `fact-unbind_label` / `skill-unbind_label` | `{"id":"<record_id>","label_id":"<label_id>"}`. Returns `{"unbound":true}` only when a binding was removed. |
| `habit-show` / `fact-show` | `{"id":"<record_id>","view":"full"}`. Includes direct `labels` in the effective record; add `"include_revisions":true` when exact revision history is needed. |
| `skill-show` | `{"id":"<record_id>"}`. Includes direct `labels` alongside current content, supporting `files` and source references. |
| `skill-export` | `{"id":"<skill_id>"}` exports the current `SKILL.md`; add `"format":"archive"` for a base64 ZIP including all supporting files from the returned `revision_id`. Does not export labels, source references, or binary attachments. Use `skill-show` to read labels. |
| `habit-list` / `fact-list` / `skill-list` | `{"label_ids":["<label_id>"]}`. Returns an array of effective records or Skill summaries. Add `"label_match":"any"` to match any of several labels (default `all`). |

MCP list filters take a non-empty `label_ids` array; omit the property to leave the list unfiltered. A single valid but unknown label UUID matches nothing. The old underscore names and separate per-record label-list tools are retired. The current tools do not accept the former list parameters `label_id`, `archived`, `confirmed`, `include_pending` or `view:"effective"`. The Web projection below has its own management filters.

The bearer-authenticated REST endpoints are `GET /api/v1/labels` (bare array, same k/v filters), `GET/POST /api/v1/properties` and `GET/PATCH /api/v1/properties/:id` (data envelope). See [OpenAPI](openapi.yaml) for examples. The old creation and cleanup endpoints have no compatibility period.

Bind by existing label UUID only. If classification finds an unambiguous existing pair, look it up with `label-list` first. Creating an entry for an unknown label requires an explicitly authorized governance action; binding never creates one. Both the legacy REST write routes and the MCP bind-by-pair arguments have been removed.

Binding is additive. Repeating a bind while the relation exists neither duplicates it nor records another binding event. The current MCP bind tools do not accept `request_id`; binding again after an unbind is a new binding. An unknown record or label at bind time returns `not_found`. Unbinding leaves the label in the catalogue.

Removing a binding changes neither the content or confirmation state nor the provenance of the resource.

## Web observation

The former knowledge REST catalogue and binding endpoints are retired. The knowledge-library page uses its authenticated, **read-only** projection:

- `GET /api/v1/knowledge-library?tab=habit&label_id=<label_id>` (also `tab=fact` or `tab=skill`) returns matching `records` and the shared `labels` catalogue. For habits and facts, `confirmed` and `archived` can be combined with the label filter.
- `GET /api/v1/knowledge-library?tab=habit&id=<record_id>` returns `detail`, its directly bound `labels` and `changes`. A record may have no labels.

No project-to-label migration or inference is performed. See [Knowledge Library](KNOWLEDGE_LIBRARY.md) for current reads and confirmation. The former `guide` tool is retired, and `review_habit_candidates` is not published. The independently granted `skill-prepare` prompt only prepares instructions; it does not read or change records or labels.
