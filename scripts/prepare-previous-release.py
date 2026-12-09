#!/usr/bin/env python3
"""Download the latest published release's signed update disk image, with its
assembled update's index when it has one: the new release keeps that release's
unchanged signed code and continues its patch chains. Never a draft or
prerelease.

Leaves the folder empty when there is no usable release (none published, an
older release record, or a build not older than the new one), so the new
release's assembled update starts fresh. A release whose bytes do not match its
published checksum stops the release."""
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


def skip(reason):
    print(f'No previous release: {reason}. The assembled update starts fresh.', file=sys.stderr)
    sys.exit(0)


def main(folder, build):
    folder.mkdir(parents=True, exist_ok=True)
    if any(folder.iterdir()):
        raise SystemExit('Previous release folder must start empty')
    releases = json.loads(gh('release', 'list', '--exclude-drafts', '--exclude-pre-releases',
                             '--limit', '1', '--json', 'tagName,isDraft,isPrerelease'))
    if not releases:
        skip('no published release')
    release = releases[0]
    tag = release['tagName']
    if release['isDraft'] or release['isPrerelease'] or not re.fullmatch(r'v\d+\.\d+\.\d+', tag):
        skip(f'latest release {tag} is not a published version')
    names = {a['name'] for a in json.loads(gh('release', 'view', tag, '--json', 'assets'))['assets']}
    if not {'release-build.json', 'SHA256SUMS.txt'} <= names:
        skip(f'{tag} has no release record')
    gh('release', 'download', tag, '--pattern', 'release-build.json', '--pattern', 'SHA256SUMS.txt',
       '--dir', str(folder))
    record = json.loads((folder / 'release-build.json').read_text())
    base, version, asset = record.get('build'), record.get('version'), record.get('full_asset')
    if not (isinstance(base, int) and not isinstance(base, bool) and base > 0
            and isinstance(version, str) and tag == 'v' + version
            and asset == f'WovenMatter_{version}_{base}_arm64.dmg' and asset in names):
        raise SystemExit(f'Invalid published release record for {tag}')
    if base >= build:
        skip(f'published build {base} is not older than build {build}')
    checksums = {}
    for line in (folder / 'SHA256SUMS.txt').read_text().splitlines():
        match = re.fullmatch(r'([0-9a-f]{64})  ([A-Za-z0-9_.-]+)', line)
        if not match:
            raise SystemExit(f'Invalid published checksum inventory for {tag}')
        checksums[match[2]] = match[1]
    if checksums.get('release-build.json') != digest(folder / 'release-build.json'):
        raise SystemExit(f'Published release record for {tag} does not match its checksum')
    gh('release', 'download', tag, '--pattern', asset, '--dir', str(folder))
    if checksums.get(asset) != digest(folder / asset):
        raise SystemExit(f'Published update {asset} does not match its checksum')
    # The published assembled update's index, whose patch chains the new one continues.
    if 'assembly.json' in names:
        gh('release', 'download', tag, '--pattern', 'assembly.json', '--dir', str(folder))
        if checksums.get('assembly.json') != digest(folder / 'assembly.json'):
            raise SystemExit(f'Published assembly.json for {tag} does not match its checksum')
    (folder / 'release-build.json').unlink()
    (folder / 'SHA256SUMS.txt').unlink()
    print(f'Prepared previous release {asset}.', file=sys.stderr)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folder', type=Path)
    parser.add_argument('build', type=int)
    args = parser.parse_args()
    main(args.folder, args.build)
