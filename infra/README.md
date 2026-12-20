# PMO development sandbox — backend

`development/` supplies the **db, minio and api** components. Pair with the same change's `pmo_frontend/infra/README.md` (contract baseline `bea276d1f61d3b42549917eddcb1dfe340dc7cba`). Give the sandbox operator both actual commit SHAs. The operator assembles **one** issue-owned Compose project, not the old `deploy/dev` stack. No release files, separate worker, build image or QA service. Commands below run in the appropriate containers, from the backend root unless stated. Stop dependent steps on any nonzero exit, uncertain write, missing evidence or permissions. Do not run setup on restart.

## Instance contract

Use the Issue UUID for the instance and `rinto.issue` on dedicated containers, networks and named volumes. `I` = lowercase identifier, also the Compose project; `D` = actual sandbox domain. Record image coordinates, index and linux/amd64 digests, SHAs, volume identities, empty-database mode, Data IDs and bucket allocation in the instance `RESOURCES.md` as allocated. Verify these against actual ownership, including stopped resources. Freeze digests after checking drift and platform capabilities; don't chase tags on reuse. No `container_name`, published host ports or shared install directories.

| Component | Image to resolve / pin | Mount and entry |
| --- | --- | --- |
| db:5432 | `pgvector/pgvector@sha256:b513c48566e4777cd3370451400000c78eda6a08131d68f4c31d4a76f27bd8fd` | PG17, own `/var/lib/postgresql/data`, stock initialization, postgres process non-root |
| minio:9000 | `cgr.dev/chainguard/minio:latest` | own `/data`, retain `/usr/bin/minio`, args `server /data`, UID 65532 |
| api:4000 and B one-offs | `gitea.kenton.wang/rinto/sandbox-elixir-1-20-2-otp-29-0-4:latest` | non-root, issue Worktree at `/app`, same working directory, `deps` and `_build` across preparation and runtime |
| web:8080 and health probe | `gitea.kenton.wang/rinto/sandbox-node-24-10:latest` | F runs its static Web entry; the separate one-shot probe below only needs Node 24.10 and its script |

Private networks: db ↔ api only; api ↔ minio and web ↔ api/minio. Verify unique private DNS targets (RFC1918 or IPv6 ULA). Web pins upstream addresses: stop it before replacing an upstream or changing its IP and restart after verifying the new mapping. Only Web joins the existing external `SANDBOX_NETWORK` for the two Host-based routes on `SANDBOX_ENTRYPOINT`; they both target `web:8080`. No direct public route to DB, API, MinIO admin, Phoenix debug, Tidewave or MCP. For RINTO-15, proof of host firewall rules, cross-instance or production egress isolation, shared-ingress access control and two-hop log protection is not a startup gate. This does not establish any of those protections. Only use sandbox credentials and synthetic data, do not intentionally access production or other instances, and do not inherit AI, Feishu, Multica, webhook or developer credentials. Keep our commands, logs and evidence free of tokens, signatures and payloads; do not change shared infrastructure.

### Ingress: public HTTPS and the proxy hop

For the **RINTO-24 sandbox topology**, clients reach W (`https://<I>-web.<D>`) and S (`https://<I>-s3.<D>`) over HTTPS. Nginx terminates TLS and forwards HTTP to Traefik at `192.168.11.219:18080`, preserving the original `Host`. On this HTTP entrypoint both issue-owned routers (`<I>-web`, `<I>-s3`) match their own external Host and **do not set `tls=true`**. Keep both client origins HTTPS, including the origin used to generate browser S3 URLs. This does not set a default for other environments: verify where TLS terminates and what protocol reaches Traefik before selecting router settings. Do not change shared Nginx/Traefik, publish new ports, or guess a replacement endpoint to make a probe pass.

Preserve the original Host, method, raw path and query, and all signed headers across Nginx, Traefik and Web. For browser S3 requests, preserve the signed external Host through the final Web-to-MinIO hop as well; `minio:9000` is the private destination, not a substitute signed Host. Proxies must not normalize or rewrite request targets or signed headers, redirect or automatically retry the request, or re-sign it. Preserve Origin and the Web WebSocket Upgrade; PMO Bearer is for W, not S. A TLS router on the internal HTTP hop is a protocol mismatch even if a direct HTTPS probe to Traefik succeeds.

### Configuration

