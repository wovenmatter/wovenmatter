#!/usr/bin/env bash
set -euo pipefail
version="${1:?VERSION BUILD DMG OUTPUT [PREVIOUS_RELEASE]}"
build="${2:?}"
dmg="${3:?}"
output="${4:?}"
# A folder holding the published release's signed DMG, which the assembled
# update patches from, and in assembly/ the newest published assembled update,
# whose chains it continues and whose compressed files it copies
# (scripts/prepare-previous-release.py). Empty or absent: it starts fresh.
previous="${5:-}"
: "${WOVENMATTER_SPARKLE_PRIVATE_KEY:?Update feeds require a release signing key file}"
# How long building and verifying the assembled update may take before the
# release ships without it.
assembly_limit="${WOVENMATTER_ASSEMBLY_TIME_LIMIT:-900}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
tools="$("$repo_root/scripts/prepare-sparkle-tools.sh")"
archives="$(mktemp -d)"
assembly="$(mktemp -d)"
trap 'rm -rf "$archives" "$assembly"' EXIT
asset="WovenMatter_${version}_${build}_arm64.dmg"

if [ -n "$previous" ] && [ -d "$previous" ]; then
  found=()
  while IFS= read -r -d '' candidate; do found+=("$candidate"); done \
    < <(find "$previous" -maxdepth 1 -type f -name 'WovenMatter_*_arm64.dmg' -print0)
  [ "${#found[@]}" -le 1 ] || { echo 'Expected at most one published release.' >&2; exit 65; }
  [ "${#found[@]}" -eq 1 ] || previous=''
else
  previous=''
fi

# A generator bug, not a slow patch: annotated so a green release run shows it.
warn() {
  echo "$1"
  if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::warning::$1"; fi
}

cp "$dmg" "$archives/$asset"
echo "Generating the update feed for $asset."
"$tools/bin/generate_appcast" \
  --ed-key-file "$WOVENMATTER_SPARKLE_PRIVATE_KEY" \
  --download-url-prefix "https://github.com/wovenmatter/wovenmatter/releases/download/v${version}/" \
  --maximum-versions 1 --maximum-deltas 0 --versions "$build" \
  --full-release-notes-url "https://github.com/wovenmatter/wovenmatter/releases/tag/v${version}" \
  -o "$archives/appcast.xml" "$archives"
# Reconstructs the full update exactly as an installer would.
python3 "$repo_root/scripts/verify-update-paths.py" "$archives"

# The verified files are copied byte for byte; the signature and checksum checks
# below bind the published copies to them.
"$tools/bin/sign_update" --ed-key-file "$WOVENMATTER_SPARKLE_PRIVATE_KEY" "$archives/appcast.xml"
"$tools/bin/sign_update" --verify --ed-key-file "$WOVENMATTER_SPARKLE_PRIVATE_KEY" "$archives/appcast.xml"
cp "$archives/$asset" "$archives/appcast.xml" "$output/"

# The assembled update (docs/DESKTOP_UPDATES.md): what an installed earlier
# release downloads instead of the disk image, continuing the published
# release's patch chains. One that fails to build or verify is left out, and
# installed apps download the disk image.
echo "Building the assembled update, limited to ${assembly_limit}s."
started=$SECONDS
status=0
python3 - "$assembly_limit" "$repo_root/scripts/build-update-assembly.py" "$archives/$asset" "$version" "$build" \
  "$archives/appcast.xml" "$assembly" --key "$WOVENMATTER_SPARKLE_PRIVATE_KEY" --tools "$tools" \
  --patch-limit $((assembly_limit / 2)) ${previous:+--previous "$previous"} <<'PY' || status=$?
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
