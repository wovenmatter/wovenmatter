#!/bin/bash
# Keep the CLI as codex-acp's direct child. The CLI receives the original
# requests, signals and approval settings from the adapter.
set -eu
export CODEX_PATH="${WOVEN_CODEX_CLI:?}"
unset WOVEN_CODEX_CLI
if [[ ${1-} == app-server ]]; then
  exec > >(exec "$WOVEN_NODE" "${0%/*}/codex-app-server.mjs")
fi
exec "$CODEX_PATH" "$@"
