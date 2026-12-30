#!/usr/bin/env bash
# Internal build and upload steps for scripts/release.py.
#
#   scripts/cut-release.sh build X.Y.Z
#     Fresh worktree of current origin/main, production Release app compiled
#     here (ad-hoc signed; the compile also builds the Linux woven-server for
#     x86_64 and aarch64 into the app, and no Claude engine is bundled) and
#     checked. Uploads nothing.
#   scripts/cut-release.sh ship X.Y.Z
#     Uploads that exact build to the private draft and pushes the tag, which
#     starts .github/workflows/release.yml to sign, notarize and package it.
#
# The runner owns the worktree and publishes after verification.
set -euo pipefail

if [ -z "${WOVEN_RELEASE_FD:-}" ]; then
  exec python3 "$(dirname "$0")/release-lock.py" bash "$0" "$@"
fi

usage() { echo 'usage: scripts/cut-release.sh build|ship X.Y.Z' >&2; exit 64; }
[ "$#" -eq 2 ] || usage
command="$1"
version="$2"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || usage
tag="v$version"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
work="${WOVEN_RELEASE_WORK:?Run scripts/release.py execute}"
[[ "${WOVEN_RELEASE_SHA:-}" =~ ^[a-f0-9]{40}$ ]] || usage
source="$work/source"
upload="$work/upload"
started=$SECONDS
step() { printf '\n==> [%dm%02ds] %s\n' $(((SECONDS - started) / 60)) $(((SECONDS - started) % 60)) "$1"; }
export GH_HOST=github.com GH_PROMPT_DISABLED=1 GH_BROWSER=/usr/bin/false

refuse_existing() {
  local remote
  remote="$(git -C "$repo_root" ls-remote --tags origin "refs/tags/$tag" | cut -f1)"
  [ -z "$remote" ] || { echo "$tag already exists at $remote; delete it first if it was never published." >&2; exit 65; }
  if gh release view "$tag" >/dev/null 2>&1; then
    echo "Conflicting release $tag" >&2
    exit 65
  fi
}

compile_app() {
  WOVENMATTER_SIGNING_IDENTITY=- WOVENMATTER_RELEASE_ALLOW_UNTAGGED=1 \
  WOVENMATTER_RELEASE_WORK_DIR="$1" WOVENMATTER_RELEASE_OUTPUT_DIR="$1/dist" \
  WOVENMATTER_COMPILER_CACHE="$HOME/Library/Caches/WovenMatter/ReleaseCompiler" \
  WOVENMATTER_PACKAGE_CACHE="$HOME/Library/Caches/WovenMatter/SourcePackages" \
    scripts/build-release.sh "$version" compile
}

build() {
  step 'Checking GitHub access'
  "$repo_root/scripts/check-release-access.sh"
  refuse_existing

  step 'Creating a fresh worktree of origin/main'
  git -C "$repo_root" fetch --no-tags origin main
  local target="$WOVEN_RELEASE_SHA"
  git -C "$repo_root" merge-base --is-ancestor "$target" origin/main
  mkdir -m 700 "$work"
  git -C "$repo_root" worktree add --detach "$source" "$target"
  cd "$source"
  revision="$(git rev-parse HEAD)"
  build_number="$(git rev-list --count HEAD)"
  echo "Building $tag (build $build_number) from $revision."

  step 'Compiling the Release app'
  compile_app "$work/build"
  local app="$work/build/DerivedData/Build/Products/Release/Woven Matter.app"

  # Includes the Linux server for x86_64 and aarch64 and the Linux Node record, Pi Durable,
  # and the channels.
  step 'Checking the app'
  python3 scripts/validate-release-metadata.py verify "$version" "$build_number" "$revision" \
    --plist "$app/Contents/Info.plist"
  scripts/validate-native-app.sh "$app"

  mkdir -p "$upload"
  ditto -c -k --keepParent "$app" "$upload/WovenMatter-unsigned.zip"
  jq -n --arg version "$version" --argjson build "$build_number" --arg revision "$revision" \
    --arg sha "$(shasum -a 256 "$upload/WovenMatter-unsigned.zip" | cut -d' ' -f1)" \
    '{version: $version, build: $build, source_revision: $revision, sha256: $sha}' > "$upload/unsigned-input.json"
  step "Build ready: $tag from $revision."
}

