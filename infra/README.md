# PMO backend infrastructure

## Components and dependencies

PostgreSQL and MinIO are independent components. Both the native application and the containerized API can use them. Oban runs in the application; no separate worker container is needed.

| Component | Compose service | Container port | Purpose |
| --- | --- | --- | --- |
| [PostgreSQL](#postgresql) | `db` | `5432` | PostgreSQL 17 with pgvector for application and job data |
| [MinIO](#minio) | `minio` | `9000` | S3-compatible attachment storage |
| [Sandbox API](#sandbox-api) | `api` | `4000` | Phoenix and Oban in a container; uses PostgreSQL and S3 |

## Usage

- **[Daily development](dev/README.md)**: run Phoenix from a worktree. The database and storage fragments do not publish host ports. Add loopback mappings when connecting from the host.
- **[Sandbox API](#sandbox-api)**: run the application on the same Compose network as its dependencies. The optional Sandbox Web component in `pmo_frontend/infra/sandbox/` uses the same API and storage bucket.
- **[Release](release/README.md)**: production build, publication and deployment are separate from development and Sandbox.

## Component reference

Run the examples from the `pmo_backend` root. Set `COMPOSE_PROJECT_NAME` to the chosen environment name. For the four-component Sandbox, use `COMPOSE_PROJECT_NAME="${PMO_SANDBOX_PROJECT:-pmo-sandbox}"` to match Sandbox Web.

Start each fragment separately with the same project name and without `--remove-orphans` to share the default network. Compose resolves relative paths against the first `-f` file, so combining fragments from different directories can select the wrong build context or worktree.

All three fragments use `env_file` with `format: raw` (Docker Compose 2.30+). Supply absolute paths to the component environment files. Values are literal, without shell quoting or expansion.

### PostgreSQL

[compose.yaml](postgres/compose.yaml) · [db.env.example](postgres/db.env.example)

Service `db` (`pgvector/pgvector:pg17`, port `5432`, volume `pg-data` at `/var/lib/postgresql/data`) reads `PMO_POSTGRES_ENV_FILE` (`POSTGRES_DB`, `POSTGRES_USER`, `POSTGRES_PASSWORD`). `db.env.example` sets `POSTGRES_DB=rinto_pmo_dev` to create the `MIX_ENV=dev` target database on first boot.

```sh
docker compose -p "$COMPOSE_PROJECT_NAME" -f infra/postgres/compose.yaml up -d db
```

### MinIO

[compose.yaml](minio/compose.yaml) · [minio.env.example](minio/minio.env.example) · [init.sh](minio/init.sh) · [policy.json](sandbox/policy.json) · [lifecycle.json](sandbox/lifecycle.json)

Service `minio` (`cgr.dev/chainguard/minio:latest`, port `9000`) uses `minio-data:/data`. Fresh volumes inherit write permissions for UID `65532`; grant that UID write access for host bind mounts.

Prepare two private **raw** files outside Git, one literal `KEY=value` per line:

- `minio.env`: fill in [minio.env.example](minio/minio.env.example) with root credentials and `MINIO_SITE_REGION`.
- `backend.env`: use [backend.env.example](sandbox/backend.env.example) or just `RINTO_S3_BUCKET` (unused lowercase DNS label, 3–63 characters; `minio` is reserved), `RINTO_S3_REGION` (same as `MINIO_SITE_REGION`), `RINTO_S3_ACCESS_KEY_ID` and `RINTO_S3_SECRET_ACCESS_KEY`.

Use separate credentials for root and the app. IDs need at least 3 characters (letters, digits, `.`, `_`, `-`; start with a letter or digit). Choose strong passwords of at least 8 printable ASCII characters without spaces or `:`. In `MC_HOST` credentials, `mc` interprets `:` as a session token separator. For application user creation and authorization, the ID and password limits are 250 and 4096 characters respectively.

With Docker Compose and `jq` on the host, run from the repository root. Use the same project name for both commands. The script runs `mc` in the service's network namespace; it needs neither published ports nor a Sandbox API.

```sh
export COMPOSE_PROJECT_NAME=my-pmo
export PMO_MINIO_ENV_FILE=/absolute/path/to/minio.env
export PMO_BACKEND_ENV_FILE=/absolute/path/to/backend.env
docker compose -p "$COMPOSE_PROJECT_NAME" -f infra/minio/compose.yaml up -d minio
sh infra/minio/init.sh
```

Run one initializer at a time. It creates a private bucket, an application user and a dedicated `pmo-attachments-<bucket>` policy granting only Get/Put/DeleteObject on `attachment-uploads/*` and `attachments/*` in that bucket. It does not install lifecycle rules. Supply the same four `RINTO_S3_*` values to the application and set its endpoint separately.

Rerunning verifies the credentials and grant without changing them. If names collide or setup was interrupted, inspect the existing bucket, user and policy before proceeding. The script does not reset passwords, adopt partial setups, overwrite policies or remove data.

### Sandbox API

[Dockerfile](sandbox/Dockerfile) · [compose.yaml](sandbox/compose.yaml) · [backend.env.example](sandbox/backend.env.example) · [prepare.sh](sandbox/prepare.sh)

Use the service names `db`, `minio` and `api` on the Sandbox network, not as addresses for native applications.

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

With the Compose variables and `PMO_BACKEND_ENV_FILE` from Step 3 set, run setup from `/app/apps/rinto_pmo` (`ecto.setup` is defined in `apps/rinto_pmo/mix.exs`, not the umbrella root; use `mix ecto.migrate` for incremental migrations). Both tasks are idempotent. The database role must be able to create the target database and enable `vector`, unless the database and extension are already provisioned.

```sh
docker compose -p "$COMPOSE_PROJECT_NAME" -f infra/sandbox/compose.yaml \
  run --rm --no-deps -w /app/apps/rinto_pmo api \
  sh -ec 'mix ecto.setup && mix rinto.actors.setup_human'
```

#### 3. Configure and start

- **Compose variables**: required `PMO_BACKEND_IMAGE`, `PMO_BACKEND_ENV_FILE` (`format: raw`), `PMO_BACKEND_WORKTREE`, `PMO_BACKEND_DEPS`, `PMO_BACKEND_BUILD`; optional `PMO_BACKEND_USER` (defaults to `0:0`, set `"$(id -u):$(id -g)"` to match host UID/GID).
- **Required at boot (`MIX_ENV=dev`)**:
  - Use the database settings for the **mounted checkout**. The pre-RINTO-84 template uses `DB_HOST` (e.g. `db`), `DB_USER`, `DB_PASSWORD` (database `rinto_pmo_dev`). With RINTO-84, supply `DATABASE_URL` using the container network address and the Sandbox database. Keep personal dotenv files out of the mounted checkout.
  - `config/runtime.exs`: `RINTO_S3_ENDPOINT` (e.g. `http://minio:9000`), `RINTO_S3_BUCKET`, `RINTO_S3_REGION` (`= MINIO_SITE_REGION`), `RINTO_S3_ACCESS_KEY_ID`, `RINTO_S3_SECRET_ACCESS_KEY`.
- **Optional (with defaults) & frontend pairing**:
  - Defaults: `MIX_ENV` (`dev`), `PORT` (`4000`), `SHELL` (`/bin/sh`), `RINTO_S3_PROVIDER` (`custom`), `RINTO_S3_BUCKET_ADDRESSING` (`path`, or `virtual` for `aliyun`), `RINTO_S3_ENDPOINT_MODE` (`service`), `RINTO_ATTACHMENT_UPLOAD_TTL_SECONDS` (`600`), `RINTO_ATTACHMENT_BIND_TTL_SECONDS` (`86400`, `>=` upload TTL).
  - Pairing & auth: `RINTO_S3_DOWNLOAD_ENDPOINT` (defaults to `RINTO_S3_ENDPOINT`; set to frontend `S3_ORIGIN` to sign browser `PUT`/`GET`), `RINTO_TOKEN` (optional at boot, required for authenticated REST/WS; matches frontend `API_TOKEN`), `RINTO_FRONTEND_ORIGIN` (optional in `dev`, required in `prod`; when non-empty, requires an `https://` origin without a path even in `dev` to match an HTTPS frontend `WEB_ORIGIN`—leave blank for local `http://` pairing).

```sh
docker compose -p "$COMPOSE_PROJECT_NAME" -f infra/sandbox/compose.yaml \
  up -d --no-build --no-deps api
```

#### Optional connectivity checks from the Sandbox network

- **MinIO**: `GET http://minio:9000/minio/health/ready` returns `200`.
- **API**: `GET http://api:4000/api/v1/actors/me` with `Authorization: Bearer <RINTO_TOKEN>` returns `200` (after setting `RINTO_TOKEN` and running `mix rinto.actors.setup_human`).
