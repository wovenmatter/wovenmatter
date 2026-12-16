#!/usr/bin/env python3
"""Real update round trips, with no provider, Apple, or production access: a signed
full update with an assembled update continued from the previous release, the
refusal of a release without a usable assembled update, and a fixture app that Sparkle updates across two releases
through an assembled update, then relaunches."""
from functools import partial
import hashlib
import http.server
import importlib.util
import json
import lzma
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]

def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

assets = load('assets', 'scripts/release-assets.py')
paths = load('update_paths', 'scripts/verify-update-paths.py')
assembly = load('update_assembly', 'scripts/build-update-assembly.py')
PREFIX = 'https://github.com/wovenmatter/wovenmatter/releases/download/v0.3.0/'


class Ranges(http.server.SimpleHTTPRequestHandler):
    """Serves one byte range per request, as release storage does."""
    def log_message(self, *args):
        pass

    def do_GET(self):
        header = self.headers.get('Range')
        if not header:
            return super().do_GET()
        path = Path(self.translate_path(self.path))
        lower, upper = (int(x) for x in header.removeprefix('bytes=').split('-'))
        with path.open('rb') as f:
            f.seek(lower)
            data = f.read(upper - lower + 1)
        self.send_response(206)
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Content-Range', f'bytes {lower}-{upper}/{path.stat().st_size}')
        self.end_headers()
        self.wfile.write(data)


# A fixture app updating itself as DesktopUpdater does: it assembles the newest
# release, offers Sparkle its feed and archive over loopback, downloads automatically
# and installs at once; relaunched on the new build, it reports and quits.
PROBE = r"""
import AppKit
import Sparkle

final class Probe: NSObject, NSApplicationDelegate, SPUUpdaterDelegate {
    var controller: SPUStandardUpdaterController?
    var offer: UpdateAssembly.Offer?
    let info = Bundle.main.infoDictionary!

    func note(_ line: String) {
        let path = info["ProbeMarker"] as! String
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        let handle = FileHandle(forWritingAtPath: path)!
        handle.seekToEndOfFile()
        handle.write(Data((line + "\n").utf8))
        handle.closeFile()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let build = info["CFBundleVersion"] as! String
        guard build == "1" else {
            note("relaunched \(build)")
            NSApp.terminate(nil)
            return
        }
        Task { @MainActor in
            do {
                let feed = URL(string: info["SUFeedURL"] as! String)!
                let (data, _) = try await URLSession.shared.data(from: feed.deletingLastPathComponent().appendingPathComponent(UpdateAssembly.indexName))
                let index = try UpdateAssembly.signedIndex(data, publicKey: info["SUPublicEDKey"] as! String)
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("probe-assembled-\(UUID().uuidString)")
                guard let result = try await UpdateAssembly.assemble(index, installed: Bundle.main.bundleURL,
                                                                    source: UpdateAssembly.Web(), into: folder) else {
                    throw UpdateAssembly.Failure("not assembled")
                }
                offer = try await UpdateAssembly.Offer.start(result)
                note("assembled \(result.downloaded) bytes")
            } catch {
                note("failed \(error)")
                NSApp.terminate(nil)
                return
            }
            let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
            self.controller = controller
            controller.updater.automaticallyDownloadsUpdates = true
            controller.startUpdater()
            controller.updater.checkForUpdatesInBackground()
        }
    }

    func feedURLString(for updater: SPUUpdater) -> String? { offer?.feed.absoluteString }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        note("downloading \(request.url!.absoluteString)")
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        note("installing \(item.versionString)")
        immediateInstallHandler()
        return true
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) { note("no update: \(error)") }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        note("aborted \(error)")
        NSApp.terminate(nil)
    }
}

let delegate = Probe()
NSApplication.shared.delegate = delegate
NSApplication.shared.run()
"""

def run(*args):
    return subprocess.check_output([str(a) for a in args], text=True).strip()

