#!/usr/bin/env python3
"""Verify the full update, and the delta applied to its published base, each
reconstruct exactly the same signed app."""
import argparse
from contextlib import contextmanager
import hashlib
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import tempfile
import urllib.parse
import xml.etree.ElementTree as ET

SPARKLE = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'


def run(*args):
    return subprocess.check_output([str(a) for a in args])


@contextmanager
def mounted_app(dmg):
    mounted = plistlib.loads(run('hdiutil', 'attach', '-readonly', '-nobrowse', '-plist', dmg))
    entities = mounted['system-entities']
    mounts = [Path(e['mount-point']) for e in entities if 'mount-point' in e]
    devices = [e['dev-entry'] for e in entities if 'dev-entry' in e]
    try:
        apps = [app for mount in mounts for app in mount.glob('*.app')]
        if len(apps) != 1:
            raise ValueError('Expected exactly one application in update disk image')
        yield apps[0]
    finally:
        if devices:
            run('hdiutil', 'detach', devices[0])


def tree(app):
    """Compare code, resources, tickets, modes and links; ignore filesystem dates."""
    result = {}
    for path in sorted(app.rglob('*')):
        mode = path.lstat().st_mode
        relative = str(path.relative_to(app))
        if stat.S_ISLNK(mode):
            payload = os.readlink(path)
        elif stat.S_ISREG(mode):
            h = hashlib.sha256()
            with path.open('rb') as stream:
                for chunk in iter(lambda: stream.read(1024 * 1024), b''):
                    h.update(chunk)
            payload = h.hexdigest()
        elif stat.S_ISDIR(mode):
            payload = ''
        else:
            raise ValueError(f'Unsupported bundle member: {relative}')
        result[relative] = (stat.S_IFMT(mode), stat.S_IMODE(mode), payload)
    return result


def trust(app, notarized):
    run('codesign', '--verify', '--deep', '--strict', app)
    if notarized:
        run('xcrun', 'stapler', 'validate', app)
        run('spctl', '--assess', '--type', 'execute', app)


def verify(folder, bases=None, tools=None, notarized=True):
    items = ET.parse(folder / 'appcast.xml').findall('./channel/item')
    if len(items) != 1:
        raise ValueError('Expected one update item')
    item = items[0]

    def asset(enclosure):
        name = urllib.parse.unquote(urllib.parse.urlsplit(enclosure.attrib['url']).path.rsplit('/', 1)[1])
        if Path(name).name != name or name in ('', '.', '..'):
            raise ValueError('Invalid update filename')
        return folder / name

    deltas = item.findall(SPARKLE + 'deltas/enclosure')
    offered = {asset(e).name for e in deltas}
    if {p.name for p in folder.glob('*.delta')} != offered:
        raise ValueError('Delta files differ from the deltas the feed offers')
    if deltas and (bases is None or tools is None):
        raise ValueError('Verifying a delta requires its base and the Sparkle tools')
    with mounted_app(asset(item.find('enclosure'))) as full, tempfile.TemporaryDirectory(prefix='wovenmatter-reconstruction-') as temp:
        trust(full, notarized)
        expected = tree(full)
        info = plistlib.loads((full / 'Contents/Info.plist').read_bytes())
        if info['CFBundleVersion'] != item.findtext(SPARKLE + 'version') or info['CFBundleShortVersionString'] != item.findtext(SPARKLE + 'shortVersionString'):
            raise ValueError('Full update version differs from feed')
        # Reconstruct the app as an installer would, preserving modes, links and tickets.
        rebuilt = Path(temp) / 'full' / full.name
        run('ditto', full, rebuilt)
        trust(rebuilt, notarized)
        if tree(rebuilt) != expected:
            raise ValueError('Full update does not reconstruct the complete signed app')
        for enclosure in deltas:
            old = enclosure.attrib[SPARKLE + 'deltaFrom']
            if not old.isdigit() or int(old) <= 0:
                raise ValueError('Invalid delta base')
            candidates = list(bases.glob(f'WovenMatter_*_{old}_arm64.dmg'))
            if len(candidates) != 1:
                raise ValueError(f'Missing or ambiguous delta base {old}')
            with mounted_app(candidates[0]) as base:
                patched = Path(temp) / f'from-{old}' / full.name
                patched.parent.mkdir()
                run(tools / 'bin/BinaryDelta', 'apply', base, patched, asset(enclosure))
                trust(patched, notarized)
                if tree(patched) != expected:
                    raise ValueError(f'Delta from build {old} does not reconstruct the complete signed app')
    print(f'Full update and {len(deltas)} delta reconstruction(s) verified' + (', with Apple trust checks.' if notarized else ', with fixture signatures.'))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folder', type=Path)
    parser.add_argument('--bases', type=Path, help='folder holding the published DMG each delta patches')
    parser.add_argument('--tools', type=Path, help='Sparkle tools folder, for BinaryDelta')
    args = parser.parse_args()
    verify(args.folder, args.bases, args.tools)
