#!/usr/bin/env python3
"""Real update round trips, with no provider, Apple, or production access: a signed
full update with one delta from the previous build, and a full-only release."""
import importlib.util
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]

def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

assets = load('assets', 'scripts/release-assets.py')
paths = load('update_paths', 'scripts/verify-update-paths.py')
naming = load('delta_naming', 'scripts/name-update-delta.py')
PREFIX = 'https://github.com/wovenmatter/wovenmatter/releases/download/v0.3.0/'

def run(*args):
    return subprocess.check_output([str(a) for a in args], text=True).strip()

def fails(action):
    try:
        action()
    except (AssertionError, ValueError, subprocess.CalledProcessError):
        return
    raise AssertionError('Invalid update was accepted')

with tempfile.TemporaryDirectory(prefix='wovenmatter-update-test-') as temp:
    root = Path(temp)
    tools = Path(os.environ.get('WOVENMATTER_TEST_SPARKLE_TOOLS') or run(ROOT / 'scripts/prepare-sparkle-tools.sh'))
    # A temporary signing identity, unrelated to the production release key.
    keyfile = root / 'key'
    public = run('swift', '-e', 'import Foundation; import CryptoKit; let k = Curve25519.Signing.PrivateKey(); try k.rawRepresentation.base64EncodedString().write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8); print(k.publicKey.rawRepresentation.base64EncodedString())', keyfile)
    runtime = os.urandom(12 * 1024 * 1024)

    def dmg(build, config, runtime, name):
        stage = root / f'stage-{name}'
        app = stage / 'Woven Matter.app'
        (app / 'Contents/MacOS').mkdir(parents=True)
        (app / 'Contents/Resources').mkdir()
        shutil.copyfile('/usr/bin/true', app / 'Contents/MacOS/Probe')
        (app / 'Contents/MacOS/Probe').chmod(0o755)
        (app / 'Contents/Resources/runtime').write_bytes(runtime)
        (app / 'Contents/Resources/config').write_text(config)
        info = dict(CFBundleIdentifier='wovenmatter.tests.update', CFBundleName='Woven Matter',
                    CFBundleExecutable='Probe', CFBundlePackageType='APPL',
                    CFBundleShortVersionString='0.3.0', CFBundleVersion=str(build), LSMinimumSystemVersion='26.0',
                    SUFeedURL='https://example.invalid/appcast.xml', SUPublicEDKey=public,
                    SURequireSignedFeed=True, SUVerifyUpdateBeforeExtraction=True)
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
        run('codesign', '--force', '--sign', '-', app)
        os.symlink('/Applications', stage / 'Applications')
        image = root / f'{name}.dmg'
        run(ROOT / 'scripts/create-release-dmg.sh', stage, image)
        return image

    def release(name, inputs, maximum_deltas):
        """The production generator flags, naming and feed signature; returns the release folder."""
        archives, output = root / f'{name}-archives', root / name
        archives.mkdir()
        output.mkdir()
        for source, asset in inputs:
            shutil.copyfile(source, archives / asset)
        run(tools / 'bin/generate_appcast', '--ed-key-file', keyfile, '--download-url-prefix', PREFIX,
            '--maximum-versions', '1', '--maximum-deltas', maximum_deltas, '--versions', '2',
            '-o', archives / 'appcast.xml', archives)
        delta = naming.name(archives, '0.3.0', 2)
        run(tools / 'bin/sign_update', '--ed-key-file', keyfile, archives / 'appcast.xml')
        run(tools / 'bin/sign_update', '--verify', '--ed-key-file', keyfile, archives / 'appcast.xml')
        for file in ['appcast.xml', 'WovenMatter_0.3.0_2_arm64.dmg', *([delta] if delta else [])]:
            shutil.copyfile(archives / file, output / file)
        shutil.copyfile(output / 'WovenMatter_0.3.0_2_arm64.dmg', output / 'WovenMatter_0.3.0_arm64.dmg')
        return output, delta

    old = dmg(1, 'old', runtime, 'old')
    new = dmg(2, 'new', runtime[:-4096] + os.urandom(8192), 'new')
    bases = root / 'bases'
    bases.mkdir()
    shutil.copyfile(old, bases / 'WovenMatter_0.3.0_1_arm64.dmg')

    # One delta from the previous build, beside the full update.
    output, delta = release('delta', [(old, 'WovenMatter_0.3.0_1_arm64.dmg'), (new, 'WovenMatter_0.3.0_2_arm64.dmg')], '1')
    assert delta == 'WovenMatter_0.3.0_2_from_1_arm64.delta', delta
    full = output / 'WovenMatter_0.3.0_2_arm64.dmg'
    patch = output / delta
    assert patch.stat().st_size * 10 < full.stat().st_size, 'Delta is not much smaller than the full update'
    paths.verify(output, bases, tools, notarized=False)
    assets.prepare(output, '0.3.0', 2, 'a' * 40)
    run('swift', ROOT / 'scripts/verify-update-signatures.swift', output, public)
    fails(lambda: assets.verify(output, '0.3.0', 'b' * 40))
    fails(lambda: paths.verify(output, notarized=False))  # a delta needs its base
    original = patch.read_bytes()
    patch.write_bytes(original + b'tampered')
    fails(lambda: assets.verify(output, '0.3.0', 'a' * 40))
    fails(lambda: run('swift', ROOT / 'scripts/verify-update-signatures.swift', output, public))
    patch.write_bytes(original)
    # A delta applied to a different build-1 app is refused.
    wrong = root / 'wrong-bases'
    wrong.mkdir()
    shutil.copyfile(dmg(1, 'other', os.urandom(len(runtime)), 'other'), wrong / 'WovenMatter_0.3.0_1_arm64.dmg')
    fails(lambda: paths.verify(output, wrong, tools, notarized=False))
    # A second delta is neither in the record nor offered by the feed.
    stray = output / 'WovenMatter_0.3.0_2_from_0_arm64.delta'
    shutil.copyfile(patch, stray)
    fails(lambda: assets.verify(output, '0.3.0', 'a' * 40))
    fails(lambda: paths.verify(output, bases, tools, notarized=False))
    stray.unlink()
    assets.verify(output, '0.3.0', 'a' * 40)

    # Full-only, as when there is no base or the delta passes its time limit.
    output, delta = release('full', [(new, 'WovenMatter_0.3.0_2_arm64.dmg')], '0')
    assert delta == ''
    full = output / 'WovenMatter_0.3.0_2_arm64.dmg'
    paths.verify(output, notarized=False)
    assets.prepare(output, '0.3.0', 2, 'a' * 40)
    run('swift', ROOT / 'scripts/verify-update-signatures.swift', output, public)
    original = full.read_bytes()
    full.write_bytes(original + b'tampered')
    fails(lambda: assets.verify(output, '0.3.0', 'a' * 40))
    fails(lambda: run('swift', ROOT / 'scripts/verify-update-signatures.swift', output, public))
    full.write_bytes(original)
    # A delta the feed does not offer is rejected, not silently skipped.
    shutil.copyfile(patch, output / 'WovenMatter_0.3.0_2_from_1_arm64.delta')
    fails(lambda: assets.verify(output, '0.3.0', 'a' * 40))
    fails(lambda: paths.verify(output, bases, tools, notarized=False))
    print(f'Update round trips passed: {patch.stat().st_size:,}-byte delta and {full.stat().st_size:,}-byte full update, '
          'each reconstructing the signed app; tampering, a wrong base, stray deltas and a wrong source revision are refused.')
