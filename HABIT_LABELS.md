# Habit labels (RINTO-93)

Labels classify habits only; they do not replace project IDs or change permissions.
The catalogue is shared within this PMO installation, like habits. Each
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
| `label_cleanup` | `{}` to preview or `{"execute":true}` to delete currently unbound labels |

`label_cleanup` returns `{"execute":false,"labels":[...]}` for a preview, or
`{"execute":true,"labels":[...]}` with the labels actually deleted. A preview
does not reserve candidates. Execution looks for unbound labels again and
rechecks bindings atomically before deletion. A binding to any habit,
including an archived one, keeps the label in use. Cleanup is MCP-only in this
version.

## Storage

Run the existing Ecto migrations before using the new routes or tools. The
migration adds a label catalogue and a habit-only join table; no backfill or
migration of projects or other resource types is needed.
