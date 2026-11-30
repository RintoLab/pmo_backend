# Isolated backend development pairing

Use this on a **trusted Docker host** with Docker Compose (`up --build --wait`) and Git. It does not replace `mise run dev` or any production deployment. Use a unique Compose project and instance for every backend. Never attach this dev API or its Tidewave routes to public preview ingress; a business preview must not forward Tidewave paths. Tidewave can execute code as the dev server process. Loopback is not a multi-tenant authorization boundary; if the host is not trusted, stop and arrange an authorized private environment rather than opening a port.

## Agree on the pairing

Record the backend worktree, the consuming task and the cleanup owner once in the task handoff. For a frontend-only change, provide a backend `main` worktree; for a cross-repo change, provide the backend revision selected for that change. When comparing revisions, name the two targets explicitly (`base` and `candidate`) rather than letting one silently replace the other. The provider runs and verifies the instance; the consumer registers it, checks identity, reads target-specific code and signals when it can be removed.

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

Confirm exactly one running, healthy API container and one `127.0.0.1:<port>` mapping (port in 1–65535). With the same `-p`, `-f` and `--env-file`, get the generation from `docker compose … ps -q api` (first 12 characters of its container ID). If any result is absent, ambiguous or unhealthy, stop. The provider records the Compose project, instance ID, source SHA, generation, private MCP URL, one distinguishing result from a real tool call, and the cleanup owner in the consuming task's handoff. Do not give a source-only caller Docker access or business credentials. When the service must outlive the provider's run, record how it is supervised, where to find its logs (`docker compose … logs api`), and how to stop only that project. Detached Compose survives the shell exit; do not promise survival across a host or Docker restart.

## Register Tidewave in Pi (private HTTP)

In the consumer's **trusted task directory**, register the URL provided by the operator. Use the verified Docker loopback mapping on the same host, or an authorized private forward to that exact mapping if Pi runs elsewhere. The pairing network is for trusted workloads; the Vite address above is not a host-side MCP URL. Do not register a public preview hostname.

```sh
# Set ADDR to the verified private host:port from the handoff.
pi mcp add -l tw_backend --url "http://${ADDR:?set the verified host:port}/tidewave/mcp?include_browser_tools=false"
```

Use `tw_frontend` for the separately handed-off frontend tool server and, when comparing backends in one task, use `tw_backend_base` and `tw_backend_candidate` instead of sharing one entry. The repository's `.pi/mcp.json` entry at `localhost:4000` is only the single-checkout default (`localhost:5173` is its frontend counterpart). Leave those defaults and the existing `apifox-pmo` API documentation MCP intact. `-l` writes `.pi/mcp.json` in the current directory; keep the added task registrations local and never commit their dynamic addresses or credentials. In an already-open Pi session, use `/reload` after an external add, update or removal.

Call `project_eval` on **the selected task server** before reading source:

```elixir
{
  System.fetch_env!("RINTO_INSTANCE_ID"),
  System.fetch_env!("RINTO_WORKTREE_SHA"),
  System.fetch_env!("HOSTNAME")
}
```

Compare all three values to the handoff. Then call `get_source_location` for a reference agreed in the handoff and read the relevant implementation using Tidewave (for example, `project_eval` on that source file, checking the same identity in the eval before reading it). Compare a source fragment that distinguishes the paired revision, not just a path, tool list or successful connection. On a mismatch, tool failure or missing registration, stop and ask the provider; never scan ports, use a cached endpoint or fall back to `main`, the single-checkout default or a different instance.

### Optional: official Tidewave MCP proxy

Use the stdio proxy only if you need it, for example to select a backend port per call without replacing a local HTTP registration. Run from the upgraded **backend checkout root** on the Docker host (Elixir 1.20 / OTP 29), even if the runtime is an older snapshot. The root lock pins dev Tidewave `0.9.2`. The dummy DB values only satisfy dev config while loading Mix; the proxy does not start Phoenix or use a database.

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

Review and trust the local config in Pi. Pass the operator-verified loopback port as an explicit integer `port` with every proxy call, including identity and source calls. For HTTP registrations the URL already selects the port. Apply the same identity and source checks in both cases.

## Rebuild or stop

Pause calls to the affected target before rebuilding. Reuse its project and instance, check the source worktree is clean, update the env SHA if the checkout advanced, and replace only its API (the DB and volumes remain):

```sh
docker compose -p pmo-be-task17-main -f deploy/dev/compose.dev.yaml \
  --env-file .env.compose.task17-main up --build --wait --no-deps --force-recreate api
```

Re-query its mapping and generation and send the replacement handoff. The consumer reruns `pi mcp add -l` with **the same entry name** and the new URL, uses `/reload` in any open session, and repeats the identity and source checks before resuming. Docker may reuse the port; it is not identity. Do not update other targets. The Vite target need not change if the pairing network and API alias stay the same.

When the consumer is finished, they stop any frontend attached to this pairing network, remove the affected task entry (`pi mcp remove -l tw_backend`, or its exact comparison name) and `/reload`, then confirm to the cleanup owner. The owner verifies the project, matching containers and frontend detachment before stopping the selected backend with its original file and env:

```sh
docker compose -p pmo-be-task17-main -f deploy/dev/compose.dev.yaml \
  --env-file .env.compose.task17-main down
```

Only add `--volumes` when you mean to delete **that project's** sandbox database and local data. If the target has already gone away or cannot be verified, revoke its entry and fail closed, even when another target still works. Never reuse a running project's name for an unrelated task or prune shared networks or volumes. Confirm that the selected project is down and no longer has a valid registration. If testing A/B teardown, verify A's stale connection fails and B still returns its own distinguishing source through B's explicitly named entry.
