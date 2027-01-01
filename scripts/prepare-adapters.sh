#!/usr/bin/env bash
# Bundles the locked ACP adapters (adapters/) into the app's resources. The server runs
# them with the Node prepare-default-agent.sh places, on Macs and on the Linux machines
# this Mac installs. Usage: prepare-adapters.sh <Resources>/adapters
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/.." && pwd -P)"
source_root="$repo_root/adapters"
output="${1:?usage: prepare-adapters.sh <output directory>}"

npm_bin="$("$repo_root/scripts/prepare-default-agent.sh" --print-npm-bin)"
lock_hash="$(cat "$source_root/package.json" "$source_root/package-lock.json" | shasum -a 256 | cut -d ' ' -f1)-node-$("$npm_bin/node" --version)-omit-optional"
# Keep installed dependencies outside a possibly cloud-synced checkout, keyed by the
# committed lockfile and toolchain, as the default agent's are.
dependency_root="${TMPDIR:-/tmp}/wovenmatter-adapters-dependencies-$lock_hash"
if [ ! -f "$dependency_root/node_modules/.woven-lock" ] || [ "$(cat "$dependency_root/node_modules/.woven-lock")" != "$lock_hash" ]; then
  mkdir -p "$dependency_root"
  cp "$source_root/package.json" "$source_root/package-lock.json" "$dependency_root/"
  (
    cd -P "$dependency_root"
    # The optional packages are only builds of Codex and Claude Code; the person's own run instead.
    PATH="$npm_bin:$PATH" npm ci --omit=dev --omit=optional --ignore-scripts --no-audit --no-fund
  )
  printf '%s' "$lock_hash" > "$dependency_root/node_modules/.woven-lock"
fi

mkdir -p "$output/node_modules"
rsync -a --delete --exclude=/node_modules --exclude=/test --exclude=.DS_Store "$source_root/" "$output/"
# The adapters are started by their packages' own entry points, so no command links ship.
rsync -a --delete --delete-excluded --exclude=.bin --exclude='*.map' "$dependency_root/node_modules/" "$output/node_modules/"
