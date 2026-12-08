#!/usr/bin/env python3
"""Real update round trips, with no provider, Apple, or production access: a signed
full update with one delta from the previous build and an assembled update, a
full-only release, and a fixture app that Sparkle updates across two releases
through an assembled update, then relaunches."""
from functools import partial
import http.server
import importlib.util
import json
import os
from pathlib import Path
import plistlib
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
naming = load('delta_naming', 'scripts/name-update-delta.py')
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
    # The assembled update, built and verified as the release builds it.
    assembly.build(full, '0.3.0', 2, output / 'appcast.xml', output, keyfile, tools, bases, prefix=PREFIX, notarized=False)
    assets.prepare(output, '0.3.0', 2, 'a' * 40)
    run('swift', ROOT / 'scripts/verify-update-signatures.swift', output, public)
    fails(lambda: assets.verify(output, '0.3.0', 'b' * 40))
    index = output / 'assembly.json'
    original = index.read_bytes()
    assert b'"build":2' in original
    index.write_bytes(original.replace(b'"build":2', b'"build":3'))
    fails(lambda: run('swift', ROOT / 'scripts/verify-update-signatures.swift', output, public))
    index.write_bytes(original)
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
        run(ROOT / 'scripts/update-assembly.sh', 'build', '--app', app, '--version', f'0.3.{build}', '--build', build,
            '--pack-url', f'{web}Probe_{build}.pack', '--full', 64 * 1024 * 1024, '--appcast', appcast,
            '--key', keyfile, '--sign-update', tools / 'bin/sign_update', '--public-key', public, '--out', out,
            *(['--previous-app', previous[0], '--previous-index', previous[1] / 'assembly.json'] if previous else []))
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
