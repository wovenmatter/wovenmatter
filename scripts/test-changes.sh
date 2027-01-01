#!/usr/bin/env bash
# Runs the test suite: static checks, the Swift packages (protocol, library and
# server, through the server package), the two Node children and the ACP adapters. No test calls
# a provider. Macs also build the server core for iOS, run iOS package tests
# and exercise keyboard focus in an offscreen AppKit window.
# Pull request CI runs the parts of --ci separately on Linux.
#
#   scripts/test-changes.sh [--all|--ci|--static|--swift|--node]
#
# WOVEN_SWIFT_SCRATCH_PATH puts the Swift build somewhere of your own, so
# parallel worktrees and agents never wait on one another's build lock.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

run_static_checks() {
  scripts/scan-public-tree.sh
  local file
  while IFS= read -r -d '' file; do
    [ ! -f "$file" ] || bash -n "$file"
  done < <(git ls-files -z -- '*.sh')
  git ls-files -z -- '*.py' | PYTHONDONTWRITEBYTECODE=1 xargs -0 python3 -c '
import ast, sys
for path in sys.argv[1:]:
    ast.parse(open(path).read(), filename=path)
'
  check_app_imports
  python3 - <<'PINS'
import json, pathlib
def pins(path):
    return json.loads(pathlib.Path(path).read_text())["pins"]
for path in ("ios/Package.resolved", "ios/WovenMatter.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"):
    if pins(path) != pins("server/Package.resolved"):
        raise SystemExit(f"{path} must match the server's package pins.")
PINS
  python3 -B scripts/test-release-check.py
  python3 -B scripts/test-js-payload.py
  python3 -B scripts/test-swift-ci-runs.py
  python3 -B scripts/test-browser-media.py
  python3 -B scripts/test-release.py
  python3 -B scripts/test-previous-release.py
  echo 'Static checks passed.'
}

# Swift files under $1 that import module $2.
importers() {
  [ -d "$1" ] || return 0
  grep -rlE "^[[:space:]]*(@testable[[:space:]]+)?(@_exported[[:space:]]+)?import[[:space:]]+$2([[:space:]]|$)" "$1" \
    --include='*.swift' || true
}

# The UI reaches the library only through a server. On a Mac nothing under
# app/ imports the library or the server's core, and only the server entry
# point imports the server. On a device only the in-app host,
# ios/Sources/WovenDevice/, and its tests import the library and the core,
# and nothing imports the machine's server.
check_app_imports() {
  local found
  found="$(importers app WovenServerKit | grep -vx 'app/App/ServerEntry.swift' || true)"
  if [ -n "$found" ]; then
    printf 'Only app/App/ServerEntry.swift may import WovenServerKit:\n%s\n' "$found" >&2
    return 1
  fi
  found="$(importers app WovenLibrary; importers app WovenServerCore)"
  if [ -n "$found" ]; then
    printf 'Nothing under app/ may import WovenLibrary or WovenServerCore:\n%s\n' "$found" >&2
    return 1
  fi
  found="$( (importers ios WovenLibrary; importers ios WovenServerCore) \
    | grep -vE '^ios/(Sources/WovenDevice|Tests/WovenDeviceTests)/' || true)"
  if [ -n "$found" ]; then
    printf 'Only ios/Sources/WovenDevice/ and its tests may import WovenLibrary or WovenServerCore:\n%s\n' "$found" >&2
    return 1
  fi
  found="$(importers ios WovenServerKit)"
  if [ -n "$found" ]; then
    printf 'Nothing under ios/ may import WovenServerKit:\n%s\n' "$found" >&2
    return 1
  fi
}

