# PMO Infrastructure Components (Sandbox)

This directory provides reference components for local development, testing, QA, integration, and temporary acceptance (all treated as Sandbox). Formal image builds, publication, and production deployment live in [`release/`](release/README.md); Sandbox components do not depend on `infra/release/`.

## Components & Dependencies

| Component | Repo & Directory | Port | Build / Prepare Dependencies | Runtime Dependencies |
| --- | --- | --- | --- | --- |
| PostgreSQL (PG17 + pgvector) | `pmo_backend/infra/postgres/` | `5432` | None | None (standalone) |
| MinIO (S3) | `pmo_backend/infra/minio/` | `9000` | None | None (standalone) |
| Sandbox API (Phoenix + Oban) | `pmo_backend/infra/sandbox/` | `4000` | None (`prepare.sh` needs no DB/MinIO) | PostgreSQL + MinIO |
| Sandbox Web (`web.mjs`) | `pmo_frontend/infra/sandbox/` | `8080` | None (`pnpm build` needs no API/MinIO/token) | API + same MinIO instance & bucket |

- Oban runs in-process with `mix phx.server`; no separate worker container is needed.
- Frontend Web and Backend API share the same MinIO instance and business bucket. For Web build/start details, see `pmo_frontend/infra/README.md`.
- Each `compose.yaml` is a reference fragment. Start only the components you need, or combine them into a single Compose file on one shared network.
- All three backend reference `compose.yaml` files load `env_file` with `format: raw` (requires Docker Compose >= 2.30). Values are read literally with no shell quoting or variable expansion (unlike frontend `/run/pmo/frontend.env`, which uses Node `util.parseEnv`).

## PostgreSQL

[compose.yaml](postgres/compose.yaml) · [db.env.example](postgres/db.env.example)

- Service `db`: PostgreSQL 17 with `pgvector` on port `5432`, data volume mounted at `/var/lib/postgresql/data`.
- Required Compose env var: `PMO_POSTGRES_ENV_FILE` (raw `KEY=value` file with `POSTGRES_DB`, `POSTGRES_USER`, `POSTGRES_PASSWORD`).
- Start from `infra/postgres/`:

```sh
docker compose -f compose.yaml up -d db
```

- In `MIX_ENV=dev`, `config/dev.exs` connects to database `rinto_pmo_dev` using `DB_HOST`, `DB_USER`, and `DB_PASSWORD`. Migrations execute `CREATE EXTENSION IF NOT EXISTS vector`, so ensure the configured DB user can create extensions (or pre-enable `vector` in `rinto_pmo_dev`).

## MinIO

[compose.yaml](minio/compose.yaml) · [minio.env.example](minio/minio.env.example)

- Service `minio`: `cgr.dev/chainguard/minio:latest` running `server /data` on port `9000`.
- The Chainguard image runs as non-root **UID `65532`** with `nocopy: true` on `/data`. Ensure the mounted volume or host directory is writable by UID `65532`.
- Required Compose env var: `PMO_MINIO_ENV_FILE` (raw `KEY=value` file with `MINIO_ROOT_USER`, `MINIO_ROOT_PASSWORD`, `MINIO_SITE_REGION`).
- Start from `infra/minio/`:

```sh
docker compose -f compose.yaml up -d minio
```

- Provision the business bucket and application S3 credentials matching `RINTO_S3_BUCKET`, `RINTO_S3_REGION` (same as `MINIO_SITE_REGION`), `RINTO_S3_ACCESS_KEY_ID`, and `RINTO_S3_SECRET_ACCESS_KEY`. Optional bucket policy and staging expiry templates are available at [policy.json](sandbox/policy.json) and [lifecycle.json](sandbox/lifecycle.json).

## Sandbox API

[Dockerfile](sandbox/Dockerfile) · [compose.yaml](sandbox/compose.yaml) · [backend.env.example](sandbox/backend.env.example) · [prepare.sh](sandbox/prepare.sh)

