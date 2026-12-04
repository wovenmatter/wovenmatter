#!/usr/bin/env bash
# Build the full download image in two steps: copy the staging folder into an
# uncompressed image, then compress that image. Compressing straight from the
# folder (`create -srcfolder -format UDZO`) leaves about 150 MB of data the
# image's block map never references; the converted image carries only the
# app. LZMA (ULMO) is the smallest format hdiutil writes and mounts on every
# macOS the app supports.
set -euo pipefail
staging="${1:?STAGING OUTPUT}"
dmg="${2:?STAGING OUTPUT}"
[ ! -e "$dmg" ] && [ ! -L "$dmg" ] || { echo 'Refusing to overwrite an existing disk image.' >&2; exit 65; }
work="$(mktemp -d "${TMPDIR:-/tmp}/wovenmatter-dmg.XXXXXX")"
trap 'rm -rf "$work"' EXIT
started=$SECONDS
hdiutil create -quiet -volname 'Woven Matter' -srcfolder "$staging" -format UDRW "$work/uncompressed.dmg"
hdiutil convert -quiet "$work/uncompressed.dmg" -format ULMO -o "$dmg"
bytes="$(stat -f %z "$dmg")"
printf 'DMG LZMA compression: %s seconds, %s bytes\n' "$((SECONDS-started))" "$bytes"
