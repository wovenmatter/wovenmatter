"""Offline regression tests for release-check.py."""
import importlib.util
import io
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('checker', Path(__file__).with_name('release-check.py'))
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)


class ReleaseCheckTests(unittest.TestCase):
    def test_failed_audit_is_never_clean(self):
        for status, body in [(1, ''), (1, '{}'), (1, '{"error":{}}'), (0, '{}'),
                             (1, '{"vulnerabilities":{}}'), (2, '{"vulnerabilities":{}}')]:
            with self.subTest(body=body, status=status), patch.object(
                    subprocess, 'run', return_value=subprocess.CompletedProcess([], status, body)):
                with self.assertRaises(ValueError):
                    checker.npm('bots', 'audit')

    def test_npm_finding_is_a_valid_response(self):
        body = '{"vulnerabilities":{"sample":{"severity":"high"}}}'
        with patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 1, body)):
            self.assertIn('sample', checker.npm('bots', 'audit'))

    def test_incomplete_advisories(self):
        with patch.object(checker, 'fetch', return_value={'results': []}):
            with self.assertRaisesRegex(ValueError, 'incomplete OSV'):
                checker.swift_security([], [])

    def test_security_report(self):
        node = (checker.ROOT / 'default-agent/.node-version').read_text().strip()

        def lookup(url, payload=None):
            if payload:
                return {'results': [{} for _ in payload['queries']]}
            if 'nodejs.org' in url:
                return [{'version': 'v' + node, 'security': False}]
            return {'macosarm64': {'versions': [{'channel': 'stable', 'cef_version': '999.0.0'}]}}

        for audit, expected in [({}, 0), ({'sample': {'severity': 'low'}}, 1), (ValueError('offline'), 2)]:
            with self.subTest(expected=expected), patch.object(checker, 'fetch', side_effect=lookup), \
                    patch.object(checker, 'npm', return_value=audit,
                                 side_effect=audit if expected == 2 else None) as npm, \
                    patch('sys.argv', ['release-check.py', '--security-only']), \
                    patch('sys.stdout', new_callable=io.StringIO) as output:
                self.assertEqual(checker.main(), expected)
                self.assertIn('CEF/Chromium', output.getvalue())
                self.assertTrue(all(call.args[1] == 'audit' for call in npm.call_args_list))
                if expected == 2:
                    self.assertIn('offline', output.getvalue())


if __name__ == '__main__':
    unittest.main()
