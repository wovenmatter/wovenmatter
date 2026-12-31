# Desktop updates

The Mac app updates itself with the Sparkle release recorded in
`app/Updater/sparkle-version.json`, which also records the exact commit the
Xcode project requires and the SHA-256 of the signing tools archive; see
[the dependency policy](DEPENDENCIES.md). Settings > Updates checks for and
installs updates; checks are manual.

Each release offers the full disk image and an assembled update, which lets an
app on any earlier release download only what changed since its own build.

## Assembled updates

The assembled update is two files: a pack and its signed index,
`assembly.json` (`app/App/Platform/UpdateAssembly.swift`). The pack holds every
file of the app, each compressed on its own and in path order; a patch from the
previous release's copy of each larger file that changed; the app's manifest;
and a small feed. The manifest lists every file, link and folder with its mode
and SHA-256, where its compressed copy is, and a chain of patches for each
larger file, oldest first, each turning one earlier copy into the next. A
release continues the published release's chains, so the links of older
releases stay in their own packs; a chain that would cost more than the whole
file is cut from the front.

Before Sparkle checks, the updater fetches `assembly.json` beside the main
feed, verifies its signature with the app's update key, and hashes the
installed app. Each file the app already has, at any path, is copied from it;
any other file is fetched as the cheaper of its patch chain from a copy the
app has or its compressed copy, by byte range, a few ranges at a time. Every
piece, every file and the result are checked against the signed hashes. The
result is one canonical archive of the new app (deterministic tar: fixed owner
and time, members in byte order of their paths), exactly the bytes the release
signed. The updater serves it with the pack's feed to Sparkle over loopback, as
Sparkle downloads only web links, and Sparkle checks the feed and archive
signatures, unpacks the archive and installs it like any download. When the
fetch would not be clearly smaller than the disk image (85%), the release has
no assembled update, the disk lacks room, assembling takes too long (30
seconds for an update another machine asked for, five minutes otherwise), or
anything fails, the check uses the main feed as before. An assembled update
that Sparkle fails to download or verify is checked again with the main feed
once Sparkle's installer has exited (three seconds), in the background for an
update another machine asked for. Checking
again while Sparkle shows an update brings that update forward. An update
another machine asked for that has not started downloading within 75 seconds
is reported as failed, and its check then downloads nothing. Downloaded updates
are kept when installation is postponed.

Release signing keeps unchanged code byte for byte: an item whose code
directory hashes (every architecture) match its copy in the published release
keeps that copy's signed bytes, so a new signature never makes unchanged code
download again.

Names with non-ASCII characters are refused when the pack is built: macOS
`tar` changes their Unicode form when it unpacks them, which would break the
app's signature. A release with one fails. The release pipeline signs the archive and the feed with a
dedicated Ed25519 key. The public key is in Info.plist; the private key is the
`SPARKLE_PRIVATE_KEY` secret in the `release` environment. Keep a secure
offline backup of it and never rotate it casually: installed apps trust that
public key.

The disk image on each release page installs the app by hand. Source maps are
left out of packaging; executable code, licenses and vendor signatures stay
intact.

`python3 scripts/test-updates.py` first checks that patches rebuild their
files, stay small and are made quickly, repetitive files included
(`scripts/test-support/UpdatePatchTests.swift`, which `scripts/test-changes.sh`
also runs on a Mac). It then checks the update paths offline with real
signed disk images and the production generator flags: the full image and the
assembled update each reconstruct the signed app, and a tampered archive or
index, a stray file and a wrong source revision are refused. A fixture app on
build 1 then updates itself to build 3 as the app does: it assembles the update
over loopback HTTP (its large file through the patch chain 1→2→3), Sparkle
installs it and relaunches build 3, and the installed app must match the
release; an index signed by another key and a tampered pack are refused.

