#!/usr/bin/env python3
"""Build CEF during maintenance. Xcode only consumes the recorded result."""

import argparse
import ast
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PIN = ROOT / 'app/Browser/cef-version.json'
FRAMEWORK = 'Chromium Embedded Framework'
GN = ('is_official_build=true is_debug=false symbol_level=0 chrome_pgo_phase=0 '
      'proprietary_codecs=true ffmpeg_branding=Chrome treat_warnings_as_errors=false')


def digest(root, archive):
    """Bind the files to the corresponding upstream SDK, including its ABI."""
    result = hashlib.sha256(archive['sha1'].encode())
    for path in sorted(root.rglob('*')):
        if path.is_symlink():
            raise ValueError(f'Unexpected symlink in CEF distribution: {path}')
        if path.is_dir():
            continue
        if not path.is_file():
            raise ValueError(f'Unexpected entry in CEF distribution: {path}')
        checksum = hashlib.sha256()
        with path.open('rb') as source:
            for block in iter(lambda: source.read(1024 * 1024), b''):
                checksum.update(block)
        result.update(path.relative_to(root).as_posix().encode() + b'\0' + checksum.digest())
    return result.hexdigest()


def select(sdk, archive, configuration):
    expected = archive.get('mediaSHA256')
    if expected and not re.fullmatch('[0-9a-f]{64}', expected):
        raise ValueError('Invalid CEF media checksum')
    media = sdk.parent / f'media-{expected}'
    if expected and (media.exists() or media.is_symlink()):
        if media.is_symlink() or not media.is_dir() or digest(media, archive) != expected:
            raise ValueError('CEF media checksum mismatch')
        return media
    if configuration != 'Debug':
        raise SystemExit('Missing verified CEF media build. Restore the recorded cache or run '
                         'scripts/browser-media.py build during dependency maintenance.')
    # Avoid a Chromium source build for unrelated work on a new development Mac.
    print('Using upstream Debug CEF without H.264/AAC. See docs/DEPENDENCIES.md.', file=sys.stderr)
    return sdk


def output(*command, cwd=ROOT):
    return subprocess.check_output(command, cwd=cwd, text=True).strip()


def revisions(record, name):
    # The checksummed upstream SDK identifies both full commits. Do not
    # resolve a branch tip, short hash or Chromium version to choose source.
    sha = record['archives']['arm64']['sha1']
    archive = output(sys.executable, ROOT / 'scripts/cached-download.py',
                     f'https://cef-builds.spotifycdn.com/{name}.tar.bz2', 'sha1', sha)
    readme = output('tar', '-xOf', archive, f'{name}/README.txt')
    cef, chromium = re.findall(r'^ +@([0-9a-f]{40})$', readme, re.M)
    if not re.fullmatch(r'\d+\.\d+\.\d+\+g' + cef[:7] + r'\+chromium-' +
                        re.escape(record['chromium']), record['version']):
        raise ValueError('CEF source does not match the recorded SDK')
    return cef, chromium


def tools_revision(cef, version):
    spec = ast.literal_eval((cef / 'CHROMIUM_BUILD_COMPATIBILITY.txt').read_text())
    if spec['chromium_checkout'] != 'refs/tags/' + version:
        raise ValueError('CEF requires a different Chromium release')
    return spec['depot_tools_checkout']


