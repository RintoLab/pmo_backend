#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
test "$(git rev-parse HEAD)" = "$GITHUB_SHA"
version="$(tr -d '[:space:]' < VERSION)"
bash "$script_dir/validate_version.sh" "$version"
case "$GITHUB_REF" in
  refs/heads/main) tag=latest ;;
  "refs/tags/v$version") tag="v$version" ;;
  *) echo 'Expected main or a release tag v<VERSION> matching VERSION.' >&2; exit 1 ;;
esac
printf 'version=%s\ntag=%s\n' "$version" "$tag" >> "$GITHUB_OUTPUT"
