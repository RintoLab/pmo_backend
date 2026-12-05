# Private attachment storage — RINTO-156

PMO uses the public interfaces of ExOss 1.2.0. It does not sign requests, construct provider object URLs, expose credentials for server-side image writes, or change existing attachment URIs. Private buckets are required; do not add anonymous/CDN access to make a configuration pass.

## RINTO-135 MCP candidate

- `attachment-prepare_upload(content_type, filename?)` uses the independent
  `tool:attachment-prepare_upload` grant and takes the actor from authenticated
  context. The response returns the permanent URI, both deadlines, and
  `upload: {method: "PUT", url, headers}`. Send the file as the PUT body with all
  returned headers, including `If-None-Match: *` and `Content-Type`. Keep the URL
  private. Only a supported PMO content save can bind the attachment; neither
  a successful PUT nor signing a GET binds it.
- `attachment-get_download_url(uri)` uses the existing
  `tool:attachment_download_url` grant and returns `url` and `expires_in` for
  an already-bound attachment. These are the only two attachment tool
  definitions. Both old protocol names were removed, with no aliases; the
  existing download grant is a key, not an extra tool.

## Configuration and compatibility

- `RINTO_S3_BUCKET`, `RINTO_S3_REGION`, `RINTO_S3_ACCESS_KEY_ID` and `RINTO_S3_SECRET_ACCESS_KEY` are unchanged. Region is explicit, including with custom endpoints. Pre-create the private bucket and allow the backend to get/put/delete its managed objects.
- `RINTO_S3_ENDPOINT` is the backend endpoint. `RINTO_S3_DOWNLOAD_ENDPOINT` selects the caller-facing endpoint before signing, defaults to the internal endpoint, and requires HTTPS in production. The two URLs may differ in host, port and prefix. Never rewrite a signed URL after generation.
- With no new variables, the configuration is ExOss `custom` / `path` / `service`. `RINTO_S3_PROVIDER` selects `custom`, `aws`, `qiniu` or `aliyun`. `RINTO_S3_BUCKET_ADDRESSING` is `path` or `virtual`; it defaults to `virtual` for native `aliyun` and `path` otherwise. `RINTO_S3_ENDPOINT_MODE` is `service` (default) or `bucket`. For native OSS, both endpoints must be origins without a path. In `service` mode ExOss resolves the bucket host; in `bucket` mode the endpoint already identifies the bucket. For S3-style `virtual`, explicitly use `bucket` mode and supply the bucket's host in each endpoint; S3-style `path` uses `service`. These options describe routing, not certification for every service/configuration.
- No database or object migration. Bare UUIDs, suffixed resource keys, `rinto://attachment/<res_key>` and the existing `attachments/` and `attachment-uploads/` locations stay unchanged.

| Operation | ExOss 1.2.0 integration |
|---|---|
| Validated image write / server-side byte read | Use the private internal endpoint. ExOss signs PUT and GET and PMO makes those requests without redirect or retry. The PUT is only used inside the backend, for bytes it already validated. This preserves prefixes that ExOss drops on S3 storage tasks. |
| Private download | Use the caller-facing endpoint and a 300-second GET for an exact bound key. Query overrides are signed: `attachment`, `private, no-store` and the inspected image type or `application/octet-stream` for unverified files. The existing REST inline behavior for inspected images is unchanged. |
| Delete / expired cleanup | Use `ExOss.Storage.run/2` with an immediate delete task. The four-second per-call deadline includes SDK retries. A confirmed deletion or an explicit S3 missing-key error envelope can converge. Ambiguous 404s (including native OSS 404s whose envelope the SDK does not expose), missing bucket, denied requests and transport failures retain the row for retry. PMO never uses `metadata/3` to decide this. |
| S3 task routing | ExOss 1.2.0 can drop an internal path prefix, force a bucket path on virtual addressing or replace an explicit endpoint. PMO refuses DELETE in those cases rather than sending it to the wrong URL. A prefixed endpoint still supports signed image reads/writes and downloads at the configured paths. Do not switch a deployment that requires an operation this configuration cannot perform. |

## Direct uploads: required storage capabilities

