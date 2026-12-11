#!/usr/bin/env bash
# RINTO-262 P2: Linux Docker and GNU coreutils, jq, openssl. Local release images only.
# No published ports, no production env or DB, no volumes reused by other projects.
set +x
set -euo pipefail
cd "$(dirname "$0")/../.."
old_image=${1:?pass N-1 image}
new_image=${2:?pass N image}
fix_image=${3:?pass compatible forward image}
old_digest=$(docker image inspect --format '{{.Id}}' "$old_image")
new_digest=$(docker image inspect --format '{{.Id}}' "$new_image")
fix_digest=$(docker image inspect --format '{{.Id}}' "$fix_image")
test "$old_digest" != "$new_digest" && test "$new_digest" != "$fix_digest"

umask 077
sandbox=$(mktemp -d)
project="pmo-grants-$(openssl rand -hex 8)"
export PMO_BACKEND_IMAGE=$old_image PMO_FRONTEND_IMAGE=unused:local
export PMO_BACKEND_ENV=$sandbox/backend.env PMO_FRONTEND_ENV=$sandbox/frontend.env
export PMO_UID=$(id -u) PMO_GID=$(id -g) PMO_API_PORT='' PMO_WEB_PORT=''
export SMOKE_DB_PASSWORD=$(openssl rand -hex 16)
manager=$(openssl rand -hex 32)
legacy_prefix=tool:workset_
# Simulate an already elapsed absolute T, holding the value fixed across N and forward.
until=2000-01-01T00:00:00Z
dc() { docker compose --env-file /dev/null -p "$project" -f compose.yaml -f deploy/compose/smoke-db.yaml "$@"; }
cleanup() {
  dc down -v --remove-orphans >&2
  rm -rf -- "$sandbox"
}
trap cleanup EXIT
printf 'DATABASE_URL=ecto://postgres:%s@db/smoke\nSECRET_KEY_BASE=%s\nRINTO_TOKEN=%s\nRINTO_OWNER_NAME=GrantSmoke\nRINTO_FRONTEND_ORIGIN=https://smoke.example.org\nERL_FLAGS=+S 4:4\n' \
  "$SMOKE_DB_PASSWORD" "$(openssl rand -hex 64)" "$manager" > "$sandbox/base.env"
cp "$sandbox/base.env" "$PMO_BACKEND_ENV"
touch "$PMO_FRONTEND_ENV"

db() { dc exec -T db psql -X -qAt -v ON_ERROR_STOP=1 -U postgres -d smoke "$@"; }
session() {
  printf "SELECT set_config('rinto_mcp.legacy_prefix', '%s', false) \\gset\n" "$legacy_prefix"
  cat deploy/mcp-grant-cleanup/session.sql
}
inventory() {
  { session; printf '%s\n' "COPY (SELECT * FROM draft_book_grant_inventory WHERE cardinality(target_old) > 0 ORDER BY id) TO STDOUT WITH (FORMAT csv, HEADER true);"; } | db
}
new_count() {
  { session; printf '%s\n' 'SELECT count(*) FROM draft_book_grant_inventory WHERE capability_keys && ARRAY(SELECT new_key FROM draft_book_grant_pairs);'; } | db
}
report() {
  {
    session
    printf '%s\n' '\copy draft_book_grant_roster FROM STDIN WITH (FORMAT csv, HEADER true)'
    cat "$sandbox/frozen.csv"
    printf '%s\n' '\.'
    cat deploy/mcp-grant-cleanup/reconcile.sql
  } | db -F $'\t'
}
api_up() {
  dc up -d --no-deps --pull never --wait --wait-timeout 60 api
  local cid
  cid=$(dc ps -q api)
  # In this project no host path can send requests ahead of the explicit probes.
  test "$(docker inspect --format '{{ len .HostConfig.PortBindings }}' "$cid")" = 0
}

# Only the synthetic credentials enter these private requests. Bodies never go to logs.
http() {
  local credential=$1 path=$2; shift 2
  dc exec -T api curl --silent --show-error --max-time 20 \
    --header "Authorization: Bearer $credential" --header 'Content-Type: application/json' \
    "http://127.0.0.1:4000$path" "$@" -w $'\n%{http_code}'
}
expect_http() {
  local expected=$1 response; shift
  response=$(http "$@")
  test "${response##*$'\n'}" = "$expected" || {
    printf '%s: unexpected HTTP status %s (expected %s)\n' "$2" "${response##*$'\n'}" "$expected" >&2
    return 1
  }
  printf '%s\n' "${response%$'\n'*}"
}
issue_body() { jq -cn --arg actor "$actor" --arg key "${legacy_prefix}list" '{actor_id:$actor,capability_keys:[$key]}'; }
issue() { expect_http 201 "$manager" /api/v1/mcp-tokens --data "$(issue_body)"; }
mcp() {
  local method name body
  method=$(jq -er .method <<<"$2")
  name=$(jq -r '.params.name // empty' <<<"$2")
  local -a headers=(--header 'Accept: application/json, text/event-stream'
    --header 'MCP-Protocol-Version: 2026-07-28' --header "MCP-Method: $method")
  if [[ -n "$name" ]]; then headers+=(--header "MCP-Name: $name"); fi
  body=$(jq -c '.params._meta = {"io.modelcontextprotocol/protocolVersion":"2026-07-28", "io.modelcontextprotocol/clientCapabilities":{}}' <<<"$2")
  expect_http 200 "$1" /mcp "${headers[@]}" --data "$body" |
    jq -Rrs 'if startswith("{") then fromjson else split("\n") | map(select(startswith("data: ")) | ltrimstr("data: ") | fromjson) | first end'
}
tools() { mcp "$1" '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' | jq -ec '[.result.tools[].name] | sort'; }
call_list() {
  mcp "$1" '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"draft_book-list","arguments":{}}}' |
    jq -e '.result != null and (.result.isError != true)' >/dev/null
}

