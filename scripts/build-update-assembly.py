#!/usr/bin/env python3
"""Build and verify a release's assembled update (docs/DESKTOP_UPDATES.md): the
pack and its signed index, with patch chains continued from the previous
release's index when it published one.

Verified as a client would use it: the signed archive is rebuilt from nothing
and from the previous release's app, byte for byte, then unpacked the way
Sparkle unpacks it into exactly the signed app."""
import argparse
import importlib.util
import json
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('update_paths', ROOT / 'scripts/verify-update-paths.py')
paths = importlib.util.module_from_spec(spec)
spec.loader.exec_module(paths)
TOOL = ROOT / 'scripts/update-assembly.sh'


def tool(*args):
    return subprocess.check_output([str(TOOL), *map(str, args)], text=True)


def build(dmg, version, build_number, appcast, output, key, tools, previous_release=None, prefix=None, notarized=True, patch_limit=900):
    pack_name = f'WovenMatter_{version}_{build_number}_arm64.pack'
    prefix = prefix or f'https://github.com/wovenmatter/wovenmatter/releases/download/v{version}/'
    pack_url = prefix + pack_name
    folder = previous_release if previous_release and previous_release.is_dir() else None
    previous_dmgs = sorted(folder.glob('WovenMatter_*_arm64.dmg')) if folder else []
    previous_index = folder / 'assembly.json' if folder and (folder / 'assembly.json').is_file() else None
    with paths.mounted_app(dmg) as app, tempfile.TemporaryDirectory(prefix='wovenmatter-assembly-') as temp:
        work = Path(temp)
        # macOS tar, which Sparkle unpacks archives with, rewrites non-ASCII names.
        odd = [str(p.relative_to(app)) for p in app.rglob('*') if not str(p.relative_to(app)).isascii()]
        if odd:
            raise ValueError(f'Non-ASCII names cannot be assembled: {odd[:3]}')
        public = plistlib.loads((app / 'Contents/Info.plist').read_bytes())['SUPublicEDKey']
        args = ['build', '--app', app, '--version', version, '--build', build_number, '--pack-url', pack_url,
                '--full', dmg.stat().st_size, '--appcast', appcast, '--key', key,
                '--sign-update', tools / 'bin/sign_update', '--public-key', public, '--out', work / 'out',
                '--patch-limit', patch_limit]
        with paths.mounted_app(previous_dmgs[0]) if previous_dmgs else nullcontext() as previous:
            if previous:
                args += ['--previous-app', previous]
                if previous_index:
                    args += ['--previous-index', previous_index]
            tool(*args)
            out = work / 'out'
            archive = next(out.glob('*.tar'))
            reports = []
            for name, seed in [('nothing', None), ('previous', previous)]:
                if name == 'previous' and not seed:
                    continue
                rebuilt = work / f'from-{name}'
                report = json.loads(tool('assemble', '--index', out / 'assembly.json', '--public-key', public,
                                         '--pack', f'{pack_url}={out / pack_name}', '--out', rebuilt,
                                         *(['--installed', seed] if seed else [])))
                subprocess.run(['cmp', '-s', archive, report['archive']], check=True)
                reports.append((name, report['downloaded']))
                subprocess.run(['rm', '-rf', rebuilt], check=True)
        # Unpacked the way Sparkle unpacks a .tar update.
        unpacked = work / 'unpacked'
        unpacked.mkdir()
        subprocess.run(['/usr/bin/tar', '-xC', unpacked, '-f', archive], check=True)
        rebuilt_app = unpacked / app.name
        paths.trust(rebuilt_app, notarized)
        if paths.tree(rebuilt_app) != paths.tree(app):
            raise ValueError('The assembled archive does not unpack into the signed app')
        output.mkdir(parents=True, exist_ok=True)
        for name in ['assembly.json', pack_name]:
            subprocess.run(['cp', out / name, output / name], check=True)
        sizes = ', '.join(f'{downloaded:,} bytes from {name}' for name, downloaded in reports)
        print(f'Assembled update verified: {(output / pack_name).stat().st_size:,}-byte pack; a client downloads {sizes}.')


class nullcontext:
    def __enter__(self):
        return None

    def __exit__(self, *exc):
        return False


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
    parser.add_argument('--previous', type=Path, help='folder holding the published release (scripts/prepare-previous-release.py)')
    parser.add_argument('--patch-limit', type=int, default=900)
    args = parser.parse_args()
    build(args.dmg, args.version, args.build, args.appcast, args.output, args.key, args.tools, args.previous,
          patch_limit=args.patch_limit)
