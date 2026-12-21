# PMO infrastructure components

Choose [PostgreSQL](#postgresql), [MinIO](#minio), or the [Sandbox API](#sandbox-api). These are references, not a stack you must start together. PostgreSQL and MinIO can run independently. You can prepare the API without either one; running it requires both. For Web use the frontend repository's `infra/README.md` at the paired revision.

Formal image build, publication, and Compose deployment definitions live in [`release/`](release/README.md). Development, testing, QA, and Sandbox components must not depend on `infra/release/`.

Use the Sandbox Skill for resource allocation, instance lifecycle, and general configuration operations. For standalone PostgreSQL or MinIO, set `instance_project` to the verified project assigned to this component instance, not a directory default. From the chosen component directory, check the exact options you will use to start it:

```sh
docker compose --project-name "${instance_project:?set the verified instance project}" \
  --env-file "$assembly_file" -f compose.yaml config --quiet
```

This checks Compose syntax and references, not ownership, isolation, or readiness. With the same options, verify that the resolved service, data volume and private network match the approved allocation and that any existing resources belong to this instance. Do not start if ownership or isolation is unclear. If the allocation uses different volume or network names, use the verified instance Compose configuration that maps those resources instead of starting the raw fragment. The assembly file supplies non-secret image coordinates and paths, not service credentials. Use Compose 2.30 or later for `env_file.format: raw`.

## PostgreSQL

[Reference Compose](postgres/compose.yaml) · [Bootstrap sample](postgres/db.env.example)

`db` serves PostgreSQL 17 with pgvector on private port 5432; its own volume mounts at `/var/lib/postgresql/data`. Set `PMO_POSTGRES_ENV_FILE` to the restricted `-db` file. From `infra/postgres/`, run this only if `${instance_project}_pg-data` and `${instance_project}_default` are the verified volume and private network for this instance:

```sh
docker compose --project-name "${instance_project:?set the verified instance project}" \
  --env-file "$assembly_file" -f compose.yaml up -d db
```

The upstream entrypoint bootstraps fresh clusters in the `postgres` maintenance database with SCRAM for TCP. This does not provision a PMO database or login, enable `vector` in your target database, or rotate a password on an existing volume. Enable the extension where needed. Bootstrap credentials stay with PostgreSQL and the authorized initializer.

## MinIO

[Reference Compose](minio/compose.yaml) · [Server sample](minio/minio.env.example)

`minio` serves S3 on private port 9000 (`server /data`). Set `PMO_MINIO_ENV_FILE` to the restricted `-minio` file and `PMO_MINIO_IMAGE` to the approved Chainguard image by digest. Keep `nocopy`. Verify UID 65532, the actual GID and host mapping; only on a confirmed fresh, dedicated volume give that identity a writable `/data` root with mode 0700. Do not recursively change ownership on a used volume or run MinIO as root. From `infra/minio/`, run this only if `${instance_project}_minio-data` and `${instance_project}_default` are the verified volume and private network for this instance:

```sh
docker compose --project-name "${instance_project:?set the verified instance project}" \
  --env-file "$assembly_file" -f compose.yaml up -d minio
```

From the private network, make bounded, unauthenticated GET requests to `/minio/health/ready` and `/minio/health/cluster`. Both must return **200 directly**, with `x-minio-server-status` not equal to `offline` (case-insensitive). Do not follow redirects; a timeout, 503 or one healthy endpoint is not a pass. This checks readiness, not persistence, authorization or pairing. The component does not create buckets, accounts or policies; server administration credentials stay out of the app.

## Sandbox API

[Dockerfile](sandbox/Dockerfile) · [Runtime Compose](sandbox/compose.yaml) · [Runtime sample](sandbox/backend.env.example)

One `mix phx.server` serves Phoenix and Oban on private port 4000. Do not expose PostgreSQL, API or MinIO/admin ports to the host or shared ingress.

### Prepare without runtime dependencies

Use the pinned linux/amd64, non-root Elixir 1.20.2 / OTP 29.0.4 image with its fixed Hex/Rebar and toolchain paths; don't override those paths with runtime env. From the backend root, with absolute paths and dedicated writable preparation directories:

```sh
docker build --platform linux/amd64 -t "$PMO_BACKEND_IMAGE" infra/sandbox
docker run --rm --pull never \
  --mount "type=bind,src=$PMO_BACKEND_WORKTREE,dst=/app,readonly" \
  --mount "type=bind,src=$PMO_BACKEND_DEPS,dst=/app/deps" \
  --mount "type=bind,src=$PMO_BACKEND_BUILD,dst=/app/_build" \
  "$PMO_BACKEND_IMAGE" sh infra/sandbox/prepare.sh cold
```

Use a separate preparation container without business env or ingress, allowing only required dependency downloads. Keep the worktree free of local `.env`, `.env.dev` and `config/*.secret.exs`. [`prepare.sh`](sandbox/prepare.sh) requires empty `deps` and `_build` for `cold`; use `update` only for an authorized update. It locks dependency retrieval, compiles and actually exercises the erlexec child process and MDEx NIF. Do not substitute a successful compile or old cache for failed preparation. Use the same worktree revision, local image ID and successful preparation mounts at runtime; do not retag the image to different contents or rebuild on startup.

### Configure and authorize

Set `PMO_BACKEND_ENV_FILE` to the restricted `-backend` file. In dev the API uses `db:5432/rinto_pmo_dev` with a dedicated low-privilege login. Verify `db` resolves uniquely to this instance's private database. Use app S3 credentials with `RINTO_S3_ENDPOINT=http://minio:9000`, `custom/path/service`, and the original bucket and region. No PostgreSQL bootstrap or MinIO root settings in the API.

Only initialize **confirmed new resources** and only when authorized:

- Provision a private bucket and app identity using [policy.json](sandbox/policy.json) and [lifecycle.json](sandbox/lifecycle.json) as templates. Read back the actual policy and **all** effective rules. The app may Get/Put/DeleteObject only under `attachment-uploads/` and `attachments/`; no bucket listing, other prefixes, anonymous or admin access.
- From `/app/apps/rinto_pmo`, run `mix ecto.setup` with a one-off authorized migrator and the **application** S3 settings; check `mix ecto.migrations` and withdraw elevated credentials on exit, including on failure. The grantor passes only the application role name as `APP_DB_USER`, mounts [grant.sql](sandbox/grant.sql) read-only and runs `psql -X -d rinto_pmo_dev -f /run/pmo/grant.sql`. Verify effective rights including `PUBLIC`: table DML and sequence use/read, migration table read-only, no ownership, extra roles or DDL.

An unknown outcome or name conflict is not absence. Inspect before continuing. Reuse does not replay initialization, recreate users or reset passwords.

### Verify the original pair before startup

1. From `/app`, run `mix run --no-start infra/sandbox/verify_db.exs` as the actual low-privilege login. This read-only check verifies PG17, the exact migration set for the mounted revision, `vector(1024)` and the open binding window.
2. With actual runtime settings and `ISSUE_UUID`, pass restricted JSON on stdin to `elixir infra/sandbox/verify_pairing.exs private`. Compare `original` allocation against **independent** `observed` values for `issue`, `pg_volume`, `database`, `minio_volume`, `store`, `bucket` and `region`: verify creation identities, login, deployment and both apps' settings, not just names. Supply all effective `lifecycle` rules, not the template: exactly one enabled staging-prefix expiry rule and no expiry for bound objects. Binding must last at least as long as a positive upload window. Expiry must be **strictly longer** than both the current binding window and `open_window_seconds`, the maximum of still-valid original historical binding durations and other known outstanding windows (not time remaining; zero needs evidence). `private` takes no `route` field but still requires the two real configured HTTPS origins below; dev fallbacks do not qualify.
3. Only after `private` passes, run `mix rinto.actors.setup_human` on first installation (it starts the app but does not issue a token). Let it exit, then run `docker compose … up -d --no-build --no-deps api` in the prepared instance. With controlled Web traffic, verify both real origins, a signed staging PUT with matching same-key bytes read privately, and an independent already-bound sample GET. Add the observed `route.web_origin`, `route.origin`, `route.bucket` and `route.store` and run `elixir infra/sandbox/verify_pairing.exs routed` before opening normal entry traffic.

The checks are explicit, not startup hooks. Pairing checks supplied evidence; it does not discover resources or verify ownership, freshness or routing on its own. A `private` pass is not proof that the entry works.

## Configuration and Web boundary

In the authorized R-Nacos Sandbox `DEFAULT_GROUP`, take only the selected `<lowercase-issue>-db`, `-minio`, `-backend` or `-frontend` unit. The first three use Compose raw literal values, without shell quoting or expansion. Web reads the restricted `-frontend` file with Node `util.parseEnv` (quote values containing `#`); its ingress variables come from Compose, not that file. Keep files outside worktrees and build contexts. Services do not take configuration-center credentials. Keep real values, credentials and signed URLs out of Git, Compose text, argv, logs and evidence.

Manual settings win, including explicit empties and extra fields. Use a sample only for confirmed absence, with authorization and protection against overwriting an existing or concurrent value; denial, conflict or unknown result is not absence. Invalid required values block the affected consumer; do not backfill. No polling or hot reload. After explicit notification, re-read actual values, recheck affected pairing, recreate only affected services and confirm consumption. A frontend-only non-secret change only recreates Web and refreshes the browser; don't migrate or recreate the human. Coordinate both sides of a token change and close old connections.

- **W and S are different canonical HTTPS origins**, without path, query, explicit port or trailing slash. `WEB_ORIGIN = RINTO_FRONTEND_ORIGIN` (W); `S3_ORIGIN = RINTO_S3_DOWNLOAD_ENDPOINT` (S signs browser PUT and GET). `S3_BUCKET = RINTO_S3_BUCKET` and `MINIO_SITE_REGION = RINTO_S3_REGION`: S and the API's private endpoint use the same original storage deployment, bucket and region.
- Only Web joins the shared ingress; it stays off the DB network. Use actual direct ingress peers for `TRUSTED_PROXY_IPS`, not forwarded IPs. Web pins a single verified instance-private IP for each of `api:4000` and `minio:9000`. Address checks do not prove network isolation or ownership. Stop Web **before** replacing either upstream or changing its address; verify the new mapping and original pair before restarting.
- W serves the page, `/api/v1/` and `/socket/websocket`; preserve Bearer and Upgrade without adding a token or forwarding Cookie. S permits only W's signed staging PUT, bound-object GET and corresponding preflight; preserve Host, raw path/query and signed headers. Web owns CORS, MinIO verifies the signature. No PMO credentials at S, redirects or automatic replay. A 502/504 or interrupted response does not prove a write failed. Web's `API_TOKEN` matches the same instance human's `RINTO_TOKEN`; visitors can read it even with `no-store`. Use only controlled entry, dedicated credentials and synthetic data.

### RINTO-24 routed Sandbox: topology and cross-hop evidence

This is the routed issue instance, not the separate loopback-only QA domain or a general ingress recipe. Keep W and S on HTTPS. Here Nginx terminates TLS and forwards HTTP to Traefik at `192.168.11.219:18080`, preserving the external `Host`. Both issue-owned Host routers (`<I>-web`, `<I>-s3`) target `web:8080` on the existing HTTP entrypoint: **do not set `tls=true`** on that internal hop. Verify the actual TLS boundary before applying this elsewhere. Do not change shared Nginx/Traefik or publish ports to pass a probe. There is no direct public API, DB, MinIO admin, Phoenix debug, Tidewave or MCP route.

Preserve the method, external Host, raw path/query and signed headers across the hops. In particular, `minio:9000` is the private upstream destination, **not** the signed Host on the Web-to-MinIO hop. Preserve Origin and WebSocket Upgrade for W; send no PMO Bearer or cookies to S. Do not normalize, redirect, retry or re-sign a signed request. A successful external probe does not excuse a wrong internal router protocol.

After `private` passes, use controlled Web traffic and authorized synthetic samples to check these hops in order. Record redacted observations and statuses only:

1. **Internal HTTP:** From the Nginx side, use the existing HTTP entrypoint and exact external W Host; require 200 for `/`, navigation to `/documents` (`Accept: text/html` in direct HTTP probes), and `/config.json`. With the separate external S Host, require the unsigned staging PUT preflight (204, exact W Origin and expected allowed headers). Do not send credentials or substitute the Traefik IP as Host. This proves only internal routing.
2. **External HTTPS:** Repeat W navigation, `/config.json` and S preflight over normal DNS and certificate verification, without Host overrides or followed redirects. Check the actual build, SPA fallback and `no-store` config. Verify the same instance human against the original DB only via approved private/in-memory checks; never capture the config body. Wrong instance, 404, DNS or certificate failure still blocks the check.
3. **Storage route:** Verify the signed staging PUT through actual S and match same-key bytes privately. Separately verify an already-bound synthetic sample's signed GET against its original private bucket bytes. Keep signatures in the protected harness, and never replay a signature against the Traefik IP. Unsigned OPTIONS, W preview or a planned bucket mapping cannot prove this hop.

Use independently observed W/S and private storage evidence for `verify_pairing.exs routed` as described above. Do not pass private-only, local-health or planned routing observations as routed evidence. On any protocol, Host, identity, bucket or endpoint mismatch, follow the stop/recovery rules below. A 502/504 or interrupted response requires reconciliation of any uncertain write, not replay. This verification does not authorize a write window in the loopback QA domain.

## Stop conditions and recovery

Before restart, reuse, refresh, migration or restored writes, recheck the original pair. A mismatch or missing/stale critical proof of the original database, bucket or effective expiry rules blocks startup, refresh, migration and restored writes. In a running instance, within authority block affected traffic and writes, verify API/Oban and other writers and automatic restart have stopped, and reconcile in-flight outcomes. Stopping Web alone is not enough. Check MinIO's independent expiry and its possible effects separately. If access or evidence is insufficient, report what is not confirmed stopped and hand off to the authorized operator.

Preserve original resources, partial results and the last usable revision and artifacts. Do not change expiry rules, switch buckets (cleanup uses the current bucket), replay unknown writes or roll back automatically. Resume only after independent read-only checks establish the original pair and data compatibility, and recovery is authorized.

For an **authorized forward migration**, first confirm the old writers and automatic restarts are stopped and in-flight work is resolved. Run read-only DB and `private` checks on the **old mounted revision**. Prepare the target with `prepare.sh update`; one authorized migrator runs `mix ecto.migrate` and checks `mix ecto.migrations` from `/app/apps/rinto_pmo`, then withdraw elevated access and reapply `grant.sql`. Recheck the actual low-privilege login, migration set and `private` under the **target mounted revision**; after startup, check `routed` before reopening. Uncertain migration outcomes keep writes stopped; do not automatically down-migrate.

## Maintainer checks

From the backend root, use `sh -n infra/sandbox/prepare.sh`, `elixir infra/sandbox/pairing_test.exs`, and `mise run check` with isolated synthetic settings and a disposable test database. These are maintainer checks, not install steps. Compose parsing, fixture-based pairing and the Web's local health check never substitute for actual permissions, resource identity, private DNS, TLS or signed object traffic.
