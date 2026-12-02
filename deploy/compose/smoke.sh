#!/usr/bin/env bash
# Linux Docker host: pass two locally built image references, never a deployment env file.
set -euo pipefail
cd "$(dirname "$0")/../.."
export PMO_BACKEND_IMAGE=${1:?pass backend image} PMO_FRONTEND_IMAGE=${2:?pass frontend image}
umask 077
sandbox=$(mktemp -d)
project="pmo-smoke-$(openssl rand -hex 8)"
export PMO_BACKEND_ENV=$sandbox/backend.env PMO_KEYS_DIR=$sandbox/keys
export PMO_RUNTIME_CONFIG=$sandbox/runtime-config.js PMO_ATTACHMENTS=$sandbox/attachments
export PMO_UID=$(id -u) PMO_GID=$(id -g) PMO_API_PORT='' PMO_WEB_PORT=''
export SMOKE_DB_PASSWORD=$(openssl rand -hex 16)
token=$(openssl rand -hex 32)
dc() { docker compose --env-file /dev/null -p "$project" -f compose.yaml -f deploy/compose/smoke-db.yaml "$@"; }
cleanup() {
  dc down -v --remove-orphans
  rm -rf -- "$sandbox"
}
trap cleanup EXIT
mkdir "$PMO_KEYS_DIR" "$PMO_ATTACHMENTS"
printf 'DATABASE_URL=ecto://postgres:%s@db/smoke\nSECRET_KEY_BASE=%s\nRINTO_TOKEN=%s\nRINTO_OWNER_NAME=Smoke\n' \
  "$SMOKE_DB_PASSWORD" "$(openssl rand -hex 64)" "$token" > "$PMO_BACKEND_ENV"
printf 'globalThis.__RINTO_CONFIG__={"apiBaseUrl":"/api/v1","socketUrl":"/socket","apiToken":"%s","resourceLinkAllowedHosts":[]}\n' "$token" > "$PMO_RUNTIME_CONFIG"
# The file is browser-readable, its parent remains private to this test.
chmod 644 "$PMO_RUNTIME_CONFIG"
dc config -q
dc up --wait --wait-timeout 90 db
dc run --rm -T --no-deps api sh -s < deploy/compose/prepare-db.sh
dc up --wait --wait-timeout 120
# Probe nginx inside the internal network; no host ports or outbound access needed.
webcurl() { dc exec -T api curl -fsS "$@"; }
api() { webcurl -H "Authorization: Bearer $token" "$@"; }
printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9WlX9ZkAAAAASUVORK5CYII=' | base64 -d > "$sandbox/check.png"
base=http://web
webcurl "$base/worksets" | grep -q '<div id="root"'
webcurl "$base/runtime-config.js" | cmp "$PMO_RUNTIME_CONFIG" -
api "$base/api/v1/actors/me" | jq -e '.data.id' > /dev/null
attachment=$(api -F 'file=@-;filename=check.png' "$base/api/v1/attachments" < "$sandbox/check.png" | jq -er '.data.id')
verify_attachment() {
  api "$base/api/v1/attachments/$attachment/content" | cmp "$sandbox/check.png" -
}
verify_attachment
# Same DB volume and attachments bind mount, new containers and private network.
dc down
dc up --wait --wait-timeout 90 db
dc up --wait --wait-timeout 120
verify_attachment
echo 'PASS: healthy release + web proxy, authenticated upload and identical bytes after stack recreation.'
