#!/usr/bin/env python3
"""Verify the full update reconstructs exactly the signed app."""
import argparse
from contextlib import contextmanager
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import tempfile
import time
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
            detach(devices[0])


def detach(device):
    # A build stopped at its time limit stops its tools at the same moment, and
    # one still exiting may hold the image's files open for a moment.
    for wait in (0, 1, 2, 4):
        time.sleep(wait)
        if subprocess.run(['hdiutil', 'detach', device], stdout=subprocess.DEVNULL).returncode == 0:
            return
    run('hdiutil', 'detach', '-force', device)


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


def verify(folder, notarized=True, keep=None):
    """With keep, the verified copy of the app is left in that folder, so the
    assembled update reads it rather than the compressed image again."""
    items = ET.parse(folder / 'appcast.xml').findall('./channel/item')
    if len(items) != 1:
        raise ValueError('Expected one update item')
    item = items[0]

    def asset(enclosure):
        name = urllib.parse.unquote(urllib.parse.urlsplit(enclosure.attrib['url']).path.rsplit('/', 1)[1])
        if Path(name).name != name or name in ('', '.', '..'):
            raise ValueError('Invalid update filename')
        return folder / name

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
        if keep:
            # The tree leaves out the app's own folder, whose mode the assembled update records.
            if stat.S_IMODE(rebuilt.lstat().st_mode) != stat.S_IMODE(full.lstat().st_mode):
                raise ValueError("The copy's app folder mode differs from the signed app's")
            shutil.move(str(rebuilt), str(keep / full.name))
    print('Full update reconstruction verified' + (', with Apple trust checks.' if notarized else ', with fixture signatures.'))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folder', type=Path)
    parser.add_argument('--keep', type=Path, help='an empty folder to leave the verified copy of the app in')
    args = parser.parse_args()
    verify(args.folder, keep=args.keep, notarized=not os.environ.get('PROOF_NOT_NOTARIZED'))  # PROOF ONLY
