# Habit and skill labels (RINTO-93, RINTO-91)

Labels classify habits and published skill records; they do not replace project
IDs, change permissions or determine provenance. Both use the same catalogue
within this PMO installation. Each
case-sensitive `(name, value)` pair has one stable UUID until the label is
deleted. Bind-by-pair trims surrounding whitespace and reuses an existing pair.
Both fields must be nonblank; maximum input sizes are 128 and 256 UTF-8 bytes
respectively. `project` is an ordinary name.

## REST examples for RINTO-94

Use the same `Authorization: Bearer <token>` as the existing habits API. Paths
below are relative to `/api/v1`; `{habit_id}` and `{label_id}` are UUIDs.

| Request | Body | 200 response |
| --- | --- | --- |
| `GET /labels` | — | Label catalogue: `[{ "id": "019be6af-e14d-7d58-a3ae-90b98717159b", "name": "project", "value": "PMO" }]` |
| `GET /habits/{habit_id}/labels` | — | Same label array shape, restricted to the habit; `[]` for no labels |
| `POST /habits/{habit_id}/labels` | `{"label_id":"019be6af-e14d-7d58-a3ae-90b98717159b"}` **or** `{"name":"project","value":"PMO"}` | The bound label object (same shape for new, existing or already-bound labels) |
| `DELETE /habits/{habit_id}/labels/{label_id}` | — | `{"unbound":true}` on removal, `{"unbound":false}` if already absent; the catalogue entry stays |
| `GET /habits?label_id=019be6af-e14d-7d58-a3ae-90b98717159b&archived=false` | — | Ordinary habit list, matching both the direct label and archive filter |

Omitting `label_id` leaves the habit list unfiltered by label. A well-formed
unknown label UUID matches no habits. Label arrays are sorted by name and
value; the catalogue includes unbound labels. A missing habit or an unknown
label selected for binding by ID returns `404 not_found`. Invalid UUIDs,
blank fields, mixed selectors and unsupported inputs return
`422 validation_error`. If a selected label is cleaned before binding, refresh
the catalogue or bind by name and value. Habit detail, archive, confirmation and
temporary skill responses are unchanged.

## Facts library (RINTO-97)

Use the same bearer token. `GET /api/v1/facts` lists facts across projects,
including archived facts, without a default label filter. Pass `?label_id=<uuid>`
to match only direct fact bindings. Obtain the ID from `GET /api/v1/labels`;
the catalogue is shared and some labels may not match any facts. An unknown
UUID returns `[]`; an invalid or blank ID returns `422 validation_error`.
Both requests return the existing fact list item shape, including `project_id`
for old detail and evidence links. The project-scoped endpoints are unchanged.

The `fact_labels` migration creates an empty binding table. It does not infer
labels from legacy project IDs and does not add a tag-writing API. For local
integration, use sandbox fixtures with explicit `fact_labels` rows, as in
`apps/rinto_pmo_web/test/rinto_pmo_web/controllers/v1/knowledge_controller_test.exs`.

## MCP examples

These tools use the existing bearer token on `/mcp/architect`, `/mcp/pm`,
`/mcp/dev` and `/mcp/all`. Here IDs in angle brackets stand for actual UUIDs.

| Tool | Example arguments |
| --- | --- |
| `label_list` | `{}` |
| `habit_label_list` | `{"id":"<habit_id>"}` |
| `habit_label_bind` | `{"id":"<habit_id>","name":"project","value":"PMO"}` or `{"id":"<habit_id>","label_id":"<label_id>"}` |
| `habit_label_unbind` | `{"id":"<habit_id>","label_id":"<label_id>"}` |
| `habit_list` | `{"label_id":"<label_id>","archived":false}` |
| `skill_label_list` | `{"id":"<skill_id>"}` |
| `skill_label_bind` | `{"id":"<skill_id>","name":"topic","value":"release"}` or `{"id":"<skill_id>","label_id":"<label_id>"}` |
| `skill_label_unbind` | `{"id":"<skill_id>","label_id":"<label_id>"}` |
| `skill_list` | `{}` for the old list or `{"label_id":"<label_id>"}` for a direct label match |
| `label_cleanup` | `{}` to preview or `{"execute":true}` to delete currently unbound labels |

`label_cleanup` returns `{"execute":false,"labels":[...]}` for a preview, or
`{"execute":true,"labels":[...]}` with the labels actually deleted. A preview
does not reserve candidates. Execution looks for unbound labels again and
rechecks bindings atomically before deletion. A binding to any habit, skill or
fact keeps the label in use, including bindings to archived resources. A shared
label remains in use after one binding is removed if another still exists.

Skill label tools use the same selector, return shapes, authentication and
errors as their habit equivalents. A well-formed unknown label ID yields an
empty filtered skill list, and a missing skill or unknown bind-by-ID target
returns `not_found`. Repeated unbind on an existing skill returns
`{"unbound":false}`. Without a filter (or with `label_id: null`), skill results
and order are unchanged. Bindings are independent of `skill_record` provenance:
labels are never inherited, and unbinding does not affect the source habits.
Skill label operations, skill filtering and cleanup are MCP-only.

## MCP habit lifecycle

Discover the templates via `prompts/list` and retrieve with `prompts/get` on
any of the four toolsets.

| Prompt | Required string arguments | Template output |
| --- | --- | --- |
| `review_habit_candidates` | `{"source":"<retrospective issue/comment/document reference>"}` | Instructions to check for source/behavior duplicates and return candidates with evidence and differences |
| `prepare_skill` | `{"habit_ids":"<uuid>,<uuid>"}` | Instructions to draft a skill, report coverage and conflicts, and recommend existing labels |

Both templates return user-role text; fetching one does not query or mutate
habit or skill records, confirm a candidate, publish an artifact or archive a
habit. The client follows the template using read-only calls and presents its
results for human review. Call `guide` with `{"name":"habit-lifecycle"}` for
the complete workflow, including explicit registration and archival after
publication.

## Storage

Run the existing Ecto migrations before using the new routes or tools. The
migrations add the shared catalogue and separate habit, skill and fact join
tables. They do not backfill bindings or migrate projects.
