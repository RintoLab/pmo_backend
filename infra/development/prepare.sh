#!/bin/sh
# From the umbrella root, in a preparation container without business config.
set -eu
[ "$(id -u)" != 0 ] && [ -f apps/rinto_pmo/mix.exs ] || exit 1
for file in .env .env.dev config/*.secret.exs; do
  if [ -e "$file" ]; then echo "unexpected local configuration" >&2; exit 1; fi
done
export MIX_ENV=dev SHELL=/bin/sh DB_HOST=127.0.0.1 DB_USER=unused DB_PASSWORD=unused
export MISE_TRUSTED_CONFIG_PATHS="$PWD" MISE_AUTO_INSTALL=0
case "${1:-}" in
  cold)
    # No cached port or stale build can count as a cold compile.
    for dir in deps _build; do
      if [ -d "$dir" ] && [ -n "$(ls -A "$dir")" ]; then
        echo "cold requires fresh dependency and build directories" >&2; exit 1
      fi
    done ;;
  update) ;;
  *) echo "usage: sh infra/development/prepare.sh cold|update" >&2; exit 1 ;;
esac
g++ --version
make --version
elixir --version
mix deps.get --check-locked
mix deps.compile
mix compile
elixir -pa '_build/dev/lib/*/ebin' infra/development/verify_native.exs
