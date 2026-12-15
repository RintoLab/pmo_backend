# RintoPMO.Umbrella

To start your Phoenix server: 

* Run `mix setup` with your database environment variables supplied to install and setup dependencies
* Start Phoenix with `mise run dev`; this only starts the server with its development environment

Run `mise run check` for the backend checks.

RINTO-268: [properties define labels](HABIT_LABELS.md); PostgreSQL normalizes names and values to lowercase; resource bindings still use label UUIDs. All six label tables must be empty at cutover. This is a [hard cut with mandatory writer drain](deploy/compose/README.md#rinto-268), not a rolling deployment.

Mise loads `.env` into the project terminal for shared values. Copy
`.env.dev.example` to `.env.dev` for development overrides: every repository
task extends the `development` task template, which sources `.env.dev` with
Bash. That file sources `.env` first, then applies its overrides only to the
task and its children. Keep both files compatible with Bash assignments and
quote values containing spaces or shell metacharacters. Keep the development
`RINTO_TOKEN` in `.env.dev`, outside the shared `.env`. Both local files are ignored by Git.

Now you can visit [`localhost:4000`](http://localhost:4000) from your browser.

The REST API contract is maintained in [`openapi.yaml`](openapi.yaml). See
[the Multica chat contract and cutover checklist](deploy/multica-chat.md) for chat,
and the [MCP publication guide](deploy/mcp-publication.md) for publicly available
tools, resources and grants. See [knowledge labels](HABIT_LABELS.md) for current
label operations, and the [knowledge library](KNOWLEDGE_LIBRARY.md) for reading
effective content and inspecting management records.

For an isolated PostgreSQL-backed Compose instance that a frontend and a private MCP client can
pair with, see [development pairing](deploy/dev/README.md).

## Frontend cutover routes (RINTO-225)

PMO projects and project-scoped routes have been removed. Use the flat routes below:

| Area | Removed | Use instead |
|---|---|---|
| Projects | `GET/POST /api/v1/projects`, `GET/PATCH/PUT/DELETE /api/v1/projects/:slug` | Removed (no project entity) |
| Requirements | `/api/v1/projects/:slug/requirements`, `/label-candidates`, `/:id` | `GET/POST /api/v1/requirements`, `GET /api/v1/requirements/label-candidates`, `GET/PATCH/DELETE /api/v1/requirements/:id` |
| Tasks | `/api/v1/projects/:slug/tasks`, `/api/v1/projects/:slug/tasks/stats` | `GET/POST /api/v1/tasks`, `GET /api/v1/tasks/stats` |
| Documents | `POST /api/v1/documents/:id/refile` | Removed |
| Filters & payloads | `project_id`, `project_slug`, `project`, `scope` (webhooks), `type=project` (search), `rinto://project/*` | Omit project fields/params; `rinto://project/*` is `unknown_type` |

Before upgrading to `20261208102019`, back up the database and stop old PMO
nodes and workers. This cutover assumes no legacy data needs migration.
Project ownership and webhook scope are dropped rather than backfilled. To
roll back, restore the pre-cutover backup and prior application versions.

## Upgrade: repository retirement

Before applying migration `20261201190530`, back up the database and stop all old PMO nodes and workers. Deploy the matching frontend and backend together. This migration removes Git credentials, registrations and task mappings; there is no compatibility period. Rollback requires restoring the backup and the prior application versions. Task and document history is preserved. Remote repositories and old on-disk working copies are not touched.

## Unified notifications

See [event contracts, rule configuration, and local verification](apps/rinto_pmo/EVENT_BUS.md). `POST /webhooks/:id` is the only internal intake for Gitea Actions and Multica Agent notifications. Each external rule must select specific addresses. Read the [cutover requirements](deploy/inbound-cutover.md) before migrating; old receipt writers are incompatible.

## Document publication webhooks

Rules and delivery history use the existing API token. A new installation has
no rules, and a new rule starts disabled unless explicitly enabled. Sending a
test submits a real POST to the configured address, even for a disabled rule.

The server encrypts destination URLs with a key derived from
`RINTO_WEBHOOK_SECRET_KEY_BASE` or `SECRET_KEY_BASE`. Set one stable shared
value of at least 32 bytes across backend nodes. Keep it available across
deploys so queued attempts and saved addresses remain readable. A dedicated
webhook secret allows the endpoint secret to rotate independently.

The sender resolves each destination and connects to a checked IP. Public
addresses are allowed by default. Set `RINTO_WEBHOOK_TRUSTED_HOSTS` to a
comma-separated list of exact hostnames or IP literals when an intentional
private or loopback receiver needs access. URL redirects are disabled.
Delivery history is cleaned hourly after 30 days in a terminal state.

## Cross-session draft books (worksets)

Draft Book is the PMO UI name for a workset; Sketchbook is the interactive view
for named HTML blocks in a draft book document. See [Draft books and Sketchbook
via MCP](deploy/mcp-draft-books.md) for the tool mapping and a worked example.

Worksets organize temporary documents around a purpose for people and agents,
such as planning, investigation, review or execution preparation. They own
free-form Markdown documents in separate tables. They do
not appear in the ordinary document library or use document
proposals, adoption, or task execution. Saving takes effect immediately and
retains an immutable snapshot. Updates require the `base_version` returned by
the previous read; `409 stale_review_document` means reread and reconcile.
Worksets start with `status: open`. Set `status` to `completed` to finish or
`open` to reopen using the workset update endpoint or MCP `draft_book-update`.
Completion still permits editing. Archiving is separate: archived worksets
retain their completion status, remain readable, and must be restored before
further editing or status changes.

Each workset also has `meta`, an arbitrary JSON value stored as PostgreSQL JSONB
and returned by both list and detail responses. It defaults to `{}` for new and
existing worksets. Agents can save stable context such as repository, branch,
task references or purpose to select the relevant workset in later sessions.
REST create/update and MCP `draft_book-create`/`draft_book-update` accept `meta`:
supplying it replaces the entire value, omitting it preserves the current value,
and `null` clears it. There are no prescribed keys or server-side selection rules.

The REST entry point is `/api/v1/worksets`; each workset exposes `/documents`, and
each document exposes `/revisions`. Directory responses omit Markdown bodies.
Both workset discovery and document search support a literal `q` substring.
REST workset discovery also accepts `status=open|completed`; omitting it lists both
statuses. The `archived` filter independently selects unarchived or archived
worksets.

The combined MCP endpoint (`/mcp`) exposes the [`draft_book-*` tools](deploy/mcp-draft-books.md)
with a [scoped MCP credential](deploy/mcp-credentials.md), no topic header.
`draft_book-list` defaults to `status=open`; use `status=completed` for finished
worksets or `status=all` for both statuses. The `archived` filter independently
defaults to `false`. With an independent template grant, `resources/read`
can read the directory at `rinto://draft_book/<id>`, but not document bodies or history.
Use REST for historical snapshots; to restore one, save it against the current version.

The legacy `/api/v1/reviews` endpoints retain their existing behavior and
`review_id` fields. The `review_*` and `workset_*` MCP tool names are not
callable. Use the `draft_book-*` protocol names and `draft_book_id` for tools;
issuance uses the same-name `tool:draft_book-*` grants; existing legacy grants
remain valid until an administrator removes them manually (RINTO-262).

For Gitea image publication and Compose deployment, the isolated persistence smoke test, and cutover/rollback procedures, see the [PMO deployment runbook](deploy/compose/README.md).

### Attachment MCP tools

The attachment group defines only two tools. Use separate grants on a
[scoped MCP credential](deploy/mcp-credentials.md):

- `attachment-prepare_upload(content_type, filename?)` uses
  `tool:attachment-prepare_upload`. It accepts no file bytes and returns a
  short-lived, create-only PUT for one private staging key.
  Send the file directly to storage. A PMO content save binds a private copy;
  general direct uploads have no PMO per-file size cap.
- `attachment-get_download_url(uri)` uses the existing
  `tool:attachment_download_url` grant. For an already-bound attachment, it
  returns `url` and `expires_in` (300 seconds). Anyone holding the URL can
  use it until expiry, even if the MCP credential is revoked. Store only the
  durable `rinto://attachment/<res_key>` URI; do not log or persist the URL.

The two former protocol names have no registrations or compatibility aliases.
Chat uses its own [authenticated upload grants](deploy/multica-chat.md#chat-image-upload-application-rinto-151); the old REST multipart upload endpoint is removed.

Downloads go directly to the private object bucket. Set `RINTO_S3_DOWNLOAD_ENDPOINT`
if MCP clients cannot reach `RINTO_S3_ENDPOINT` or that endpoint uses HTTP
in production. The effective download endpoint must use HTTPS in production
and address the same bucket. Clients must use the signed URL without rewriting it.

For ExOss configuration and required bucket capabilities, see [Private attachment storage](deploy/direct-attachments.md).

### Workset static prototypes

Worksets can also store and preview static website artifacts independently of
Markdown. See [the prototype API and isolated-origin configuration](deploy/workset-prototypes.md).

## Umbrella project

This is an Elixir umbrella project. It is composed of multiple apps:

* [RintoPMO](apps/rinto_pmo) - The core logic
* [RintoPMOWeb](apps/rinto_pmo_web) - The Phoenix web interface

Each app has its own README and configuration.

## Learn more

* Official website: https://www.phoenixframework.org/
* Guides: https://phoenix.hexdocs.pm/overview.html
* Docs: https://phoenix.hexdocs.pm
* Forum: https://elixirforum.com/c/phoenix-forum
* Source: https://github.com/phoenixframework/phoenix
