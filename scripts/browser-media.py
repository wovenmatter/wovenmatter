#!/usr/bin/env python3
"""Build CEF during maintenance. Xcode only consumes the recorded result."""

import argparse
import ast
import filecmp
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
PATCH = ROOT / 'app/Browser/mac-media.patch'
BACKUP = Path(os.environ.get('WOVENMATTER_CEF_MEDIA_DIR',
                             Path.home() / 'Library/Developer/Woven Matter/BrowserMedia'))
# Recognize the media types, but leave decoding to VideoToolbox and AudioToolbox.
GN = ('is_official_build=true is_debug=false symbol_level=0 chrome_pgo_phase=0 '
      'proprietary_codecs=true ffmpeg_branding=Chromium media_use_openh264=false '
      'rtc_use_h264=false enable_ffmpeg_video_decoders=false '
      'enable_hevc_parser_and_hw_decoder=false treat_warnings_as_errors=false')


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


def select(sdk, archive, configuration, backup=None):
    expected = archive.get('mediaSHA256')
    if expected == 'omitted':
        print('The CEF pin explicitly omits H.264/AAC for this SDK.', file=sys.stderr)
        return sdk
    if expected and not re.fullmatch('[0-9a-f]{64}', expected):
        raise ValueError('Invalid CEF media checksum')
    for root in (sdk.parent, backup):
        if not root or not expected:
            continue
        media = root / f'media-{expected}'
        if not media.exists() and not media.is_symlink():
            continue
        if media.is_symlink() or not media.is_dir() or digest(media, archive) != expected:
            raise ValueError('CEF media checksum mismatch. The files changed or the SDK was updated. '
                             'Restore the verified backup from WOVENMATTER_CEF_MEDIA_DIR or run '
                             'browser-media.py build during maintenance.')
        inputs = json.loads((media / 'build.json').read_text())
        check_flags('\n'.join(inputs['args']))
        if inputs['patchSHA256'] != hashlib.sha256(PATCH.read_bytes()).hexdigest():
            raise ValueError('Rebuild CEF after changing the Mac media patch.')
        return media
    if configuration != 'Debug':
        raise SystemExit('Missing verified CEF media build. Restore the recorded cache or run '
                         'scripts/browser-media.py build during dependency maintenance.')
    # Avoid a Chromium source build for unrelated work on a new development Mac.
    print('Using upstream Debug CEF without H.264/AAC. See docs/DEPENDENCIES.md.', file=sys.stderr)
    return sdk


def output(*command, cwd=ROOT):
    return subprocess.check_output(command, cwd=cwd, text=True).strip()


def revisions(record, readme):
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


def check_encoders():
    encoders = output('ffmpeg', '-hide_banner', '-encoders')
    for encoder in ('aac', 'aac_at', 'h264_videotoolbox'):
        if not re.search(r'^ +[A-Z.]+ +' + encoder + ' ', encoders, re.M):
            raise ValueError(f'The playback fixture needs ffmpeg with the {encoder} encoder')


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
                    custom_vars=dict(checkout_pgo_profiles=False, source_tarball=False),
                    url=f'https://chromium.googlesource.com/chromium/src.git@{chromium}')
    (work / 'chromium/.gclient').write_text(f'solutions = {[solution]!r}\n')
    env = dict(os.environ, PATH=f"{depot}:{os.environ['PATH']}", DEPOT_TOOLS_UPDATE='0',
               DEPOT_TOOLS_METRICS='0', GIT_TERMINAL_PROMPT='0', GN_DEFINES=GN)
    # Disabling depot_tools updates also skips its usual Python bootstrap.
    subprocess.run([depot / 'ensure_bootstrap'], cwd=work, env=env, check=True)
    automate = [sys.executable, 'cef/tools/automate/automate-git.py', f'--download-dir={work}',
                '--branch=' + version.split('.')[2], '--no-cef-update', '--no-depot-tools-update',
                '--no-chromium-history', '--arm64-build', '--no-debug-build']
    subprocess.run([*automate, '--no-build', '--no-distrib'], cwd=work, env=env, check=True)
    subprocess.run(['git', 'apply', PATCH], cwd=work / 'chromium/src', check=True)
    subprocess.run([*automate, '--no-chromium-update', '--force-build', '--minimal-distrib-only',
                    '--no-distrib-docs', '--no-distrib-symbols', '--no-distrib-archive'],
                   cwd=work, env=env, check=True)


def check_flags(args):
    flags = dict(line.split('=', 1) for line in args.replace(' ', '').replace('"', '').splitlines()
                 if '=' in line)
    for flag in [*GN.split(), 'target_cpu=arm64']:
        key, value = flag.split('=')
        if flags.get(key) != value:
            raise ValueError(f'Missing CEF build setting {flag}')


