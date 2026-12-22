"""Offline checks for selection of the framework that goes into the app."""
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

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
        inputs = dict(args=[*media.GN.split(), 'target_cpu="arm64"'],
                      patchSHA256=hashlib.sha256(media.PATCH.read_bytes()).hexdigest())
        (stage / 'build.json').write_text(json.dumps(inputs))
        self.archive['mediaSHA256'] = media.digest(stage, self.archive)
        self.payload = stage.rename(self.sdk.parent / ('media-' + self.archive['mediaSHA256']))

    def test_shipping_architecture_has_a_pin(self):
        archive = json.loads(media.PIN.read_text())['archives']['arm64']
        self.assertRegex(archive['mediaSHA256'], r'^(omitted|[0-9a-f]{64})$')

    def test_only_an_explicit_omission_allows_a_stock_release(self):
        for digest in ('missing', '', 'a' * 63, '../invalid'):
            with self.assertRaises((SystemExit, ValueError)):
                media.select(self.sdk, dict(self.archive, mediaSHA256=digest), 'Release')
        self.assertEqual(media.select(self.sdk, dict(self.archive, mediaSHA256='omitted'), 'Release'), self.sdk)

    def test_verified_backup_survives_cache_eviction(self):
        backup = self.sdk.parent / 'backup'
        backup.mkdir()
        copy = self.payload.rename(backup / self.payload.name)
        self.assertEqual(media.select(self.sdk, self.archive, 'Release', backup), copy)
        (copy / 'CREDITS.html').unlink()
        with self.assertRaisesRegex(ValueError, 'checksum'):
            media.select(self.sdk, self.archive, 'Release', backup)

    def test_new_files_are_not_silently_shipped(self):
        (self.payload / 'Release/extra').touch()
        with self.assertRaisesRegex(ValueError, 'checksum'):
            media.select(self.sdk, self.archive, 'Release')

    def test_patch_change_requires_a_new_build(self):
        other = self.sdk / 'changed.patch'
        other.write_bytes(b'changed')
        with patch.object(media, 'PATCH', other), self.assertRaisesRegex(ValueError, 'Rebuild CEF'):
            media.select(self.sdk, self.archive, 'Release')

    def test_checks_full_source_revisions(self):
        cef, chromium = 'a' * 40, 'b' * 40
        version = {'version': '1.0.2+gaaaaaaa+chromium-test', 'chromium': 'test'}
        self.assertEqual(media.revisions(version, f'   @{cef}\n   @{chromium}'), (cef, chromium))
        for text in (f'   @{cef}', f'   @{cef[:7]}\n   @{chromium}', f'   @{chromium}\n   @{cef}'):
            with self.assertRaises(ValueError):
                media.revisions(version, text)

    def test_rejects_bundled_codecs(self):
        args = [*media.GN.split(), 'target_cpu="arm64"']
        for setting in ('ffmpeg_branding="Chrome"', 'media_use_openh264=true', 'rtc_use_h264=true',
                        'enable_ffmpeg_video_decoders=true', 'enable_hevc_parser_and_hw_decoder=true',
                        'proprietary_codecs=false'):
            with self.assertRaises(ValueError):
                media.check_flags('\n'.join([*args, setting]))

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
