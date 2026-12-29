#!/usr/bin/env bash
# Run from a PMO test toolchain shell. Never target a pre-existing DB or URL.
set -euo pipefail
umask 077
suite=$(cd -- "$(dirname -- "$0")" && pwd)
PMO_TEST_ROOT=$(cd "$suite/../.." && pwd)
export PMO_TEST_ROOT
multica=$(cd "${1:?pass path to pinned multica source checkout}" && pwd)
rev=35b54a3742bb51bdf5ffa688655367ec98044862
[[ $(git -C "$multica" rev-parse HEAD) == "$rev" ]] || { echo "Expected Multica $rev" >&2; exit 1; }
tmp=$(mktemp -d)
cid=''
cleanup() {
  if [[ -n $cid ]]; then docker rm -fv "$cid" >/dev/null; fi
  rm -rf -- "$tmp"
}
trap cleanup EXIT
export MIX_ENV=test MIX_TEST_PARTITION=fact_autopilot PGPORT=5432
db_password=$(openssl rand -hex 24)
cid=$(docker run -d --network bridge -e "POSTGRES_PASSWORD=$db_password" pgvector/pgvector:pg17)
db_host=$(docker inspect --format '{{.NetworkSettings.Networks.bridge.IPAddress}}' "$cid")
[[ -n $db_host ]] || { echo 'No private bridge address; refusing to run' >&2; exit 1; }
for _ in {1..60}; do
  if docker exec "$cid" pg_isready -h 127.0.0.1 -U postgres >/dev/null; then break; fi
  sleep 1
done
docker exec "$cid" createdb -U postgres multica_fact_test
export DATABASE_URL="postgres://postgres:$db_password@$db_host:$PGPORT/multica_fact_test?sslmode=disable"
export PMO_DATABASE_URL="ecto://postgres:$db_password@$db_host:$PGPORT/rinto_pmo_test"
cd "$multica/server"
go run ./cmd/migrate up
# Go overlays add a test to the upstream package without modifying the checkout.
jq -n --arg path "$PWD/internal/handler/pmo_fact_test.go" --arg test "$suite/ingress_test.go" \
  '{Replace:{($path):$test}}' >"$tmp/overlay.json"
go test -v -count=1 -overlay="$tmp/overlay.json" -run '^TestPMOFactRoundTrip$' ./internal/handler
