#!/usr/bin/env bash
# Alias of install-app.sh: running locally updates the one installed Release.
set -euo pipefail
exec bash "$(dirname "$0")/install-app.sh" "$@"
