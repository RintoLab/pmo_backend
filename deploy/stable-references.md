# Stable PMO references (RINTO-127 v1.1)

`test_support/stable-reference-v1.json` is the six-resource frontend contract fixture. Its UUIDs are examples, not seeded rows. Its `location` values are the expected `target_path` strings in v1.1, not HTTP headers. `ReferenceToolsTest` creates real resources and exercises the same mappings through the authenticated router, MCP and write-back.

## Backend interfaces

- `POST /api/v1/references/resolve`, with `{ "uris": [...] }`, retains its positional results and per-entry states for canonical internal URIs. For `state: ok` and a supported type, it adds `id` and `web_url`. Copy `uri` for internal use and **copy `web_url` as returned** for web use; do not assemble it from a page route or from a project slug. Unsupported, missing and invalid targets do not have a `web_url`.
- `GET /api/v1/references/target/:type/:id` returns `200 {"target_path":"/documents/D?block=B"}` (example for a block). The response contains only the site-relative page path, including any required query. The endpoint never redirects and sends `Cache-Control: no-store`, including on auth errors. Missing/invalid Bearer requests get 401 before lookup; invalid or unsupported references and deleted resources get 404. Failures return no target path or `Location`. The target page independently retains its normal access controls.
- MCP `reference_resolve({input})` returns `type`, `id`, `uri`, `web_url`, `title` in `structuredContent` and a titled Markdown web link in `content`. `reference_read({input})` also returns `resource` at the corresponding detail granularity. Grant each new tool explicitly, plus the appropriate existing detail capability in the fixture. A generic grant is not a substitute for a detail grant. Non-local, unsupported or lossy inputs fail with `not_convertible`; missing recognized targets fail with `not_found`.
- `GET /api/v1/requirements/:id` reads the requirement and directly associated document summaries without a project lookup; the response does not include the legacy embedded `project` on this GET. The current storage and creation schema still require a project FK; this PR does not migrate requirement ownership.
- A real publication snapshots `uri` and `web_url` for the document alongside the unchanged `revision_id`, `event_id`, and proposal IDs. Test deliveries have synthetic IDs and do not emit links.

## Deployment and handoff

Set `RINTO_FRONTEND_ORIGIN` to the exact public frontend HTTPS origin, including a non-default port if needed. No subpath, credentials, query or fragment. It is required in production; it is not inferred from incoming headers. Serve `/r/:type/:id` as a frontend entry route through the SPA fallback, not a Phoenix redirect. Keep forwarding `/api/` as before.

The entry route does not serve resource data. It calls the resolver using the SPA's existing API client and Bearer header, then replaces the current history entry with `target_path`. On failure, stay on the entry route with the corresponding error; never guess a parent or home route. Do not put credentials in the URL or inject them in the proxy.

The frontend must render `/requirements/:id` by ID, `/draft-books/:id` as the directory, and `/documents/:id/proposals/:proposalId` as the proposal itself. The document reader must select the specific `block` or `annotation` query target. If the UI still generates any other equivalent current route, extend the backend mapping and fixtures together. Do not treat review, revision or prototype views as their parent resource. Verify browser selection, back navigation, invalid credentials and deleted targets in a paired deployment under the issue's v1.1 acceptance criteria; an API response alone does not establish browser acceptance.
