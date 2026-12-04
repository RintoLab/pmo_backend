# Stable PMO references (RINTO-127 v1.0)

`test_support/stable-reference-v1.json` is the six-resource frontend contract fixture. Its UUIDs are examples, not seeded rows. `ReferenceToolsTest` creates real resources and exercises the same mappings through the authenticated router, MCP and write-back.

## Backend interfaces

- `POST /api/v1/references/resolve`, with `{ "uris": [...] }`, retains its positional results and per-entry states for canonical internal URIs. For `state: ok` and a supported type, it adds `id` and `web_url`. Copy `uri` for internal use and **copy `web_url` as returned** for web use; do not assemble it from a page route or from a project slug. Unsupported, missing and invalid targets do not have a `web_url`.
- `GET /r/:type/:id` returns `302 Location: <same-origin path>` with `Cache-Control: no-store` on success. The Phoenix route uses the existing human Bearer policy; a request without that credential is denied before lookup. Invalid/unsupported IDs and missing targets return 404 without `Location`. The target page independently retains its normal access controls.
- MCP `reference_resolve({input})` returns `type`, `id`, `uri`, `web_url`, `title` in `structuredContent` and a titled Markdown web link in `content`. `reference_read({input})` also returns `resource` at the corresponding detail granularity. Grant each new tool explicitly, plus the appropriate existing detail capability in the fixture. A generic grant is not a substitute for a detail grant. Non-local, unsupported or lossy inputs fail with `not_convertible`; missing recognized targets fail with `not_found`.
- `GET /api/v1/requirements/:id` reads the requirement and directly associated document summaries without a project lookup; the response does not include the legacy embedded `project` on this GET. The current storage and creation schema still require a project FK; this PR does not migrate requirement ownership.
- A real publication snapshots `uri` and `web_url` for the document alongside the unchanged `revision_id`, `event_id`, and proposal IDs. Test deliveries have synthetic IDs and do not emit links.

## Deployment and handoff

Set `RINTO_FRONTEND_ORIGIN` to the exact public frontend HTTPS origin, including a non-default port if needed. No subpath, credentials, query or fragment. It is required in production; it is not inferred from incoming headers. Configure the same-origin ingress to forward `/r/` to Phoenix before SPA fallback. Do not enable link output for users until the frontend destinations and ingress are verified together.

The current SPA supplies its Bearer in JavaScript API requests. An ordinary address-bar or external link navigation does not send that header. Before enabling `/r/`, confirm which existing trusted ingress authenticates these navigation requests and how it propagates that authorization to Phoenix. Do not inject the human Bearer for arbitrary public requests or place it in URLs. With no such ingress, the existing policy returns 401 rather than disclosing resource existence or the destination.

The frontend must render `/requirements/:id` by ID, `/draft-books/:id` as the directory, and `/documents/:id/proposals/:proposalId` as the proposal itself. The document reader must select the specific `block` or `annotation` query target. If the UI still generates any other equivalent current route, extend the backend mapping and fixtures together. Do not treat review, revision or prototype views as their parent resource. Verify final browser selection in a paired deployment as specified in v1.0 §4; a backend 302 alone does not establish that acceptance.
