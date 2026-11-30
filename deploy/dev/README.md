# RINTO-32: isolated backend development pairing

Use this on a **trusted Docker host** with Docker Compose (`up --build --wait`) and Git. It does not replace `mise run dev` or any production deployment. Use a unique Compose project and instance for every backend. The API and Tidewave must not be attached to public preview ingress; loopback is not a multi-tenant authorization boundary.

## Start and select a backend

From the backend checkout containing this template, create one private env file per instance:

```sh
(umask 077; cp deploy/dev/instance.env.example .env.compose.task17-main)
git rev-parse HEAD
```

In the copied file, set `PMO_DEV_SHA` to the printed SHA, choose a distinct `PMO_DEV_INSTANCE` (a lowercase DNS label, at most 59 characters), and fill in a dedicated sandbox DB password and API token. Use different credentials for each project. The file is ignored by Git. Use a clean source worktree: Compose builds the **files in that worktree**; it does not check out the SHA you enter. Check `git status --short` before building. Do not export conflicting `PMO_DEV_*` variables in the shell, since Compose gives shell values precedence over the instance file.

By default the template builds its own checkout. To build a different snapshot (including main before this template lands), set `PMO_DEV_SOURCE` to the absolute path of that clean checkout and `PMO_DEV_DOCKERFILE` to the absolute path of *this* template's `deploy/dev/Dockerfile`; record the **source** checkout's SHA. The Dockerfile-specific ignore file limits the build context to application sources and required config and skills; it excludes Git data, dotenv files, credentials and build caches.

```sh
docker compose -p pmo-be-task17-main -f deploy/dev/compose.dev.yaml \
  --env-file .env.compose.task17-main up --build --wait
```

Repeat with another project/env file to run a feature backend alongside main. Each project owns its isolated pgvector PostgreSQL, private network and volumes; no database port is published. The unprivileged API runs `mix ecto.setup` and the existing idempotent `mix rinto.actors.setup_human` with the instance-specific sandbox name. Use the API token only for sandbox business requests, not for Tidewave or browser build config.

### One project, two addresses

- **Frontend Vite container**: select the external network `<backend-project>_pairing` and set `API_PROXY_TARGET=http://api-<instance>:4000`. This is the same backend's container address, not its host port. See the frontend checkout's development guide.
- **Pi on the Docker host**: a trusted operator queries that same backend project for the currently assigned loopback mapping. Docker allocates it at container start; do not preselect a host port.

```sh
docker compose -p pmo-be-task17-main -f deploy/dev/compose.dev.yaml \
  --env-file .env.compose.task17-main ps api
docker compose -p pmo-be-task17-main -f deploy/dev/compose.dev.yaml \
  --env-file .env.compose.task17-main port api 4000
```

Confirm exactly one running, healthy API container and one `127.0.0.1:<port>` mapping. Give the Pi caller the integer port and the expected instance ID/SHA from the selected worktree/env. When checking a fresh generation, also provide the short container ID shown by `docker compose ps -q api` (first 12 characters). If absent, ambiguous or unhealthy, stop. Do not give Docker access or sandbox credentials to a source-only agent, and do not fall back to another project.

For a fixed target, the operator can export the Docker result before starting Pi. In Bash:

```bash
addr=$(docker compose -p pmo-be-task17-main -f deploy/dev/compose.dev.yaml \
  --env-file .env.compose.task17-main port api 4000) &&
  [[ $addr =~ ^127\.0\.0\.1:([1-9][0-9]{0,4})$ ]] &&
  export PMO_BACKEND_PORT="${BASH_REMATCH[1]}" || exit 1
```

The caller validates `PMO_BACKEND_PORT` as a base-10 integer in 1–65535 and passes it explicitly to every tool call. The proxy does not read it. No generated binding file is needed. If the instance changes or restarts, the operator re-queries Docker and supplies the new value to the task. Another shell's `export` does not update an existing process.

## Use the official Tidewave MCP proxy

Run from the upgraded **backend checkout root** on the Docker host (Elixir 1.20 / OTP 29), even if the chosen runtime is an older snapshot with its own lock. The root lock pins dev Tidewave `0.9.2`. The dummy DB values below only satisfy dev config while loading Mix; the proxy does not start Phoenix or use a database.

```sh
# From the upgraded backend checkout, with Elixir, Hex and Rebar available:
export BACKEND_DIR="$PWD"
MIX_ENV=dev DB_HOST=127.0.0.1 DB_USER=unused DB_PASSWORD=unused mix deps.get --check-locked
MIX_ENV=dev DB_HOST=127.0.0.1 DB_USER=unused DB_PASSWORD=unused mix deps.compile

# From the trusted Pi task workspace:
pi mcp add -l tw_phoenix --cwd "$BACKEND_DIR" \
  --env MIX_ENV=dev --env DB_HOST=127.0.0.1 --env DB_USER=unused --env DB_PASSWORD=unused \
  -- mix tidewave.proxy --no-browser-tools
```

Review and trust the local config in Pi. Before reading source, verify the selected target via `project_eval`: compare `System.fetch_env!("RINTO_INSTANCE_ID")` and `System.fetch_env!("RINTO_WORKTREE_SHA")` with the operator-provided values, and `System.fetch_env!("HOSTNAME")` with the short container ID when supplied. On success, for example, call `get_source_location` with `{"reference":"RintoPMO.Embeddings.Worker.perform/1","port":32769}` if Docker actually returned `32769`, then use `project_eval` on that port to read the source, rechecking identity inside the same eval. On failure stop, without scanning or using a cached endpoint.

## Rebuild or stop

Pause the affected Pi calls before rebuilding. Reuse the same project/instance, update the env SHA if the checkout advanced, and replace only its API (the DB and volumes remain):

```sh
docker compose -p pmo-be-task17-main -f deploy/dev/compose.dev.yaml \
  --env-file .env.compose.task17-main up --build --wait --no-deps --force-recreate api
```

Re-query its mapping and container ID and repeat the identity check before resuming. Docker may reuse the port; it is not identity. The Vite target need not change if the same pairing network and API alias remain.

Stop that frontend's Compose project first, then the selected backend:

```sh
docker compose -p pmo-be-task17-main -f deploy/dev/compose.dev.yaml \
  --env-file .env.compose.task17-main down
```

Only add `--volumes` when you mean to delete **that project's** sandbox database and local data. Never reuse a running project's name for an unrelated task; do not remove or prune shared networks or volumes. Stop using the old port after teardown.