Use the R-Nacos sandbox namespace ID, `DEFAULT_GROUP`, Data IDs `<I>-db`, `<I>-minio`, `<I>-backend` from the corresponding `development/*.env.example`; `<I>-frontend` belongs to F. Only initialize confirmed absent units when authorized. Preserve manual and extra fields, distinguish unset from empty, and stop on conflicts. Use restricted per-consumer runtime files with literal values (e.g. raw env files, no shell expansion); keep them outside the Worktree and build context. Empty required values are **not** credentials. An authorized person supplies dedicated secrets via the secure configuration channel. Never put secrets in Git, argv, Compose text, logs, resource records, screenshots, debug pages or reports. No shell tracing, config dumps, persisted client aliases or unfiltered failure output; dev connection errors may be sensitive. Never provide R-Nacos credentials to services.

- `db`: bootstrap credentials for PostgreSQL and necessary initialization only. `POSTGRES_DB=postgres`, not the business DB. No trust authentication. `minio`: storage root credentials only there and in the restricted administrative step. Match `MINIO_SITE_REGION` to the verified region.
- `backend`: dedicated runtime `DB_USER`/`DB_PASSWORD`, `DB_HOST=db`; dev fixes `rinto_pmo_dev` and uses 5432. Do not inject `DB_NAME`, `DB_PORT` or `DATABASE_URL`. `RINTO_TOKEN` must match F's separately supplied `API_TOKEN` for this instance's human. `/config.json` (`no-store`) returns the instance human's token. Anyone who can reach W may read it; `no-store` is not access control. Do not expose any other backend credentials in frontend config. `RINTO_FRONTEND_ORIGIN=W=https://<I>-web.<D>` (stable links, **not** access control). W proxies `/api/v1/` and `/socket/websocket` Upgrade with query intact; enforce Origin at Web because dev disables `check_origin`.
- `RINTO_S3_ENDPOINT=http://minio:9000` for server operations; `RINTO_S3_DOWNLOAD_ENDPOINT=S=https://<I>-s3.<D>` for **both** browser PUT and GET. Origins only, no prefixes, credentials, query or trailing slash. Use `custom/path/service`, explicit `RINTO_S3_REGION`, `RINTO_S3_BUCKET` matching Web's `S3_BUCKET`, and the dedicated application keys only. Use an instance-specific DNS-safe bucket (lowercase letters, digits, internal hyphens, 3–63 characters). Both routes must reach the same private bucket.
- S only forwards signed `PUT /<bucket>/attachment-uploads/<res_key>` and `GET /<bucket>/attachments/<res_key>`, with no cookies or PMO Bearer. Web alone handles CORS on S for exact W, including unsigned, credential-free OPTIONS; allow Content-Type and, for general uploads, If-None-Match. No wildcard or duplicate upstream CORS. Verify functional routing after connecting Web; do not claim an untested DNS, TLS or bucket mapping.

## First installation

Check actual UID/GID and user namespace mappings, writable private HOME/Mix/Hex/rebar/temp, executable mounts and label ownership. Provision only **confirmed new empty** volume roots via an authorized mechanism; `/data` must be exclusively writable by container UID 65532 (0700). Don't guess GID, recursively change ownership, use 777 or run the server as root. Existing volumes are read-only checks, never a blank start inferred from missing containers. Exclude developer `.env`, `.env.dev`, `config/*.secret.exs` and unrelated files. Trust only this reviewed Worktree's mise configuration. Validate generated Compose with `config --quiet`. Run preparations as isolated one-offs without starting implicit dependencies. A–C can overlap subject to the dependencies below.

### A. Backend preparation

Only the updated Elixir base with `g++` (C++17), `make`, OTP headers/libei, Git, Hex and rebar3 qualifies; **reject the old `017acb76…` image**. If unavailable, stop this part; no derivative, package install or replacement. Allow controlled dependency and precompiled NIF downloads only during preparation. No business environment here. Use reviewed mise shims or `mise exec --` for the pinned toolchain, no auto-install.

```sh
sh infra/development/prepare.sh cold
```

This uses non-connecting DB placeholders only to load dev Mix config, not to run the app. Require fresh directories for the first build. Record the actual Elixir 1.20.2 / OTP 29.0.4 image digest, `mix.lock` unchanged, rebar3 C++ compile/link evidence for erlexec 2.3.4 and executable `deps/erlexec/priv/*/exec-port`. Recheck offline in a fresh one-off on the runtime mounts with `SHELL=/bin/sh`:

```sh
elixir -pa '_build/dev/lib/*/ebin' infra/development/verify_native.exs
```

The child must print the expected output and exit cleanly; MDEx separately exercises the NIF. A cached port or tool version alone isn't cold-build evidence.

