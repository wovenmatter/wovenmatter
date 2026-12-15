#!/usr/bin/env bash
set -euo pipefail
version="${1:?VERSION BUILD DMG OUTPUT [PREVIOUS_RELEASE]}"
build="${2:?}"
dmg="${3:?}"
output="${4:?}"
# A folder holding the published release's signed DMG, which the assembled
# update patches from, and in assembly/ the newest published assembled update,
# whose chains it continues and whose compressed files it copies
# (scripts/prepare-previous-release.py), or only first-release when no release
# was ever published. Absent: it starts fresh.
previous="${5:-}"
: "${WOVENMATTER_SPARKLE_PRIVATE_KEY:?Update feeds require a release signing key file}"
# A guard against a hung build: the assembled update takes a few minutes, and
# a release without one fails.
assembly_limit=900
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
tools="$("$repo_root/scripts/prepare-sparkle-tools.sh")"
archives="$(mktemp -d)"
assembly="$(mktemp -d)"
trap 'rm -rf "$archives" "$assembly"' EXIT
asset="WovenMatter_${version}_${build}_arm64.dmg"

# The release folder given must hold the published release and assembled
# update, unless no release was ever published; without a folder (a local or
# test run) the assembled update starts fresh.
if [ -n "$previous" ] && [ -f "$previous/first-release" ]; then
  previous=''
elif [ -n "$previous" ]; then
  found=()
  while IFS= read -r -d '' candidate; do found+=("$candidate"); done \
    < <(find "$previous" -maxdepth 1 -type f -name 'WovenMatter_*_arm64.dmg' -print0)
  [ "${#found[@]}" -eq 1 ] && [ -f "$previous/assembly/assembly.json" ] \
    || { echo 'The previous release folder lacks the published release or its assembled update.' >&2; exit 65; }
fi

# Annotated so the failed release run shows why.
fatal() {
  echo "$1" >&2
  if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::error::$1"; fi
  exit 1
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
# release's patch chains. Without it every installed app downloads the whole
# disk image, so a release whose assembled update fails to build or verify fails.
echo "Building the assembled update, limited to ${assembly_limit}s."
started=$SECONDS
status=0
python3 - "$assembly_limit" "$repo_root/scripts/build-update-assembly.py" "$archives/$asset" "$version" "$build" \
  "$archives/appcast.xml" "$assembly" --key "$WOVENMATTER_SPARKLE_PRIVATE_KEY" --tools "$tools" \
  ${previous:+--previous "$previous"} <<'PY' || status=$?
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
  fatal "The assembled update passed its ${assembly_limit}s limit; the release stops without it."
else
  fatal "The assembled update failed to build or verify after $((SECONDS - started))s; the release stops without it."
fi
# Writes release-build.json and SHA256SUMS.txt, then checks the exact inventory.
swift "$repo_root/scripts/verify-update-signatures.swift" "$output"
python3 "$repo_root/scripts/release-assets.py" prepare "$output" "$version" "$(git -C "$repo_root" rev-parse HEAD)" --build "$build"