# Sync, sessions and server-to-server tests for protocol/, library/ and
# server/. They use a stand-in runtime and a stand-in tailnet. The committed
# Package.resolved is used as it is.
run_swift_tests() (
  local args=(--package-path server --force-resolved-versions)
  [ -z "${WOVEN_SWIFT_SCRATCH_PATH:-}" ] || args+=(--scratch-path "$WOVEN_SWIFT_SCRATCH_PATH")
  # Only the runtime under test should supply a model to the fake ACP agent.
  unset CODEX_CONFIG
  # A shell started by Woven inherits the installed app's resource path.
  # Exercise the harness files in this checkout.
  unset WOVEN_RESOURCES
  # Stand-in CLIs never count as uses of the person's own.
  local uses
  uses="$(mktemp -d)"
  trap 'rm -rf "$uses"' EXIT
  export WOVEN_CLI_UPDATES="$uses/cli-updates"
  if [ "$(uname -s)" = Linux ] && [ "$1" != --all ]; then
    # Several Swift tests silently skip when the Node runtime is missing.
    if [ "$(node --version)" != "v$(cat default-agent/.node-version)" ]; then
      echo 'Swift CI requires the pinned Node release.' >&2
      return 1
    fi
    swift build --build-tests "${args[@]}"
    python3 -B scripts/test-swift-ci.py "${args[@]}"
  else
    swift test "${args[@]}"
    if [ "$(uname -s)" = Darwin ]; then
      # Test the two apps' channel presentation against the protocol the server just built.
      local products
      products="$(swift build "${args[@]}" --show-bin-path)"
      swiftc -swift-version 6 -I "$products" "$products/WovenProtocol.o" \
        app/App/Client/Types/{ChannelTurns,ConversationHTMLRender}.swift \
        app/App/Client/Types/{MessageAttachments,WorkspaceAssetTabs,WorkspaceVisibleContext}.swift scripts/test-support/ChannelTurnTests.swift \
        -o "$products/check-channel-turns"
      "$products/check-channel-turns"
      swiftc -swift-version 6 -I "$products" "$products/WovenProtocol.o" \
        app/App/Client/Types/{ChannelChatKey,DropPlacement,Machine,SubagentStatus,Workspace}.swift scripts/test-support/InboxActivityTests.swift \
        -o "$products/check-inbox-activity"
      "$products/check-inbox-activity"
      swiftc -swift-version 6 -I "$products" "$products/WovenProtocol.o" \
        app/App/Client/Types/{Channels,ChatPanelLayout,DropPlacement}.swift scripts/test-support/ChannelsLayoutEditTests.swift \
        -o "$products/check-channel-layout-edits"
      "$products/check-channel-layout-edits"
      swiftc -swift-version 6 -I "$products" "$products/WovenProtocol.o" \
        app/App/Client/Types/{ChannelChatList,ChannelLists,Channels,ChatPanelLayout,DeletedChannelThreads,DropPlacement,Machine,Workspace}.swift \
        app/App/Client/ChannelsWireMapping.swift app/App/Views/RecentItem.swift \
        scripts/test-support/RecentItemTests.swift -o "$products/check-recents"
      "$products/check-recents"
      swiftc -swift-version 6 -I "$products" "$products/WovenProtocol.o" \
        app/App/Client/Types/{MessageAttachments,WorkspaceAssetTabs,WorkspaceVisibleContext}.swift \
        scripts/test-support/MessageAttachmentTests.swift -o "$products/check-message-attachments"
      "$products/check-message-attachments"
      swiftc -swift-version 6 -I "$products" "$products/WovenProtocol.o" \
        app/App/Client/Types/{Channels,ChatPanelLayout,DropPlacement}.swift scripts/test-support/ChannelCardsTests.swift \
        -o "$products/check-channel-cards"
      "$products/check-channel-cards"
      swiftc -swift-version 6 -I "$products" "$products/WovenProtocol.o" \
        app/App/Client/Types/{ChatPanelLayout,DropPlacement,Machine,Workspace}.swift \
        ios/Sources/MobileApp/Channels/ChannelPermission.swift scripts/test-support/ChannelPermissionTests.swift \
        -o "$products/check-channel-permission"
      "$products/check-channel-permission"
      swiftc -swift-version 6 -I "$products" "$products/WovenProtocol.o" \
        app/App/Client/ChannelsWireMapping.swift \
        app/App/Client/Types/{Channels,ChatPanelLayout,DropPlacement,Machine,Workspace}.swift \
        scripts/test-support/ChannelProfileSpeedTests.swift \
        -o "$products/check-channel-profile-speeds"
      "$products/check-channel-profile-speeds"
      swiftc -swift-version 6 -I "$products" "$products/WovenProtocol.o" \
        app/App/Client/Types/{WorkspaceAssetTabs,WorkspaceVisibleContext}.swift scripts/test-support/WorkspaceVisibleContextTests.swift \
        -o "$products/check-shared-on-send"
      "$products/check-shared-on-send"
      swiftc -swift-version 6 -I "$products" "$products/WovenProtocol.o" \
        app/App/Client/{MachinesStore,MachinesStore+Harnesses}.swift app/App/Client/Connection/MachineConnections.swift \
        app/App/Client/Types/{DropPlacement,HarnessInstallation,Machine,MachineServer,UpdateCheck,Workspace}.swift \
        scripts/test-support/HarnessReconnectTests.swift -o "$products/check-harness-reconnect"
      "$products/check-harness-reconnect"
      swiftc -swift-version 6 app/App/Documents/AppDataJavaScript.swift scripts/test-support/AppDataPageTests.swift \
        -o "$products/check-app-data"
      "$products/check-app-data"
      swiftc -swift-version 6 -I "$products" "$products/WovenProtocol.o" \
        app/App/Client/VaultInbox.swift app/App/Client/VaultInboxDelivery.swift app/VaultShare/ShareViewController.swift \
        scripts/test-support/VaultInboxTests.swift -o "$products/check-vault"
      "$products/check-vault"
      swiftc -swift-version 6 -I "$products" "$products/WovenProtocol.o" \
        app/App/Client/Types/{ConversationPresentation,ConversationMessageLayout}.swift \
        app/App/Views/{ConversationHistory,ConversationRowBand}.swift \
        scripts/test-support/ConversationTranscriptTests.swift -o "$products/check-transcript"
      "$products/check-transcript"
      swiftc -swift-version 6 -I "$products" "$products/WovenProtocol.o" \
        app/App/Client/Types/{AgentRunActivity,AssistantStreamingText,AssistantTranscriptProjection,AssistantTurnDisplay}.swift \
        app/App/Client/Types/{ConversationHTMLRender,ConversationPresentation,ConversationShellOperation,ConversationWorkTimeline}.swift \
        app/App/Client/Types/{ConversationActivityPresentation,ConversationMessageLayout,ConversationTranscriptState}.swift \
        app/App/Views/{ConversationMetrics,ConversationWorkTranscript,WovenColors,WovenStyle}.swift \
        scripts/test-support/{ConversationWorkTimelineTests,ConversationWorkViewTests}.swift -o "$products/check-work-timeline"
      "$products/check-work-timeline"
    fi
  fi
)

