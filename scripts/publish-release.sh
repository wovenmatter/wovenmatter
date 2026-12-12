#!/usr/bin/env bash
set -euo pipefail

if [ -z "${WOVEN_RELEASE_FD:-}" ]; then
  exec python3 "$(dirname "$0")/release-lock.py" bash "$0" "$@"
fi

usage() {
  printf '%s\n' 'usage: publish-release.sh [--verify-only | --approved-notes FILE | --scheduled-notes FILE] vX.Y.Z EXPECTED_COMMIT_SHA' >&2
  exit 64
}

verify_only=true
notes_file=""
case "${1:-}" in
  --verify-only) shift ;;
  --approved-notes|--scheduled-notes)
    if [ "$1" = --scheduled-notes ]; then
      : "${WOVEN_SCHEDULED_STATE:?Only the standing-authority runner can supply scheduled notes}"
    elif [ -n "${WOVEN_SCHEDULED_STATE:-}" ]; then
      usage
    fi
    [ "$#" -ge 2 ] || usage
    notes_file="$2"
    verify_only=false
    shift 2
    ;;
esac

[ "$#" -eq 2 ] || usage
tag="$1"
expected_sha="$2"
repository="wovenmatter/wovenmatter"

[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || usage
[[ "$expected_sha" =~ ^[0-9a-f]{40}$ ]] || usage

# Snapshot the description before changing directory or contacting GitHub.
# Only --approved-notes attests to Trey's approval.
notes_snapshot="$(mktemp)"
trap 'rm -f "$notes_snapshot"' EXIT
if ! "$verify_only"; then
  [ -f "$notes_file" ] || { printf '%s\n' 'Release notes file is required.' >&2; exit 65; }
  cp "$notes_file" "$notes_snapshot"
  python3 - "$notes_snapshot" <<'PYNOTES'
from pathlib import Path
import sys
body = Path(sys.argv[1]).read_text(encoding="utf-8").strip()
if not body or body == "Signed and notarized Apple Silicon release.":
    sys.exit("Release description must not be empty or the workflow placeholder.")
PYNOTES
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$repo_root"

export GH_HOST=github.com
export GH_PROMPT_DISABLED=1
export GH_BROWSER=/usr/bin/false
scripts/check-release-access.sh

git fetch origin main --tags
local_tag_sha="$(git rev-parse "${tag}^{commit}")"
test "$local_tag_sha" = "$expected_sha" \
  || { printf '%s does not resolve to expected commit %s.\n' "$tag" "$expected_sha" >&2; exit 65; }

remote_tag_sha="$(git ls-remote --tags origin "refs/tags/${tag}^{}" | awk 'NR == 1 { print $1 }')"
if [ -z "$remote_tag_sha" ]; then
  remote_tag_sha="$(git ls-remote --tags origin "refs/tags/${tag}" | awk 'NR == 1 { print $1 }')"
fi
test "$remote_tag_sha" = "$expected_sha" \
  || { printf 'Remote %s does not resolve to expected commit %s.\n' "$tag" "$expected_sha" >&2; exit 65; }
git merge-base --is-ancestor "$expected_sha" origin/main \
  || { printf '%s is not an accepted main commit.\n' "$expected_sha" >&2; exit 65; }

release_runs="$(gh run list --repo "$repository" --workflow release.yml \
  --event push --branch "$tag" --limit 20 \
  --json headSha,status,conclusion,url)"
release_run_url="$(jq -r --arg sha "$expected_sha" '
  map(select(
    .headSha == $sha
    and .status == "completed"
    and .conclusion == "success"
  )) | first | .url // empty
' <<<"$release_runs")"
test -n "$release_run_url" \
  || { printf 'No successful Release workflow found for %s at %s.\n' "$tag" "$expected_sha" >&2; exit 65; }

version="${tag#v}"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/wovenmatter-publish-${version}.XXXXXX")"
trap 'rm -rf "$temporary"; rm -f "$notes_snapshot"' EXIT
# Fresh GitHub metadata selects rehashed private local bytes; each asset digest
# is downloaded at most once. Every check below runs on every invocation.
record="$temporary/release-record.json"
assets="$temporary/assets"
# fetch refuses a non-draft release before downloading anything.
python3 scripts/release-artifacts.py fetch "$repository" "$tag" "$expected_sha" "$assets" "$record"

(
  cd "$assets"
  shasum -a 256 -c SHA256SUMS.txt
)
# The exact asset inventory, provenance record, signed feed and checksums.
python3 scripts/release-assets.py verify "$assets" "$version" "$expected_sha"
swift scripts/verify-update-signatures.swift "$assets"

dmg="${assets}/WovenMatter_${version}_arm64.dmg"

codesign --verify --verbose=2 "$dmg"
codesign -dvv "$dmg" 2>&1 | grep -F 'Authority=Developer ID Application:' >/dev/null
xcrun stapler validate "$dmg"
gatekeeper_result="$(spctl --assess --type open --context context:primary-signature --verbose=4 "$dmg" 2>&1)"
grep -Fq 'accepted' <<<"$gatekeeper_result"
grep -Fq 'source=Notarized Developer ID' <<<"$gatekeeper_result"

# In both modes, the verified bytes must still be the draft's current assets:
# refuse if the draft, its ID, or any asset ID/size/digest/upload time changed
# while downloading or verifying. This directly precedes publication.
if [ -n "${WOVEN_SCHEDULED_STATE:-}" ]; then
  guard=(guard --tag "$tag" --sha "$expected_sha")
  if ! "$verify_only"; then guard+=(--notes "$notes_snapshot"); fi
  python3 scripts/scheduled-release.py "${guard[@]}"
fi
python3 scripts/release-artifacts.py unchanged "$record"
printf 'Verified private release %s at %s.\n' "$tag" "$expected_sha"
printf 'Release workflow: %s\n' "$release_run_url"
if "$verify_only"; then
  printf '%s\n' 'Release remains private. Manual publication requires explicit approval of the exact notes.'
  exit 0
fi

gh release edit "$tag" --repo "$repository" --notes-file "$notes_snapshot" --draft=false >/dev/null
python3 scripts/release-artifacts.py published "$record" "$notes_snapshot"
printf 'Published https://github.com/%s/releases/tag/%s\n' "$repository" "$tag"