def fails(action):
    try:
        action()
    except (AssertionError, ValueError, subprocess.CalledProcessError):
        return
    raise AssertionError('Invalid update was accepted')

def refused(action, reason):
    """Like fails, for this reason only."""
    try:
        action()
    except (AssertionError, ValueError) as error:
        assert reason in str(error), f'Refused for another reason: {error}'
        return
    raise AssertionError('Invalid update was accepted')

def detaches_a_busy_image():
    """A tool still exiting when a stopped build detaches keeps its image busy for
    a moment: the detach waits and retries, then forces it."""
    sleep, path = paths.time, os.environ['PATH']
    with tempfile.TemporaryDirectory(prefix='wovenmatter-detach-test-') as temp:
        bin, calls = Path(temp), Path(temp) / 'calls'
        (bin / 'hdiutil').write_text(f"""#!/bin/sh
echo "$*" >> '{calls}'
[ "$2" = -force ] && exit 0
[ "$(wc -l < '{calls}')" -gt "$BUSY" ] && exit 0
exit 16
""")
        (bin / 'hdiutil').chmod(0o755)
        paths.time = type('Clock', (), {'sleep': staticmethod(lambda seconds: None)})
        os.environ['PATH'] = f'{bin}:{path}'
        try:
            for busy, expected in [(2, ['detach /dev/disk9'] * 3),
                                   (99, ['detach /dev/disk9'] * 4 + ['detach -force /dev/disk9'])]:
                calls.write_text('')
                os.environ['BUSY'] = str(busy)
                paths.detach('/dev/disk9')
                assert calls.read_text().splitlines() == expected, calls.read_text()
        finally:
            paths.time, os.environ['PATH'] = sleep, path
            os.environ.pop('BUSY', None)

detaches_a_busy_image()

