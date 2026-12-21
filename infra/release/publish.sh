#!/usr/bin/env bash
set -euo pipefail

test "$(git rev-parse HEAD)" = "$GITHUB_SHA"
if [[ "$TAG" == latest ]]; then
  # A queued or retried run must not replace a newer main image.
  tip="$(git ls-remote --exit-code "$GITHUB_SERVER_URL/$GITHUB_REPOSITORY.git" refs/heads/main)"
  if [[ "${tip%%$'\t'*}" != "$GITHUB_SHA" ]]; then
    echo 'Skipping superseded main commit; latest was not changed.'
    exit 0
  fi
fi

: "${REGISTRY_USER:?missing Actions variable PACKAGE_PUBLISH_USER}"
: "${REGISTRY_TOKEN:?missing Actions secret PACKAGE_PUBLISH_TOKEN}"

umask 077
work="$(mktemp -d)"
builder="pmo-backend-${GITHUB_RUN_ID}-${BASHPID}"
export DOCKER_CONFIG="$work/docker"
mkdir -p "$DOCKER_CONFIG" "$work/input"
trap 'docker buildx rm "$builder" || true; rm -rf -- "$work"' EXIT

# Keep runtime file modes even though the temporary credential directory is private.
tar --extract --file handoff/image-input.tar --directory "$work/input" --no-same-owner --same-permissions
docker buildx create --name "$builder" --driver docker-container \
  --driver-opt image=moby/buildkit@sha256:baf6138eb8c37644800c7c913fba051e840ebb9ba13eaf92d92ef9a1712d0b4c

registry=gitea.kenton.wang
image="$registry/rinto/pmo_backend"
printf '%s' "$REGISTRY_TOKEN" | docker login "$registry" --username "$REGISTRY_USER" --password-stdin
docker buildx build --builder "$builder" --platform linux/amd64 --provenance=false \
  --build-context "build=$work/input/compiled" \
  --label "org.opencontainers.image.version=$VERSION" \
  --label "org.opencontainers.image.revision=$GITHUB_SHA" \
  --push --tag "$image:$TAG" \
  --metadata-file "$work/metadata.json" "$work/input/context"

digest="$(jq -er '."containerimage.digest" | select(test("^sha256:[a-f0-9]{64}$"))' "$work/metadata.json")" ||
  { echo 'Missing or invalid Buildx image digest.' >&2; exit 1; }
printf 'Published %s:%s\nDeploy image: %s@%s\n' "$image" "$TAG" "$image" "$digest"