### 1. Build image and compile dependencies

The image fixes non-root UID `10001` and Elixir 1.20.2 / OTP 29.0.4 with Hex/Rebar on `PATH` (do not override `PATH` at runtime). From the backend repository root:

```sh
docker build --platform linux/amd64 -t "$PMO_BACKEND_IMAGE" infra/sandbox
docker run --rm --pull never \
  --mount "type=bind,src=$PMO_BACKEND_WORKTREE,dst=/app,readonly" \
  --mount "type=bind,src=$PMO_BACKEND_DEPS,dst=/app/deps" \
  --mount "type=bind,src=$PMO_BACKEND_BUILD,dst=/app/_build" \
  "$PMO_BACKEND_IMAGE" sh infra/sandbox/prepare.sh cold
```

`prepare.sh` enforces the following checks (failing any exits `1`):
- Must run as non-root (`UID != 0`).
- Worktree must not contain `.env`, `.env.dev`, or `config/*.secret.exs`.
- `cold` requires empty `deps` and `_build` directories; use `sh infra/sandbox/prepare.sh update` when reusing existing build caches.
- After compilation, it verifies the `erlexec` port and `MDEx` NIF.

### 2. Initialize database and human actor

Using the prepared image, mounts, and API environment file (`PMO_BACKEND_ENV_FILE`):

- Run database setup from **`/app/apps/rinto_pmo`** (`ecto.setup` is defined in `apps/rinto_pmo/mix.exs`, not the umbrella root):

```sh
mix ecto.setup
# or for an existing database:
mix ecto.migrate
```

- On first installation, create the human actor (idempotent; required before `/api/v1/actors/me` returns `200`):

```sh
mix rinto.actors.setup_human
```

### 3. Configure and start

Required Compose env vars for `infra/sandbox/compose.yaml`:
- `PMO_BACKEND_IMAGE`, `PMO_BACKEND_ENV_FILE` (`format: raw`), `PMO_BACKEND_WORKTREE`, `PMO_BACKEND_DEPS`, `PMO_BACKEND_BUILD`.

Key runtime variables in [`backend.env.example`](sandbox/backend.env.example) (enforced by `config/dev.exs` and `config/runtime.exs`):
- Core: `MIX_ENV=dev`, `SHELL=/bin/sh`, `PORT=4000`, `DB_HOST=db`, `DB_USER`, `DB_PASSWORD`.
- Auth & Web pairing: `RINTO_TOKEN` (must match frontend `API_TOKEN`), `RINTO_FRONTEND_ORIGIN` (HTTPS origin without path; matches frontend `WEB_ORIGIN`).
- Object storage (required outside `:test`): `RINTO_S3_ENDPOINT=http://minio:9000`, `RINTO_S3_DOWNLOAD_ENDPOINT` (matches frontend `S3_ORIGIN`; signs both browser PUT and GET), `RINTO_S3_PROVIDER=custom`, `RINTO_S3_BUCKET_ADDRESSING=path`, `RINTO_S3_ENDPOINT_MODE=service`, `RINTO_S3_BUCKET` (matches frontend `S3_BUCKET`), `RINTO_S3_REGION` (matches `MINIO_SITE_REGION`), `RINTO_S3_ACCESS_KEY_ID`, `RINTO_S3_SECRET_ACCESS_KEY`.
- Attachment TTLs: `RINTO_ATTACHMENT_UPLOAD_TTL_SECONDS` (default `600`) and `RINTO_ATTACHMENT_BIND_TTL_SECONDS` (default `86400`; must be `>=` upload TTL).

Start from `infra/sandbox/`:

```sh
docker compose -f compose.yaml up -d --no-build --no-deps api
```

## Optional Connectivity Checks

- **MinIO**: `GET http://minio:9000/minio/health/ready` returns `200`.
- **API**: `GET http://api:4000/api/v1/actors/me` with `Authorization: Bearer <RINTO_TOKEN>` returns `200`.
