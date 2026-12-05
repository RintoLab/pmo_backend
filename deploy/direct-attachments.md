# Direct attachment uploads — RINTO-150

Implements the RINTO-135 v2 attachment contract with Kenton's daily-cleanup
decision (`01a24239-f0f6-7f10-a7de-e10211fbe800`). RINTO-150 implemented the
domain methods; RINTO-135 connects only the two approved MCP entry points.

## MCP entry points and domain interface

- `attachment-prepare_upload(content_type, filename?)` uses the independent
  `tool:attachment-prepare_upload` grant. It does not accept file bytes or an
  actor ID.
- `attachment-get_download_url(uri)` uses the existing
  `tool:attachment_download_url` grant. Neither historical protocol name
  (`attachment_upload`, `attachment_download_url`) is available.

- `RintoPMO.Attachments.prepare_upload(%{actor_id: id, content_type: type, filename: name})`:
  the entry point supplies the authenticated actor, not an actor selected by
  the client. Only `filename` is optional; use `application/octet-stream` for
  an unknown type. No `byte_size` or extension parameter is accepted by the
  intended entry point. The key uses the first MIME-mapped extension (without
  Content-Type parameters), e.g. `<uuid>.json-api`. If MIME has no mapping,
  the key is the bare UUID; an explicit library mapping such as
  `application/octet-stream` to `.bin` is retained. Filename does not affect
  the key. Accepts atom or string keys. Returns
  `{:ok, %{res_key: id, uri: uri, upload: %{method: "POST", url: url, fields: fields}, upload_expires_at: datetime, bind_expires_at: datetime}}`.
  Serialize both timestamps as UTC ISO 8601. Send a multipart form with every
  returned field unchanged, then the binary `file` part **last**. A successful
  POST does not bind. Treat the entire POST grant as a temporary credential;
  never include it in documents or normal logs. Invalid actor syntax returns
  `{:error, :bad_request, details}`; field or actor-existence failures return
  `{:error, changeset}`; signing failure returns `{:error, :storage_unavailable}`.
- `RintoPMO.Attachments.bind_references(repo, texts)` is a write-path helper,
  **not** a public finish or preview operation. Call inside the same
  `Repo.transact` as the business save; propagate its two-element errors so
  both changes roll back. Existing prose writes use `References.Guard`,
  including Markdown for documents/revisions, proposals, drafts, annotations
  and tasks, and the normalized author-prose fields in RINTO-130. It accepts
  ordinary Markdown links and attachment image nodes, not code examples,
  chat, titles or machine metadata. When editing, only newly introduced
  attachment keys in the saved body are checked; an existing dangling key
  neither blocks an unrelated edit nor becomes valid through that edit. It
  can be removed or replaced. Previews do not validate attachment binding.
  Other resource kinds retain their existing reference checks. At public save boundaries the error is
  `{:error, :unresolvable_references, %{uris: [...], reason: reason}}`.
  Reasons distinguish `attachment_not_found`, `binding_expired` (apply again),
  `object_missing` (upload first), `object_too_large`,
  `content_type_mismatch`, `invalid_object_metadata`, `object_changed`,
  and `storage_failed` / `storage_unavailable`. If a save failed after an
  immutable copy was made, retry with the same staged file. Use a new
  application for different bytes if the prior copy is already present.
- `RintoPMO.Attachments.download_url(uri)` accepts a stable attachment URI.
  Returns `{:ok, url, 300}` (map to `url` and `expires_in` at the entry
  point), `{:error, :bad_request, details}` for wrong syntax/type,
  `{:error, :not_found}` for an absent or still pending key, or
  `{:error, :attachment_unreadable, details}` if signing fails. The holder
  of the temporary URL can download; do not cache or log the URL. This is
  a read only and does not check or modify pending applications.

## Storage, migration and operations

