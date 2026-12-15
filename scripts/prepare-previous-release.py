#!/usr/bin/env python3
"""Download the latest published release's signed update disk image, the
patch base: the new release keeps that release's unchanged signed code and
patches from its app. Also download the newest published assembled update (its
signed index and pack, into assembly/), which may be from an earlier release
when the latest has none: the new release continues its patch chains and copies
the files it already compressed. Never a draft or prerelease.

Only when no release was ever published does the new release start fresh: the
folder then holds just FIRST_RELEASE. Anything else that leaves no patch base or
no assembled update to continue (the latest release without a record, a build
not older than the new one, no published assembled update) stops the release,
which would otherwise make every installed app download the whole disk image,
as does a release whose bytes do not match its published checksum."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

REPO = 'wovenmatter/wovenmatter'


def gh(*args):
    return subprocess.check_output(['gh', *args, '--repo', REPO], text=True)


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


# The marker of the one case that starts fresh (scripts/generate-update-feed.sh).
FIRST_RELEASE = 'first-release'


def record(tag, names, folder):
    """The release's verified record and checksums, downloaded into folder."""
    if not {'release-build.json', 'SHA256SUMS.txt'} <= names:
        return None, None
    gh('release', 'download', tag, '--pattern', 'release-build.json', '--pattern', 'SHA256SUMS.txt',
       '--dir', str(folder))
    published = json.loads((folder / 'release-build.json').read_text())
    base, version, asset = published.get('build'), published.get('version'), published.get('full_asset')
    if not (isinstance(base, int) and not isinstance(base, bool) and base > 0
            and isinstance(version, str) and tag == 'v' + version
            and asset == f'WovenMatter_{version}_{base}_arm64.dmg' and asset in names):
        raise SystemExit(f'Invalid published release record for {tag}')
    checksums = {}
    for line in (folder / 'SHA256SUMS.txt').read_text().splitlines():
        match = re.fullmatch(r'([0-9a-f]{64})  ([A-Za-z0-9_.-]+)', line)
        if not match:
            raise SystemExit(f'Invalid published checksum inventory for {tag}')
        checksums[match[2]] = match[1]
    if checksums.get('release-build.json') != digest(folder / 'release-build.json'):
        raise SystemExit(f'Published release record for {tag} does not match its checksum')
    (folder / 'release-build.json').unlink()
    (folder / 'SHA256SUMS.txt').unlink()
    return published, checksums


def download(tag, name, checksums, folder):
    gh('release', 'download', tag, '--pattern', name, '--dir', str(folder))
    if checksums.get(name) != digest(folder / name):
        raise SystemExit(f'Published {name} for {tag} does not match its checksum')


def assets(tag):
    return {a['name'] for a in json.loads(gh('release', 'view', tag, '--json', 'assets'))['assets']}


def main(folder, build):
    folder.mkdir(parents=True, exist_ok=True)
    if any(folder.iterdir()):
        raise SystemExit('Previous release folder must start empty')
    releases = [r for r in json.loads(gh('release', 'list', '--exclude-drafts', '--exclude-pre-releases',
                                         '--limit', '20', '--json', 'tagName,isDraft,isPrerelease'))
                if not r['isDraft'] and not r['isPrerelease'] and re.fullmatch(r'v\d+\.\d+\.\d+', r['tagName'])]
    # Highest version first, not the order the releases were created in.
    releases.sort(key=lambda r: tuple(int(n) for n in r['tagName'][1:].split('.')), reverse=True)
    if not releases:
        (folder / FIRST_RELEASE).write_text('No release has been published; the assembled update starts fresh.\n')
        print('No published release: the assembled update starts fresh.', file=sys.stderr)
        return
    tag = releases[0]['tagName']
    names = assets(tag)
    published, checksums = record(tag, names, folder)
    if not published:
        raise SystemExit(f'The latest release {tag} has no release record to patch from')
    if published['build'] >= build:
        raise SystemExit(f'The latest release {tag} has build {published["build"]}, not older than build {build}')
    download(tag, published['full_asset'], checksums, folder)
    print(f'Prepared previous release {published["full_asset"]}.', file=sys.stderr)

    # The newest published assembled update, whose chains the new one continues
    # and whose compressed files it copies.
    assembly = folder / 'assembly'
    assembly.mkdir()
    for release in releases:
        tag = release['tagName']
        names = names if tag == releases[0]['tagName'] else assets(tag)
        if 'assembly.json' not in names:
            continue
        published, checksums = record(tag, names, assembly)
        if not published or published['build'] >= build:
            continue
        pack = f'WovenMatter_{published["version"]}_{published["build"]}_arm64.pack'
        if published.get('assembly_assets') != [pack, 'assembly.json'] or pack not in names:
            print(f'{tag} records no assembled update in this form; looking further back.', file=sys.stderr)
            continue
        download(tag, 'assembly.json', checksums, assembly)
        download(tag, pack, checksums, assembly)
        print(f'Prepared the assembled update of {tag}.', file=sys.stderr)
        return
    raise SystemExit('No published release has an assembled update to continue')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folder', type=Path)
    parser.add_argument('build', type=int)
    args = parser.parse_args()
    main(args.folder, args.build)
