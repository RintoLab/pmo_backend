# Private attachment storage — RINTO-156

PMO uses the public interfaces of ExOss 1.2.0. It does not sign requests, construct provider object URLs, expose credentials for server-side image writes, or change existing attachment URIs. Private buckets are required; do not add anonymous/CDN access to make a configuration pass.

## RINTO-135 MCP candidate (not cleared to merge)

- `attachment-prepare_upload(content_type, filename?)` uses the independent
  `tool:attachment-prepare_upload` grant and takes the actor from authenticated
  context. With ExOss 1.2.0 it returns a tool error `503 (storage_unavailable)`
  with `reason: unsupported_capability` and `capability: size_limited_post`;
  no upload application or credential is issued.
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

## Direct uploads: deliberately unavailable with the locked version

`RintoPMO.Attachments.prepare_upload/1` retains the RINTO-150 bounded multipart POST contract. ExOss 1.2.0 exposes a presigned PUT, not the existing bundle of exact key, type, actual byte interval and expiration. PMO returns `{:error, {:unsupported_capability, :size_limited_post}}` and rolls back registration; it does not expose the SDK PUT as a substitute. A declaration or post-upload size check is not a server-enforced upload limit. `RINTO_ATTACHMENT_UPLOAD_TTL_SECONDS` (default 600) and `RINTO_ATTACHMENT_BIND_TTL_SECONDS` (default 86,400) are unchanged, including the ordering check.

Old pending submissions cannot be safely promoted on this version: `metadata/3` does not expose a stable source identity or final provenance, and normal cloud-to-cloud copy does not prove both source-version and target-create-only conditions. An attempt to bind a still-live pending application reports `{:unsupported_capability, :conditional_promotion}` as its reference error reason; no content is committed, the pending row remains, and the object is not exposed for download. Already bound references still work. **Drain in-flight submissions before switching an environment that issued grants.** Do not delete their rows to force the switch.

The daily Oban worker at 03:38 UTC still locks expired pending rows and retries unresolved staging/final deletions. Only those two keys are in scope: it does not scan the bound table or historical images. For deployments with old uploads, keep any bucket-side expiry restricted to `attachment-uploads/`, longer than the binding window (including noncurrent staged versions if applicable).

To enable direct uploads, the minimum missing public operations are: a bounded single-key grant in the existing contract, inspection with opaque source identity, and atomic conditional promotion with proof of matching destination on retry. A prefix-preserving/bounded delete with an unambiguous missing-key result is also needed for affected routes. Verify these capabilities on the configured service, including empty/oversize rejection, wrong key, old-credential replay, copy conflicts and full upload → bind → private download → expiry cleanup. No provider configuration is certified for direct upload by this change.

## Verification

- Real RustFS 1.0.7, private S3-compatible `custom` / `path` bucket, `us-east-1`, distinct loopback internal and caller-facing hosts. Verified backend image PUT/GET, anonymous and PUT rejection on the download URL, suffixed file response overrides, and repeated worker cleanup of both staged and rollback objects. The raw SDK PUT rejected a changed key but accepted an object one byte beyond PMO's configured maximum; PMO refuses issuance and refuses binding of an old staged application. This is **not** a direct-upload acceptance pass.
- HTTP boundary tests with native OSS `virtual` / `bucket` addressing in `cn-hangzhou`: exercise signed requests without duplicating the bucket, signed response overrides, HEAD 403/404 collapsing to `:no_metadata`, and actual DELETE responses driving retention and cleanup. A separate `custom` boundary test observes both configured prefixes and verifies unsupported deletion sends no request. These tests do **not** authenticate against native OSS or a real prefixed gateway.

Run the real-service tests with a disposable, pre-created private bucket and an isolated test database:

```sh
ATTACHMENT_TEST_S3_ENDPOINT=… \
ATTACHMENT_TEST_S3_DOWNLOAD_ENDPOINT=… \
ATTACHMENT_TEST_S3_BUCKET=… \
ATTACHMENT_TEST_S3_ACCESS_KEY=… \
ATTACHMENT_TEST_S3_SECRET_KEY=… \
mix test apps/rinto_pmo/test/rinto_pmo/attachments/s3_integration_test.exs
```

`ATTACHMENT_TEST_S3_REGION` defaults to `us-east-1`; the download endpoint defaults to the internal endpoint. Both integration tests are skipped unless a test endpoint is supplied. The storage compatibility and database lifecycle tests run without any external object service.

With the same bucket settings, the public MCP socket test in
`apps/rinto_pmo_web/test/rinto_pmo_web/mcp/credential_http_test.exs` verifies
that the default adapter refuses issuance without leaving an application,
while an already-bound object can be downloaded through MCP. A separate test
uses a test-only adapter to check success serialization and actor attribution;
it does not verify a working provider POST grant or a direct upload.
