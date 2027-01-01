# Repository guidance

- Use the repository-configured GitHub SSH identity; never use the GitHub connector.
- Never initiate or operate account login, device authorization, or authentication
  UI. Release authorization does not authorize authentication recovery. Use only
  existing credentials; never run `gh auth login`, `refresh`, `logout`, or `switch`.
  A sandboxed `gh` failure does not prove a missing or invalid credential. Retry
  the read-only `scripts/check-release-access.sh` through the approved execution
  permission path; if it still fails, stop and report the blocker to the user.
- [The architecture](docs/ARCHITECTURE.md) is the contract: the library, the
  background server and the thin UI, and the rules they keep. A change that
  breaks one of its rules is wrong even if it works.
- No version numbers inside the codebase: not on schemas, protocols, routes,
  tables, files, types, capabilities or features. Only the app has a version.
- Build and launch: `scripts/build_and_run.sh --instance NAME`. Each instance
  has its own bundle identifier, its own data folder and its own server. It
  never reads or changes the data of an installed app. Its server stays off
  the tailnet. For the Simulator, or two instances on one Mac, use
  `--loopback PORT`, which opens it on `127.0.0.1` alone. `--port PORT` puts it
  on the person's live tailnet: use it only when the work needs another device.
  `--plan` prints the instance's profile without building.
- Tests never ask the live Tailscale, through its command line or its local
  API: give them `StandInTailnet` or a stand-in for what Tailscale answers.
- Follow [the style guide](docs/STYLE_GUIDE.md). Use “channels” everywhere: UI,
  prompts, docs, code, wire names and storage. The name earlier releases gave
  them stays only in `ChannelsConversion.swift`, the app's
  `ChannelsPreferenceConversion.swift` and `WovenAppLink.swift` and their
  tests, and in the names of what those releases installed, which
  `ChannelsHost.swift`, `LinuxInstall.swift` and `channels/src/carry.ts` clean
  up. The Lucide `bot` icon and the `WovenMatter-Bot` web user agent are other
  uses of the word: leave them as they are.
- Validate: `scripts/test-changes.sh`. It checks the tree and tests the server
  (including `library/` and `protocol/`), Pi Durable, the channels runtime
  (`channels/`) and the ACP adapters (`adapters/`).
  Macs also build the iOS server core and run iOS package tests. See
  CONTRIBUTING.md for Linux CI scope. Set `WOVEN_SWIFT_SCRATCH_PATH` for
  a separate Swift build folder. Tests must not consume provider services.
- Keep one-off audit reports, generated coverage inventories, and review evidence
  out of Git. Record results in PR descriptions or external build artifacts.
- A desktop release request or configured release schedule starts the same
  process through publication. Follow `.agents/skills/cut-release-wovenmatter/SKILL.md`.
  Build locally, sign and notarize on GitHub, verify privately, publish and
  confirm public state without asking for approval of the version or notes.
  Installation and delivery outside the release still require an explicit request.
- Validate the iPhone and iPad app in `ios/` with `scripts/test-ios.sh`.
  Its TestFlight and App Store builds follow `ios/README.md` independently
  of desktop releases. Use the iOS tooling only for iOS delivery.

## Dependencies

Follow [the dependency policy](docs/DEPENDENCIES.md).

- Stay current. Declare ordinary npm dependencies with minimum-only ranges
  (`>=version`) whose floor is the tested release; newer stable majors remain
  eligible. Never leave a dependency on an old version or major without a reason.
- An exact or narrowed selection needs a concrete security or core-function
  reason, documented beside it and in `docs/DEPENDENCIES.md`. It also needs
  a documented maintenance process and a stated validation boundary.
- Lockfiles, `app/Package.resolved`, `server/Package.resolved`, and the Node,
  CEF, Sparkle and Linux build records are required. Builds and tests consume
  the committed package graphs (`npm ci`, frozen Swift resolution) and runtime
  records. Change recorded selections through maintenance refresh and
  regenerate dependent provenance in the same change. Never hand-edit a
  `Package.resolved`; use package-manager tooling.
- Keep checksums, signatures, updater keys, and provenance. Keep every copy of
  one selection in sync and verify that the records agree before proposing updates.
- Read-only workflow helpers may track `@main`. Workflows with write tokens or
  signing material use exact current release SHAs, reviewed during maintenance.
- Do not add Dependabot or GitHub-hosted dependency-proposal jobs. Scheduled
  dependency upkeep belongs in Codex or on an owned machine, configured
  separately from repository CI.
- Bundled signed or offline components reach users only through app delivery.
- Desktop release preparation uses only `scripts/release-check.py --security-only` on
  the Mac against the exact release commit. Report ordinary findings, hold for
  confirmed serious exposure in shipped code, known exploitation or incomplete
  required checks after retry. Consume committed selections. Keep freshness
  checks, updates and dependency PRs in maintenance. Never wait for a merge
  or trigger, rerun or wait for CI as part of release preparation.
