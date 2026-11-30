# RINTO-32: isolated backend development pairing

Use this on a **trusted local Docker host** (Docker Engine / Compose with `up --wait`, Git, tar, Python 3.10+ on POSIX). It does not replace `mise run dev` or any production deployment. Use a distinct project and instance per running backend; never attach this API or its Tidewave endpoint to public preview ingress. Neither the binding file nor loopback is a multi-tenant authorization boundary.

## Start from this checkout

```sh
# Use the same task directory on subsequent commands; keep it out of Git.
task_dir=$(mktemp -d)
export RINTO_DEV_BINDINGS="$task_dir/bindings.json"

# ROLE          PROJECT       INSTANCE  BACKEND_REF
python3 deploy/dev/backend.py up pmo-main pmo-be-task17-main task17-main HEAD
# Optional second backend (the feature ref must already exist locally):
python3 deploy/dev/backend.py up pmo-feature pmo-be-task17-feature task17-feature my-backend-feature
```

Run the command from a checkout containing this template. It builds the requested **committed** Git snapshot, not the working directory, so neither uncommitted code nor local `.env` files are sent to Docker. Commit your feature before using it as a backend ref. The base image and pgvector PostgreSQL image are pinned; the Elixir image registry and Hex must be reachable. No published database port, shared PMO DB, production dotenv, external integration token, or manual port is needed.

Each Compose project has a private DB network and independent volumes. The unprivileged API initializes its database with `mix ecto.setup` and creates the sandbox actor using the existing idempotent `mix rinto.actors.setup_human` task. The launcher generates per-role sandbox credentials and stores them in its private state next to the binding file. For an operator running an authenticated sandbox smoke test, `python3 deploy/dev/backend.py token pmo-main` returns only that role's sandbox API token; do not log or give it to a source-only agent.

The API listens on container port 4000. The launcher waits for health, discovers the unique Docker-assigned `127.0.0.1:<port>` using the actual project's `compose port api 4000`, and checks the instance ID, SHA, container identity and running Tidewave version against the selected snapshot's `mix.lock` before publishing. The binding is an atomically replaced 0600 JSON file in a 0700 task directory. It contains no credentials and preserves other roles.

## Use the same binding from frontend and Pi

The frontend consumer (pmo_frontend PR #3) selects the role from the same file:

```sh
# From the frontend checkout containing its dev-pair script:
node scripts/dev-pair.mjs up pmo-main pmo-fe-task17 my-frontend-feature
```

The binding has `.roles[ROLE]` with `instance_id`, `sha`, `container_id`, `host` (loopback), integer `port`, `api_proxy_target`, and `pairing_network`. The frontend joins the selected `<project>_pairing` network and uses `API_PROXY_TARGET=http://api-<instance>:4000`. It does **not** use the host MCP port or proxy `/tidewave`.

Run the official proxy from the upgraded **backend checkout root** on the same host as Docker (Elixir 1.20 / OTP 29). The root `mix.lock` pins dev Tidewave `0.9.2`; there is no separate Mix project. The checkout that supplies the command need not match the backend instance's ref: an older snapshot still runs its own locked version. The dummy database values below only satisfy dev config while loading Mix; the proxy does not start Phoenix or use a database.

```sh
# From the upgraded backend checkout, with Elixir, Hex and Rebar available:
export BACKEND_DIR="$PWD"
MIX_ENV=dev DB_HOST=127.0.0.1 DB_USER=unused DB_PASSWORD=unused mix deps.get --check-locked
MIX_ENV=dev DB_HOST=127.0.0.1 DB_USER=unused DB_PASSWORD=unused mix deps.compile

# From the trusted Pi task workspace; keep RINTO_DEV_BINDINGS exported.
pi mcp add -l tw_phoenix --cwd "$BACKEND_DIR" \
  --env MIX_ENV=dev --env DB_HOST=127.0.0.1 --env DB_USER=unused --env DB_PASSWORD=unused \
  -- mix tidewave.proxy --no-browser-tools
```

Inspect the project-local configuration and trust it in Pi before use. Before each backend operation, read the current role (e.g. with the frontend checkout's `node scripts/dev-pair.mjs binding pmo-main`). Pass its integer `port` to the one `tw_phoenix` proxy. Use `project_eval` to verify `RINTO_INSTANCE_ID`, `RINTO_WORKTREE_SHA` and `HOSTNAME` match the record (hostname is the first 12 characters of the container ID). Then use that port for `get_source_location` and for `project_eval` to read the function; recheck identity inside the eval that reads it. Missing role, failed call, or mismatch: stop, do not reuse old ports, scan, or fall back to main. The agent need not have Docker access.

### One fixed target: pass the assigned port at Pi startup

If the backend will not change for this Pi session, an operator can query the running Compose project directly and start Pi from the same shell. The command below is a read-only lookup by project/service; the null files avoid reading a local Compose or dotenv file and do not supply configuration for `up`.

```bash
addr=$(docker compose -p pmo-be-task17-main -f /dev/null --env-file /dev/null port api 4000) &&
  [[ $addr =~ ^127\.0\.0\.1:([1-9][0-9]{0,4})$ ]] &&
  export PMO_BACKEND_PORT="${BASH_REMATCH[1]}" || exit 1
# Start Pi from this shell.
```

For example, if Docker returns `127.0.0.1:32769`, the caller parses `PMO_BACKEND_PORT` as an integer (1–65535) and calls `get_source_location` with `{"reference":"RintoPMO.Embeddings.Worker.perform/1","port":32769}` after checking the target identity. The official proxy does not read this env variable. An existing Pi process does not see another shell's exports: use the role binding for multiple targets or for rebuilds without restarting Pi.

## Rebuild, revoke and clean up

Pause calls to the role, then rerun `up` with the **same role/project/instance** and the desired ref. After the image builds, the launcher withdraws the old record, recreates only `api`, keeps the PostgreSQL and local data volumes, and republishes only after discovery and verification. The new container ID distinguishes the new run even if Docker reuses a port. Pi picks up the next record without re-registering; existing Vite can keep using the unchanged internal name. If the API replacement fails, the role stays unbound; rerun `up` to recover or use `down` to clean up. The task's launcher operations are serialized; do not modify the same project using out-of-band Compose calls or share its project name with another task.

```sh
# Stop new tools from resolving the role before shutting down consumers.
python3 deploy/dev/backend.py revoke pmo-main

# From the frontend checkout, detach its external networking before backend cleanup.
node scripts/dev-pair.mjs down pmo-fe-task17

# From the backend checkout, remove only its own Compose resources and sandbox data.
python3 deploy/dev/backend.py down pmo-main
```

`revoke` leaves the instance running; `down` also revokes, and preserves other roles. A frontend still attached to the pairing network can prevent Docker from removing that network. Stop it and rerun `down` if needed. Images are not removed automatically; after stopping, remove the matching `pmo-dev-<project>:<sha>` images if not needed. Once all roles are down, remove the task directory if you no longer need it.

Run `python3 -m unittest discover -s deploy/dev` to check binding permissions, port parsing, runtime identity validation and per-role updates without Docker.
