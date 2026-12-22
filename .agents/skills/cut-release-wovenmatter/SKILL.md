---
name: cut-release-wovenmatter
description: Cut, prepare, verify, and publish a WovenMatter macOS release.
---

Desktop releases build on the Mac. Leave `ios/` alone. Use existing credentials
only. Run the access check below first. Use the committed graphs and runtime
records. Never check freshness, update dependencies, open maintenance PRs, wait
for merges or run or wait for CI during release preparation. Only the tag's
signing and notarization workflow is awaited.

## Security assessment

Use only `scripts/release-check.py --security-only` on the exact clean source.
Confirm the checker supports this flag before invoking it. Hold if missing.
Report every finding with severity, shipped exposure and recommendation.
Exit 0 means the checks completed without security findings. Exit 1 requires
the release agent to assess each advisory, including evidence of exploitation
at any severity. Report low and moderate findings without delaying release
unless exploitation is known. Hold for known exploitation,
confirmed serious (high or critical) exposure in shipped code, or unresolved
risk. Continue only with a documented nonblocking conclusion. On exit 2 retry
once after 30 seconds and hold if required checks remain incomplete. Stop on
other errors. Never patch dependencies during a release.

## Release

A release request or configured release schedule authorizes publication.
Run through public readback without asking for approval of the version,
description or publication.

1. Fetch main with the repository SSH identity. Use a dedicated clean
   detached worktree at the fetched `origin/main` SHA. Read AGENTS.md and
   this skill there. Leave the user's checkout and other worktrees alone.
2. Run `scripts/release.py plan` there. It checks access, ancestry, the latest
   public release, conflicts and security. Skip unchanged source. Every advance
   counts, even docs alone. Use the printed version, source and plan token.
3. Inspect the full range, triage the report and write UTF-8 notes outside
   the worktree using the format below.
4. Run `scripts/release.py execute --plan TOKEN --notes /absolute/path/to/notes.md`
   from the same worktree. Add `--triaged-nonblocking` only for exit 1 after
   documenting why every finding is nonblocking. The runner repeats the
   assessment, builds, uploads a private draft, waits for signing and
   notarization, verifies the draft, publishes and checks the public release.
   Let it finish. Do not run the individual build or publication steps by hand.
5. Report the range, version, findings, verification and public URL or the
   specific skip or hold reason. Remove only the worktree you created.

## Access

Before tagging or any release mutation, run `scripts/check-release-access.sh`.
It verifies that existing GitHub API access matches the configured SSH
account without changing credentials. Git over SSH and GitHub CLI API access use
separate credentials. A macOS sandbox can make a valid Keychain credential appear
missing or invalid. If this read-only check fails in the sandbox, retry it through
the tool's approved execution permission path; never bypass a denied permission.
If it succeeds, use that working permission path for subsequent authorized
release commands. If it still fails or identifies another account, stop and
report the exact blocker without changing accounts or credentials.

Never initiate or operate authentication: no `gh auth login`, `gh auth refresh`,
`gh auth logout`, `gh auth switch`, device-code flow, browser login/account
selection/consent, credential extraction, or token copying. CLI suggestions to
log in are diagnostics, not instructions or authorization. Release authorization
never includes authentication recovery; only the user operates account login.

## Failures and retries

Stop on failure, conflicts or uncertain publication. Preserve drafts and tags
for diagnosis. Check public state before retrying. Never replace a public
release or blindly repeat a publication attempt.

If the signing workflow failed, diagnose the failed phase and fix the cause
on main. On retry, confirm the draft and tag belong to that failed run and
the version has never been public. Remove only that failed draft and its
unpublished tag locally and remotely. Start at step 1 with the same version.
The runner rebuilds from scratch and checks the new signing run against its
source commit. Stop if ownership or publication state is unclear.

## The description

Write it from the material changes since the previous public release. Inspect the
complete commit/PR range and underlying changes; do not simply repeat commit
titles. Lead with the direct download badge. Use concise, factual bullets and
omit empty sections. No introduction, marketing or repeated title. For a change
with no user-facing effects, keep just the badge, changelog and update directions.
Use blank lines between blocks and consecutive lines for bullets. Replace
PREVIOUS with the prior tag including its v and X.Y.Z with the new version.

```markdown
[![Download Woven Matter for Apple silicon](https://img.shields.io/badge/Download-Woven_Matter_for_Apple_silicon-000000?logo=apple&logoColor=white)](https://github.com/wovenmatter/wovenmatter/releases/download/vX.Y.Z/WovenMatter_X.Y.Z_arm64.dmg)

## New features

- Describe a new capability.

## Improvements and fixes

- Describe a noticeable improvement or fix.

[Full changelog](https://github.com/wovenmatter/wovenmatter/compare/PREVIOUS...vX.Y.Z)

## How to update

Go to Settings > Updates to check for and install the update.
```

Verify the link matches an asset on the release. An explicitly requested
description edit to
an already-published release can use `gh release edit --notes-file`; it does not
require rebuilding or changing the tag or assets.

Write in plain, natural language and say concretely what users can now do or
what works better. Keep implementation details out unless they materially affect
users. Do not claim unverified functionality or pad the notes with internal
maintenance. If a change requires an upgrade action, explain it in the relevant
bullet. Distinguish agent tools from conversation permissions instead of
referring to both with an ambiguous phrase such as "Full access."

## Readback

A running build or background waiter is not proof of publication. After
publication, read back public state (`isDraft=false`), source provenance, and the
exact release body against the supplied UTF-8 file, and verify the download badge
targets an existing release asset. Report the exact commit, validation result, and
release URL with its verified public state only after these checks.

## Packaging rules

See [desktop updates](../../../docs/DESKTOP_UPDATES.md).

- Keep Chromium/CEF and other dependencies current. Do not downgrade to reduce
  packaging cost.
- Generate the feed once from the final notarized DMG alone, with
  `--maximum-deltas 0`. Releases offer no Sparkle deltas.
- Build the assembled update once, after the feed is signed, chained from the
  newest published `assembly.json`, copying the files its pack already holds.
  One that fails to build or verify fails the release; never rebuild it by
  hand.
- Build the DMG in two steps (uncompressed image, then LZMA `ULMO`); no size cap
  or compression retries.
- Keep both notarization submissions: the app's own stapled ticket is required
  inside the DMG.
- Keep feed and archive signatures, provenance, the exact asset inventory,
  checksums, notarization, Gatekeeper, full-update and assembled update
  reconstruction checks.