with tempfile.TemporaryDirectory(prefix='wovenmatter-update-test-') as temp:
    root = Path(temp)
    # Patches rebuild their files, stay small and are made quickly, repetitive files included.
    run('xcrun', 'swiftc', '-swift-version', '6', '-O', ROOT / 'app/App/Platform/UpdateAssembly.swift',
        ROOT / 'scripts/test-support/UpdatePatchTests.swift', '-o', root / 'check-update-patches')
    print(run(root / 'check-update-patches'))
    tools = Path(os.environ.get('WOVENMATTER_TEST_SPARKLE_TOOLS') or run(ROOT / 'scripts/prepare-sparkle-tools.sh'))
    # A temporary signing identity, unrelated to the production release key.
    keyfile = root / 'key'
    public = run('swift', '-e', 'import Foundation; import CryptoKit; let k = Curve25519.Signing.PrivateKey(); try k.rawRepresentation.base64EncodedString().write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8); print(k.publicKey.rawRepresentation.base64EncodedString())', keyfile)
    runtime = os.urandom(12 * 1024 * 1024)

    def dmg(build, config, runtime, name, extra={}):
        stage = root / f'stage-{name}'
        app = stage / 'Woven Matter.app'
        (app / 'Contents/MacOS').mkdir(parents=True)
        (app / 'Contents/Resources').mkdir()
        shutil.copyfile('/usr/bin/true', app / 'Contents/MacOS/Probe')
        (app / 'Contents/MacOS/Probe').chmod(0o755)
        (app / 'Contents/Resources/runtime').write_bytes(runtime)
        (app / 'Contents/Resources/config').write_text(config)
        for file, data in extra.items():
            (app / 'Contents/Resources' / file).write_bytes(data)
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

    def release(name, new, build=2):
        """The production generator flags and feed signature; returns the release folder."""
        archives, output = root / f'{name}-archives', root / name
        archives.mkdir()
        output.mkdir()
        image = f'WovenMatter_0.3.0_{build}_arm64.dmg'
        shutil.copyfile(new, archives / image)
        run(tools / 'bin/generate_appcast', '--ed-key-file', keyfile, '--download-url-prefix', PREFIX,
            '--maximum-versions', '1', '--maximum-deltas', '0', '--versions', str(build),
            '-o', archives / 'appcast.xml', archives)
        run(tools / 'bin/sign_update', '--ed-key-file', keyfile, archives / 'appcast.xml')
        run(tools / 'bin/sign_update', '--verify', '--ed-key-file', keyfile, archives / 'appcast.xml')
        for file in ['appcast.xml', image]:
            shutil.copyfile(archives / file, output / file)
        shutil.copyfile(output / image, output / 'WovenMatter_0.3.0_arm64.dmg')
        paths.verify(output, notarized=False)
        return output

    old = dmg(1, 'old', runtime, 'old')
    new = dmg(2, 'new', runtime[:-4096] + os.urandom(8192), 'new')
    previous = root / 'previous'
    previous.mkdir()
    shutil.copyfile(old, previous / 'WovenMatter_0.3.0_1_arm64.dmg')

    # The full update and the assembled update, continued from the previous release.
    output = release('assembled', new)
    full = output / 'WovenMatter_0.3.0_2_arm64.dmg'
    assembly.build(full, '0.3.0', 2, output / 'appcast.xml', output, keyfile, tools, previous, prefix=PREFIX, notarized=False)
    assets.prepare(output, '0.3.0', 2, 'a' * 40)
    run('swift', ROOT / 'scripts/verify-update-signatures.swift', output, public)
    fails(lambda: assets.verify(output, '0.3.0', 'b' * 40))
    index = output / 'assembly.json'
    original = index.read_bytes()
    assert b'"build":2' in original
    index.write_bytes(original.replace(b'"build":2', b'"build":3'))
    fails(lambda: run('swift', ROOT / 'scripts/verify-update-signatures.swift', output, public))
    index.write_bytes(original)
    original = full.read_bytes()
    full.write_bytes(original + b'tampered')
    fails(lambda: assets.verify(output, '0.3.0', 'a' * 40))
    fails(lambda: run('swift', ROOT / 'scripts/verify-update-signatures.swift', output, public))
    full.write_bytes(original)
    # A file outside the release record is refused.
    stray = output / 'WovenMatter_0.3.0_1_arm64.dmg'
    stray.write_bytes(b'stray')
    fails(lambda: assets.verify(output, '0.3.0', 'a' * 40))
    stray.unlink()
    assets.verify(output, '0.3.0', 'a' * 40)
    # Built from the copy the full update's check verified and kept, as releases are.
    output = release('kept', new)
    kept = root / 'kept-app'
    kept.mkdir()
    paths.verify(output, notarized=False, keep=kept)
    assert paths.tree(kept / 'Woven Matter.app'), 'The verified copy was not kept'
    assembly.build(output / 'WovenMatter_0.3.0_2_arm64.dmg', '0.3.0', 2, output / 'appcast.xml', output, keyfile, tools,
                   previous, prefix=PREFIX, notarized=False, app=kept / 'Woven Matter.app')
    assets.prepare(output, '0.3.0', 2, 'a' * 40)
    run('swift', ROOT / 'scripts/verify-update-signatures.swift', output, public)

    # The next release's case: the patch base (build 12) published no assembled
    # update, so chains continue from, and unchanged files are copied out of,
    # build 11's, whose own chains began at build 10. The runtime changes in
    # every build, `b` only in 11 and 13, and `c` never.
    def changed(data):
        return data[:-8192] + os.urandom(8192)
    a = [os.urandom(1 << 20)]
    for _ in range(3):
        a.append(changed(a[-1]))
    b0, c = os.urandom(1 << 20), os.urandom(1 << 20)
    b1 = changed(b0)
    b3 = changed(b1)
    images = {build: dmg(build, f'config {build}', a[build - 10], f'g{build}', {'b': bee, 'c': c})
              for build, bee in [(10, b0), (11, b1), (12, b1), (13, b3)]}

    def pack_of(build):
        return f'WovenMatter_0.3.0_{build}_arm64.pack'

    def chained(build, base, published):
        """Build's assembled update, patched from base's image and continuing published's."""
        output = release(f'r{build}', images[build], build)
        previous = None
        if base:
            previous = root / f'p{build}'
            (previous / 'assembly').mkdir(parents=True)
            shutil.copyfile(images[base], previous / f'WovenMatter_0.3.0_{base}_arm64.dmg')
            for name in ['assembly.json', pack_of(published)]:
                shutil.copyfile(root / f'r{published}' / name, previous / 'assembly' / name)
        assembly.build(output / f'WovenMatter_0.3.0_{build}_arm64.dmg', '0.3.0', build, output / 'appcast.xml',
                       output, keyfile, tools, previous, prefix=PREFIX, notarized=False)
        return output

    def manifest(build):
        folder = root / f'r{build}'
        index = json.loads((folder / 'assembly.json').read_text().split('\n', 1)[1])
        with (folder / pack_of(build)).open('rb') as pack:
            pack.seek(index['manifest']['offset'])
            data = pack.read(index['manifest']['length'])
        return {e['path']: e for e in json.loads(lzma.decompress(data))['entries']}

    chained(10, None, None)
    chained(11, 10, 10)
    logs = []
    build_tool = assembly.tool

    def logged(*args):
        result = subprocess.run([str(assembly.TOOL), *map(str, args)], capture_output=True, text=True, check=True)
        logs.append(result.stderr)
        return result.stdout
    assembly.tool = logged
    try:
        newest = chained(13, 12, 11)
    finally:
        assembly.tool = build_tool
    copied = re.search(r'Copied (\d+) unchanged files', logs[0])
    assert copied and int(copied[1]) >= 1, f'Nothing was copied from the published pack:\n{logs[0]}'
    entries, before = manifest(13), manifest(11)
    sha = lambda data: hashlib.sha256(data).hexdigest()
    chain = lambda entry: [patch['from'] for patch in entry.get('patches') or []]
    # Changed in 12 and 13: only the patch from the base.
    assert chain(entries['Contents/Resources/runtime']) == [sha(a[2])], entries['Contents/Resources/runtime']
    # Changed only in 13: build 11's chain, then the patch from the base.
    assert chain(entries['Contents/Resources/b']) == [sha(b0), sha(b1)], entries['Contents/Resources/b']
    # Build 11's patch, in build 11's pack, which its own index names implicitly.
    inherited = json.loads(json.dumps(before['Contents/Resources/b']['patches'][0]))
    inherited['piece']['url'] = inherited['piece'].get('url') or PREFIX + pack_of(11)
    assert entries['Contents/Resources/b']['patches'][0] == inherited, entries['Contents/Resources/b']
    assert not entries['Contents/Resources/c'].get('patches')
    # Apps on builds 10, 11 and 12 each rebuild build 13 (assemble checks its signed hash).
    packs = [arg for build in (10, 11, 13) for arg in ('--pack', f'{PREFIX}{pack_of(build)}={root / f"r{build}" / pack_of(build)}')]
    for build in (10, 11, 12):
        with paths.mounted_app(images[build]) as installed:
            report = json.loads(run(ROOT / 'scripts/update-assembly.sh', 'assemble', '--index', newest / 'assembly.json',
                                    '--public-key', public, '--installed', installed, *packs,
                                    '--out', root / f'from-{build}'))
        # The runtime's chain starts at build 12, so earlier apps fetch it whole;
        # `b` comes through its chain and `c` from the app, so nothing else is whole.
        limit = (256 << 10) + (0 if build == 12 else 1 << 20)
        assert report['downloaded'] < limit, f'Build {build} downloaded {report["downloaded"]:,} bytes'
        shutil.rmtree(root / f'from-{build}')

    # A release without its assembled update is refused: every installed app
    # would download the whole disk image.
    output = release('full', new)
    refused(lambda: assets.prepare(output, '0.3.0', 2, 'a' * 40), 'The release has no assembled update')
    # So is one the published release's app would not use, being no smaller than the image.
    unrelated = dmg(2, 'new', os.urandom(len(runtime)), 'unrelated')
    output = release('unrelated', unrelated)
    refused(lambda: assembly.build(output / 'WovenMatter_0.3.0_2_arm64.dmg', '0.3.0', 2, output / 'appcast.xml',
                                   output, keyfile, tools, previous, prefix=PREFIX, notarized=False),
            'would not use the assembled update')
    assert not (output / 'assembly.json').exists(), 'A refused assembled update reached the release folder'
    print(f'Update round trips passed: {full.stat().st_size:,}-byte full update and its assembled update, '
          'each reconstructing the signed app; tampering, stray files, a wrong source revision, a missing '
          'assembled update and one no smaller than the image are refused.')

    # Sparkle installs an assembled update in a real app: build 1 fetches only
    # what it lacks of build 3 (its runtime through the chain of patches 1→2→3),
    # Sparkle verifies the signed archive, installs it and relaunches build 3.
    probe_source = root / 'probe'
    probe_source.mkdir()
    (probe_source / 'main.swift').write_text(PROBE)
    run('xcrun', 'swiftc', '-swift-version', '5', '-O', '-F', tools, '-framework', 'Sparkle',
        '-Xlinker', '-rpath', '-Xlinker', '@executable_path/../Frameworks',
        probe_source / 'main.swift', ROOT / 'app/App/Platform/UpdateAssembly.swift', '-o', probe_source / 'Probe')
    served = root / 'served'
    served.mkdir()
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), partial(Ranges, directory=str(served)))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    web = f'http://127.0.0.1:{server.server_address[1]}/'
    marker = root / 'probe.log'
    probe_runtime = os.urandom(12 * 1024 * 1024)
    releases = {}
    for build in (1, 2, 3):
        app = root / f'probe-{build}' / 'Probe.app'
        (app / 'Contents/MacOS').mkdir(parents=True)
        (app / 'Contents/Resources').mkdir()
        run('ditto', tools / 'Sparkle.framework', app / 'Contents/Frameworks/Sparkle.framework')
        shutil.copyfile(probe_source / 'Probe', app / 'Contents/MacOS/Probe')
        (app / 'Contents/MacOS/Probe').chmod(0o755)
        probe_runtime = probe_runtime[:-8192] + os.urandom(8192)
        (app / 'Contents/Resources/runtime').write_bytes(probe_runtime)
        info = dict(CFBundleIdentifier='wovenmatter.tests.update.probe', CFBundleName='Probe',
                    CFBundleExecutable='Probe', CFBundlePackageType='APPL', LSUIElement=True,
                    CFBundleShortVersionString=f'0.3.{build}', CFBundleVersion=str(build),
                    LSMinimumSystemVersion='26.0', SUFeedURL=web + 'appcast.xml', SUPublicEDKey=public,
                    SUEnableAutomaticChecks=False, SUAutomaticallyUpdate=False, SUAllowsAutomaticUpdates=True,
                    SURequireSignedFeed=True,
                    SUVerifyUpdateBeforeExtraction=True, ProbeMarker=str(marker))
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
        run('codesign', '--force', '--sign', '-', app)
        appcast = root / f'probe-{build}' / 'appcast.xml'
        appcast.write_text('<?xml version="1.0" encoding="utf-8"?><rss version="2.0" '
                           'xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>Probe</title>'
                           f'<item><title>0.3.{build}</title><sparkle:version>{build}</sparkle:version>'
                           f'<sparkle:shortVersionString>0.3.{build}</sparkle:shortVersionString>'
                           '<sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>'
                           f'<enclosure url="{web}Probe_{build}.dmg" length="1" type="application/octet-stream"/>'
                           '</item></channel></rss>')
        out = root / f'probe-{build}' / 'out'
        previous = releases.get(build - 1)

        def build_probe(out, previous_pack=None):
            return subprocess.run([str(a) for a in [
                ROOT / 'scripts/update-assembly.sh', 'build', '--app', app, '--version', f'0.3.{build}',
                '--build', build, '--pack-url', f'{web}Probe_{build}.pack', '--full', 64 * 1024 * 1024,
                '--appcast', appcast, '--key', keyfile, '--sign-update', tools / 'bin/sign_update',
                '--public-key', public, '--out', out,
                *(['--previous-app', previous[0], '--previous-index', previous[1] / 'assembly.json',
                   '--previous-pack', previous_pack or previous[1] / f'Probe_{build - 1}.pack'] if previous else [])]],
                capture_output=True, text=True, check=True).stderr
        if previous:
            # A previous pack whose files differ from its signed index is refused.
            index = json.loads((previous[1] / 'assembly.json').read_text().split('\n', 1)[1])
            corrupt = bytearray((previous[1] / f'Probe_{build - 1}.pack').read_bytes())
            for offset in range(index['manifest']['offset']):
                corrupt[offset] ^= 0xFF
            (root / 'corrupt.pack').write_bytes(corrupt)
            try:
                build_probe(root / f'probe-{build}' / 'corrupt', root / 'corrupt.pack')
                raise AssertionError('A corrupt previous pack was accepted')
            except subprocess.CalledProcessError as error:
                assert 'does not match its signed index' in error.stderr, error.stderr
        log = build_probe(out)
        # Sparkle's framework is unchanged, so its files are copied from the previous pack.
        copied = re.search(r'Copied (\d+) unchanged files', log)
        assert not previous or (copied and int(copied[1]) > 0), f'Nothing was copied from the previous pack:\n{log}'
        shutil.copyfile(out / f'Probe_{build}.pack', served / f'Probe_{build}.pack')
        releases[build] = (app, out)
    newest = releases[3][1]
    shutil.copyfile(newest / 'assembly.json', served / 'assembly.json')
    expected = paths.tree(releases[3][0])

    def assemble(*args):
        return json.loads(run(ROOT / 'scripts/update-assembly.sh', 'assemble', '--index', served / 'assembly.json',
                              '--out', root / 'probe-assembled', *args))
    report = assemble('--public-key', public, '--installed', releases[1][0])
    shutil.rmtree(root / 'probe-assembled')
    assert report['downloaded'] < len(probe_runtime) // 20, f'Assembled update fetched {report["downloaded"]:,} bytes'
    # A different signing key, or a pack piece that differs from its hash, is refused.
    other = run('swift', '-e', 'import CryptoKit; print(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString())')
    fails(lambda: assemble('--public-key', other, '--installed', releases[1][0]))
    tampered = root / 'tampered.pack'
    pack = bytearray((served / 'Probe_3.pack').read_bytes())
    pack[len(pack) // 3] ^= 0xFF
    tampered.write_bytes(pack)
    fails(lambda: assemble('--public-key', public, '--pack', f'{web}Probe_3.pack={tampered}'))

    installed = root / 'installed' / 'Probe.app'
    run('ditto', releases[1][0], installed)
    run('open', '-n', installed)
    deadline = time.time() + 180
    while time.time() < deadline and 'relaunched 3' not in (marker.read_text() if marker.exists() else ''):
        time.sleep(1)
    log = marker.read_text() if marker.exists() else ''
    assert 'relaunched 3' in log, f'Sparkle did not install the assembled update:\n{log}'
    assert paths.tree(installed) == expected, 'The installed app differs from the release'
    server.shutdown()
    subprocess.run(['defaults', 'delete', 'wovenmatter.tests.update.probe'], capture_output=True)
    print(f'Assembled update installed by Sparkle and relaunched after fetching {report["downloaded"]:,} of a '
          f'{len(probe_runtime):,}-byte runtime; a wrong key and a tampered pack are refused.')
