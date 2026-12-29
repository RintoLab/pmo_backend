# PMO Infrastructure Components (Sandbox)

Reference components for local development, testing, QA, integration, and temporary acceptance (all treated as Sandbox). Production image builds, publication, and deployment live in [`release/`](release/README.md); Sandbox components do not depend on `infra/release/`.

## Components & Dependencies

| Component | Directory | Port | Build / Prepare Dependencies | Runtime Dependencies |
| --- | --- | --- | --- | --- |
| PostgreSQL (PG17 + pgvector) | [`infra/postgres/`](postgres/compose.yaml) | `5432` | None | None (standalone) |
| MinIO (S3) | [`infra/minio/`](minio/compose.yaml) | `9000` | None | None (standalone) |
| Sandbox API (Phoenix + Oban) | [`infra/sandbox/`](sandbox/compose.yaml) | `4000` | None (`prepare.sh` needs no DB/MinIO) | PostgreSQL + MinIO |
| Sandbox Web (`web.mjs`) | `pmo_frontend/infra/sandbox/` | `8080` | None (`pnpm build` needs no API/MinIO/token) | API + same MinIO instance & bucket |

- Oban runs in-process with `mix phx.server`; no separate worker container is needed.
- Use one shared Compose project name (e.g. `-p "${PMO_SANDBOX_PROJECT:-pmo-sandbox}"`, without `--remove-orphans`) across fragments—or combine `-f` files—so `db`, `minio`, and `api` join the same default network and resolve each other by service name.
- All three backend `compose.yaml` files load `env_file` with `format: raw` (requires Docker Compose >= 2.30): values are literal with no shell quoting or expansion (unlike frontend `/run/pmo/frontend.env`, which uses Node `util.parseEnv`).

## Build, Initialize & Start

Run all commands below from the `pmo_backend` repository root.

### PostgreSQL

[compose.yaml](postgres/compose.yaml) · [db.env.example](postgres/db.env.example)

Service `db` (`pgvector/pgvector:pg17`, port `5432`, volume `pg-data` at `/var/lib/postgresql/data`) reads `PMO_POSTGRES_ENV_FILE` (`POSTGRES_DB`, `POSTGRES_USER`, `POSTGRES_PASSWORD`). `db.env.example` sets `POSTGRES_DB=rinto_pmo_dev` to create the `MIX_ENV=dev` target database on first boot.

```sh
docker compose -p "${PMO_SANDBOX_PROJECT:-pmo-sandbox}" -f infra/postgres/compose.yaml up -d db
```

### MinIO

[compose.yaml](minio/compose.yaml) · [minio.env.example](minio/minio.env.example) · [policy.json](sandbox/policy.json) · [lifecycle.json](sandbox/lifecycle.json)

Service `minio` (`cgr.dev/chainguard/minio:latest`, UID `65532`, port `9000`) reads `PMO_MINIO_ENV_FILE` (`MINIO_ROOT_USER`, `MINIO_ROOT_PASSWORD`, `MINIO_SITE_REGION`). Fresh named volumes (`minio-data:/data`) automatically inherit UID `65532` write permissions from the image (for host bind mounts, grant UID `65532` write access). Create the bucket and app credentials matching `RINTO_S3_BUCKET`, `RINTO_S3_REGION` (`= MINIO_SITE_REGION`), `RINTO_S3_ACCESS_KEY_ID`, and `RINTO_S3_SECRET_ACCESS_KEY`.

```sh
docker compose -p "${PMO_SANDBOX_PROJECT:-pmo-sandbox}" -f infra/minio/compose.yaml up -d minio
```

### Sandbox API

[Dockerfile](sandbox/Dockerfile) · [compose.yaml](sandbox/compose.yaml) · [backend.env.example](sandbox/backend.env.example) · [prepare.sh](sandbox/prepare.sh)

#### 1. Build image and compile dependencies

The image configures shared `MIX_HOME=/opt/mix` and `HEX_HOME=/opt/hex`, supporting `root` (`0:0`) or any `UID:GID` via `PMO_BACKEND_USER` (exporting it once keeps Step 1, 2, and 3 on the same owner; unset in Compose defaults to `0:0`). `prepare.sh` works on real development worktrees (existing `.env`, `.env.dev`, or `config/*.secret.exs` are allowed), runs idempotently by default (`cold` clears `deps`/`_build` contents first), and smoke-tests `erlexec` and `MDEx`. Because `prepare.sh` runs `mix deps.get` by default with a writable `/app` mount, branch changes to `mix.exs` may update the worktree `mix.lock`; pass `-e PMO_CHECK_LOCKED=1` (`PMO_CHECK_LOCKED=1`) to enforce `--check-locked` instead.