Reference: [publishing](https://sparkle-project.org/documentation/publishing/).

## Release pipeline

Release preparation consumes committed selections and runs only the read-only
`scripts/release-check.py --security-only` assessment locally. Report low and
moderate findings. Triage
exit 1 and hold for known exploitation, confirmed serious risk in shipped code
or unresolved risk. Retry incomplete checks (exit 2) once, then hold on
continued failure. Freshness checks and dependency PRs belong to maintenance.
Release preparation never waits for merges or CI.

A release request and a configured release schedule both run
`scripts/release.py plan` and `scripts/release.py execute --plan TOKEN --notes FILE`.
Execution publishes after private verification without another prompt. The
runner compares the latest public stable tag with the
fetched main SHA. No advance means no release. Any advance counts, including
documentation. Increment the patch digit, carrying into the minor number
(0.6.9 to 0.7.0 and 0.9.9 to 0.10.0). Never select 1.0 automatically.

The plan binds the public release ID, tag and commit, target version, main
commit and security report. Later main advances wait for the next run. The
Mac holds one local release lock throughout execution. A draft for the
planned tag stops a new run. Drafts for other tags are left alone. Before
publication the runner requires exactly one draft for the planned tag,
with the ID and source commit it recorded. Conflicting tags, changed
baselines and signing failures stop the run. Preserve failed drafts and tags
for diagnosis. After fixing a failed build, follow the release skill to retry
through the same runner. The runner checks the signed assets again immediately
before publication and reads back the public release and exact notes.

The runner checks the repository SSH identity and GitHub CLI account before
the build. It checks again before creating the draft. Desktop builds use
Xcode’s `netrc` package provider to keep SwiftPM out of Keychain. The public
packages need no credentials or `~/.netrc` file. On the release Mac, leave
GitHub credentials out of that file so these downloads stay anonymous.

`scripts/cut-release.sh build X.Y.Z` makes a fresh
worktree of the selected main commit on this Mac and compiles the production
Release app with an ad-hoc signature and the release version, build number and
source revision. The compile builds everything the app carries, including the
Linux `woven-server` for x86_64 and aarch64 and the Linux Node record
(`scripts/prepare-linux-server.sh`, into `Contents/Resources/linux-server`).
The Mac installs that server on Linux machines over SSH with its own Pi
Durable, channel runtime and harness files, and the machine downloads its Node
from nodejs.org and its Chromium from Playwright's CDN. The script then runs the
native app checks. `scripts/cut-release.sh ship X.Y.Z` creates a private draft.
GitHub can take time to find it by tag. The Mac retries a missing lookup every
five seconds for up to a minute and checks the draft ID, tag, commit and empty asset
list before uploading the zipped app and build record (version, build, commit,
SHA-256). Before pushing the `vX.Y.Z` tag, it checks the same draft again,
allowing the same delay for both assets and their SHA-256 digests to appear.
A mismatch stops the run immediately. Only the read checks are repeated.

The tag starts `.github/workflows/release.yml`. It compiles nothing: it
downloads the app, checks the record against the tag, and runs six visible
phases: import; re-sign with Developer ID and validate; notarize the app;
create and sign the disk image; notarize the disk image; and generate the
signed feed and assembled update, the provenance record (`release-build.json`), checksums
and the reconstruction check. Re-signing replaces every ad-hoc signature,
innermost code first, keeping each item's identifier and entitlements; vendor
Developer ID signatures are left as they are, and Sparkle is signed by
`scripts/sign-release-updater.sh`. The signed app's entitlements must match
their source files before anything reaches Apple. Each step receives only the
secrets it uses and repeats the source, tag and clean-tree checks, and each
phase accepts only the work of the one before it. A failed run is fixed and
run again; nothing resumes a failed phase. Finally the unsigned input is
removed from the draft and the signed artifacts are uploaded.

Both notarization submissions remain: the full update must carry the app's own
stapled ticket, which offline installs rely on, and stapling it inside an
already notarized image would change the image's bytes.

The disk image is built in two steps: the staging folder is copied into an
uncompressed image, which is then converted to LZMA (`ULMO`)
(`scripts/create-release-dmg.sh`). Compressing straight from the folder
leaves data the image's block map never references, about a third of the
image.

Before any signing key reaches the runner, `scripts/prepare-previous-release.py`
downloads the signed disk image of the latest published release, never a draft
or prerelease, and the `assembly.json` and pack of the newest published release
that has an assembled update (the same release, or an earlier one when the
latest has none), and checks each against its release's `SHA256SUMS.txt`; a
mismatch stops the release. Signing
(`scripts/resign-release-app.py`) keeps the signed bytes of code unchanged
since that image. No published release, a latest release without a record or
with a build not older than the new one, or no published assembled update at
all stops the release.

The feed is generated once, after the disk image is signed, notarized and
stapled, with only that image and `--maximum-deltas 0`: releases offer no
Sparkle deltas, which work only from the one release before.

After the feed is signed, `scripts/build-update-assembly.py` builds the
assembled update from the notarized disk image's app, using the copy the
full-update check made and verified (`scripts/update-assembly.sh`,
which compiles `scripts/update-assembly.swift` with the app's own
`UpdateAssembly.swift`), with patches from the published release's app and
chains continued from the newest published `assembly.json`. A file that pack
already holds is copied from it, checked against its signed piece hash, so only
new and changed files are compressed, largest first. Every larger changed file
gets its patch. The builder indexes every eighth byte of the old file and
scans the new file byte by byte to find matching runs. It applies each patch
and compares the result to the new file before compressing the patch. A
failure stops the release. The 30-minute limit covers the entire assembly
and verification process, including releases that replace both browsers.
The signed archive is then rebuilt as a client
would, from nothing (every file from the new pack alone) and from the published
release's app; each must match its signed length and SHA-256, and the rebuild
from nothing must equal the signed file byte for byte. At the same
time it is unpacked with `/usr/bin/tar` as Sparkle unpacks it, and must pass the
trust checks and match the signed app file for file. The archive itself is never
uploaded. An assembled update that fails to build or verify, passes the
guard, or that the published release's app would not use (a download not
clearly smaller than the disk image) fails the release: without one every
installed app downloads the whole disk image.

The exact asset inventory is the two names of the disk image (one with the
build number for the feed, one without for the download link), the pack and
`assembly.json` named in `release-build.json`'s `assembly_assets`, `appcast.xml`,
`release-build.json` and `SHA256SUMS.txt`; anything else fails the release.
The index must name the release's version, build, pack and disk image length,
and its signature and the pack's manifest and feed are verified with the
update signatures.
The update is mounted, its app verified, then copied as an installer would and
compared with the original, including contents, modes, symlinks and ticket
files.

`scripts/publish-release.sh` keeps downloaded draft bytes in a private local
store, `~/Library/Caches/WovenMatter/ReleaseArtifacts/OWNER/REPO/RELEASE_ID-COMMIT`,
so `--verify-only` followed by publication downloads each file once.
Only bytes are stored, never a verification result. Every run reads fresh
GitHub asset metadata, rehashes each copy, and discards corrupt, partial, or
replaced bytes. A release that is not a private draft is refused before any
download. The script then repeats every checksum, provenance, update-signature,
Developer ID, notarization and Gatekeeper check. Directly before publication
the release ID, draft state, and every asset ID, size, digest, and upload time
must still match the verified snapshot. Afterward the published description
must match the supplied file exactly; only CRLF line endings are normalized.
The store for that release is then removed. A store for an abandoned draft can
be deleted at any time.