def build(work, record, cef, chromium):
    if ' ' in str(work):
        raise ValueError('CEF requires a build directory without spaces')
    subprocess.run(['xcrun', 'metal', '--version'], check=True)
    work.mkdir(parents=True)
    origin = output('git', 'remote', 'get-url', 'origin')
    if not origin.startswith('git@') or ':' not in origin:
        raise ValueError('Use the project GitHub SSH remote to fetch CEF.')
    host = origin.split(':')[0]
    # CEF computes its version from the release branch and origin/master.
    subprocess.run(['git', 'clone', '--no-checkout', f'{host}:chromiumembedded/cef.git', 'cef'],
                   cwd=work, check=True)
    subprocess.run(['git', 'checkout', '--detach', cef], cwd=work / 'cef', check=True)
    version = record['chromium']
    tools = tools_revision(work / 'cef', version)
    depot = work / 'depot_tools'
    subprocess.run(['git', 'init', depot], check=True)
    subprocess.run(['git', 'fetch', '--depth=1',
                    'https://chromium.googlesource.com/chromium/tools/depot_tools.git', tools],
                   cwd=depot, check=True)
    subprocess.run(['git', 'checkout', '--detach', tools], cwd=depot, check=True)
    # Supply the solution to avoid automate-git's floating Siso override.
    # Chromium's own DEPS pins the compiler and build tools.
    (work / 'chromium').mkdir()
    solution = dict(name='src', managed=False,
                    url=f'https://chromium.googlesource.com/chromium/src.git@{chromium}')
    (work / 'chromium/.gclient').write_text(f'solutions = {[solution]!r}\n')
    env = dict(os.environ, PATH=f"{depot}:{os.environ['PATH']}", DEPOT_TOOLS_UPDATE='0',
               DEPOT_TOOLS_METRICS='0', GIT_TERMINAL_PROMPT='0', GN_DEFINES=GN)
    # Disabling depot_tools updates also skips its usual Python bootstrap.
    subprocess.run([depot / 'ensure_bootstrap'], cwd=work, env=env, check=True)
    subprocess.run([sys.executable, 'cef/tools/automate/automate-git.py', f'--download-dir={work}',
                    '--branch=' + version.split('.')[2], '--no-cef-update', '--no-depot-tools-update',
                    '--no-chromium-history', '--arm64-build', '--no-debug-build',
                    '--minimal-distrib-only', '--no-distrib-docs', '--no-distrib-symbols',
                    '--no-distrib-archive'], cwd=work, env=env, check=True)


def record_build(work, record, name, cef, chromium):
    src = work / 'chromium/src'
    for directory, expected in [(src, chromium), (src / 'cef', cef),
                                (work / 'depot_tools', tools_revision(src / 'cef', record['chromium']))]:
        if output('git', 'rev-parse', 'HEAD', cwd=directory) != expected:
            raise ValueError(f'Unexpected source revision in {directory}')
    args = (src / 'out/Release_GN_arm64/args.gn').read_text().replace(' ', '').splitlines()
    for flag in ('proprietary_codecs=true', 'ffmpeg_branding="Chrome"', 'target_cpu="arm64"',
                 'is_official_build=true', 'is_debug=false'):
        if flag not in args:
            raise ValueError(f'Missing CEF build setting {flag}')
    dist = src / 'cef/binary_distrib' / name
    binary = dist / 'Release' / (FRAMEWORK + '.framework') / FRAMEWORK
    if output('lipo', '-archs', binary) != 'arm64':
        raise ValueError('Unexpected CEF architecture')
    # Only the framework and its notices differ. Use the original wrapper
    # and headers for every build of the same CEF revision.
    cache = Path(os.environ.get('WOVENMATTER_CEF_CACHE_DIR', Path.home() / 'Library/Caches/WovenMatter/CEF'))
    cache.mkdir(parents=True, exist_ok=True)
    archive = record['archives']['arm64']
    with tempfile.TemporaryDirectory(dir=cache) as temp:
        stage = Path(temp) / 'media'
        shutil.copytree(dist / 'Release', stage / 'Release', symlinks=True)
        for notice in ('CREDITS.html', 'LICENSE.txt'):
            shutil.copyfile(dist / notice, stage / notice)
        checksum = digest(stage, archive)
        destination = cache / f'media-{checksum}'
        if not destination.exists():
            stage.rename(destination)
        archive['mediaSHA256'] = checksum
        select(cache / name, archive, 'Release')
    PIN.write_text(json.dumps(record, indent=2) + '\n')
    print(f'Recorded {destination}. Run the browser playback fixture before proposing this pin.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='action', required=True)
    select_parser = commands.add_parser('select')
    select_parser.add_argument('sdk', type=Path)
    select_parser.add_argument('arch')
    select_parser.add_argument('configuration')
    commands.add_parser('build', help='Build in a new directory and record the result').add_argument('work', type=Path)
    commands.add_parser('record', help='Record an existing build').add_argument('work', type=Path)
    args = parser.parse_args()
    record = json.loads(PIN.read_text())
    if args.action == 'select':
        print(select(args.sdk, record['archives'][args.arch], args.configuration))
        return
    name = f"cef_binary_{record['version']}_{record['archives']['arm64']['platform']}_minimal"
    cef, chromium = revisions(record, name)
    work = args.work.resolve()
    if args.action == 'build':
        build(work, record, cef, chromium)
    record_build(work, record, name, cef, chromium)


if __name__ == '__main__':
    main()