dc config -q
dc up --pull never --wait --wait-timeout 90 db s3
dc run --rm -T --no-deps api sh -s < deploy/compose/prepare-db.sh
api_up
actor=$(expect_http 200 "$manager" /api/v1/actors/me | jq -er '.data.id')
b=$(issue)
b_token=$(jq -er .token <<<"$b")
call_list "$b_token"
printf 'project=%s N-1=%s N=%s forward=%s T=%s\n' "$project" "$old_digest" "$new_digest" "$fix_digest" "$until"

# Early failure: N cannot start with this config; never send an external request to it.
dc stop api
export PMO_BACKEND_IMAGE=$new_image
printf 'RINTO_MCP_LEGACY_KEY_ISSUANCE_UNTIL=not-a-timestamp\n' >> "$PMO_BACKEND_ENV"
if dc up -d --no-deps --pull never --wait --wait-timeout 20 api; then
  echo 'FAIL: invalid N started' >&2; exit 1
fi
failed=$(dc ps -aq api)
test "$(docker inspect --format '{{ len .HostConfig.PortBindings }}' "$failed")" = 0
test "$(docker inspect --format '{{ .Image }}' "$failed")" = "$new_digest"
dc logs --no-color api | grep -F 'RINTO_MCP_LEGACY_KEY_ISSUANCE_UNTIL must be an ISO 8601 UTC timestamp' >/dev/null
test "$(new_count)" = 0
dc stop api
export PMO_BACKEND_IMAGE=$old_image
cp "$sandbox/base.env" "$PMO_BACKEND_ENV"
api_up
call_list "$b_token"
echo 'PASS: invalid N never served (private network, no published ports or external probes); N-1 restored and original grant works.'

# First successful activation: C must be issued by N-1 AFTER the optional pre-export.
inventory > "$sandbox/preview.csv"
c=$(issue)
c_id=$(jq -er .credential.id <<<"$c")
c_token=$(jq -er .token <<<"$c")
if grep -qF "$c_id" "$sandbox/preview.csv"; then
  echo 'FAIL: pre-export unexpectedly contains C' >&2; exit 1
fi
old_id=$(dc ps -q api)
dc stop api
finished=$(docker inspect --format '{{.State.FinishedAt}}' "$old_id")
inventory > "$sandbox/frozen.csv"
mtime=$(stat -c %y "$sandbox/frozen.csv")
test "$(stat -c %a "$sandbox/frozen.csv")" = 600
grep -qF "$c_id" "$sandbox/frozen.csv"
test "$(new_count)" = 0
export PMO_BACKEND_IMAGE=$new_image
printf 'RINTO_MCP_LEGACY_KEY_ISSUANCE_UNTIL=%s\n' "$until" >> "$PMO_BACKEND_ENV"
api_up
started=$(docker inspect --format '{{.State.StartedAt}}' "$(dc ps -q api)")
test "$(date -u -d "$finished" +%s%N)" -lt "$(date -u -d "$mtime" +%s%N)"
test "$(date -u -d "$mtime" +%s%N)" -lt "$(date -u -d "$started" +%s%N)"
inventory > "$sandbox/rechecked.csv"
cmp "$sandbox/frozen.csv" "$sandbox/rechecked.csv"
printf 'N-1 stopped=%s roster mtime=%s N started=%s mode=0600 C=%s new-count=0 roster-match=exact\n' "$finished" "$mtime" "$started" "$c_id"

expect_http 200 "$manager" "/api/v1/mcp-tokens/$c_id" \
  --request PATCH --data '{"capability_keys":["tool:draft_book-list","tool:fact-list"]}' >/dev/null
test "$(db -c "SELECT capability_keys FROM mcp_credentials WHERE id = '$c_id';")" = '{tool:draft_book-list,tool:fact-list}'
report | cut -f4 | jq -e --arg id "$c_id" 'any(.[]; .id == $id and .disposition == "pending" and .still_old == [] and .still_new == ["tool:draft_book-list"])' >/dev/null
echo 'PASS: criterion 12, C absent from pre-export, issued by N-1 before stop (201), frozen then found pending by ID after convergence.'

# N has served and written canonical keys. The N-1 rollback is now prohibited.
c_before=$(tools "$c_token")
b_before=$(tools "$b_token")
call_list "$c_token"
call_list "$b_token"
test "$(new_count)" -gt 0
export PMO_BACKEND_IMAGE=$fix_image
api_up
test "$(docker inspect --format '{{.Image}}' "$(dc ps -q api)")" = "$fix_digest"
test "$(tools "$c_token")" = "$c_before"
test "$(tools "$b_token")" = "$b_before"
call_list "$c_token"
call_list "$b_token"
expect_http 422 "$manager" /api/v1/mcp-tokens --data "$(issue_body)" | jq -e '.error == "invalid_capability_keys"' >/dev/null
report | cut -f4 | jq -e --arg id "$c_id" 'any(.[]; .id == $id and .disposition == "pending")' >/dev/null
echo 'PASS: served N only rolled forward; same absolute T, legal new storage, both original tokens and frozen roster remain valid for reconciliation.'
