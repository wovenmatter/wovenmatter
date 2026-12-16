#!/usr/bin/env bash
# Throwaway runner proof for the assembled update (never merged).
#   real      0.6.6 -> the published 0.6.7 app, with Apple trust checks
#   trimmed   0.6.6 -> 0.6.7 without its Linux Chromiums (the next release's shape)
#   failures  the feed script's timeout and build-failure paths must fail the step
#   feed      the release's own generate-update-feed.sh on the published 0.6.7, Apple checks on
set -euo pipefail
mode="${1:?real|trimmed|failures|feed}"
work="$RUNNER_TEMP/proof"
rm -rf "$work"
mkdir -p "$work/v066" "$work/v067" "$work/prev/assembly" "$work/out"

echo "== Runner"
sysctl -n machdep.cpu.brand_string hw.ncpu hw.memsize
df -h "$RUNNER_TEMP" | tail -1

echo "== Release selection for a next build"
python3 scripts/prepare-previous-release.py "$work/selection" 2900
find "$work/selection" -type f | sort
rm -rf "$work/selection"

gh release download v0.6.6 --repo wovenmatter/wovenmatter -D "$work/v066" \
  -p WovenMatter_0.6.6_2781_arm64.dmg -p assembly.json -p WovenMatter_0.6.6_2781_arm64.pack
gh release download v0.6.7 --repo wovenmatter/wovenmatter -D "$work/v067" -p WovenMatter_0.6.7_2856_arm64.dmg
cp "$work/v066/WovenMatter_0.6.6_2781_arm64.dmg" "$work/prev/"
cp "$work/v066/assembly.json" "$work/v066/WovenMatter_0.6.6_2781_arm64.pack" "$work/prev/assembly/"
tools="$(scripts/prepare-sparkle-tools.sh)"

# A temporary update key made here and never printed; only its public half is.
PROOF_PUBLIC_KEY="$(swift -e 'import Foundation; import CryptoKit; let k = Curve25519.Signing.PrivateKey(); try k.rawRepresentation.base64EncodedString().write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8); print(k.publicKey.rawRepresentation.base64EncodedString())' "$work/key")"
export PROOF_PUBLIC_KEY

monitor() {
  while sleep 10; do
    printf '%s free=%s ' "$(date -u +%H:%M:%S)" "$(df -k "$RUNNER_TEMP" | awk 'NR==2 {print $4 "K"}')"
    vm_stat | awk '/Pages free|Pages active|Pages wired|Pageouts/ {printf "%s%s ", $0, ""} END {print ""}' | tr -s ' '
  done
}

assemble() {
  local dmg="$1" version="$2" build="$3"
  mkdir -p "$work/feed"
  cp "$dmg" "$work/feed/WovenMatter_${version}_${build}_arm64.dmg"
  "$tools/bin/generate_appcast" --ed-key-file "$work/key" \
    --download-url-prefix "https://github.com/wovenmatter/wovenmatter/releases/download/v${version}/" \
    --maximum-versions 1 --maximum-deltas 0 --versions "$build" -o "$work/feed/appcast.xml" "$work/feed"
  monitor & local watcher=$!
  local started=$SECONDS
  rm -rf "$work/verified"; mkdir -p "$work/verified"
  python3 scripts/verify-update-paths.py "$work/feed" --keep "$work/verified"
  echo "PROOF VERIFY: full update checked and copy kept in $((SECONDS - started))s"
  local assembling=$SECONDS
  /usr/bin/time -l python3 scripts/build-update-assembly.py "$work/feed/WovenMatter_${version}_${build}_arm64.dmg" \
    "$version" "$build" "$work/feed/appcast.xml" "$work/out" --key "$work/key" --tools "$tools" --previous "$work/prev" \
    --app "$work/verified/Woven Matter.app"
  kill "$watcher"
  echo "PROOF TOTAL: assembled update built and verified in $((SECONDS - assembling))s (with the full-update check, $((SECONDS - started))s)"
  ls -l "$work/out"
}