The RINTO-151 [chat image flow](multica-chat.md#chat-image-upload-application-rinto-151)
uses a separate upload purpose and validates actual image bytes before sending.
Both paths store staging objects separately from the bound download objects.

Kenton's updated RINTO-135 decision removes the PMO per-file maximum for new
MCP direct uploads at both PUT and binding. Provider limits still apply; in
particular PUT and single-operation COPY support and size limits may differ
by provider. Storage and transfer costs can grow. Chat still verifies the actual
image format and pixel dimensions; the legacy multipart upload route remains
removed. ExOss remains at 1.2.0.

Direct upload has no feature switch. The internal and caller-facing endpoints
must address the same private bucket. Native OSS conditional COPY and S3
routes that ExOss cannot safely address (such as a prefixed internal endpoint)
return a specific unsupported capability rather than issuing an unusable
grant. A bucket that ignores the signed one-byte range cannot bind a pending
application. Existing bound downloads and REST image reads retain their routing
and errors.
The temporary grant lives for at most the upload window (default 600 s);
the separate bind window defaults to 86,400 s.

For generic uploads, PMO signs a create-only PUT for exactly one key under
`attachment-uploads/`.
It deliberately does not sign a PUT to the permanent key: a late upload could
otherwise leave an orphan after expiry cleanup, or recreate an explicitly
deleted object while an old URL still works. Keeping the prefixes separate also
lets the bucket expire staging without expiring objects in use by historical
content.

Binding locks the application row in the same database transaction as the
content save. A signed one-byte GET range supplies the actual object size,
declared type and store ETag without buffering the file. PMO rejects missing,
empty, wrongly typed or uninspectable objects. It asks ExOss to copy that source
with the ETag condition into a create-only `attachments/` key, and checks the
final size, octet-stream type and server-written source marker before committing
the permanent row. A failed content save leaves the key inaccessible through PMO;
a retry only accepts a matching copy. Unrelated or replaced objects do not bind.
The old upload grant cannot write the permanent key even if staging is deleted
and the grant is replayed.

The Oban worker at 03:38 UTC locks expired applications and retries failed
deletions. For a bound chat image it removes only the staging key and application,
not the permanent image. General applications are removed on successful binding.
Configure bucket expiration **only** on `attachment-uploads/`, longer than the binding window (for example
three days with the defaults; include noncurrent staged versions where needed).
This removes staging objects for successful binds and catches writes that
finish after the database cleanup. No expiration rule may cover
`attachments/`. A provider-side COPY that finishes after both a timed-out
save and its later cleanup can leave an inaccessible permanent orphan; do
not use a permanent-prefix TTL to sweep it. Verify the deployment bucket before
cutover, and do not move in-flight grants to a different storage configuration.

## Verification

For the target private bucket, verify signed create-only PUT rejects changed
keys, MIME headers and replacement; signed one-byte GET reports size, MIME,
ETag and copy provenance. Check COPY rejects a changed source and an occupied
destination, matching retries succeed, and DELETE only affects the intended
object. Inspect bucket lifecycle rules to confirm they cannot expire the
permanent prefix. Then bind a real file through the PMO flow, compare download
bytes before and after replay, and exercise expired unbound cleanup.

Isolated RustFS 1.0.7 covers the S3-compatible path layout. The MCP socket test
uploads 20,000,001 bytes, saves a document with the attachment URI through REST,
downloads the full file and verifies unchanged bytes after replay, including
after recreating staging. It also checks unbound cleanup. The real storage
tests cover legacy reads, default issuance, and copy conflict/rollback/retry.
They also exercise the checked chat copy on RustFS while substituting a local
Multica HTTP response; they do not verify receipt recovery against live Multica.
HTTP-boundary tests cover concrete rejections for unsupported S3 routing,
native OSS conditional COPY and an ignored range; they do not certify a real
native OSS bucket or prefixed gateway for direct uploads.

Run the real-service tests with a disposable, pre-created private bucket and an isolated test database:

```sh
ATTACHMENT_TEST_S3_ENDPOINT=… \
ATTACHMENT_TEST_S3_DOWNLOAD_ENDPOINT=… \
ATTACHMENT_TEST_S3_BUCKET=… \
ATTACHMENT_TEST_S3_ACCESS_KEY=… \
ATTACHMENT_TEST_S3_SECRET_KEY=… \
mix test apps/rinto_pmo/test/rinto_pmo/attachments/s3_integration_test.exs
```

`ATTACHMENT_TEST_S3_REGION` defaults to `us-east-1`; the download endpoint defaults to the internal endpoint. The real-service tests are skipped unless a test endpoint is supplied. The storage compatibility and database lifecycle tests run without any external object service.

With the same bucket settings, run the real MCP socket test via
`mix test apps/rinto_pmo_web/test/rinto_pmo_web/mcp/credential_http_test.exs`.
The test exercises the configured bucket without any feature toggle and makes
no production configuration changes.
