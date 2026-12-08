#!/usr/bin/env bash
# Compiles scripts/update-assembly.swift with the app's own UpdateAssembly.swift
# (once per source change) and runs it with the given arguments.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
sources=("$root/app/App/Platform/UpdateAssembly.swift" "$root/scripts/update-assembly.swift")
# The per-user temporary folder, which only this user can write.
binary="$(getconf DARWIN_USER_TEMP_DIR)wovenmatter-update-assembly-$(cat "${sources[@]}" | shasum -a 256 | cut -c1-16)"
if [ ! -x "$binary" ]; then
  xcrun swiftc -O -parse-as-library "${sources[@]}" -o "$binary.$$"
  mv "$binary.$$" "$binary"
fi
exec "$binary" "$@"
