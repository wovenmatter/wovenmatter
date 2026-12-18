#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/.." && pwd -P)"
agent_root="$repo_root/default-agent"
# One tested Node stable record for this bundle, CI, and the managed adapter runtime.
# Dependency maintenance must update it and the checksums below together.
version="$(tr -d '[:space:]' < "$agent_root/.node-version")"
arch="${CURRENT_ARCH:-$(uname -m)}"
if [ "$arch" = undefined_arch ]; then arch="${NATIVE_ARCH_ACTUAL:-$(uname -m)}"; fi
case "$arch" in
  arm64) node_arch=arm64; checksum=61736b6519adcc3142aba5a7cffe0763cd750f96b58a27ea4c95f109d9fe6515 ;;
  x86_64) node_arch=x64; checksum=e03baed9ebdf74d98987bff133984d3546458ace517fe6669c6e995ff0c61a32 ;;
  *) printf 'Unsupported Built-in architecture: %s\n' "$arch" >&2; exit 1 ;;
esac
cache="${TMPDIR:-/tmp}/wovenmatter-node-$version-$node_arch"
if [ ! -x "$cache/bin/node" ]; then
  stage="$(mktemp -d)"
  trap 'rm -rf "$stage"' EXIT
  archive="$(python3 "$repo_root/scripts/cached-download.py" "https://nodejs.org/dist/v$version/node-v$version-darwin-$node_arch.tar.gz" sha256 "$checksum")"
  mkdir -p "$cache"
  tar -xzf "$archive" --strip-components=1 -C "$cache"
fi
# Test scripts run suites on this same verified Node without building a bundle.
if [ "${1:-}" = --print-node-bin ]; then printf '%s\n' "$cache/bin"; exit 0; fi
export PATH="$cache/bin:$PATH"
# Bootstrap npm only prepares the verified current private tooling. Use that
# tooling for the locked SDK install as well as the installed Settings updater.
npm_selection="$(node -e 'console.log(JSON.stringify({prefix:process.argv[1],node:process.argv[2]+"/bin/node",bootstrap:[process.argv[2]+"/bin/node",process.argv[2]+"/lib/node_modules/npm/bin/npm-cli.js"],securityGraph:process.argv[3]+"/harnesses/npm-runtime"}))' "${TMPDIR:-/tmp}/wovenmatter-private-npm" "$cache" "$repo_root")"
private_npm="$(node "$repo_root/harnesses/prepare-npm.mjs" "$npm_selection")"
export PATH="${private_npm%/npm}:$PATH"
npm_provenance="${private_npm%/bin/npm}/provenance.json"
tooling_hash="$(shasum -a 256 "$npm_provenance" | cut -d ' ' -f1)"
lock_hash="$(shasum -a 256 "$agent_root/package-lock.json" | cut -d ' ' -f1)-node-$version-darwin-$node_arch-npm-$tooling_hash-omit-optional"
# Keep reproducible dependencies outside a possibly cloud-synced checkout.
# Copying node_modules from Desktop can block on File Provider hydration (and
# include conflict copies) even when every package version is already locked.
dependency_root="${TMPDIR:-/tmp}/wovenmatter-agent-dependencies-$lock_hash"
if [ ! -f "$dependency_root/node_modules/.woven-lock" ] || [ "$(cat "$dependency_root/node_modules/.woven-lock")" != "$lock_hash" ]; then
  mkdir -p "$dependency_root"
  cp "$agent_root/package.json" "$agent_root/package-lock.json" "$dependency_root/"
  (
    # npm must see the physical working directory on macOS, where TMPDIR
    # commonly begins with the /var symlink to /private/var.
    cd -P "$dependency_root"
    # Optional packages are only the Claude Agent SDK's engines; the installed Claude Code runs instead.
    npm ci --omit=dev --omit=optional --ignore-scripts --no-audit --no-fund --cpu="$node_arch" --os=darwin
  )
  printf '%s' "$lock_hash" > "$dependency_root/node_modules/.woven-lock"
fi
output="${1:-$agent_root}"
if [ "$output" != "$agent_root" ]; then
  mkdir -p "$output"
  rsync -a --delete --exclude=/bin --exclude=/lib --exclude=/node_modules --exclude=/test --exclude=/.build --exclude=/.node-version --exclude=.DS_Store "$agent_root/" "$output/"
  cp "$agent_root/.node-version" "$output/.node-version"
fi
mkdir -p "$output/node_modules"
rsync -a --delete "$dependency_root/node_modules/" "$output/node_modules/"

# The retained coding tools and Durable runtime may nest dependencies. Cover that
# layout and hoisted dependencies without changing either SDK's locked tree.
for modules in "$output/node_modules" "$output/node_modules/@earendil-works/pi-coding-agent/node_modules" "$output/node_modules/@earendil-works/pi-durable/node_modules"; do
  # Keep pi-tui's JavaScript, but omit unused terminal clipboard/modifier helpers.
  rm -rf "$modules/@earendil-works/pi-tui/native"
  # Built-in disables extensions and uses only Chord's runtime APIs. Its optional
  # plugin compiler, platform executables, and CLI link are not used in the app.
  rm -rf "$modules/esbuild" "$modules/@esbuild"
  rm -f "$modules/.bin/esbuild"
done

# Source maps are diagnostic build output; Node executes the original JS/TS.
# Leave executable code, declarations, licenses, and vendor signatures intact.
find "$output/node_modules" -type f -name '*.map' -delete

mkdir -p "$output/bin"
cp "$cache/bin/node" "$output/bin/node"
if [ "$output" != "$agent_root" ]; then
  python3 "$repo_root/scripts/prepare-browser.py" "$output" "$node_arch"
fi
cp "$cache/LICENSE" "$output/bin/NODE-LICENSE"
# SDK maintenance runs npm with the signed bundled Node, without relying on a system install.
mkdir -p "$output/lib/npm"
rsync -a --delete "${private_npm%/bin/npm}/lib/node_modules/npm/" "$output/lib/npm/"
# The private copy is owner-only; the bundle's copy is readable like every other file.
install -m 0644 "$npm_provenance" "$output/lib/npm/woven-provenance.json"
if [ "${CODE_SIGNING_ALLOWED:-NO}" = YES ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
  timestamp=--timestamp=none
  if [ "${CONFIGURATION:-Debug}" = Release ] && [ "$EXPANDED_CODE_SIGN_IDENTITY" != - ]; then timestamp=--timestamp; fi
  if [ "$output" != "$agent_root" ]; then
    for lib in "$output/bin/browser/"*.dylib; do
      codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --options runtime "$timestamp" "$lib"
    done
    codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --options runtime "$timestamp" --entitlements "$repo_root/app/Browser/Helper.entitlements" "$output/bin/browser/chrome-headless-shell"
  fi
  codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --options runtime "$timestamp" --entitlements "$repo_root/default-agent/node-entitlements.plist" "$output/bin/node"
fi
