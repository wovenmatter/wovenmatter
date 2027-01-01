# Dependency policy

Woven Matter stays on current upstream releases without forcing app releases
for every package update. Three separate mechanisms do that:

1. **Source maintenance** runs in Woven Matter on an owned Mac. It proposes
   current stable releases, majors included, in one manually merged PR.
   The task is configured separately from this repository and CI.
2. **Builds and tests** install the committed npm lockfiles with `npm ci`,
   resolve Swift packages only from the committed `Package.resolved` files, and
   consume the recorded native selections. Dependency refresh belongs in
   maintenance.
3. **Installed apps** install no packages. The Pi Durable SDK, the ACP adapters
   and everything else Woven Matter runs with Node change only with an app
   release. Agent CLIs are the person's own and follow the rules below.

## What each record means

| Record | Kind | Updated by |
| --- | --- | --- |
| `package.json` minimum-only ranges (`>=version`) | Declaration. The floor is the current tested release; there is no upper cap on stable releases. | Maintenance PRs raise floors, including majors |
| `default-agent/package-lock.json`, `channels/package-lock.json`, `adapters/package-lock.json` | Exact tested snapshot of what ships, with integrity hashes, installed with `npm ci --omit=dev --omit=optional` | The same PRs |
| `scripts/build-npm/package-lock.json` | The repairs to the npm that builds the app. Never ships | The same PRs |
| `library/Package.resolved` | The library's Swift graph, including swift-crypto and swift-asn1 | `swift package resolve --package-path library` during maintenance |
| `docs/assets/lucide-provenance.json` | Lucide icon source and recorded selection: the `LucideGlyph` names and the channel icons | `scripts/lucide-icons.py --version X` regenerates the icons, the channel icons' search words, the license and the provenance together |
| `server/Package.resolved` | The server's Swift graph: swift-nio, swift-crypto and their transitive packages (swift-asn1, swift-atomics, swift-collections, swift-system) | `swift package resolve` during maintenance |
| `app/Package.resolved` (and its copy in the Xcode workspace) | The app's combined SwiftPM/Xcode graph: Sparkle plus the server's graph, which the app links at its server entry | `xcodebuild -resolvePackageDependencies` during maintenance, after `server/Package.resolved` |
| `ios/Package.resolved` | The iPhone and iPad packages' Swift graph: the server's, which `WovenDevice` brings into resolution by depending on the server's core; the core links none of it, so an iOS build has no NIO or swift-crypto | `swift package resolve --package-path ios` during maintenance, after `server/Package.resolved`; the pins must equal the server's |
| `ios/Runtime/package-lock.json` | esbuild, which bundles the on-device Pi Durable SDK from `default-agent/package-lock.json` (`ios/Runtime/README.md`) | Maintenance PR, with the bundle rebuilt and checked |
| `default-agent/.node-version` and the Node checksums in `scripts/prepare-default-agent.sh` | One current stable Node release and its official macOS archive SHA-256 values | Maintenance PR, all copies together |
| `scripts/build-npm/npm-version.json` | The archive of the npm that builds the app, and its registry integrity | Maintenance PR |
| `server/linux-build.json` | The swift.org macOS toolchain package (SHA-256 and signer), the Static Linux SDK archive SHA-256, the SQLite amalgamation SHA-256, and the Linux Node archives' SHA-256 (the release in `default-agent/.node-version`) for the Linux `woven-server` release the Mac app carries | Maintenance PR, all together; the toolchain and SDK must be the same Swift release |
| `default-agent/browser-build.json` | Chrome Headless Shell matched to the locked Playwright runtime for Mac and Linux on Intel and ARM. The build verifies both Linux archives and the Mac one for the architecture it builds, and bundles only that Mac one, with its license. A Linux install downloads its architecture’s archive, checks it against this record and unpacks it with the bundled Playwright. | Refresh all four SHA-256 values from Playwright’s corresponding Chrome for Testing archives with each browser change. The Node test and build check the selected release. Validate the signed Mac helper and a Linux install for each architecture. |
| `app/Automation/cua-version.json` | Exact Cua Driver archive/executable digests, source and signing identity | Maintenance PR with desktop acceptance |
| `app/Browser/cef-version.json` | Exact CEF SDK and archive SHA-1 values per architecture, SHA-256 of the Apple silicon media framework and notices bound to that SDK | Maintenance PR |
| `app/Updater/sparkle-version.json` and the Xcode Sparkle revision | Release, exact commit, and tools archive SHA-256 for the updater | Maintenance PR, both together |

