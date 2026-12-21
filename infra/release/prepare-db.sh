#!/bin/sh
# Run in a one-off api container; do not run implicitly on restart.
set -eu
exec bin/pmo_backend eval 'RintoPMO.Release.migrate(); RintoPMO.Release.setup_human(); RintoPMO.Release.seed_prompt_shortcuts()'
