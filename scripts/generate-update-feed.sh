#!/usr/bin/env bash
set -euo pipefail
version="${1:?VERSION BUILD DMG OUTPUT [DELTA_BASES]}"
build="${2:?}"
dmg="${3:?}"
output="${4:?}"
# A folder holding at most one published signed DMG to patch from
# (scripts/prepare-delta-base.py). Empty or absent: the release is full-only.
bases="${5:-}"
: "${WOVENMATTER_SPARKLE_PRIVATE_KEY:?Update feeds require a release signing key file}"
# How long the generator may spend building the delta before the release falls
# back to full-only. On a maintainer Mac, 0.5.7 to 0.5.8 took under 5 minutes
# and 0.5.6 to 0.5.7, across a Chromium update, about 11; the release runner is
# about half as fast, so a Chromium update may ship full-only. The limit keeps a
# slow patch from holding up a release.
delta_limit="${WOVENMATTER_DELTA_TIME_LIMIT:-1200}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
tools="$("$repo_root/scripts/prepare-sparkle-tools.sh")"
archives="$(mktemp -d)"
trap 'rm -rf "$archives"' EXIT
asset="WovenMatter_${version}_${build}_arm64.dmg"

base=''
if [ -n "$bases" ] && [ -d "$bases" ]; then
  found=()
  while IFS= read -r -d '' candidate; do found+=("$candidate"); done \
    < <(find "$bases" -maxdepth 1 -type f -name 'WovenMatter_*_arm64.dmg' -print0)
  [ "${#found[@]}" -le 1 ] || { echo 'Expected at most one delta base.' >&2; exit 65; }
  base="${found[0]:-}"
fi

# generate MAXIMUM_DELTAS [TIME_LIMIT]
generate() {
  local limit="${2:-0}"
  python3 - "$limit" "$tools/bin/generate_appcast" \
    --ed-key-file "$WOVENMATTER_SPARKLE_PRIVATE_KEY" \
    --download-url-prefix "https://github.com/wovenmatter/wovenmatter/releases/download/v${version}/" \
    --maximum-versions 1 --maximum-deltas "$1" --versions "$build" \
    --full-release-notes-url "https://github.com/wovenmatter/wovenmatter/releases/tag/v${version}" \
    -o "$archives/appcast.xml" "$archives" <<'PY'
import subprocess, sys
limit = int(sys.argv[1])
try:
    sys.exit(subprocess.run(sys.argv[2:], timeout=limit or None).returncode)
except subprocess.TimeoutExpired:
    sys.exit(124)
PY
}

reset_archives() {
  find "$archives" -mindepth 1 -delete
  cp "$dmg" "$archives/$asset"
}

delta=''
if [ -n "$base" ]; then
  reset_archives
  cp "$base" "$archives/"
  echo "Generating update feed with one delta from $(basename "$base"), limited to ${delta_limit}s."
  started=$SECONDS
  status=0
  generate 1 "$delta_limit" || status=$?
  elapsed=$((SECONDS - started))
  if [ "$status" -eq 0 ]; then
    # Gives the delta its immutable release name; prints nothing if the
    # generator left it out (for example, one not much smaller than the DMG).
    delta="$(python3 "$repo_root/scripts/name-update-delta.py" "$archives" "$version" "$build")"
    if [ -n "$delta" ]; then
      echo "Generated update feed and $delta ($(stat -f %z "$archives/$delta") bytes) in ${elapsed}s."
    else
      echo "The generator offered no delta after ${elapsed}s; this release ships full-only."
      status=1
    fi
  elif [ "$status" -eq 124 ]; then
    echo "Delta generation passed its ${delta_limit}s limit; this release ships full-only."
  else
    echo "generate_appcast with a delta failed with status $status after ${elapsed}s; this release ships full-only."
  fi
  [ "$status" -eq 0 ] || delta=''
fi

if [ -z "$delta" ]; then
  reset_archives
  echo "Generating full-only update feed for $asset."
  started=$SECONDS
  status=0
  generate 0 || status=$?
  elapsed=$((SECONDS - started))
  if [ "$status" -ne 0 ]; then
    echo "generate_appcast failed with status $status after ${elapsed}s." >&2
    exit "$status"
  fi
  echo "Generated full-only update feed in ${elapsed}s."
  if find "$archives" -maxdepth 1 -name '*.delta' | grep -q .; then
    echo "generate_appcast produced a delta for a full-only release." >&2
    exit 1
  fi
fi

"$tools/bin/sign_update" --ed-key-file "$WOVENMATTER_SPARKLE_PRIVATE_KEY" "$archives/appcast.xml"
"$tools/bin/sign_update" --verify --ed-key-file "$WOVENMATTER_SPARKLE_PRIVATE_KEY" "$archives/appcast.xml"
cp "$archives/$asset" "$archives/appcast.xml" "$output/"
if [ -n "$delta" ]; then cp "$archives/$delta" "$output/"; fi
# Writes release-build.json and SHA256SUMS.txt, then checks the exact inventory.
swift "$repo_root/scripts/verify-update-signatures.swift" "$output"
python3 "$repo_root/scripts/release-assets.py" prepare "$output" "$version" "$(git -C "$repo_root" rev-parse HEAD)" --build "$build"

# Applies the delta to the published base and requires the exact signed app.
python3 "$repo_root/scripts/verify-update-paths.py" "$output" ${bases:+--bases "$bases"} --tools "$tools"