# On a Mac, builds the server's core, with the library and the protocol, for
# the iOS Simulator, so a change that breaks the device is caught here.
run_ios_core_build() {
  [ "$(uname -s)" = Darwin ] || return 0
  local derived="${WOVEN_SWIFT_SCRATCH_PATH:-$repo_root/server/.build}/ios-core"
  (cd server && xcodebuild -quiet -scheme WovenServerCore -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$derived" -onlyUsePackageVersionsFromResolvedFile build)
  echo 'The server core builds for iOS.'
}

# On a Mac, the iPhone and iPad app's package tests: the in-app host, Pi
# Durable in the app and the on-device inference, with a build folder of
# their own so they never wait on the server's.
run_ios_package_tests() {
  [ "$(uname -s)" = Darwin ] || return 0
  local scratch=()
  [ -z "${WOVEN_SWIFT_SCRATCH_PATH:-}" ] || scratch=(--scratch-path "$WOVEN_SWIFT_SCRATCH_PATH/ios-package")
  swift test --package-path ios --force-resolved-versions ${scratch[@]+"${scratch[@]}"}
}

# Installs a Node project's committed package graph, with any further npm options,
# when node_modules is missing or older than the lockfile, then runs its tests
# with the repository's Node.
run_node_tests() {
  local project="$1"
  shift
  (cd "$project" && {
    [ -f node_modules/.package-lock.json ] && [ ! package-lock.json -nt node_modules/.package-lock.json ] \
      || "$repo_root/scripts/with-pinned-node.sh" npm ci --no-audit --no-fund "$@"
  } && "$repo_root/scripts/with-pinned-node.sh" npm test)
}

run_children() {
  run_node_tests default-agent
  run_node_tests channels
  # As they ship: without the CLI builds their packages offer.
  run_node_tests adapters --omit=optional --ignore-scripts
}

case "${1:---all}" in
  --static) run_static_checks ;;
  --swift) run_swift_tests --swift ;;
  --node) run_children ;;
  --all|--ci)
    run_static_checks
    if [ "$(uname -s)" = Darwin ]; then
      (
        scratch="$(mktemp -d)"
        trap 'rm -rf "$scratch"' EXIT
        swiftc -swift-version 6 app/App/Views/{ChatPanelContainer,ComposerFocus,ComposerTextEditor,WovenColors,WovenStyle}.swift \
          app/App/Platform/TextInputFocus.swift scripts/test-support/ComposerFocusTests.swift -o "$scratch/check-focus"
        "$scratch/check-focus"
        swiftc -swift-version 6 app/App/Views/{ChatPanelContainer,ConversationReadingPlace}.swift \
          scripts/test-support/ConversationReadingPlaceTests.swift -o "$scratch/check-reading-place"
        "$scratch/check-reading-place"
        swiftc -swift-version 6 app/App/Views/VisualReplyPanel.swift \
          scripts/test-support/VisualReplyPanelTests.swift -o "$scratch/check-visual-reply"
        "$scratch/check-visual-reply"
        swiftc -swift-version 6 app/App/Views/{NotePasteTextView,WovenColors}.swift \
          scripts/test-support/NotePasteTests.swift -o "$scratch/check-note-paste"
        "$scratch/check-note-paste"
        swiftc -swift-version 6 app/App/Client/Types/UpdateCheck.swift \
          scripts/test-support/UpdateCheckTests.swift -o "$scratch/check-update-status"
        "$scratch/check-update-status"
        swiftc -swift-version 6 app/App/Client/Types/HarnessSetupPresentation.swift \
          scripts/test-support/HarnessSetupTests.swift -o "$scratch/check-harness-setup"
        "$scratch/check-harness-setup"
        swiftc -swift-version 6 -O app/App/Platform/UpdateAssembly.swift \
          scripts/test-support/UpdatePatchTests.swift -o "$scratch/check-update-patches"
        "$scratch/check-update-patches"
        swiftc -swift-version 6 app/App/Platform/ServerLaunchAgent.swift \
          scripts/test-support/ServerLaunchAgentTests.swift -o "$scratch/check-server-launch"
        "$scratch/check-server-launch"
        swiftc -swift-version 6 app/App/Platform/ChannelsPreferenceConversion.swift \
          scripts/test-support/ChannelsPreferenceConversionTests.swift -o "$scratch/check-channels-preferences"
        "$scratch/check-channels-preferences"
        swiftc -swift-version 6 app/App/Client/Types/WovenAppLink.swift \
          scripts/test-support/WovenAppLinkTests.swift -o "$scratch/check-app-links"
        "$scratch/check-app-links"
        swiftc -swift-version 6 app/App/Client/Types/ChatPanelLayout.swift \
          scripts/test-support/ChatPanelMachineTests.swift -o "$scratch/check-panel-machine"
        "$scratch/check-panel-machine"
      )
    fi
    run_swift_tests "${1:---all}"
    run_ios_core_build
    run_ios_package_tests
    run_children
    ;;
  *)
    echo 'usage: scripts/test-changes.sh [--all|--ci|--static|--swift|--node]' >&2
    exit 64
    ;;
esac