### B. PostgreSQL and role separation

1. Check `pg_isready` and then authenticate to the **actual** maintenance DB, confirm PG17, original allocation and absent business DB for a fresh setup. Restrict database access to intended identities and databases, including PUBLIC defaults. No production data.
2. After A, use a one-shot dev migration process with `DB_HOST=db` and **only there** substitute the authorized DB identity able to create the database and install vector. Non-test Mix commands loading `config/runtime.exs` also require the valid application S3 settings, never storage root. Run from the child defining the alias:

   ```sh
   (cd apps/rinto_pmo && mix ecto.setup && mix ecto.migrations)
   ```

   Setup already creates and migrates. Compare status to `apps/rinto_pmo/priv/repo/migrations/` at this SHA; no pending, unexpected or missing versions. Exit and withdraw the migration credentials even on failure. Do not start the app with them.
3. The authorized initializer creates a **confirmed absent** dedicated LOGIN, no object ownership, memberships, superuser, database/role creation, replication or bypass RLS. Use protected input (e.g. psql `\password` with protected logs); never reset an existing password on reuse. With `APP_DB_USER` set to that role name, run in the PG container as authorized grantor with `grant.sql` mounted read-only:

   ```sh
   psql -X -d rinto_pmo_dev -f /run/pmo/grant.sql
   ```

   No grants outside this dedicated database. Reapply after forward migrations for new tables and sequences. Check effective grants including PUBLIC, required function execution and no access to unrelated DBs. Do not grant runtime DDL/schema CREATE to run `mix ecto.migrations`: it may try to create the migration table even when present.
4. Back at B root with the actual low-privilege `backend` settings, run `mix run --no-start infra/development/verify_db.exs`. It uses a read-only transaction, checks identity and permissions, compares migration versions via SELECT, checks extension version and `document_blocks.embedding` (`vector(1024)`), and requires distance 5. Keep the aggregate `open_window_seconds` for the pairing check. Also verify application writes through human setup and job consumption below.

### C. Private storage

1. Probe from the instance private network without credentials: `node infra/development/minio_ready.mjs`. Both ready and cluster must return 200 without offline status within 90s. No in-image shell, curl, mc or healthcheck assumed. Separately confirm non-root writes and persistence.
2. Before creating a bucket, verify the frozen image's actual compatible `mc` path, version, commands and protected credential input in a disconnected, credential-free one-off. **Stop before creation and report if unconfirmed.** Only a previously authorized, trusted, versioned management client with verified capabilities could substitute; don't pull new tools, install on host or grant API root. Use restricted ephemeral client configuration and stdin, no credentials in argv, output or persistent alias. Remove temporary copies after use.
3. Inspect ownership, user/groups, attached policies, bucket and all lifecycle rules with the management identity. Only for confirmed absent resources: private bucket (`mb`), dedicated application identity (`admin user add`), `admin policy create/attach` using `policy.json` with both `<bucket>` occurrences replaced by the validated name, and lifecycle (`ilm rule` or equivalent) per `lifecycle.json`. Translate to the verified client's format without changing semantics. Read back each step; no anonymous/extra group grants. A 403, name collision, partial success or unknown result is **not** absence. Don't use ignore-existing or overwrite policy/rules on restart.
4. Application role: Get/Put/DeleteObject only on the two specified prefixes. Confirm permitted operations with synthetic keys and denial for listing, other prefixes, admin and anonymous access. Check missing key semantics (403 isn't 404; ambiguous DELETE 404 isn't success). Only staging expires; three days assumes default PUT 600 s and bind 86400 s. Shortest enabled staging expiration must strictly exceed **both** current and outstanding old binding windows; no permanent-prefix expiry. Verify on reuse too.

### D. Verify general attachment behavior in isolation

Use only an authorized disposable private test bucket and test DB, on the same frozen MinIO with equivalent prefix permissions and separate keys. No working data or management credentials. Supply `ATTACHMENT_TEST_S3_ENDPOINT` and `ATTACHMENT_TEST_S3_DOWNLOAD_ENDPOINT` both as `http://minio:9000`, plus `ATTACHMENT_TEST_S3_BUCKET`, `ATTACHMENT_TEST_S3_ACCESS_KEY`, `ATTACHMENT_TEST_S3_SECRET_KEY` and `ATTACHMENT_TEST_S3_REGION`. Set `SANDBOX_WORK_BUCKET` from the resource record and `APPROVED_DISPOSABLE_BUCKET` from the test authorization independently. Do not inject `RINTO_S3_*` or root settings.