def provenance(work, cef, chromium, tools):
    src = work / 'chromium/src'
    subprocess.run(['git', 'apply', '--reverse', '--check', PATCH], cwd=src, check=True)
    args = (src / 'out/Release_GN_arm64/args.gn').read_text()
    check_flags(args)
    deps = output('buildtools/mac/gn', 'desc', 'out/Release_GN_arm64', '//cef:cef_framework',
                  'deps', '--all', cwd=src)
    if '//third_party/openh264' in deps or '//third_party/ffmpeg:ffmpeg_internal' not in deps:
        raise ValueError('Review the changed CEF media dependencies')
    config = (src / 'third_party/ffmpeg/chromium/config/Chromium/mac/arm64/config_components.h').read_text()
    for decoder in ('H264', 'AAC', 'AAC_FIXED'):
        if f'#define CONFIG_{decoder}_DECODER 0' not in config.splitlines():
            raise ValueError(f'Unexpected FFmpeg decoder {decoder}')
    revisions = output('env', 'DEPOT_TOOLS_UPDATE=0', 'DEPOT_TOOLS_METRICS=0',
                       work / 'depot_tools/gclient', 'revinfo', '-a', cwd=work / 'chromium')
    flags = (src / 'out/Release_GN_arm64/gen/media/media_buildflags.h').read_text()
    return dict(cef=cef, chromium=chromium, depotTools=tools, args=args.splitlines(),
                mediaFlags=flags.splitlines(),
                xcode=output('xcodebuild', '-version'),
                sdk=output('xcrun', '--sdk', 'macosx', '--show-sdk-build-version'),
                patchSHA256=hashlib.sha256(PATCH.read_bytes()).hexdigest(),
                revisions=sorted(revisions.splitlines()))


def test_playback(dist):
    # Exercise the candidate with the pinned upstream wrapper before changing
    # the record. The normal build-only path ends before selecting a runtime.
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        env = dict(os.environ, ARCHS='arm64', DERIVED_FILE_DIR=temp, BUILT_PRODUCTS_DIR=temp,
                   WOVENMATTER_BROWSER_BUILD_ONLY='1', WOVENMATTER_BROWSER_CACHE=temp)
        subprocess.run([ROOT / 'scripts/prepare-browser.sh'], env=env, check=True)
        build = root / 'cef-arm64'
        cmake = next(line.split('=', 1)[1] for line in (build / 'CMakeCache.txt').read_text().splitlines()
                     if line.startswith('CMAKE_COMMAND:INTERNAL='))
        subprocess.run([cmake, '--build', build, '--parallel', '6',
                        '--target', 'WovenBrowserAutomationTests'], check=True)
        (root / 'Contents').mkdir()
        (root / 'Contents/Frameworks').symlink_to(dist / 'Release')
        subprocess.run([sys.executable, '-B', ROOT / 'scripts/test-browser-automation.py',
                        build, root, '--media'], check=True)


def record_build(work, record, name, cef, chromium):
    src = work / 'chromium/src'
    tools = tools_revision(src / 'cef', record['chromium'])
    for directory, expected in [(src, chromium), (src / 'cef', cef), (work / 'depot_tools', tools)]:
        if output('git', 'rev-parse', 'HEAD', cwd=directory) != expected:
            raise ValueError(f'Unexpected source revision in {directory}')
    inputs = provenance(work, cef, chromium, tools)
    dist = src / 'cef/binary_distrib' / name
    binary = dist / 'Release' / (FRAMEWORK + '.framework') / FRAMEWORK
    out = src / 'out/Release_GN_arm64'
    if (binary.stat().st_mtime_ns < (out / 'args.gn').stat().st_mtime_ns or
            not filecmp.cmp(binary, out / (FRAMEWORK + '.framework') / FRAMEWORK, shallow=False)):
        raise ValueError('Stale CEF distribution. Finish building before recording it.')
    if output('lipo', '-archs', binary) != 'arm64':
        raise ValueError('Unexpected CEF architecture')
    test_playback(dist)
    # Only the framework and its notices differ. Use the original wrapper
    # and headers for every build of the same CEF revision.
    cache = Path(os.environ.get('WOVENMATTER_CEF_CACHE_DIR', Path.home() / 'Library/Caches/WovenMatter/CEF'))
    cache.mkdir(parents=True, exist_ok=True)
    archive = record['archives']['arm64'].copy()
    with tempfile.TemporaryDirectory(dir=cache) as temp:
        stage = Path(temp) / 'media'
        shutil.copytree(dist / 'Release', stage / 'Release', symlinks=True)
        for notice in ('CREDITS.html', 'LICENSE.txt'):
            shutil.copyfile(dist / notice, stage / notice)
        (stage / 'build.json').write_text(json.dumps(inputs, indent=2) + '\n')
        checksum = digest(stage, archive)
        destination = cache / f'media-{checksum}'
        if not destination.exists():
            stage.rename(destination)
        archive['mediaSHA256'] = checksum
        select(cache / name, archive, 'Release')
        BACKUP.mkdir(parents=True, exist_ok=True)
        backup = BACKUP / destination.name
        if not backup.exists():
            with tempfile.TemporaryDirectory(dir=BACKUP) as tmp:
                shutil.copytree(destination, Path(tmp) / 'media').rename(backup)
        select(BACKUP / name, archive, 'Release')
    if json.loads(PIN.read_text()) != record:
        raise ValueError('CEF selection changed during the build. Check the new pin before recording.')
    record['archives']['arm64'] = archive
    PIN.write_text(json.dumps(record, indent=2) + '\n')
    print(f'Recorded {destination} after playback passed. Backup at {backup}.')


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
        print(select(args.sdk, record['archives'][args.arch], args.configuration, BACKUP))
        return
    check_encoders()
    name = f"cef_binary_{record['version']}_{record['archives']['arm64']['platform']}_minimal"
    # Read both full source commits from the checksummed upstream SDK.
    sha = record['archives']['arm64']['sha1']
    archive = output(sys.executable, ROOT / 'scripts/cached-download.py',
                     f'https://cef-builds.spotifycdn.com/{name}.tar.bz2', 'sha1', sha)
    cef, chromium = revisions(record, output('tar', '-xOf', archive, f'{name}/README.txt'))
    work = args.work.resolve()
    if args.action == 'build':
        build(work, record, cef, chromium)
    record_build(work, record, name, cef, chromium)


if __name__ == '__main__':
    main()
