# RintoPMO.Umbrella

To start your Phoenix server: 

* Run `mix setup` with your database environment variables supplied to install and setup dependencies
* Start Phoenix with `mise run dev`; this only starts the server with its development environment

Run `mise run check` for the backend checks.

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
and [knowledge labels](HABIT_LABELS.md) for MCP operations and the read-only Web projection.

For an isolated PostgreSQL-backed Compose instance that a frontend and a private MCP client can
pair with, see [development pairing](deploy/dev/README.md).

## Upgrade: repository retirement

Before applying migration `20261201190530`, back up the database and stop all old PMO nodes and workers. Deploy the matching frontend and backend together. This migration removes Git credentials, registrations and task mappings; there is no compatibility period. Rollback requires restoring the backup and the prior application versions. Task and document history is preserved. Remote repositories and old on-disk working copies are not touched.

## Unified notifications

See [event contracts, rule configuration, and local verification](apps/rinto_pmo/EVENT_BUS.md). The internal event intakes are `POST /webhook` (legacy conversation events) and `POST /webhooks/:id` ([configured Gitea Actions ingress](apps/rinto_pmo/EVENT_BUS.md#接入-gitea-actions-rinto-69)); neither chooses a default bot.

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
such as planning, investigation, review or execution preparation. They have no
project ownership. They own free-form Markdown documents in separate tables. They do
not appear in the ordinary document library or use document
proposals, adoption, or task execution. Saving takes effect immediately and
retains an immutable snapshot. Updates require the `base_version` returned by
the previous read; `409 stale_review_document` means reread and reconcile.
Worksets start with `status: open`. Set `status` to `completed` to finish or
`open` to reopen using the workset update endpoint or MCP `workset_update`.
Completion still permits editing. Archiving is separate: archived worksets
retain their completion status, remain readable, and must be restored before
further editing or status changes.

Each workset also has `meta`, an arbitrary JSON value stored as PostgreSQL JSONB
and returned by both list and detail responses. It defaults to `{}` for new and
existing worksets. Agents can save stable context such as repository, branch,
task references or purpose to select the relevant workset in later sessions.
REST create/update and MCP `workset_create`/`workset_update` accept `meta`:
supplying it replaces the entire value, omitting it preserves the current value,
and `null` clears it. There are no prescribed keys or server-side selection rules.

The REST entry point is `/api/v1/worksets`; each workset exposes `/documents`, and
each document exposes `/revisions`. Directory responses omit Markdown bodies.
Both workset discovery and document search support a literal `q` substring.
REST workset discovery also accepts `status=open|completed`; omitting it lists both
statuses. The `archived` filter independently selects unarchived or archived
worksets.

The combined MCP endpoint (`/mcp`) offers `workset_list`, `workset_show`, `workset_create`, `workset_update`,
`workset_archive`, `workset_restore`, `workset_document_list`,
`workset_document_show`, `workset_document_create`, `workset_document_update`,
`workset_document_revisions`, and `workset_document_revision`. They require a
[scoped MCP credential](deploy/mcp-credentials.md) and no topic header. To restore historical
content, read the snapshot and save it against the current document version.
MCP `workset_list` defaults to `status=open`; use `status=completed` for finished
worksets or `status=all` for both statuses. The `archived` filter remains independent
and defaults to `false`, including when `status=all`.

The UI rename does not change tool names, storage or history and needs no data migration.
The legacy `/api/v1/reviews` endpoints and `review_*` MCP tools remain compatible,
including their `review_id` field and error codes. New clients use `/api/v1/worksets`,
`workset_*` tools and `workset_id`.

For Gitea image publication and Compose deployment, the isolated persistence smoke test, and cutover/rollback procedures, see the [PMO deployment runbook](deploy/compose/README.md).

### Image attachments over MCP

Grant `tool:attachment_upload` and/or `tool:attachment_download_url` on a
[scoped MCP credential](deploy/mcp-credentials.md). The grants are independent
and are not added to existing credentials automatically.

- `attachment_upload` takes standard padded `content_base64` and optional
  `filename`. Like REST, it accepts images up to 20,000,000 bytes with neither
  edge over 8,000 pixels. It credits the credential's actor and returns
  `{uri, attachment}`. Use the durable `rinto://attachment/<id>` URI in Markdown
  or other records.
- `attachment_download_url` takes `uri` and returns `{url, expires_in}` (300
  seconds). It can resolve shared attachment references, not just one's own
  uploads. Anyone holding the URL can GET the bytes until it expires, even if
  the issuing credential is revoked in the meantime. Do not log or persist the
  URL; exchange the durable URI again when needed.

A 20,000,000-byte image encodes to 26,666,668 Base64 characters. The complete
`POST /mcp` JSON envelope is capped at 30,000,000 bytes. The REST
`POST /api/v1/attachments` multipart envelope is capped at 22,000,000 bytes.

Downloads go directly to the private S3 bucket. Set `RINTO_S3_DOWNLOAD_ENDPOINT`
if MCP clients cannot reach `RINTO_S3_ENDPOINT` or that endpoint uses HTTP
in production. The effective download endpoint (including the fallback) must
use HTTPS in production and support path-style signing for the same bucket.
Clients must use the returned URL without rewriting it.

For the unpublished direct-upload domain API, setup prerequisites, and S3
acceptance tests, see [Direct attachment uploads](deploy/direct-attachments.md).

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