```sh
elixir -pa '_build/dev/lib/*/ebin' infra/development/verify_copy.exs
```

This checks that an absent target reads 404, the wrong source ETag is rejected without creating an object, and the right source copies to a fresh target with matching bytes, type and marker. It also checks MIME tampering, create-only staging PUT replay with 412 and unchanged bytes, and signed Range 206. It does not perform COPY on an occupied target: the previous target-side 412 requirement is withdrawn for RINTO-15. This probe is not a service startup prerequisite; if a retained check fails or a write result is unknown, stop that verification, preserve evidence and do not retry or switch storage. Leave only synthetic keys for inspection; no cleanup on failure.

Run the full project check in the separate test environment with an isolated `rinto_pmo_test${MIX_TEST_PARTITION}` capable of vector installation. Omit real S3 variables from that full run so the optional real S3 module's mixed tests do not exercise the retired occupied-target assertion. Report skips explicitly. For real S3 evidence, select only applicable cases in `apps/rinto_pmo/test/rinto_pmo/attachments/s3_integration_test.exs`; do not run the two mixed cases that exercise an occupied target (the conditional PUT/COPY case and the rollback/provenance case). Verify retained behaviors separately with fresh synthetic keys, the probe above and a supported document save. For a matching-copy retry, start with a fresh key and use a deliberately rolled-back save of the same sample; do not prefill an unrelated target. `apps/rinto_pmo_web/test/rinto_pmo_web/mcp/credential_http_test.exs` verifies the HTTP contract; it is not storage proof. Record endpoint/digest, cases executed and omissions. Private-network tests cannot certify browser CORS or proxy routing.

## Pairing before startup and after routing

Before any `app.start`, re-enabling writes, update, restart or refresh, compare the original allocation to live mounts, DB and private storage destination, **not just names**. With `ISSUE_UUID` and the actual runtime configuration, run `elixir infra/development/verify_pairing.exs private` with restricted JSON on stdin:

- `original` and `observed`: each contains nonempty strings `issue` (UUID), `pg_volume`, `database` (`rinto_pmo_dev`), `minio_volume`, `store`, `bucket`, `region`. Derive the first from the confirmed allocation and the second independently from current labels, actual mount identities (include creation identity), connected DB, MinIO deployment identity, private endpoint and bucket readback. Never copy one to stand in for the other. Check that B and F are configured for the same bucket.
- `open_window_seconds`: numeric aggregate from B step 4, zero only when confirmed; include any longer known outstanding window. `lifecycle`: complete effective readback in the shape of `lifecycle.json`, **not the template**. Only the single understood staging rule is accepted. Unknown or overlapping rules, unverified historical windows, mismatches or unavailable private evidence mean stop.

After private pairing passes and Web is connected, verify routing in order. Use only the authorized instance and synthetic data; record status, expected instance identity and redacted observations, not response bodies or signed URLs.

1. **Internal HTTP hop** (RINTO-24 only): from an authorized network on the Nginx side, send HTTP to `192.168.11.219:18080` with the exact external W hostname in `Host`; check `/`, a direct GET of `/documents`, and `/config.json` return 200 directly from the expected Web instance. Check S separately with its own external Host and an unsigned OPTIONS for `PUT /<bucket>/attachment-uploads/<res_key>` with the exact W Origin and allowed request headers; require the expected Web CORS response (204). This probes Host/entrypoint routing without sending credentials or touching storage. Do not use HTTPS or the Traefik IP as Host for this hop. A 200/204 here is not proof of external forwarding, S3 signatures or bucket identity.
2. **External HTTPS hop**: use the real DNS names and normal certificate verification, without following redirects or overriding Host. Repeat external W GETs for `/`, `/documents` and `/config.json`; require 200 on each, correct Web build/SPA fallback and JSON with `no-store` for `/config.json`. Do not print or capture its token-bearing body; verify that the configured human is the one in the original DB using the approved private/in-memory checks. Repeat the S preflight via external HTTPS, checking the exact W Origin and one CORS response. Internal success does not excuse external DNS, certificate, redirect, wrong-instance or 404 failures.
3. **External S3 and private readback**: use the signed browser PUT and GET under **Start and validate** via S's real HTTPS origin. Keep the original URL and headers in the protected harness; do not replay the signature against the Traefik IP. Require the expected bytes and response, then independently read back the synthetic staging and bound samples through the original private MinIO deployment and bucket. A bare config or bucket name, an unsigned preflight, or a successful Web probe is not an S3 mapping check.