case "$mode" in
  real)
    assemble "$work/v067/WovenMatter_0.6.7_2856_arm64.dmg" 0.6.7 2856
    ;;
  trimmed)
    mkdir -p "$work/mount" "$work/stage"
    hdiutil attach -readonly -nobrowse -mountpoint "$work/mount" "$work/v067/WovenMatter_0.6.7_2856_arm64.dmg" >/dev/null
    ditto "$work/mount/Woven Matter.app" "$work/stage/Woven Matter.app"
    hdiutil detach "$work/mount" >/dev/null
    app="$work/stage/Woven Matter.app"
    rm -rf "$app/Contents/Resources/default-agent/browser-x86_64" "$app/Contents/Resources/default-agent/browser-aarch64"
    codesign --force --sign - "$app"
    ln -s /Applications "$work/stage/Applications"
    scripts/create-release-dmg.sh "$work/stage" "$work/trimmed.dmg"
    ls -l "$work/trimmed.dmg"
    PROOF_NOT_NOTARIZED=1 assemble "$work/trimmed.dmg" 0.6.7 2856
    ;;
  failures)
    dmg="$work/v067/WovenMatter_0.6.7_2856_arm64.dmg"
    check() {
      local name="$1" log="$2" status="$3" output="$4"
      [ "$status" -ne 0 ] || { echo "PROOF FAIL: $name exited 0"; exit 1; }
      grep -q '^::error::' "$log" || { echo "PROOF FAIL: $name printed no ::error::"; exit 1; }
      ! ls "$output"/*.pack "$output"/assembly.json 2>/dev/null || { echo "PROOF FAIL: $name left assembled files"; exit 1; }
      ! hdiutil info | grep -q 'WovenMatter_' || { echo "PROOF FAIL: $name left a disk image attached"; hdiutil info; exit 1; }
      echo "PROOF OK: $name exited $status with $(grep '^::error::' "$log")"
    }
    mkdir -p "$work/timeout"
    status=0
    PROOF_ASSEMBLY_LIMIT=20 WOVENMATTER_SPARKLE_PRIVATE_KEY="$work/key" \
      scripts/generate-update-feed.sh 0.6.7 2856 "$dmg" "$work/timeout" "$work/prev" > "$work/timeout.log" 2>&1 || status=$?
    tail -5 "$work/timeout.log"
    check timeout "$work/timeout.log" "$status" "$work/timeout"
    # A previous pack whose files differ from its signed index.
    python3 -c 'import sys; p = open(sys.argv[1], "r+b"); p.seek(4096); p.write(bytes(4096)); p.close()' \
      "$work/prev/assembly/WovenMatter_0.6.6_2781_arm64.pack"
    mkdir -p "$work/broken"
    status=0
    WOVENMATTER_SPARKLE_PRIVATE_KEY="$work/key" \
      scripts/generate-update-feed.sh 0.6.7 2856 "$dmg" "$work/broken" "$work/prev" > "$work/broken.log" 2>&1 || status=$?
    tail -5 "$work/broken.log"
    grep -q 'does not match its signed index' "$work/broken.log" || { echo 'PROOF FAIL: broken pack failed for another reason'; exit 1; }
    check broken "$work/broken.log" "$status" "$work/broken"
    ;;
  feed)
    # As build-release.sh leaves it: the notarized image under its download name.
    cp "$work/v067/WovenMatter_0.6.7_2856_arm64.dmg" "$work/out/WovenMatter_0.6.7_arm64.dmg"
    monitor & watcher=$!
    started=$SECONDS
    WOVENMATTER_SPARKLE_PRIVATE_KEY="$work/key" \
      scripts/generate-update-feed.sh 0.6.7 2856 "$work/out/WovenMatter_0.6.7_arm64.dmg" "$work/out" "$work/prev"
    kill "$watcher"
    echo "PROOF FEED: generate-update-feed.sh finished in $((SECONDS - started))s"
    ls -l "$work/out"
    expected='SHA256SUMS.txt WovenMatter_0.6.7_2856_arm64.dmg WovenMatter_0.6.7_2856_arm64.pack WovenMatter_0.6.7_arm64.dmg appcast.xml assembly.json release-build.json'
    actual="$(ls "$work/out" | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
    [ "$actual" = "$(echo "$expected" | tr ' ' '\n' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')" ] \
      || { echo "PROOF FAIL: release folder holds: $actual"; exit 1; }
    ! hdiutil info | grep -q 'WovenMatter_' || { echo 'PROOF FAIL: a disk image stayed attached'; hdiutil info; exit 1; }
    cat "$work/out/release-build.json"
    echo 'PROOF OK: the release folder holds exactly the expected files and no image is attached'
    ;;
esac
