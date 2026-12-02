#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
sandbox=$(mktemp -d)
trap 'rm -rf -- "$sandbox"' EXIT
mkdir "$sandbox/bin" "$sandbox/host"
root="$sandbox/host"
export CHECK_ROOT="$root" CALLS="$sandbox/calls"
export EXPECT_BACKEND="gitea.kenton.wang/rinto/pmo_backend@sha256:$(printf 'a%.0s' {1..64})"
export EXPECT_FRONTEND="gitea.kenton.wang/rinto/pmo_frontend@sha256:$(printf 'b%.0s' {1..64})"
# Stale image values in both places must not take precedence over the candidate.
export PMO_BACKEND_IMAGE=stale-shell PMO_FRONTEND_IMAGE=stale-shell
printf 'PMO_BACKEND_IMAGE=stale-file\nPMO_FRONTEND_IMAGE=stale-file\n' > "$root/deploy.env"
cp "$root/deploy.env" "$sandbox/original.env"
export PATH="$sandbox/bin:$PATH"
cat > "$sandbox/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1 $2 $3 $4 $5 $6 $7 $8 ${10}" == "compose --project-name pmo --project-directory $CHECK_ROOT --env-file $CHECK_ROOT/deploy.env --env-file -f" ]]
[[ "${PMO_BACKEND_IMAGE+x}${PMO_FRONTEND_IMAGE+x}" == '' ]]
# argv: compose (1), project (2..3), project dir (4..5), two env files (6..9), -f + file (10..11).
cmp -s "${11}" compose.yaml
diff -u <(printf 'PMO_BACKEND_IMAGE=%s\nPMO_FRONTEND_IMAGE=%s\n' "$EXPECT_BACKEND" "$EXPECT_FRONTEND") "$9"
shift 11
if [[ "$1" == exec ]]; then
  [[ $# == 6 && "$1 $2 $3 $4 $5" == 'exec -T api sh -ec' ]]
  printf '%s\n' 'exec -T api sh -ec' >> "$CALLS"
  RINTO_TOKEN=probe-token sh -ec "$6"
else
  printf '%s\n' "$*" >> "$CALLS"
  if [[ ${FAIL_AT:-} == "$1" ]]; then exit 9; fi
fi
DOCKER
cat > "$sandbox/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
[[ "$*" == *'Authorization: Bearer probe-token http://web/api/v1/actors/me' ]]
if [[ ${FAIL_AT:-} == exec ]]; then printf '200 text/html'; else printf '200 application/json; charset=utf-8'; fi
CURL
chmod +x "$sandbox/bin/docker" "$sandbox/bin/curl"
apply() { bash deploy/compose/apply-release.sh "$root" "$1" "$2" compose.yaml; }
reject() { if apply "$@"; then echo 'Unexpected deployment success' >&2; exit 1; fi; }

printf '1: refuse tags and reversed packages without invoking Docker\n'
reject 'gitea.kenton.wang/rinto/pmo_backend:latest' "$EXPECT_FRONTEND"
reject "$EXPECT_FRONTEND" "$EXPECT_BACKEND"
[[ ! -e "$CALLS" ]]

printf '2: hold the deployment lock without touching containers\n'
(
  flock -n 8
  reject "$EXPECT_BACKEND" "$EXPECT_FRONTEND"
) 8>"$root/deploy.lock"
[[ ! -e "$CALLS" ]]

printf '3: pull, wait for health, probe via web, then record the pinned pair\n'
apply "$EXPECT_BACKEND" "$EXPECT_FRONTEND"
healthy=$(readlink "$root/current")
[[ -f "$root/$healthy/compose.yaml" && -f "$root/$healthy/images.env" ]]
cmp "$root/deploy.env" "$sandbox/original.env"
diff -u <(printf '%s\n' 'config -q' pull 'up -d --pull never --wait --wait-timeout 120' \
  'exec -T api sh -ec' ps) "$CALLS"

printf '4: pull or health failure stops immediately and keeps the previous healthy pointer\n'
for stage in pull up exec; do
  : > "$CALLS"
  export FAIL_AT=$stage
  reject "$EXPECT_BACKEND" "$EXPECT_FRONTEND"
  [[ $(readlink "$root/current") == "$healthy" ]]
  last=$(tail -1 "$CALLS")
  [[ ${last%% *} == "$stage" ]]
done
printf 'PASS: Compose apply\n'
