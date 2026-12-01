# RintoPMO.Umbrella

To start your Phoenix server: 

* Run `mix setup` with your database environment variables supplied to install and setup dependencies
* Compile the development CLI separately with `mise run cli:build`
* Start Phoenix with `mise run dev`; this only starts the server with its development environment

The development CLI configuration and source skills are described in
[`cli/README.md`](cli/README.md#local-development). The ordinary terminal keeps
using the installed production CLI. Run `mise run check` for the backend checks.

Mise loads `.env` into the project terminal for shared values. Copy
`.env.dev.example` to `.env.dev` for development overrides: every repository
task extends the `development` task template, which sources `.env.dev` with
Bash. That file sources `.env` first, then applies its overrides only to the
task and its children. Keep both files compatible with Bash assignments and
quote values containing spaces or shell metacharacters. Keep the development
`RINTO_TOKEN` in `.env.dev`, outside the shared `.env`, so it cannot override
the production CLI's configured token. Both local files are ignored by Git.
Task-specific settings take precedence, including the connection and topic
variables cleared by `rinto-pmo:dev`.

Now you can visit [`localhost:4000`](http://localhost:4000) from your browser.

The REST API contract is maintained in [`openapi.yaml`](openapi.yaml). See
[the Multica chat contract and cutover checklist](deploy/multica-chat.md) for chat.

For an isolated PostgreSQL-backed Compose instance that a frontend and a private MCP client can
pair with, see [development pairing](deploy/dev/README.md).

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

## Cross-session worksets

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

All existing MCP toolsets (`/mcp/architect`, `/mcp/pm`, `/mcp/dev`, `/mcp/all`)
offer `workset_list`, `workset_show`, `workset_create`, `workset_update`,
`workset_archive`, `workset_restore`, `workset_document_list`,
`workset_document_show`, `workset_document_create`, `workset_document_update`,
`workset_document_revisions`, and `workset_document_revision`. They use the
existing bearer token and require no topic header. To restore historical
content, read the snapshot and save it against the current document version.
MCP `workset_list` defaults to `status=open`; use `status=completed` for finished
worksets or `status=all` for both statuses. The `archived` filter remains independent
and defaults to `false`, including when `status=all`.

Restart the backend to register the `workset_*` MCP tools. Existing collections,
documents and history remain in the same storage; this rename needs no data migration.
The legacy `/api/v1/reviews` endpoints and `review_*` MCP tools remain compatible,
including their `review_id` field and error codes. New clients use `/api/v1/worksets`,
`workset_*` tools and `workset_id`. This feature adds no CLI commands.

## Install the CLI

The published CLI currently supports Linux amd64 and macOS Apple Silicon. Run
the installer directly:

```sh
curl -fsSL "https://gitea.kenton.wang/api/packages/Rinto/generic/rinto-pmo/latest/install.sh" | sh
```

It detects the operating system and architecture, verifies the selected asset's
SHA-256, and atomically installs it as `~/.local/bin/rinto-pmo` without a
platform suffix. If that directory is not on `PATH`, it prints the exact export
to add to your shell profile; it does not edit profile files automatically.
Set `RINTO_INSTALL_DIR` to choose another directory or `RINTO_VERSION` to install
a specific published version. See [`cli/README.md`](cli/README.md) for setup and
update details.

Ready to run in production? Please [check our deployment guides](https://phoenix.hexdocs.pm/deployment.html).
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
