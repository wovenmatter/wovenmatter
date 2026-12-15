---
name: cut-release-wovenmatter
description: Cut, prepare, verify, and publish a WovenMatter macOS release.
---

Desktop releases build on the Mac. Leave `ios/` alone. Use existing credentials
only. Run the access check below first. Use the committed graphs and runtime
records. Never check freshness, update dependencies, open maintenance PRs, wait
for merges or run or wait for CI during release preparation. Only the tag's
signing and notarization workflow is awaited.

## Security assessment for either path

Use only `scripts/release-check.py --security-only` on the exact clean source.
This requires the companion security-only checker change. The legacy checker
ignores flags, so confirm support before invoking it. Hold if missing.
Report every finding with severity, shipped exposure and recommendation.
Exit 0 means the checks completed without security findings. Exit 1 requires
the release agent to assess each advisory, including evidence of exploitation
at any severity. Report low and moderate findings without delaying release
unless exploitation is known. Hold for known exploitation,
confirmed serious (high or critical) exposure in shipped code, or unresolved
risk. Continue only with a documented nonblocking conclusion. On exit 2 retry
once after 30 seconds and hold if required checks remain incomplete. Stop on
other errors. Never patch dependencies during a release.

## Scheduled Mac Mini job only

Only a run initiated by the separately authorized scheduled automation has
standing authority. A time of day, an ordinary release request or possession
of these instructions grants none. Do not ask Trey for notes approval in
that job. Never pass `--approved-notes` or recover a failed draft automatically.

1. Fetch main and create a dedicated clean detached worktree at the fetched
   `origin/main` SHA. From there run `scripts/scheduled-release.py plan`.
   It checks access, ancestry, public baseline, conflicts and security. Stop
   on unchanged source or any failure. Every advance counts, even docs alone.
2. Inspect the printed commit range, triage the report and write notes outside
   the checkout using the format below. Keep the same checkout and plan token.
3. Run `scripts/scheduled-release.py execute --standing-authority --plan TOKEN --notes /absolute/path/to/notes.md`.
   Add `--triaged-nonblocking` only for exit 1 after documenting why every
   finding is nonblocking. The runner repeats the assessment and checks its
   digest. It owns build, private upload, signing wait, verification,
   publication under `--scheduled-notes` and readback. Never invoke that
   internal flag directly. Stop and report conflicts, failures or uncertain
   publication state. Leave drafts and tags intact for diagnosis.
4. Report the range, version, findings, verification and public URL or hold
   reason. Remove only the dedicated worktree created for this run.

## Manual release

Use a supplied version as given. Otherwise choose an unused semantic version
from the changes since the previous public release. State it and ask if ambiguous.
Assess security on current main. Run `scripts/cut-release.sh build X.Y.Z` and
check that its printed SHA matches the assessed commit. If main moved, assess
the actual build commit and revise the description before proceeding.
Review the description with Trey. After the build succeeds and Trey explicitly
approves the exact notes for that commit, run `scripts/cut-release.sh ship X.Y.Z`.
This uploads the checked build to a private draft and pushes the annotated
tag for signing. Verify privately before publishing. Neither a requested
version nor approval for a previous release counts as notes approval.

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

For manual releases only, if the signing workflow fails, find the cause, fix it on main, delete the
unpublished tag, and build and ship again with the same version; only a published
version is final. Never publish two releases with the same version. Its six named
phase steps show live progress and record per-phase timings; the failing step and
its `release-timing` lines show where it stopped. A new attempt builds and ships
again; it never resumes a failed phase. Diagnose before retrying; do not
substitute repeated builds for diagnosis.

After a successful run, verify with
`scripts/publish-release.sh --verify-only vX.Y.Z EXPECTED_COMMIT_SHA`. It checks
source, workflow, assets, checksums, signing, notarization and Gatekeeper, and
keeps downloaded bytes, never results, in a private local store; the later
`--approved-notes` run rehashes them, repeats every check, and refuses a draft or
asset changed since verification. Do not clear that store between the two runs.

Approval of the exact description persists for the same release; do not request it
again merely because the build finished. Publication still requires a successful
workflow and standard artifact verification.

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

Verify the link matches an asset on the release. Include the badge in the full
description presented for approval. An explicitly requested description edit to
an already-published release can use `gh release edit --notes-file`; it does not
require rebuilding or changing the tag or assets.

Write in plain, natural language and say concretely what users can now do or
what works better. Keep implementation details out unless they materially affect
users. Do not claim unverified functionality or pad the notes with internal
maintenance. If a change requires an upgrade action, explain it in the relevant
bullet. Distinguish agent tools from conversation permissions instead of
referring to both with an ambiguous phrase such as "Full access."

## Manual approval and publication

Save the description in a UTF-8 Markdown file and update the private draft with
`gh release edit vX.Y.Z --notes-file /absolute/path/to/notes.md`. Present the full
description to Trey along with the exact commit, validation result, and draft
URL. If that exact description has not already been approved, stop and wait for
his explicit approval; leave the release private. Apply requested edits and show
the revised description for approval. Any later change to the description or
release commit requires fresh approval.

Only after approval, publish with
`scripts/publish-release.sh --approved-notes /absolute/path/to/notes.md vX.Y.Z EXPECTED_COMMIT_SHA`.
This option attests that Trey approved that exact description for this release;
never supply it preemptively. The script publishes the supplied text and repeats
artifact verification. Its default invocation only verifies and leaves the draft
private. Never bypass this gate with direct GitHub publication commands.

## Readback for either path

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
  One that fails to build or verify ships the release without it; never
  rebuild it by hand.
- Build the DMG in two steps (uncompressed image, then LZMA `ULMO`); no size cap
  or compression retries.
- Keep both notarization submissions: the app's own stapled ticket is required
  inside the DMG.
- Keep feed and archive signatures, provenance, the exact asset inventory,
  checksums, notarization, Gatekeeper, full-update and assembled update
  reconstruction checks.