```sh
export PMO_BACKEND_USER="${PMO_BACKEND_USER:-$(id -u):$(id -g)}"
docker build --platform linux/amd64 -t "$PMO_BACKEND_IMAGE" infra/sandbox
docker run --rm --user "$PMO_BACKEND_USER" \
  --mount "type=bind,src=$PMO_BACKEND_WORKTREE,dst=/app" \
  --mount "type=bind,src=$PMO_BACKEND_DEPS,dst=/app/deps" \
  --mount "type=bind,src=$PMO_BACKEND_BUILD,dst=/app/_build" \
  "$PMO_BACKEND_IMAGE" sh infra/sandbox/prepare.sh
```

#### 2. Initialize database and human actor

With the Compose variables and `PMO_BACKEND_ENV_FILE` from Step 3 set, run setup from `/app/apps/rinto_pmo` (`ecto.setup` is defined in `apps/rinto_pmo/mix.exs`, not the umbrella root; use `mix ecto.migrate` for incremental migrations). Both tasks are idempotent. If the database user in `DATABASE_URL` is not a superuser, ensure it can create `rinto_pmo_dev` (when not pre-created) and run `CREATE EXTENSION IF NOT EXISTS vector` (or pre-enable `vector` in `rinto_pmo_dev`).

```sh
docker compose -p "${PMO_SANDBOX_PROJECT:-pmo-sandbox}" -f infra/sandbox/compose.yaml \
  run --rm --no-deps -w /app/apps/rinto_pmo api \
  sh -ec 'mix ecto.setup && mix rinto.actors.setup_human'
```

#### 3. Configure and start

- **Compose variables**: required `PMO_BACKEND_IMAGE`, `PMO_BACKEND_ENV_FILE` (`format: raw`), `PMO_BACKEND_WORKTREE`, `PMO_BACKEND_DEPS`, `PMO_BACKEND_BUILD`; optional `PMO_BACKEND_USER` (defaults to `0:0`, set `"$(id -u):$(id -g)"` to match host UID/GID). `compose.yaml` sets `RINTO_ENV_DIR=""` on `api` so bind-mounted host `envs/.env.*.local` files never leak into the container.
- **Required at boot (`MIX_ENV=dev`, read in `config/runtime.exs`)**:
  - `DATABASE_URL` (e.g. `ecto://postgres:<url-encoded-password>@db/rinto_pmo_dev`).
  - `RINTO_S3_ENDPOINT` (e.g. `http://minio:9000`), `RINTO_S3_BUCKET`, `RINTO_S3_REGION` (`= MINIO_SITE_REGION`), `RINTO_S3_ACCESS_KEY_ID`, `RINTO_S3_SECRET_ACCESS_KEY`.
- **Optional (with defaults) & frontend pairing**:
  - Defaults: `MIX_ENV` (`dev`), `PORT` (`4000`), `SHELL` (`/bin/sh`), `RINTO_S3_PROVIDER` (`custom`), `RINTO_S3_BUCKET_ADDRESSING` (`path`, or `virtual` for `aliyun`), `RINTO_S3_ENDPOINT_MODE` (`service`), `RINTO_ATTACHMENT_UPLOAD_TTL_SECONDS` (`600`), `RINTO_ATTACHMENT_BIND_TTL_SECONDS` (`86400`, `>=` upload TTL).
  - Pairing & auth: `RINTO_S3_DOWNLOAD_ENDPOINT` (defaults to `RINTO_S3_ENDPOINT`; set to frontend `S3_ORIGIN` to sign browser `PUT`/`GET`), `RINTO_TOKEN` (optional at boot, required for authenticated REST/WS; matches frontend `API_TOKEN`), `RINTO_FRONTEND_ORIGIN` (optional in `dev`, required in `prod`; when non-empty, requires an `https://` origin without a path even in `dev` to match an HTTPS frontend `WEB_ORIGIN`—leave blank for local `http://` pairing).

```sh
docker compose -p "${PMO_SANDBOX_PROJECT:-pmo-sandbox}" -f infra/sandbox/compose.yaml \
  up -d --no-build --no-deps api
```

## Optional Connectivity Checks

- **MinIO**: `GET http://minio:9000/minio/health/ready` returns `200`.
- **API**: `GET http://api:4000/api/v1/actors/me` with `Authorization: Bearer <RINTO_TOKEN>` returns `200` (after setting `RINTO_TOKEN` and running `mix rinto.actors.setup_human`).
