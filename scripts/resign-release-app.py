#!/usr/bin/env python3
"""Replace the ad-hoc signatures of an app compiled on a maintainer Mac with
Developer ID, innermost code first, keeping each item's identifier and
entitlements. Code that already carries a vendor's Developer ID signature is
left untouched, as is Sparkle (sign-release-updater.sh signs it and the app).

With the previous release's disk image, an item whose new signature seals
exactly the same code as the previous release's copy (equal code directory
hashes) takes that copy's bytes instead. Unchanged code then stays byte for
byte the same from release to release, so updates reuse it rather than
downloading it again (docs/DESKTOP_UPDATES.md).

--check-entitlements confirms the signed app kept the entitlements its sources
declare, so a lost JIT or virtualization entitlement fails before notarization.
"""
from contextlib import contextmanager
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
MAGIC = {bytes.fromhex(value) for value in (
    'feedface', 'cefaedfe', 'feedfacf', 'cffaedfe', 'cafebabe', 'bebafeca', 'cafebabf', 'bfbafeca')}
BUNDLES = ('.app', '.framework', '.xpc', '.appex', '.bundle', '.plugin')
SPARKLE = Path('Contents/Frameworks/Sparkle.framework')

def macho(path):
    with path.open('rb') as source:
        return source.read(4) in MAGIC

def needs_signature(path):
    result = subprocess.run(['codesign', '-dvv', str(path)], capture_output=True, text=True)
    details = result.stdout + result.stderr
    return result.returncode != 0 or 'Signature=adhoc' in details

def code_items(app):
    items = []
    for directory, folders, files in os.walk(app):  # never follows symlinks
        here = Path(directory)
        for name in folders:
            path = here / name
            if name.endswith(BUNDLES) and not path.is_symlink():
                items.append(path)
        for name in files:
            path = here / name
            if not path.is_symlink() and macho(path):
                items.append(path)
    inside = lambda path: path.relative_to(app)
    items = [p for p in items if p != app and SPARKLE not in (inside(p), *inside(p).parents)]
    # Deepest first: nested code is sealed before anything that contains it.
    return sorted(items, key=lambda p: (-len(inside(p).parts), str(p)))

def code_directories(path):
    """Every architecture's code directory hash, or None when unsigned."""
    archs = subprocess.run(['lipo', '-archs', str(executable(path))], capture_output=True, text=True).stdout.split()
    hashes = []
    for arch in archs or [None]:
        result = subprocess.run(['codesign', '-dvvv', *(['--arch', arch] if arch else []), str(path)],
                                capture_output=True, text=True)
        match = re.search(r'^CDHash=([0-9a-f]{40})$', result.stderr, re.M)
        if result.returncode or not match:
            return None
        hashes.append(match[1])
    return hashes

def executable(path):
    """A bundle's main executable; the path itself for a file."""
    if not path.is_dir():
        return path
    shallow = not (path / 'Contents').is_dir()
    try:
        info = plistlib.loads((path / ('Resources/Info.plist' if shallow else 'Contents/Info.plist')).read_bytes())
        return (path if shallow else path / 'Contents/MacOS') / info['CFBundleExecutable']
    except (OSError, KeyError, plistlib.InvalidFileException):
        return path

def layout(path):
    """Every member's relative path, kind and mode, ignoring signatures."""
    members = [path, *path.rglob('*')] if path.is_dir() else [path]
    return sorted((str(m.relative_to(path)), os.lstat(m).st_mode) for m in members
                  if '_CodeSignature' not in m.relative_to(path).parts)

@contextmanager
def mounted(dmg):
    if dmg is None:
        yield None
        return
    info = plistlib.loads(subprocess.check_output(['hdiutil', 'attach', '-readonly', '-nobrowse', '-plist', str(dmg)]))
    entities = info['system-entities']
    try:
        apps = [app for e in entities if 'mount-point' in e for app in Path(e['mount-point']).glob('*.app')]
        if len(apps) != 1:
            raise SystemExit('The previous release image does not hold one app')
        yield apps[0]
    finally:
        subprocess.run(['hdiutil', 'detach', next(e['dev-entry'] for e in entities if 'dev-entry' in e)], check=True)

def resign(app, identity, previous=None):
    signed = reused = 0
    for path in code_items(app):
        if not needs_signature(path):
            continue
        subprocess.run(['codesign', '--force', '--sign', identity, '--options', 'runtime', '--timestamp',
                        '--preserve-metadata=identifier,entitlements', str(path)], check=True)
        signed += 1
        old = previous / path.relative_to(app) if previous else None
        if old and not old.is_symlink() and old.is_dir() == path.is_dir() and old.exists():
            new_hashes = code_directories(path)
            # The copy must also verify (equal hashes alone do not prove its sealed
            # files intact) and keep the same files, folders and modes, which the
            # hashes do not cover.
            if new_hashes and code_directories(old) == new_hashes and layout(old) == layout(path) and subprocess.run(
                    ['codesign', '--verify', '--strict', str(old)], capture_output=True).returncode == 0:
                if path.is_dir():
                    shutil.rmtree(path)
                else:
                    path.unlink()
                subprocess.run(['ditto', str(old), str(path)], check=True)
                reused += 1
    print(f'Re-signed {signed} ad-hoc code items with {identity}'
          + (f'; {reused} kept the previous release\'s identical signed copy.' if previous else '.'))

def entitlements(path):
    result = subprocess.run(['codesign', '-d', '--entitlements', '-', '--xml', str(path)],
                            capture_output=True, check=True)
    return plistlib.loads(result.stdout) if result.stdout.strip() else {}

def check(app):
    product = plistlib.loads((app / 'Contents/Info.plist').read_bytes())['CFBundleExecutable']
    expected = {
        app: 'app/App/WovenMatter.entitlements',
        app / 'Contents/Resources/default-agent/bin/browser/chrome-headless-shell': 'app/Browser/Helper.entitlements',
        app / 'Contents/Resources/default-agent/bin/node': 'default-agent/node-entitlements.plist',
    }
    for suffix in ('', ' (GPU)', ' (Renderer)', ' (Plugin)', ' (Alerts)'):
        expected[app / f'Contents/Frameworks/{product} Helper{suffix}.app'] = 'app/Browser/Helper.entitlements'
    vm_helper = app / 'Contents/Helpers/WovenMatterVMHelper'
    if vm_helper.exists():
        expected[vm_helper] = 'app/VMHelper/WovenMatterVMHelper.entitlements'
    failures = []
    for path, source in expected.items():
        declared = plistlib.loads((ROOT / source).read_bytes())
        if not path.exists():
            failures.append(f'{path.relative_to(app.parent)}: missing')
        elif entitlements(path) != declared:
            failures.append(f'{path.relative_to(app.parent)}: entitlements differ from {source}')
    if failures:
        raise SystemExit('Release entitlement check failed:\n' + '\n'.join(failures))
    print(f'Entitlements match their sources for {len(expected)} signed items.')

if __name__ == '__main__':
    arguments = sys.argv[1:]
    if len(arguments) == 2 and arguments[0] == '--check-entitlements':
        check(Path(arguments[1]))
    elif len(arguments) in (2, 3) and not arguments[0].startswith('-'):
        with mounted(Path(arguments[2]) if len(arguments) == 3 else None) as previous:
            resign(Path(arguments[0]), arguments[1], previous)
    else:
        raise SystemExit('usage: resign-release-app.py APP IDENTITY [PREVIOUS_RELEASE_DMG] | --check-entitlements APP')
