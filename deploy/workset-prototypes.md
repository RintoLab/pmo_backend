# Workset static prototypes (RINTO-112)

A prototype is a named set of original file bytes under one workset, with one
explicit HTML entry. It is not a workset document; the Markdown API and preview
do not change. Upload a browser-ready output directory, not a source tree that
needs a build or a server.

## Save and open

Use the current workset API bearer on these requests only. The base path is
`/api/v1/worksets/{workset_id}/prototypes`.

| Request | Input | Success |
| --- | --- | --- |
| `GET {base}` | — | `200 {"data":[…]}`, summaries including drafts |
| `POST {base}` | JSON `{title, entry_path, files}` | `201 {"data":{…}}`, saved summary |
| `POST {base}/{id}/files` | JSON `{files}` | `200 {"data":{…}}`, updated summary |
| `POST {base}/{id}/preview` | Empty or `{}` | `200 {"data":{"url":"…","expires_in":900}}` |

Each member of `files` is `{"path":"pages/index.html","content_base64":"…"}`.
Base64 is standard padded encoding of the original bytes. The same JSON
manifest can carry one HTML file or represent an entire directory as a single
bundle. The API does not decompress ZIP archives. Clients that accept ZIP
should unpack locally with bounded output and submit the same manifest; see
`openapi.yaml` for request/response schemas.

For example, from a local PMO checkout with a test workset and the local
`RINTO_TOKEN` set:

```bash
base="http://localhost:4000/api/v1/worksets/$WORKSET_ID/prototypes"
jq -n --rawfile html ./index.html \
  '{title:"Design",entry_path:"index.html",files:[{path:"index.html",content_base64:($html|@base64)}]}' \
  | curl -fsS "$base" -H "Authorization: Bearer $RINTO_TOKEN" \
      -H "Content-Type: application/json" --data-binary @-
# Use data.id from the preceding response as PROTOTYPE_ID.
curl -fsS -X POST "$base/$PROTOTYPE_ID/preview" -H "Authorization: Bearer $RINTO_TOKEN"
```

Use the full returned URL verbatim. The preview listener accepts only GET/HEAD,
no cookies or Authorization. A grant is a transferable bearer URL for one
prototype and all of its files; do not persist or log it. Obtain a new grant
when opening/reopening a preview or after expiration (900 seconds); no refresh
endpoint is needed. An issued grant can see subsequent appends to the same
prototype. Missing files, invalid grants and expired grants all return 404.

When embedding, use `<iframe sandbox="allow-scripts" referrerpolicy="no-referrer">`
without `allow-same-origin`; destroy the old iframe on switch or close. The PMO
frontend's own CSP must permit the specific preview origin as a frame source;
do not allow preview script execution in PMO. The listener independently sends
CSP sandbox and permits embedding only by the configured PMO frontend origin.
It uses opaque-origin CORS for relative ES modules and reads of files in the
same grant, not for access to PMO.

Provide a relative HTML entry (e.g. `pages/index.html`). A draft is returned
with `ready:false` until that file is present; requesting a grant then returns
`409 prototype_not_ready`. Appends are atomic and add files only; duplicate
paths and file/directory conflicts are rejected. Archived worksets are
readable/previewable but cannot be edited until restored. Access follows the
existing workset bearer model and is scoped by both workset and prototype ID.

Limits: 100 prototypes per workset; 200 files per prototype; 2 MiB decoded
per file and 5 MiB decoded per prototype across batches. The existing 8 MB
HTTP JSON parser limit also applies. Paths are case-sensitive UTF-8 (at most
512 bytes), with forward slashes and no dot segments, empty segments, controls,
backslash, colon, percent or query/fragment delimiters. Directory links ending
in `/` resolve to `index.html`. File contents are not rewritten. Use relative
links for assets/navigation; server-side routing, root-relative URL remapping,
external resource loads, workers and third-party APIs are not supported.
The sandbox and CSP are not a total browser network firewall (in particular,
arbitrary document navigation is not guaranteed to be offline).

## Configuration (local validation)

The listener is opt-in. With no preview origin, storage still works and grant
creation returns `503 prototype_preview_unavailable`; PMO never serves the
prototype on its normal listener. For local testing, add to gitignored `envs/.env.dev.local` (pure `KEY=value`, without `export`):

```dotenv
RINTO_PROTOTYPE_PREVIEW_ORIGIN=http://127.0.0.1:4101
RINTO_PROTOTYPE_FRAME_ORIGIN=http://localhost:5173
RINTO_PROTOTYPE_PREVIEW_PORT=4101
```

Open the frontend and call the API through `localhost`, **not** `127.0.0.1`.
Run `mise run dev` on the backend after running the Ecto migrations. The single
permitted frontend origin includes its port and must match the actual embedding
page.

## Preview listener address

With previews enabled, `RINTO_PROTOTYPE_PREVIEW_BIND_IP` selects the local
address for the preview listener only. Unset, empty or whitespace-only values
default to `127.0.0.1`. Use a plain IPv4 or IPv6 address (for example,
`192.0.2.10` or `::1`), without a scheme, brackets, port or zone ID. Surrounding
whitespace is ignored. An invalid value prevents startup. When previews are
disabled, the setting is ignored. It does not change the public preview origin
or the port.

For Docker bridge networking with Nginx on a separate machine, set
`RINTO_PROTOTYPE_PREVIEW_BIND_IP=0.0.0.0` inside the container and publish the
preview port on the Docker host's private interface. **For any non-loopback
binding, restrict access with a firewall or security group so only the trusted
reverse proxy can reach the listener.** Check that Docker's port forwarding
does not bypass this restriction. Do not expose the preview port publicly.

For a temporary Docker + Traefik integration instance, see the
[development overlay](dev/README.md#optional-workset-prototype-previews-through-traefik).
That explicit development-only profile permits the paired HTTPS hosts under
`*.dev.kenton.wang` and verifies the browser sends no PMO credentials. With
`RINTO_PROTOTYPE_DEV_INSTANCE` set in development, the listener still resolves
`preview-<instance>` instead of using the configured IP. The IP setting must
still be valid if supplied.

For production deployment (not part of RINTO-112), the preview origin must be
HTTPS on a dedicated cookie domain distinct from **both** the frontend and API.
Settings reject shared DNS suffixes conservatively and the grant endpoint also
checks the incoming API host. A trusted proxy would expose only the dedicated
listener on that host, preserve the public Host, omit credential forwarding and
avoid logging the grant path or caching responses. Do not route PMO endpoints
or set session cookies on that host. No deployment or DNS changes are required
to run the local configuration above.
