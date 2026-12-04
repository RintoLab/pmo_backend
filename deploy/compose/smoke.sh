#!/usr/bin/env bash
# Linux Docker host: pass two locally built image references, never a deployment env file.
set +x  # Do not trace commands containing synthetic credentials.
set -euo pipefail
cd "$(dirname "$0")/../.."
export PMO_BACKEND_IMAGE=${1:?pass backend image} PMO_FRONTEND_IMAGE=${2:?pass frontend image}
umask 077
sandbox=$(mktemp -d)
project="pmo-smoke-$(openssl rand -hex 8)"
export PMO_BACKEND_ENV=$sandbox/backend.env PMO_FRONTEND_ENV=$sandbox/frontend.env
export PMO_ATTACHMENTS=$sandbox/attachments
export PMO_UID=$(id -u) PMO_GID=$(id -g) PMO_API_PORT='' PMO_WEB_PORT=''
export SMOKE_DB_PASSWORD=$(openssl rand -hex 16)
# The literal dollar expression must survive both raw env files unchanged.
token="$(openssl rand -hex 32)"'$PMO_SMOKE_RAW'
hosts_a=before.example.org
hosts_b=after.example.org
dc() { docker compose --env-file /dev/null -p "$project" -f compose.yaml -f deploy/compose/smoke-db.yaml "$@"; }
cleanup() {
  dc down -v --remove-orphans
  rm -rf -- "$sandbox"
}
trap cleanup EXIT
mkdir "$PMO_ATTACHMENTS"
printf 'DATABASE_URL=ecto://postgres:%s@db/smoke\nSECRET_KEY_BASE=%s\nRINTO_TOKEN=%s\nRINTO_OWNER_NAME=Smoke\nRINTO_FRONTEND_ORIGIN=https://smoke.example.org\nPMO_SMOKE_BACKEND_ONLY=backend-only-sentinel\n' \
  "$SMOKE_DB_PASSWORD" "$(openssl rand -hex 64)" "$token" > "$PMO_BACKEND_ENV"
write_frontend_env() {
  printf 'RESOURCE_LINK_ALLOWED_HOSTS=%s\nAPI_TOKEN=%s\n' "$1" "$token" > "$PMO_FRONTEND_ENV"
}
write_frontend_env "$hosts_a"
dc config -q
dc up --wait --wait-timeout 90 db
dc run --rm -T --no-deps api sh -s < deploy/compose/prepare-db.sh
dc up --wait --wait-timeout 120
# Probe nginx inside the internal network; no host ports or outbound access needed.
webcurl() { dc exec -T api curl -fsS "$@"; }
api() { webcurl -H "Authorization: Bearer $token" "$@"; }
printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9WlX9ZkAAAAASUVORK5CYII=' | base64 -d > "$sandbox/check.png"
base=http://web
webcurl "$base/worksets" | grep '<div id="root"' > /dev/null

verify_browser_config() {
  # Require exactly the configured allowlist and browser credential, with no extra keys.
  if ! webcurl "$base/config.json" | jq -es --arg host "$1" --arg token "$token" \
    '. == [{resourceLinkAllowedHosts: [$host], apiToken: $token}]' > /dev/null 2>&1; then
    echo 'FAIL: /config.json did not match the expected browser config.' >&2
    exit 1
  fi
  # A whitelist alone would hide an accidental backend.env injection from the JSON check.
  dc exec -T api sh -ec 'test "${PMO_SMOKE_BACKEND_ONLY-}" = backend-only-sentinel'
  dc exec -T web sh -ec 'test "${PMO_SMOKE_BACKEND_ONLY+x}" != x && test "${RINTO_TOKEN+x}" != x'
}

verify_browser_config "$hosts_a"
api_before=$(dc ps -q api)
db_before=$(dc ps -q db)
web_before=$(dc ps -q web)
web_image=$(docker inspect --format '{{.Image}}' "$web_before")

write_frontend_env "$hosts_b"
dc up --no-deps --pull never --force-recreate --wait --wait-timeout 120 web
web_after=$(dc ps -q web)
test "$web_before" != "$web_after"
test "$web_image" = "$(docker inspect --format '{{.Image}}' "$web_after")"
test "$api_before" = "$(dc ps -q api)"
test "$db_before" = "$(dc ps -q db)"
verify_browser_config "$hosts_b"
echo 'PASS: healthy web, isolated browser config and config refresh with only web recreated on the same image.'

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