- Pending applications live in `attachment_uploads`; formal objects remain in
  `attachments`. The UUID remains the database identity and the suffix is
  persisted at issue time. Historical bare UUIDs and their S3 paths are not
  rewritten. The suffix must match exactly for a new reference or URL signing;
  it is not recalculated later or treated as evidence of file content. REST
  still accepts the UUID as a record identifier and also accepts the exact
  suffixed key used by document clients.
  Only direct uploads have null width, height and SHA-256 checksum; MIME is
  then a declaration, not proof of content. REST keeps serving inspected
  historical images inline. Direct uploads are served as octet-stream with
  attachment disposition, even when declared as an image. Once direct uploads
  have been bound, an application rollback may leave this additive migration in
  place; reversing the migration's non-null constraints needs separate data
  handling for those rows.
- The upload policy fixes the bucket, `attachment-uploads/<res_key>`, declared
  Content-Type and actual file length (1 through `max_bytes`, default
  20,000,000). Override the upload and binding windows through
  `RINTO_ATTACHMENT_UPLOAD_TTL_SECONDS` (default 600) and
  `RINTO_ATTACHMENT_BIND_TTL_SECONDS` (default 86,400). Runtime configuration
  refuses non-positive or non-integer values, and refuses an upload window
  longer than the binding window. An already uploaded object can still bind
  after the grant expires.
- PMO checks the staged HEAD and copies server-to-server into
  `attachments/<res_key>` using the source ETag precondition **and**
  destination `If-None-Match: *`. The client never has write authority
  there. The final HEAD verifies size and the marker for the inspected
  source. Only the DB transaction makes the final key a readable attachment.
  Copy retries cannot overwrite the final object, including a copy with a
  delayed response. ETag is an S3 validator, not a PMO content checksum.
- Before exposing the new entry point, verify the target S3 provider actually
  enforces SigV4 POST conditions and both CopyObject preconditions. Keep the
  bucket private; grant the service Get/Put/DeleteObject on both prefixes.
  The client-reachable `RINTO_S3_DOWNLOAD_ENDPOINT` also serves POST forms;
  it must permit multipart POST and preserve the path-style bucket URL.
- Configure S3 expiration **only** on `attachment-uploads/`, longer than
  the configured binding window (e.g. 3 days for the default). It reaps staging
  copies for successful binds and any late POST that completed after cleanup;
  it must not include the permanent `attachments/` prefix. If using
  versioning, verify the staging lifecycle also expires noncurrent versions;
  an ordinary DeleteObject only removes the current view in a versioned
  bucket. This bucket-side policy is an operational prerequisite, not applied
  by the migration. The existing REST image routes need no such policy.
- One Oban Cron entry runs at 03:38 UTC. The worker walks the pending deadline
  index, locks and rechecks each row, then deletes the staging key and any
  inaccessible copy left by a failed save before deleting the pending row.
  Delete success and an explicit missing-object result are both terminal;
  no extra HEAD/GET confirmation is needed. Transport or permission errors
  leave the pending row to retry.
  Expiry is checked on attempted saves even if no sweep has run. The sweep
  never scans revisions, counts backlinks, or deletes a bound object.

## Isolated S3 check

Run `mix test apps/rinto_pmo/test/rinto_pmo/attachments/s3_integration_test.exs`
with `ATTACHMENT_TEST_S3_ENDPOINT`, `ATTACHMENT_TEST_S3_ACCESS_KEY`,
`ATTACHMENT_TEST_S3_SECRET_KEY`, and optionally `ATTACHMENT_TEST_S3_REGION`.
Use a disposable S3-compatible service with permission to create/delete test
buckets and an isolated test database. The tests create and remove their own
buckets and objects. Without that endpoint the external tests are skipped;
the database/HTTP-boundary lifecycle tests still run. With the same disposable
S3 configuration, the public MCP socket test in
`apps/rinto_pmo_web/test/rinto_pmo_web/mcp/credential_http_test.exs` also submits
the returned POST form and downloads the bound bytes via the returned GET URL.
