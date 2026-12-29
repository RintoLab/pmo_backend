#!/usr/bin/env bash
# Run from the umbrella root. Only this freshly created disposable database is used.
set -euo pipefail
cd "$(dirname "$0")/../.."
export MIX_ENV=test MIX_TEST_PARTITION= RINTO_ENV_DIR=
db_password="$(openssl rand -hex 16)"
cid=$(docker run -d -e POSTGRES_PASSWORD="$db_password" pgvector/pgvector:pg17)
trap 'docker rm -f "$cid" >/dev/null' EXIT
db_host=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$cid")
export DATABASE_URL="ecto://postgres:${db_password}@${db_host}/rinto_pmo_test"
for _ in {1..30}; do docker exec "$cid" pg_isready -U postgres >/dev/null && break; sleep 1; done
mix ecto.create --quiet
mix ecto.migrate --quiet
checks=(apps/rinto_pmo/test/rinto_pmo/multica_chat apps/rinto_pmo/test/rinto_pmo/documents/proposals_test.exs apps/rinto_pmo/test/rinto_pmo/references/resolver_test.exs apps/rinto_pmo_web/test/rinto_pmo_web/{mcp/server_test,channels/chat_channel_test,channels/multica_realtime_test,controllers/v1/chat_controller_test}.exs)
mix test "${checks[@]}"
mix run test_support/retire_local_chat/seed.exs
# Recover into a different database; never run the destructive step on the source.
source_db=rinto_pmo_test
export MIX_TEST_PARTITION=_restored
restored=${source_db}${MIX_TEST_PARTITION}
docker exec "$cid" createdb -U postgres "$restored"
docker exec "$cid" pg_dump -U postgres -Fc "$source_db" | docker exec -i "$cid" pg_restore -U postgres -e -d "$restored"
snapshot() {
  docker exec "$cid" psql -XAtq -v ON_ERROR_STOP=1 -U postgres -d "$1" -c "
    SELECT to_jsonb(d) FROM documents d ORDER BY id;
    SELECT to_jsonb(r)-'source_conversation_id' FROM document_revisions r ORDER BY id;
    SELECT to_jsonb(p)-'conversation_id' FROM block_proposals p ORDER BY id;
    SELECT to_jsonb(l) FROM links l WHERE source_type NOT IN ('conversation','message') AND target_type NOT IN ('conversation','message') ORDER BY id;"
}
before=$(snapshot "$source_db")
[[ -n "$before" && $(snapshot "$restored") == "$before" ]]
[[ $(docker exec "$cid" psql -XAtq -U postgres -d "$restored" -c "SELECT count(*) FROM message_refs r JOIN messages m ON r.message_id=m.id JOIN conversations c ON c.id=m.conversation_id") == 1 ]]
mix ecto.migrate --migrations-path apps/rinto_pmo/priv/repo/retire_local_chat
[[ $(snapshot "$restored") == "$before" ]]
[[ $(docker exec "$cid" psql -XAtq -U postgres -d "$restored" -c "SELECT to_regclass('conversations') IS NULL AND to_regclass('messages') IS NULL AND to_regclass('message_refs') IS NULL AND NOT EXISTS (SELECT FROM links WHERE source_type IN ('message','conversation') OR target_type IN ('message','conversation'))") == t ]]
mix run test_support/retire_local_chat/publish.exs
mix test "${checks[@]}"
