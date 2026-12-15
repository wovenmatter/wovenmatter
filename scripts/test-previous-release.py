"""Offline tests of which published release scripts/prepare-previous-release.py
chooses: its patch base and the newest assembled update. A stand-in gh serves
fixture releases; nothing reaches GitHub."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parent

GH = '''#!/usr/bin/env python3
import json, os, shutil, sys
from pathlib import Path
root = Path(os.environ['FIXTURE'])
args = sys.argv[1:]
args = args[:args.index('--repo')]
if args[:2] == ['release', 'list']:
    print(json.dumps([{'tagName': t, 'isDraft': False, 'isPrerelease': False}
                      for t in json.loads((root / 'order.json').read_text())]))
elif args[:2] == ['release', 'view']:
    print(json.dumps({'assets': [{'name': p.name} for p in (root / args[2]).iterdir()]}))
elif args[:2] == ['release', 'download']:
    tag, folder = args[2], Path(args[args.index('--dir') + 1])
    for i, a in enumerate(args):
        if a == '--pattern':
            shutil.copyfile(root / tag / args[i + 1], folder / args[i + 1])
else:
    sys.exit('unexpected gh ' + ' '.join(args))
'''


def release(root, version, build, assembled):
    """A published release folder, with its record and checksums."""
    folder = root / ('v' + version)
    folder.mkdir()
    dmg = f'WovenMatter_{version}_{build}_arm64.dmg'
    pack = f'WovenMatter_{version}_{build}_arm64.pack'
    (folder / dmg).write_bytes(f'dmg {version}'.encode())
    (folder / f'WovenMatter_{version}_arm64.dmg').write_bytes(f'dmg {version}'.encode())
    assembly = [pack, 'assembly.json'] if assembled else []
    if assembled:
        (folder / pack).write_bytes(f'pack {version}'.encode())
        (folder / 'assembly.json').write_text(f'signature\n{{"pack":"https://example.invalid/{pack}"}}')
    (folder / 'release-build.json').write_text(json.dumps(dict(
        version=version, build=build, source_revision='a' * 40, full_asset=dmg, assembly_assets=assembly)))
    (folder / 'SHA256SUMS.txt').write_text(''.join(
        f'{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n' for p in sorted(folder.iterdir())))
    return folder


class PreviousRelease(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.fixture = self.root / 'fixture'
        self.fixture.mkdir()
        bin_folder = self.root / 'bin'
        bin_folder.mkdir()
        (bin_folder / 'gh').write_text(GH)
        (bin_folder / 'gh').chmod(0o755)
        self.env = dict(os.environ, FIXTURE=str(self.fixture), PATH=f'{bin_folder}:{os.environ["PATH"]}')

    def prepare(self, order, build):
        (self.fixture / 'order.json').write_text(json.dumps(order))
        out = self.root / 'previous'
        result = subprocess.run([sys.executable, '-I', SCRIPTS / 'prepare-previous-release.py', out, str(build)],
                                env=self.env, capture_output=True, text=True)
        files = sorted(str(p.relative_to(out)) for p in out.rglob('*') if p.is_file()) if out.exists() else []
        return result, files

    def test_latest_with_an_assembled_update_provides_both(self):
        release(self.fixture, '0.6.5', 2774, True)
        release(self.fixture, '0.6.6', 2781, True)
        result, files = self.prepare(['v0.6.6', 'v0.6.5'], 2900)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(files, ['WovenMatter_0.6.6_2781_arm64.dmg', 'assembly/WovenMatter_0.6.6_2781_arm64.pack',
                                 'assembly/assembly.json'])

    def test_latest_without_one_takes_the_newest_earlier_one(self):
        release(self.fixture, '0.6.5', 2774, True)
        release(self.fixture, '0.6.6', 2781, True)
        release(self.fixture, '0.6.7', 2856, False)
        # Listed out of version order: the highest version is still the patch base.
        result, files = self.prepare(['v0.6.6', 'v0.6.7', 'v0.6.5'], 2900)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(files, ['WovenMatter_0.6.7_2856_arm64.dmg', 'assembly/WovenMatter_0.6.6_2781_arm64.pack',
                                 'assembly/assembly.json'])

    def test_no_published_release_stops_the_release(self):
        result, _ = self.prepare([], 2900)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('No published release to patch from', result.stderr)

    def test_a_latest_build_not_older_than_the_new_one_stops_the_release(self):
        release(self.fixture, '0.6.6', 2781, True)
        result, _ = self.prepare(['v0.6.6'], 2781)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('not older than build 2781', result.stderr)

    def test_no_published_assembled_update_stops_the_release(self):
        release(self.fixture, '0.6.6', 2781, False)
        release(self.fixture, '0.6.7', 2856, False)
        result, _ = self.prepare(['v0.6.7', 'v0.6.6'], 2900)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('No published release has an assembled update', result.stderr)

    def test_a_checksum_mismatch_stops_the_release(self):
        release(self.fixture, '0.6.6', 2781, True)
        release(self.fixture, '0.6.7', 2856, False)
        (self.fixture / 'v0.6.6' / 'WovenMatter_0.6.6_2781_arm64.pack').write_bytes(b'tampered')
        result, _ = self.prepare(['v0.6.7', 'v0.6.6'], 2900)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('does not match its checksum', result.stderr)


if __name__ == '__main__':
    unittest.main()
