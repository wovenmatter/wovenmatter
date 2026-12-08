# Desktop updates

The Mac app updates itself with the Sparkle release recorded in
`app/Updater/sparkle-version.json`, which also records the exact commit the
Xcode project requires and the SHA-256 of the signing tools archive; see
[the dependency policy](DEPENDENCIES.md). Settings > Updates checks for and
installs updates; checks are manual.

Each release offers the full disk image, at most one binary delta from the
release before it, and an assembled update, which lets an app on any earlier
release download only what changed since its own build.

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
no assembled update, the disk lacks room, assembling takes too long (45
seconds for an update another machine asked for, five minutes otherwise), or
anything fails, the check uses the main feed as before. An assembled update
that Sparkle fails to install is checked again with the main feed. Checking
again while Sparkle shows an update brings that update forward. Downloaded updates are kept when installation is
postponed.

Release signing keeps unchanged code byte for byte: an item whose code
directory hashes (every architecture) match its copy in the published release
keeps that copy's signed bytes, so a new signature never makes unchanged code
download again.

Names with non-ASCII characters are refused when the pack is built: macOS
`tar` changes their Unicode form when it unpacks them, which would break the
app's signature. A release with one ships without an assembled update. The release pipeline signs the archive and the feed with a
dedicated Ed25519 key. The public key is in Info.plist; the private key is the
`SPARKLE_PRIVATE_KEY` secret in the `release` environment. Keep a secure
offline backup of it and never rotate it casually: installed apps trust that
public key.

The disk image on each release page installs the app by hand. Source maps are
left out of packaging; executable code, licenses and vendor signatures stay
intact.

`python3 scripts/test-updates.py` checks the update paths offline with real
signed disk images and the production generator flags: a delta from the
previous build, the full image and the assembled update each reconstruct the
signed app, and a tampered archive, delta or index, a delta against the wrong
base, a stray delta and a wrong source revision are refused. A fixture app on
build 1 then updates itself to build 3 as the app does: it assembles the update
over loopback HTTP (its large file through the patch chain 1→2→3), Sparkle
installs it and relaunches build 3, and the installed app must match the
release; an index signed by another key and a tampered pack are refused.

Reference: [publishing](https://sparkle-project.org/documentation/publishing/),
[delta updates](https://sparkle-project.org/documentation/delta-updates/).

## Release pipeline

`scripts/release-check.py` reports outdated dependencies and known
vulnerabilities first. `scripts/cut-release.sh build X.Y.Z` then makes a fresh
worktree of current `origin/main` on this Mac and compiles the production
Release app with an ad-hoc signature and the release version, build number and
source revision. The compile builds everything the app carries, including the
Linux `woven-server` for x86_64 and aarch64 and the Linux Node record
(`scripts/prepare-linux-server.sh`, into `Contents/Resources/linux-server`).
The Mac installs that server on Linux machines over SSH with its own Pi
Durable, bots runtime and harness files, and the machine downloads its Node
from nodejs.org. The script then runs the
native app checks. `scripts/cut-release.sh ship X.Y.Z` uploads that zipped app
and a small record (version, build, commit, SHA-256) to the private draft, then
pushes the `vX.Y.Z` tag.

The tag starts `.github/workflows/release.yml`. It compiles nothing: it
downloads the app, checks the record against the tag, and runs six visible
phases: import; re-sign with Developer ID and validate; notarize the app;
create and sign the disk image; notarize the disk image; and generate the
signed feed and delta, the provenance record (`release-build.json`), checksums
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

Before any signing key reaches the runner, `scripts/prepare-delta-base.py`
downloads the signed disk image of the latest published release, never a draft
or prerelease, with its `assembly.json` when it has one, and checks them
against that release's `SHA256SUMS.txt`; a mismatch stops the release. Signing
(`scripts/resign-release-app.py`) keeps the signed bytes of code unchanged
since that image. With no published release record, or no older
build, there is no base and the release is full-only.

The feed is generated once, after the disk image is signed, notarized and
stapled, with that image and the base in the generator's input folder and
`--maximum-deltas 1`. The generator has `WOVENMATTER_DELTA_TIME_LIMIT` seconds
(1200 by default). The delta is renamed
`WovenMatter_VERSION_BUILD_from_BASE_arm64.delta` and applied to the base's app
with Sparkle's `BinaryDelta` before the feed is signed. If the generator passes
the limit, fails, or leaves the delta out because it is not much smaller than
the image, or the delta does not rebuild the signed app, the feed is generated
again full-only with `--maximum-deltas 0`, so a delta never holds up a release;
the start, elapsed time and outcome are logged.

After the feed is signed, `scripts/build-update-assembly.py` builds the
assembled update from the notarized disk image's app (`scripts/update-assembly.sh`,
which compiles `scripts/update-assembly.swift` with the app's own
`UpdateAssembly.swift`), with patches from the base's app and chains continued
from its `assembly.json`. The step has `WOVENMATTER_ASSEMBLY_TIME_LIMIT`
seconds (900) and its patches half of that; a file without a patch is fetched
whole. The signed archive is then rebuilt as a client
would, from nothing and from the base's app, and must match byte for byte; it
is unpacked with `/usr/bin/tar` as Sparkle unpacks it, and must pass the trust
checks and match the signed app file for file. The archive itself is never
uploaded. An assembled update that fails to build or verify, or passes the
limit, is left out with a warning; the release ships without it.

The exact asset inventory is the two names of the disk image (one with the
build number for the feed, one without for the download link), the delta
named in `release-build.json`'s `delta_assets`, if any, the pack and
`assembly.json` named in its `assembly_assets`, if any, `appcast.xml`,
`release-build.json` and `SHA256SUMS.txt`; anything else fails the release.
The index must name the release's version, build, pack and disk image length,
and its signature and the pack's manifest and feed are verified with the
update signatures.
The update is mounted, its app verified, then copied as an installer would and
compared with the original, including contents, modes, symlinks and ticket
files. The delta is applied to the base's app with Sparkle's `BinaryDelta`,
and the result must pass the same trust checks and match the full update file
for file.

`scripts/publish-release.sh` keeps downloaded draft bytes in a private local
store, `~/Library/Caches/WovenMatter/ReleaseArtifacts/OWNER/REPO/RELEASE_ID-COMMIT`,
so `--verify-only` followed by `--approved-notes` downloads each file once.
Only bytes are stored, never a verification result. Every run reads fresh
GitHub asset metadata, rehashes each copy, and discards corrupt, partial, or
replaced bytes. A release that is not a private draft is refused before any
download. The script then repeats every checksum, provenance, update-signature,
Developer ID, notarization and Gatekeeper check. Directly before publication
the release ID, draft state, and every asset ID, size, digest, and upload time
must still match the verified snapshot. Afterward the published description
must match the approved file exactly; only CRLF line endings are normalized.
The store for that release is then removed. A store for an abandoned draft can
be deleted at any time.