## Build selections and compatibility boundaries

Security-critical runtimes keep verified exact selections. Ordinary libraries
use minimum-only ranges with their resolved versions recorded in lockfiles.
Maintenance checks both for newer releases; recorded does not mean frozen.

- **Swift packages.** The server uses `apple/swift-nio` for its WebSocket
  server and client on macOS and Linux alike, and `apple/swift-crypto`
  only on Linux, as the replacement for CryptoKit (every use is
  `#if canImport(CryptoKit) … #else import Crypto`, and the product is
  conditioned on `.linux`, so Apple builds never compile it). Both are
  minimum-only ranges (`"x.y.z"..<"1000.0.0"`). `protocol/` has no
  dependencies. Never hand-edit a `Package.resolved`: run
  `swift package resolve --package-path library` and
  `swift package resolve --package-path server`, then
  `xcodebuild -resolvePackageDependencies` for the app, so all graphs
  agree. Tests use `--force-resolved-versions` and app builds use
  `-onlyUsePackageVersionsFromResolvedFile`, so nothing selects new versions
  during a build. On Linux, `CSQLite` links the distribution's SQLite for tests
  (`libsqlite3-dev`, FTS5 and JSON required).
- **The Linux server** (`woven-server`). `scripts/prepare-linux-server.sh`
  cross-compiles it on the Mac, statically linked against musl, for x86_64
  and aarch64, with the swift.org toolchain (unpacked from its signed package,
  never installed; swift.org publishes no checksum for it, so its SHA-256 and
  the Developer ID signer are recorded) and the Static Linux SDK (checksum
  from swift.org's release list, verified again by `swift sdk install`). Xcode's
  compiler cannot use that SDK. SQLite is the recorded amalgamation, compiled
  with FTS5 and math functions. This is an exact selection because the binary
  is fully static. The app carries only that binary for each architecture
  (`linux-<arch>/woven-server`, uncompressed so update patches stay small)
  and `node.json`, the Node release of `default-agent/.node-version` with the
  Linux archives' SHA-256 from
  `server/linux-build.json`. An install sends the binary with the Mac's own
  Pi Durable (without its macOS Node), channel runtime, ACP adapters and harness files;
  their packages are plain JavaScript and identical on both systems. The
  target downloads the official Linux Node from nodejs.org, verifies that
  SHA-256 before using it and unpacks only `bin/node` and its license. The script downloads both Linux Node archives too,
  so a build proves the recorded checksums. Release builds always build it;
  Debug builds copy one already built. Maintenance moves the toolchain and SDK
  together. A Linux machine receives a new binary only from an updated Mac app.
- **Node** runs Pi Durable, the channel runtime and the ACP adapters. It ships
  without npm. Select the newest stable release, including
  Current; do not restrict selection to LTS. Exclude nightlies and
  prereleases. CI and release builds use the same release
  (`node-version-file: default-agent/.node-version`); `scripts/test-changes.sh`
  runs the Node suites through `scripts/with-pinned-node.sh`, which on a Mac
  with another default Node uses the checksummed copy
  `prepare-default-agent.sh` caches.
- **Build npm** installs the committed lockfiles while the app is built, and
  never ships. It is selected independently of the Node archive, whose bundled npm
  may lag. `scripts/build-npm/prepare-npm.mjs` verifies the recorded npm archive
  integrity and applies the locked vendor repairs beside it
  (glob, minimatch, postcss-selector-parser and tar). npm ignores overrides
  for its bundled dependencies, so the replacement is explicit. Its
  copy of tar stays at the latest compatible patch, 7.5.24. npm's pacote
  pipes archives into the writable stream returned by `tar.x(options)`.
  The next major needs an input and returns a promise, which breaks every
  install. This patch leaves known archive handling advisories open. They reach
  only the building Mac, where npm unpacks the archives the lockfiles name,
  each checked against its recorded integrity first. `scripts/release-check.py`
  reports them as build tooling. It audits only the repairs' lockfile: npm's
  other bundled packages have none, so look those up in OSV on each refresh.
  On each refresh check npm and pacote for support for the current tar API,
  check for security backports and remove each repair once npm ships a secure
  version. Validate the prepared npm with a clean locked production install
  and a disposable registry package install. No global npm or active Node
  tree changes.
- **CEF** is compiled and signed into the app. The newest stable build is
  always proposed: Chromium ships security fixes only on its current major.
  The upstream SDK omits H.264 and AAC. Chromium recognizes and parses the
  streams. Only macOS decodes them, using VideoToolbox and AudioToolbox.
  Keep FFmpeg's Chromium configuration and leave OpenH264 disabled. Do not
  introduce bundled H.264 or AAC implementations without a separate review
  of redistribution rights. For each SDK change, review the Mac media patch,
  build from the exact source commits on the release Mac and commit the
  resulting checksum in the same maintenance PR. Follow the
  [browser build and playback checks](design/embedded-browser.md#build-and-maintenance).
  Release builds require the verified result. Debug builds can use stock CEF
  without these codecs when the media build is absent. An urgent Chromium
  security update can explicitly set `mediaSHA256` to `"omitted"` in the
  reviewed pin. This ships stock CEF and suspends playback until a follow-up
  maintenance PR restores the media build.
- **Sparkle** delivers every later fix, so the Xcode project requires the exact
  release commit, and its signing tools come from the same release record.
- **Cua Driver** runs Woven's `computer` tool. Codex's own Computer Use plugin
  comes from the person's installation and is never bundled. This exact Cua selection
  is required because it executes desktop input under the app's macOS
  permissions. `scripts/prepare-cua.py` verifies the download and executable,
  preserves the upstream signature, and bundles only the self-contained
  universal executable and notices. Builds never run an upstream installer.
  Maintenance checks Cua's non-nightly release channel (upstream marks plain
  SemVer driver releases as GitHub prereleases; they are stable) and refreshes
  every record and notice together.
- **Pi family and Chord** must resolve to one release, taken as upstream ships
  it: the versions Pi and Chord pin themselves are not overridden. A known
  vulnerability in one of those pins is reported at release time rather than
  patched inside the package.
- **Claude Agent SDK** ships as its JavaScript library only. Its optional
  per-platform packages, each a copy of the Claude Code executable, are never
  installed (`npm ci --omit=optional`) or shipped. Pi Durable and channels run
  the machine's installed Claude Code (`claude` on the path) for queries and
  for its sign-in, so the Claude subscription needs Claude Code installed there.
- **ACP adapters** (`adapters/`) are the two connectors as their releases publish
  them, from `agentclientprotocol`, with the minimum-only ranges and lockfile of
  any other project here. Their optional packages are builds of Codex and Claude
  Code for each platform. None is ever installed or shipped: the server names the
  person's own CLI (`CODEX_PATH`, `CLAUDE_CODE_EXECUTABLE`). The adapters
  have a Claude Agent SDK of their own, at the version they pin. An adapter can
  need a CLI newer than the one installed, and then says so in the chat. Maintenance
  takes each release after `adapters/test`, which starts both with a stand-in
  CLI, and a chat with each current CLI.
- **Channel runtime** (`channels/`) declares the same Pi family, Chord, Claude Agent
  SDK and ws selections as `default-agent` for its type check and tests. At
  run time it never loads its own copy of the SDK packages: it resolves them from the copy Pi Durable bundles
  (`channels/src/pi-durable-sdk.ts`), and packaging removes the duplicate
  (`scripts/prune-channels-sdk.py`). Channel tools use
  programs already installed on their machine.

## What ships, and what installed apps install

`scripts/prepare-default-agent.sh`, `prepare-channels.sh` and
`prepare-adapters.sh` put the three locked graphs into the app, and a Linux
install sends the same files. `scripts/verify-js-payload.py <Resources>` holds a
built app to this checkout's lockfiles: the app carries the same lockfiles, and
exactly their production packages by place, name and version, without development
or optional ones, a package manager or a vendor CLI build. So the audit of the lockfiles is the audit of what ships. Release validation
(`scripts/validate-native-app.sh`) runs it; `--list` prints the inventory.

An installed machine never installs or updates a package. What earlier releases
downloaded there (ACP connectors and Pi Durable SDK updates) stays and is
ignored, even where it is newer than the bundle: the next release brings the
newer version.

Agent CLIs are the person's own installs: Woven Matter installs a missing one
with its vendor's official installer and updates it with what owns it (the
vendor's own command, `brew upgrade` or `npm install --global`), so it records
no CLI selection. One it cannot prove the owner of it leaves alone.
`harnesses/catalog.json` sets no minimum versions for them: install and update
always take the latest of the channel the installation follows. Its `needs`
names what Woven Matter runs a CLI through, looked for in the CLI's own help, so
a CLI without it is reported from evidence rather than from a version. Both come
only from an explicit Settings action. There is no background updater.

## Runtime data

Usage API estimates read LiteLLM's public model price file at run time, only
after someone turns them on. It is display data, not code: parsed as untrusted
JSON, size-limited, cached for a day, and never bundled or used for billing.
There is no pinned selection to maintain.

## Source maintenance

The daily Woven Matter task runs at **6 AM Eastern** (`America/New_York`).
Manual maintenance follows the same procedure. Keep scheduling outside GitHub
and the repository. Do not add Dependabot.

1. Start from current `origin/main` in an isolated worktree. Check for the
   existing open dependency maintenance PR targeting `main`. Preserve its
   pending work and review feedback when bringing it up to date.
2. Run `scripts/release-check.py` on the Mac. Read the report even on exit 0.
   Review every desktop record above, including direct development packages,
   exact action pins, image and toolchain copies, and the runner choices below.
   Retry incomplete lookups and report unresolved gaps. Never infer that a
   missing result means a selection is current. Leave `ios/` alone.
3. Update all available stable top-level selections together, including majors.
   Take upstream packages with their own pins. Keep Pi and Chord on one fully
   published release. Use package managers for lockfiles and Swift graphs.
   Regenerate and verify checksums, signatures, notices, generated resources
   and provenance together. Check all copies against each other.
4. Review breaking changes, including 0.x minors, adapt affected code and run
   `scripts/test-changes.sh` plus the relevant platform checks above. Rerun
   the full report. Explain any deferred update and its compatibility or
   security reason, findings, and validation results in the PR.
5. Update that same open PR or create one if needed. With no changes, open
   nothing. Leave merge to a person after CI and review. This task has no
   authority to release, install, publish or deploy.

## GitHub Actions

Read-only CI and analytics helpers follow their upstream default branch
(`@main`). Workflows holding write tokens or signing material pin the exact
current release commit, with a comment naming the reason: `release.yml` and
`pr-author.yml`. Maintenance reviews those SHAs against current releases.
The Swift job runs in the official `swift` container image of the release
recorded in `server/linux-build.json`. Only main seeds the shared build cache,
keyed by workflow, toolchain record, Swift manifests and lockfiles. PRs
restore it when available and always rebuild the selected tests with frozen
resolution. Static checks and Node suites use the Ubuntu runner directly.
Both test jobs use the recorded Node release.

Desktop jobs (release signing, desktop validation)
use the `xcode-27` image with `DEVELOPER_DIR` set to Xcode 27.3, the
toolchain the app is developed with. Review newer stable Xcode releases and
runner labels during maintenance.

## Releases

Run `scripts/release-check.py --security-only` on the Mac at the selected
release commit. It reads the npm audits of the lockfiles that ship and, listed
apart as build tooling, of the repairs to the npm that builds the app, Swift advisories
from OSV and the Node security flags for the pinned major. A newer Node
release alone is informational. Ordinary version lookups, including the CEF
build index, run only during maintenance. Release preparation never refreshes
dependencies, opens a maintenance PR or waits for one to merge.

Both modes print a report and use these exit codes.

- **0** means all requested checks completed without security findings.
  Ordinary updates may still be listed.
- **1** means findings need triage. Check the advisory, severity, evidence
  of exploitation and whether affected code ships. Report low and moderate
  findings without delaying release. Hold for a confirmed high or critical
  issue affecting shipped code or a known exploited vulnerability. Check
  exploitation separately, including for lower severity findings. The script
  does not determine exploitability or grant approval.
- **2** means at least one requested check was incomplete, even if others
  found vulnerabilities. Retry the required checks. Hold if the security
  check remains incomplete. A failed daily freshness lookup does not block
  a release.

Packaging uses the committed lockfiles, frozen Swift graphs and runtime
records. A release request or configured release schedule starts the same
process. It publishes after private verification of the draft and artifacts.
Dependency maintenance alone never triggers publication.

## Delivery

Merging source changes updates nothing that is already installed. Node, CEF,
Sparkle, Cua Driver, the Pi Durable SDK, the ACP adapters and the Linux server reach
installed machines only in a signed app release. Deployment to a machine
still requires an explicit request.