Only then run `elixir infra/development/verify_pairing.exs routed` (also the default) with the same inputs plus `route` containing independently observed `web_origin` (W), `origin` (S), `bucket` and `store`. Do not include `route` in private mode. Neither mode discovers resources or proves network security; it matches the observations supplied by the operator.

Never switch buckets via refresh. Bound records don't store the bucket. Even after PUT grants expire, uploads may still bind; Oban may delete keys in a new bucket and then remove the old upload row. On an endpoint, Host, protocol or identity mismatch, or if original bucket mapping cannot be proved, do not open access or writes. If already running, close affected routes, halt writes and cleanup jobs (including API/Oban and automatic restarts within authority), and check in-flight effects and **independent storage expiry**. Do not work around a mismatch by downgrading external HTTPS, rewriting signed requests or editing shared infrastructure. Preserve volumes, DB, bucket and rules; escalate immediately. Don't change lifecycle or migrate data to resolve a mismatch.

## Start and validate

Once the DB, private bucket and private pairing checks pass, inject only runtime credentials. First installation only: `mix rinto.actors.setup_human --name "sandbox-$I"` creates the sole human, not the token. It starts the app; let it exit before the **only** long-running `mix phx.server`. For the validation start use this instead of the plain server command, with automatic restarts off:

```sh
mix phx.server --require infra/development/verify_oban.exs
```

Same VM: expect default 10, publish_webhooks 5, embeddings 1, notify 1, unpaused. Allow 150 s for a **new** minute Cron `RintoPMO.Notify.RecoveryWorker` completed on this default producer after the DB watermark. Use an empty instance without outstanding notifications. Check embeddings separately without inferring inference or delivery success. A stale row, running container or test-mode Oban isn't proof. On failure inspect leader, permissions, queue and backlog; never edit jobs to pass.

- From a private one-off with only `RINTO_TOKEN` and prepared code run `elixir -pa '_build/dev/lib/*/ebin' infra/development/verify_api.exs`. Check human and 401, then enable Web on the approved existing routes for the routing checks above and the synthetic requests below. Do not mark routed pairing complete until those checks pass. Verify actual SHAs/mounts, frozen digests, four stable services and one-off exits. Check W's human matches this DB, bad token 401, WSS 101 and rejection of bad origin/token.
- From W obtain a synthetic PNG grant (`POST /api/v1/chat/attachments/uploads`, 201, no-store), preflight and PUT to S with returned headers, no PMO credentials, redirects or referrer. Run `mix run --no-start infra/development/verify_chat.exs "$RES_KEY" /run/pmo/fixture.png` with that bare UUID and synthetic file. Verify actor, staging row and private bytes. This is not binding; no real chat, no general-upload replay assertion for chat.
- Separately use `RintoPMO.Attachments.download_url(uri)` for an authorized bound sample. Pass the 300 s URL only in memory via the protected browser harness to a W fetch; never log or put it in argv. Require exact bytes, type, attachment and `private, no-store`; test missing/expired signature, wrong key or origin. Same-origin `/attachments/:id/content` is not this test. Missing safe handoff means unverified.

## Updates and local checks

Reuse only after the pre-start check. No change: inspect, don't rebuild. Restart with original SHA/digests and volumes; verify unchanged human and unexpired synthetic bytes. Config refresh reads only current units and recreates affected env-injected containers; no implicit password rotation. Coordinate token changes across both sides, including closing old connections. Frontend-only updates never migrate the DB. For authorized B forward changes stop affected services before aligning code, run `prepare.sh update` via `sh`, run `mix ecto.migrate` then `mix ecto.migrations` as the one-shot migrator, repeat grants and low-privilege checks, then recheck pairing and restart. Never rerun initial setup. Preserve last known versions and partial state on failure. No automatic rollback, reset, volume removal or second instance. Code rollback requires instance-wide compatibility review and authorization.

Offline checks from B root after A (no services required):

```sh
elixir infra/development/pairing_test.exs
elixir -pa '_build/dev/lib/*/ebin' infra/development/copy_probe_test.exs
mix format --check-formatted infra/development/*.exs
```

The in-memory adapter exercises signed request construction and negative responses, not MinIO. Separately run `mise run check` in an isolated verification Worktree with test-only settings, never developer secrets or the work DB. Record exact versions, commands, redacted outcomes and gaps separately for native build, DB, queues, object protocol, browser and reuse.
