#!/usr/bin/env python3
"""Build and verify a release's assembled update (docs/DESKTOP_UPDATES.md): the
pack and its signed index, patched from the published release's app, with patch
chains continued and unchanged files copied from the newest published assembled
update (scripts/prepare-previous-release.py).

Verified as a client would use it: the signed archive is rebuilt from nothing
and from the previous release's app, byte for byte, then unpacked the way
Sparkle unpacks it into exactly the signed app."""
import argparse
import contextlib
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('update_paths', ROOT / 'scripts/verify-update-paths.py')
paths = importlib.util.module_from_spec(spec)
spec.loader.exec_module(paths)
TOOL = ROOT / 'scripts/update-assembly.sh'


def tool(*args):
    return subprocess.check_output([str(TOOL), *map(str, args)], text=True)


def build(dmg, version, build_number, appcast, output, key, tools, previous_release=None, prefix=None, notarized=True,
          app=None):
    """app: the disk image's app, already copied off it and verified
    (verify-update-paths.py --keep); otherwise the image is mounted."""
    pack_name = f'WovenMatter_{version}_{build_number}_arm64.pack'
    prefix = prefix or f'https://github.com/wovenmatter/wovenmatter/releases/download/v{version}/'
    pack_url = prefix + pack_name
    folder = previous_release if previous_release and previous_release.is_dir() else None
    previous_dmgs = sorted(folder.glob('WovenMatter_*_arm64.dmg')) if folder else []
    # The newest published assembled update, which may be older than the patch base.
    published = folder / 'assembly' if folder else None
    previous_index = published / 'assembly.json' if published and (published / 'assembly.json').is_file() else None
    previous_pack = previous_url = None
    if previous_index:
        # The pack its index names, so the copied files are that index's own.
        previous_url = json.loads(previous_index.read_text().split('\n', 1)[1])['pack']
        previous_pack = published / previous_url.rsplit('/', 1)[-1]
        if not previous_pack.is_file():
            raise ValueError(f'The published assembled update lacks its pack {previous_pack.name}')
    with (contextlib.nullcontext(app) if app else paths.mounted_app(dmg)) as app, \
            tempfile.TemporaryDirectory(prefix='wovenmatter-assembly-') as temp:
        work = Path(temp)
        # macOS tar, which Sparkle unpacks archives with, rewrites non-ASCII names.
        odd = [str(p.relative_to(app)) for p in app.rglob('*') if not str(p.relative_to(app)).isascii()]
        if odd:
            raise ValueError(f'Non-ASCII names cannot be assembled: {odd[:3]}')
        public = plistlib.loads((app / 'Contents/Info.plist').read_bytes())['SUPublicEDKey']
        # PROOF ONLY: the old index keeps the production key; the new one uses the temporary key.
        production, public = public, os.environ.get('PROOF_PUBLIC_KEY', public)
        args = ['build', '--app', app, '--version', version, '--build', build_number, '--pack-url', pack_url,
                '--full', dmg.stat().st_size, '--appcast', appcast, '--key', key,
                '--sign-update', tools / 'bin/sign_update', '--public-key', public, '--out', work / 'out']
        with paths.mounted_app(previous_dmgs[0]) if previous_dmgs else contextlib.nullcontext() as previous:
            if previous:
                args += ['--previous-app', previous]
                if previous_index:
                    args += ['--previous-index', previous_index, '--previous-pack', previous_pack,
                             '--previous-public-key', production]
            tool(*args)
            out = work / 'out'
            archive = next(out.glob('*.tar'))

            # Rebuilt as clients would, from nothing (every file from this pack
            # alone) and from the published app, alongside the unpack check.
            # Each must reproduce the archive's signed length and SHA-256, which
            # assemble checks; the rebuild from nothing must also equal the file
            # that was signed, byte for byte.
            def rebuild(name, seed):
                started = time.monotonic()
                rebuilt = work / f'from-{name}'
                # Only a client with an earlier app follows chains, which may reach the published pack.
                local = ['--pack', f'{previous_url}={previous_pack}'] if seed and previous_pack else []
                report = json.loads(tool('assemble', '--index', out / 'assembly.json', '--public-key', public,
                                         '--pack', f'{pack_url}={out / pack_name}', *local, '--out', rebuilt,
                                         *(['--installed', seed] if seed else [])))
                if not seed:
                    subprocess.run(['cmp', '-s', archive, report['archive']], check=True)
                subprocess.run(['rm', '-rf', rebuilt], check=True)
                print(f'Rebuilt the archive from {name} in {time.monotonic() - started:.1f}s.', file=sys.stderr)
                return name, report['downloaded']

            # Unpacked the way Sparkle unpacks a .tar update, into exactly the signed app.
            def unpack():
                started = time.monotonic()
                unpacked = work / 'unpacked'
                unpacked.mkdir()
                subprocess.run(['/usr/bin/tar', '-xC', unpacked, '-f', archive], check=True)
                rebuilt_app = unpacked / app.name
                paths.trust(rebuilt_app, notarized)
                if paths.tree(rebuilt_app) != paths.tree(app):
                    raise ValueError('The assembled archive does not unpack into the signed app')
                print(f'Unpacked and checked the archive in {time.monotonic() - started:.1f}s.', file=sys.stderr)
            print(f'{shutil.disk_usage(work).free:,} bytes free before verification.', file=sys.stderr)
            seeds = [('nothing', None)] + ([('previous', previous)] if previous else [])
            with ThreadPoolExecutor(len(seeds) + 1) as pool:
                unpacking = pool.submit(unpack)
                reports = list(pool.map(lambda item: rebuild(*item), seeds))
                unpacking.result()
        sizes = ', '.join(f'{downloaded:,} bytes from {name}' for name, downloaded in reports)
        # The app takes the assembled update only when it is clearly smaller than
        # the disk image (DesktopUpdater.swift); otherwise the published release's
        # users would download the whole image anyway.
        full = dmg.stat().st_size
        for name, downloaded in reports:
            if name == 'previous' and not downloaded * 100 < full * 85:
                raise ValueError(f'From the published release a client would download {downloaded:,} of the '
                                 f'{full:,}-byte disk image, so the app would not use the assembled update.')
        output.mkdir(parents=True, exist_ok=True)
        for name in ['assembly.json', pack_name]:
            subprocess.run(['cp', out / name, output / name], check=True)
        print(f'Assembled update verified: {(output / pack_name).stat().st_size:,}-byte pack; a client downloads {sizes}.')


if __name__ == '__main__':
    # Stopped at its time limit, it still detaches its disk images and removes its files.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(124))
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('dmg', type=Path)
    parser.add_argument('version')
    parser.add_argument('build', type=int)
    parser.add_argument('appcast', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--key', type=Path, required=True)
    parser.add_argument('--tools', type=Path, required=True)
    parser.add_argument('--app', type=Path, help="the disk image's app, verified and copied off it")
    parser.add_argument('--previous', type=Path,
                        help='folder holding the published release and, in assembly/, '
                             'the newest published assembled update (scripts/prepare-previous-release.py)')
    args = parser.parse_args()
    build(args.dmg, args.version, args.build, args.appcast, args.output, args.key, args.tools, args.previous,
          app=args.app, notarized=not os.environ.get('PROOF_NOT_NOTARIZED'))  # PROOF ONLY
