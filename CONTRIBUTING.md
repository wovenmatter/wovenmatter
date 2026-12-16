# Contributing

Thank you for helping improve Woven Matter.

## Build from source

Use an Apple silicon Mac with macOS 26, Xcode 27 and the Node.js release
in `default-agent/.node-version`. Builds and tests need no provider credentials.
Read the [architecture](docs/ARCHITECTURE.md) first.

| Path | What it is |
| --- | --- |
| `protocol/` | The wire types every client and server speaks |
| `library/` | The library: schema, writer, reads and sync |
| `server/` | The background server, for macOS and Linux |
| `app/` | The Mac app (`app/WovenMatter.xcodeproj`) |
| `ios/` | [iPhone and iPad app](ios/README.md) |
| `default-agent/` | Pi Durable, a Node child of the server |
| `channels/` | Channel runtime, a Node child of the server |
| `harnesses/` | The harness catalog and adapters |

For a compile-only check, run `scripts/build_and_run.sh check`. It builds
unsigned in a temporary directory and discards the app, DerivedData and
package checkouts on exit. Use a named build when you need the app afterwards.

Build and launch a development instance:

```sh
scripts/build_and_run.sh --instance NAME
```

Each instance has its own bundle identifier, its own data folder and its own
server, and never reads or changes the data of an installed app. Development
builds are separate from signed production releases; build and test scripts
never publish or notarize a release. Follow the
[style guide](docs/STYLE_GUIDE.md) for UI changes.

## Before opening a change

- Search existing issues and keep each change focused.
- If you do not have write access, fork the repository and work on a
  short-lived branch in your fork. Collaborators also use a short-lived branch
  rather than committing directly to `main`.
- Open the pull request against `main`.
- Do not include credentials, provider transcripts, personal paths, private
  hosts, generated build products, or proprietary assets.
- Keep the Mac app useful on its own, without a Linux machine or another Mac.
- Do not bundle third-party harness CLIs or ACP adapters. Settings installs
  them, or uses the installations people already have.
- Follow the [dependency policy](docs/DEPENDENCIES.md) for any new or updated
  dependency, and record new third-party code or assets in
  [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Validate

```sh
scripts/test-changes.sh
```

It checks the tree and tests the server (including the library and protocol),
Pi Durable and channels. Macs also build the iOS server core and run iOS
package tests. Use deterministic stand-ins without provider credentials or
model calls. Keep one test per critical behavior.

In a linked Git worktree, each validation uses temporary Swift build folders
and installs the Node test dependencies in temporary copies of both packages.
Repeated runs trade incremental builds for less retained disk space.
Set `WOVEN_SWIFT_SCRATCH_PATH` to reuse a Swift build folder you manage.
Primary checkouts retain incremental builds and Node installs. In either
case the server tests clean up their own temporary databases.

Pull request CI always runs static checks. If the
merge changes only Swift files under `app/App/` or Markdown at the root or
under `docs/`, the Linux check ends there. Otherwise Swift and Node run in
parallel on separate runners. The CI gate requires every selected job to
pass. Run `scripts/test-changes.sh --ci` for all portable checks on Linux.
Run the full local checks for Mac changes and describe any platform limitation
in the pull request.

## Pull requests

Explain the product behavior that changed, list the validation you ran, and
call out security, privacy, persistence, or third-party provenance impacts.
Every pull request targeting `main` needs approval from the code owner before
it can merge.

Comment `/recheck-author` on a pull request to give it an author label.
Verified members of the Woven Matter GitHub organization, including owners and
agent accounts, receive `author:organization`. Outside contributors and
authors whose membership cannot be verified receive
`author:external-or-unverified` for closer review. Collaborator access or bot
status alone does not establish membership. Labels never bypass code-owner approval, branch protections, or
required checks.

## Documentation

The [README](README.md) sets the product story and feature order. The
[documentation index](docs/README.md) shows where new material belongs: user
guides in `docs/guide/`, implementation contracts and references elsewhere in
`docs/`.

- Write guides for someone who knows AI agents and harnesses but may not be an
  engineer. Explain what they can do in the app before any Git or terminal
  workflow.
- Use direct sentences, familiar words, and short headings without periods.
  Describe features through their workflows. Avoid maturity labels and
  promotional claims that lack evidence.
- Call the product "Woven Matter". Check every UI label and behavior against
  the code before writing it down.
- Keep version-specific changes in release notes, not in the README or
  guides.
- Keep one-off audits, coverage inventories, and review evidence out of the
  repository. Put them in the pull request description or a build artifact.
- Legal notices, the security policy, and release instructions keep their own
  plain wording rather than the README's voice.

## License

By submitting a contribution, you agree that it is licensed under this
project's [MIT License](LICENSE).
