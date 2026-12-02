#!/usr/bin/env bash
# Run on the approved Compose host, after any explicit database preparation.
set -euo pipefail
umask 077

if [[ $# != 4 ]]; then
  echo 'usage: apply-release.sh <deploy-dir> <backend-image@digest> <frontend-image@digest> <compose-file>' >&2
  exit 64
fi
root=$1 backend=$2 frontend=$3 source_compose=$4
[[ "$backend" =~ ^gitea\.kenton\.wang/rinto/pmo_backend@sha256:[a-f0-9]{64}$ &&
   "$frontend" =~ ^gitea\.kenton\.wang/rinto/pmo_frontend@sha256:[a-f0-9]{64}$ ]] ||
  { echo 'Expected the backend and frontend PMO registry digest references.' >&2; exit 64; }
[[ "$root" == /* && -f "$root/deploy.env" && -f "$source_compose" ]] ||
  { echo 'Expected an absolute deployment directory with deploy.env and a Compose file.' >&2; exit 64; }

# One deployment or operator rollback at a time on this host.
exec 9>"$root/deploy.lock"
flock -n 9 || { echo 'Another PMO deployment or rollback holds deploy.lock.' >&2; exit 1; }
mkdir -p -- "$root/releases"
release=$(mktemp -d "$root/releases/release.XXXXXXXX")
cp -- "$source_compose" "$release/compose.yaml"
printf 'PMO_BACKEND_IMAGE=%s\nPMO_FRONTEND_IMAGE=%s\n' "$backend" "$frontend" > "$release/images.env"
previous=$(readlink "$root/current" || true)
printf 'Candidate: %s\nPrevious healthy release: %s\n' "$release" "${previous:-none}"
printf 'Backend: %s\nFrontend: %s\n' "$backend" "$frontend"

dc() (
  # Compose gives the shell precedence over env files. Only the recorded pair
  # must determine the image references, not a stale exported override.
  unset PMO_BACKEND_IMAGE PMO_FRONTEND_IMAGE
  docker compose --project-name pmo --project-directory "$root" \
    --env-file "$root/deploy.env" --env-file "$release/images.env" \
    -f "$release/compose.yaml" "$@"
)

dc config -q
dc pull
dc up -d --pull never --wait --wait-timeout 120
# Web's static probe does not exercise the Nginx upstream. Check the same
# authenticated endpoint against it, without echoing the runtime token.
dc exec -T api sh -ec '
  probe=$(curl -fsS --max-time 8 -o /dev/null -w "%{http_code} %{content_type}" \
    -H "Authorization: Bearer $RINTO_TOKEN" http://web/api/v1/actors/me)
  [ "${probe%%;*}" = "200 application/json" ] || { echo "Unexpected web API response" >&2; exit 1; }
'
dc ps

# Do not mark an unhealthy or partial deployment as current. Do not revert the
# running stack on failure: previous binaries may not match the prepared DB.
ln -s -- "releases/${release##*/}" "$release/.current"
mv -Tf -- "$release/.current" "$root/current"
printf 'Healthy PMO release recorded: %s\n' "$release"
