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
# back to full-only, so a slow patch never holds up a release.
delta_limit="${WOVENMATTER_DELTA_TIME_LIMIT:-1200}"
# The same for building and verifying the assembled update.
assembly_limit="${WOVENMATTER_ASSEMBLY_TIME_LIMIT:-900}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
tools="$("$repo_root/scripts/prepare-sparkle-tools.sh")"
archives="$(mktemp -d)"
assembly="$(mktemp -d)"
trap 'rm -rf "$archives" "$assembly"' EXIT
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

# A generator bug, not a slow patch: annotated so a green release run shows it.
warn() {
  echo "$1"
  if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::warning::$1"; fi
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
  if [ "$status" -eq 124 ]; then
    echo "Delta generation passed its ${delta_limit}s limit; this release ships full-only."
  elif [ "$status" -ne 0 ]; then
    echo "generate_appcast with a delta failed with status $status after ${elapsed}s; this release ships full-only."
  # Gives the delta its immutable release name; prints nothing if the
  # generator left it out (for example, one not much smaller than the DMG).
  elif ! delta="$(python3 "$repo_root/scripts/name-update-delta.py" "$archives" "$version" "$build")"; then
    warn "The generated delta could not be named; this release ships full-only."
    delta=''
  elif [ -z "$delta" ]; then
    echo "The generator offered no delta after ${elapsed}s; this release ships full-only."
  # Reconstructs the full update and applies the delta to the published base.
  # A delta that does not rebuild the exact signed app is dropped, not shipped.
  elif ! python3 "$repo_root/scripts/verify-update-paths.py" "$archives" --bases "$bases" --tools "$tools"; then
    warn "$delta failed verification against its base; this release ships full-only."
    delta=''
  else
    echo "Generated and verified $delta ($(stat -f %z "$archives/$delta") bytes) in $((SECONDS - started))s."
  fi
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
  # Reconstructs the full update exactly as an installer would.
  python3 "$repo_root/scripts/verify-update-paths.py" "$archives"
fi

# The verified files are copied byte for byte; the signature and checksum checks
# below bind the published copies to them.
"$tools/bin/sign_update" --ed-key-file "$WOVENMATTER_SPARKLE_PRIVATE_KEY" "$archives/appcast.xml"
"$tools/bin/sign_update" --verify --ed-key-file "$WOVENMATTER_SPARKLE_PRIVATE_KEY" "$archives/appcast.xml"
cp "$archives/$asset" "$archives/appcast.xml" "$output/"
if [ -n "$delta" ]; then cp "$archives/$delta" "$output/"; fi

# The assembled update (docs/DESKTOP_UPDATES.md): what an installed earlier
# release downloads instead of the disk image, continuing the published
# release's patch chains. One that fails to build or verify is left out, and
# installed apps download the disk image.
echo "Building the assembled update, limited to ${assembly_limit}s."
started=$SECONDS
status=0
python3 - "$assembly_limit" "$repo_root/scripts/build-update-assembly.py" "$archives/$asset" "$version" "$build" \
  "$archives/appcast.xml" "$assembly" --key "$WOVENMATTER_SPARKLE_PRIVATE_KEY" --tools "$tools" \
  --patch-limit $((assembly_limit / 2)) ${base:+--bases "$bases"} <<'PY' || status=$?
import os, signal, subprocess, sys
# Its own process group, so passing the limit stops every tool it started:
# asked first, so it detaches its disk images and removes its files.
process = subprocess.Popen([sys.executable, *sys.argv[2:]], start_new_session=True)
def stop():
    os.killpg(process.pid, signal.SIGTERM)
    try:
        process.wait(timeout=60)
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
try:
    sys.exit(process.wait(timeout=int(sys.argv[1])))
except subprocess.TimeoutExpired:
    stop()
    sys.exit(124)
except KeyboardInterrupt:
    stop()
    raise
PY
if [ "$status" -eq 0 ]; then
  cp "$assembly/assembly.json" "$assembly/WovenMatter_${version}_${build}_arm64.pack" "$output/"
  echo "Built and verified the assembled update in $((SECONDS - started))s."
elif [ "$status" -eq 124 ]; then
  warn "The assembled update passed its ${assembly_limit}s limit; this release ships without it."
else
  warn "The assembled update failed to build or verify after $((SECONDS - started))s; this release ships without it."
fi
# Writes release-build.json and SHA256SUMS.txt, then checks the exact inventory.
swift "$repo_root/scripts/verify-update-signatures.swift" "$output"
python3 "$repo_root/scripts/release-assets.py" prepare "$output" "$version" "$(git -C "$repo_root" rev-parse HEAD)" --build "$build"
