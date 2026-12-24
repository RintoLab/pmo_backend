#!/bin/sh
# Prepare and verify backend dependencies from the umbrella root.
set -eu

if [ ! -f apps/rinto_pmo/mix.exs ]; then
  echo "run prepare.sh from the backend umbrella root" >&2
  exit 1
fi

export MIX_ENV="${MIX_ENV:-dev}" SHELL="${SHELL:-/bin/sh}" \
  DB_HOST="${DB_HOST:-127.0.0.1}" DB_USER="${DB_USER:-unused}" DB_PASSWORD="${DB_PASSWORD:-unused}"

case "${1:-update}" in
  update)
    ;;
  cold)
    for dir in deps _build; do
      if [ -d "$dir" ]; then
        find "$dir" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
      fi
    done
    ;;
  *)
    echo "usage: sh infra/sandbox/prepare.sh [update|cold]" >&2
    exit 1
    ;;
esac

g++ --version
make --version
elixir --version

if [ "${PMO_CHECK_LOCKED:-0}" = "1" ]; then
  mix deps.get --check-locked
else
  mix deps.get
fi
mix deps.compile
mix compile

# Exercise the native erlexec port and MDEx NIF.
elixir -pa "_build/${MIX_ENV}/lib/*/ebin" -e '
{:ok, _} = Application.ensure_all_started(:erlexec)
{:ok, [stdout: output]} = :exec.run(["/bin/sh", "-c", "printf ready"], [:sync, :stdout])
"ready" = IO.iodata_to_binary(output)
{:ok, _} = MDEx.parse_document("ok")
IO.puts("native: erlexec exec-port and MDEx OK")
'
