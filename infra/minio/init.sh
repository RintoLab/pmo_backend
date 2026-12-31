#!/bin/sh
# Bootstrap one private attachment bucket on a running Compose service.
set -eu
export LC_ALL=C
exec </dev/null

fail() { echo "MinIO init: $1" >&2; exit 1; }

command -v jq >/dev/null || fail "install jq first"
dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
project=${COMPOSE_PROJECT_NAME:?set COMPOSE_PROJECT_NAME}
server=${PMO_MINIO_ENV_FILE:?set PMO_MINIO_ENV_FILE}
backend=${PMO_BACKEND_ENV_FILE:?set PMO_BACKEND_ENV_FILE}
for file in "$server" "$backend"; do
  case "$file" in /*) ;; *) fail "supply absolute paths to both env files" ;; esac
  [ -f "$file" ] || fail "missing MinIO or backend env file"
done

# Read just the required literal assignments. Never source either file.
value() {
  awk -v key="$2" '
    { sub(/^[[:space:]]+/, ""); sub(/\r$/, "") }
    $0 == key { exit 1 }
    index($0, key "=") == 1 { count++; value = substr($0, length(key) + 2) }
    END { if (count != 1 || value == "") exit 1; print value }
  ' "$1" 2>/dev/null || fail "expected one non-empty $2=... assignment"
}

root=$(value "$server" MINIO_ROOT_USER)
password=$(value "$server" MINIO_ROOT_PASSWORD)
region=$(value "$server" MINIO_SITE_REGION)
bucket=$(value "$backend" RINTO_S3_BUCKET)
app_region=$(value "$backend" RINTO_S3_REGION)
user=$(value "$backend" RINTO_S3_ACCESS_KEY_ID)
secret=$(value "$backend" RINTO_S3_SECRET_ACCESS_KEY)

[ "$region" = "$app_region" ] || fail "RINTO_S3_REGION must match MINIO_SITE_REGION"
[ "$root" != "$user" ] || fail "use a separate application user"
[ "$password" != "$secret" ] || fail "do not reuse the root password"
[ "$bucket" != minio ] || fail "minio is a reserved bucket name"
printf '%s\n' "$bucket" | grep -Eq '^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$' ||
  fail "use a 3-63 character lowercase DNS label for RINTO_S3_BUCKET"
for id in "$root" "$user"; do
  printf '%s\n' "$id" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.-]{2,}$' ||
    fail "invalid MinIO user name"
done
for key in "$password" "$secret"; do
  case "$key" in *:*) fail "mc treats ':' in a password as a session token separator" ;; esac
  printf '%s\n' "$key" | grep -Eq '^[[:graph:]]{8,}$' ||
    fail "passwords need at least 8 printable ASCII characters without spaces"
done
# Policy mappings need room for "<ID>.json"; mc reads one buffered line per key.
[ "${#user}" -le 250 ] || fail "application user ID exceeds 250 characters"
[ "${#secret}" -le 4096 ] || fail "mc would truncate an application password over 4096 characters"

# Use this service's network namespace, not a host port or a guessed network.
id=$(docker compose --env-file /dev/null -p "$project" -f "$dir/compose.yaml" ps -q minio 2>/dev/null) ||
  fail "cannot locate the Compose project; check Docker and the MinIO env file"
[ "${#id}" -eq 64 ] || fail "start one minio service first"
mc() {
  docker run --rm -i --network "container:$id" -e MC_HOST_pmo \
    cgr.dev/chainguard/minio-client:latest --json "$@" 2>/dev/null
}
export MC_HOST_pmo="http://$root:$password@127.0.0.1:9000"
tries=0
until actual_region=$(mc admin info pmo | jq -er '.info.region'); do
  tries=$((tries + 1))
  [ "$tries" -lt 10 ] || fail "cannot connect as root; check mc, service readiness and credentials"
  sleep 1
done
[ "$actual_region" = "$region" ] || fail "running MinIO region does not match MINIO_SITE_REGION"

# Both mc add and policy create can overwrite existing state. Only an explicit
# not-found response permits creation; all other failures stop the bootstrap.
lookup() {
  if result=$(mc admin "$1" info pmo "$2"); then
    printf '%s' "$result" | jq -cse 'select(length == 1) | .[0] | select(.status == "success")' ||
      fail "cannot read existing $1"
  else
    printf '%s' "$result" | jq -se --arg code "$3" 'length == 1 and .[0].error.cause.error.Code == $code' >/dev/null ||
      fail "could not check existing $1"
  fi
}

policy="pmo-attachments-$bucket"
document=$(sed "s/<bucket>/$bucket/g" "$dir/../sandbox/policy.json")
account=$(lookup user "$user" XMinioAdminNoSuchUser)
existing=$(lookup policy "$policy" XMinioAdminNoSuchPolicy)

if [ -z "$account$existing" ]; then
  mc mb "pmo/$bucket" >/dev/null || fail "cannot create bucket; choose an unused name"
  printf '%s\n' "$document" | mc admin policy create pmo "$policy" /dev/stdin >/dev/null ||
    fail "cannot create attachment policy"
  printf '%s\n%s\n' "$user" "$secret" | mc admin user add pmo >/dev/null ||
    fail "cannot create application user"
  mc admin policy attach pmo "$policy" --user "$user" >/dev/null ||
    fail "cannot attach policy"
  existing=$(lookup policy "$policy" XMinioAdminNoSuchPolicy)
elif [ -z "$account" ] || [ -z "$existing" ]; then
  fail "user or policy already exists; refusing to adopt or repair it"
fi

# Repeat runs verify the exact grant, including credentials, without writing.
printf '%s' "$existing" | jq -e --argjson expected "$document" '
  def normalize: .Statement |= map(.Action |= sort | .Resource |= sort);
  (.policyInfo.Policy | normalize) == ($expected | normalize)
' >/dev/null || fail "policy differs from the attachment policy"
mc admin policy entities pmo --policy "$policy" |
  jq -e --arg user "$user" '.result.policyMappings | length == 1 and
    .[0].users == [$user] and (.[0].groups | length == 0)' >/dev/null ||
  fail "policy is shared or not assigned exclusively to this user"
mc stat "pmo/$bucket" | jq -e '.Policy.type == "none"' >/dev/null ||
  fail "bucket missing or not private"
export MC_HOST_pmo="http://$user:$secret@127.0.0.1:9000"
mc admin user info pmo "$user" |
  jq -e --arg policy "$policy" '.userStatus == "enabled" and
    .policyName == $policy and (.memberOf | length == 0)' >/dev/null ||
  fail "check application credentials, user status and extra grants"
echo "MinIO attachment bucket and application user verified."
