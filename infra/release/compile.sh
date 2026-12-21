#!/usr/bin/env bash
set -euo pipefail

export MIX_ENV="${MIX_ENV:-prod}"
export ERL_FLAGS="${ERL_FLAGS:-+S 4:4}"

test "$(uname -m)" = x86_64
npm --prefix apps/rinto_pmo/priv/notify ci --omit=dev --ignore-scripts
mix local.hex --force
mix local.rebar --force
mix deps.get --only prod --check-locked
mix deps.compile
mix compile --warnings-as-errors
mix release pmo_backend

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/context" "$work/compiled/src/_build/prod/rel"
cp infra/release/Dockerfile "$work/context/"
mv _build/prod/rel/pmo_backend "$work/compiled/src/_build/prod/rel/"
tar --create --file image-input.tar --directory "$work" context compiled