# The signing workflow and gh release upload both find drafts by pending tag.
# Wait for that lookup to return this run's draft. Never retry a mutation here.
wait_for_draft() {
  local id="$1" revision="$2" expected="$3" attempt response state
  local fields=databaseId,isDraft,isPrerelease,tagName,targetCommitish,assets
  for ((attempt=1; attempt<=13; attempt++)); do
    if response="$(gh release view "$tag" --json "$fields" 2>&1)"; then
      state="$(jq -er --argjson id "$id" --arg tag "$tag" --arg sha "$revision" --argjson expected "$expected" '
        if .databaseId != $id or .isDraft != true or .isPrerelease != false or
           .tagName != $tag or .targetCommitish != $sha or (.assets | type) != "array"
        then error("Unexpected draft for " + $tag)
        elif any(.assets[]; ($expected[.name] == null) or
                 (.state != "uploaded" and (.state != "starter" or .digest != null)) or
                 (.digest != null and .digest != $expected[.name])) or
             ((.assets | map(.name) | unique | length) != (.assets | length))
        then error("Unexpected assets on " + $tag + ": " + (.assets | map({name,state,digest}) | tostring))
        elif (.assets | length) == ($expected | length) and all(.assets[]; .digest != null)
        then "ready" else "pending" end
      ' <<< "$response")"
      if [ "$state" = ready ]; then return; fi
    elif [ "$response" != 'release not found' ]; then
      echo "$response" >&2
      exit 65
    fi
    if [ "$attempt" -lt 13 ]; then
      echo "Waiting for GitHub to show draft $id and its expected assets for $tag ($attempt/13)"
      sleep 5
    fi
  done
  echo "Timed out verifying draft $id for $tag. Leaving the draft in place." >&2
  exit 65
}

ship() {
  [ -f "$upload/unsigned-input.json" ] && [ -f "$upload/WovenMatter-unsigned.zip" ] \
    || { echo "No build for $tag; run scripts/cut-release.sh build $version first." >&2; exit 65; }
  local revision archive_digest
  revision="$(jq -er .source_revision "$upload/unsigned-input.json")"
  test "$revision" = "$WOVEN_RELEASE_SHA"
  test "$(jq -er .version "$upload/unsigned-input.json")" = "$version"
  archive_digest="$(shasum -a 256 "$upload/WovenMatter-unsigned.zip" | cut -d' ' -f1)"
  test "$archive_digest" = "$(jq -er .sha256 "$upload/unsigned-input.json")" \
    || { echo 'The built app changed since it was checked.' >&2; exit 65; }

  step 'Checking GitHub access'
  "$repo_root/scripts/check-release-access.sh"
  refuse_existing
  git -C "$repo_root" fetch --no-tags origin main
  git -C "$repo_root" merge-base --is-ancestor "$revision" origin/main \
    || { echo "$revision is not on origin/main." >&2; exit 65; }

  local draft_id expected
  step "Creating the private draft for $tag"
  draft_id="$(gh api repos/wovenmatter/wovenmatter/releases -f tag_name="$tag" -f target_commitish="$revision" \
    -f name="Woven Matter $tag" -F draft=true -f body='Signed and notarized Apple Silicon release.' \
    | jq -er --arg tag "$tag" --arg sha "$revision" '
      select(.draft == true and .prerelease == false and .tag_name == $tag and
             .target_commitish == $sha and .assets == []) | .id')"
  [[ "$draft_id" =~ ^[1-9][0-9]*$ ]] || { echo 'Invalid draft ID' >&2; exit 65; }
  echo "$draft_id" > "$work/draft-id"

  step "Checking empty private draft $draft_id for $tag"
  wait_for_draft "$draft_id" "$revision" '{}'
  local record_digest
  record_digest="$(shasum -a 256 "$upload/unsigned-input.json" | cut -d' ' -f1)"
  expected="$(jq -n --arg app "sha256:$archive_digest" --arg record "sha256:$record_digest" \
    '{"WovenMatter-unsigned.zip": $app, "unsigned-input.json": $record}')"
  step "Uploading the app and build record to draft $draft_id"
  gh release upload "$tag" "$upload/WovenMatter-unsigned.zip" "$upload/unsigned-input.json"

  step "Checking both uploads on draft $draft_id"
  wait_for_draft "$draft_id" "$revision" "$expected"

  step "Pushing $tag to start signing and notarization"
  git -C "$repo_root" tag -a "$tag" "$revision" -m "Woven Matter $tag"
  git -C "$repo_root" push origin "refs/tags/$tag"
  step "Pushed $tag ($revision)."
}

case "$command" in
  build) build ;;
  ship) ship ;;
  *) usage ;;
esac
