"""Offline checks for selection of the framework that goes into the app."""
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('media', Path(__file__).with_name('browser-media.py'))
media = importlib.util.module_from_spec(spec)
spec.loader.exec_module(media)


class MediaTests(unittest.TestCase):
    def setUp(self):
        cache = tempfile.TemporaryDirectory()
        self.addCleanup(cache.cleanup)
        self.sdk = Path(cache.name) / 'upstream'
        self.sdk.mkdir()
        self.archive = {'sha1': 'a' * 40}
        stage = self.sdk.parent / 'stage'
        (stage / 'Release').mkdir(parents=True)
        (stage / 'Release/framework').write_bytes(b'framework')
        (stage / 'CREDITS.html').write_bytes(b'credits')
        self.archive['mediaSHA256'] = media.digest(stage, self.archive)
        self.payload = stage.rename(self.sdk.parent / ('media-' + self.archive['mediaSHA256']))

    def test_shipping_architecture_has_a_pin(self):
        archive = json.loads(media.PIN.read_text())['archives']['arm64']
        self.assertRegex(archive['mediaSHA256'], r'^[0-9a-f]{64}$')

    def test_only_debug_can_use_stock_cef_when_cache_is_absent(self):
        for config in ('Release', 'Debug'):
            self.assertEqual(media.select(self.sdk, self.archive, config), self.payload)
        self.payload.rename(self.sdk.parent / 'unrelated')
        self.assertEqual(media.select(self.sdk, self.archive, 'Debug'), self.sdk)
        for archive in (self.archive, {'sha1': 'a' * 40}):
            with self.assertRaises(SystemExit):
                media.select(self.sdk, archive, 'Release')

    def test_payload_belongs_to_one_sdk(self):
        with self.assertRaisesRegex(ValueError, 'checksum'):
            media.select(self.sdk, dict(self.archive, sha1='b' * 40), 'Release')

    def test_changed_or_linked_contents_are_never_used(self):
        for config in ('Debug', 'Release'):
            for path in (self.payload / 'Release/framework', self.payload / 'CREDITS.html'):
                original = path.read_bytes()
                path.write_bytes(original + b'!')
                with self.assertRaisesRegex(ValueError, 'checksum'):
                    media.select(self.sdk, self.archive, config)
                path.write_bytes(original)
        (self.payload / 'link').symlink_to(self.sdk)
        with self.assertRaisesRegex(ValueError, 'symlink'):
            media.select(self.sdk, self.archive, 'Release')


if __name__ == '__main__':
    unittest.main()
