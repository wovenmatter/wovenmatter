"""Offline regression tests for release-check.py."""
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('checker', Path(__file__).with_name('release-check.py'))
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)


def audit(items):
    return json.dumps({'vulnerabilities': items, 'metadata': {'vulnerabilities': {'total': len(items)}}})


class ReleaseCheckTests(unittest.TestCase):
    def test_failed_audit_is_never_clean(self):
        for status, body in [(1, ''), (1, '{}'), (1, '{"error":{}}'), (0, '{}'),
                             (0, '{"vulnerabilities":{}}'), (1, audit({})), (2, audit({})),
                             (0, audit({}).replace('0', '1')), (1, audit({'sample': {}}))]:
            with self.subTest(body=body, status=status), patch.object(
                    subprocess, 'run', return_value=subprocess.CompletedProcess([], status, body)):
                with self.assertRaises(ValueError):
                    checker.npm('channels', 'audit')

    def test_audit_with_and_without_findings(self):
        for items in [{}, {'sample': {'severity': 'high', 'via': ['dependency']}}]:
            with patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess(
                    [], int(bool(items)), audit(items))):
                self.assertEqual(checker.npm('channels', 'audit'), items)

    def test_shipped_and_build_tooling_findings_are_told_apart(self):
        found = {'sample': {'severity': 'high', 'via': [{'title': 'Sample', 'url': 'https://example.com'}]}}
        reported = []
        with patch.object(checker, 'npm', side_effect=lambda folder, *_: found if folder in ('adapters', 'scripts/build-npm') else {}):
            checker.npm_security([], reported)
        self.assertEqual(len(reported), 2)
        self.assertIn('`adapters` (production graph)', reported[0])
        self.assertIn('`scripts/build-npm` (build tooling, repairs to npm only, never ships)', reported[1])
        for folder in checker.LOCKFILES:
            self.assertTrue((checker.ROOT / folder / 'package-lock.json').is_file(), folder)

    def test_swift_package_names_and_advisories(self):
        def lookup(url, payload):
            packages = [q['package']['name'] for q in payload['queries']]
            self.assertIn('github.com/apple/swift-nio', packages)
            self.assertIn('github.com/apple/swift-atomics', packages)
            self.assertIn('github.com/sparkle-project/sparkle', packages)
            results = [{} for _ in packages]
            results[packages.index('github.com/apple/swift-nio')] = {'vulns': [{'id': 'GHSA-example'}]}
            return {'results': results}

        findings = []
        with patch.object(checker, 'fetch', side_effect=lookup):
            checker.swift_security([], findings)
        self.assertEqual(len(findings), 1)
        self.assertIn('swift-nio', findings[0])
        self.assertIn('GHSA-example', findings[0])

    def test_incomplete_advisories(self):
        count = len(checker.swift_pins(include_transitive=True))
        for results in [[], [{'error': 'failed'}] * count, [{'next_page_token': 'more'}] * count,
                        [{'vulns': None}] * count, [{'vulns': [{'id': ''}]}] * count]:
            with patch.object(checker, 'fetch', return_value={'results': results}):
                with self.assertRaises(ValueError):
                    checker.swift_security([], [])

    def test_node_index(self):
        node = (checker.ROOT / 'default-agent/.node-version').read_text().strip()
        current = {'version': 'v' + node, 'security': False}
        newer = {'version': 'v' + node.split('.')[0] + '.999.0', 'security': True}
        for releases in [[], [newer], [current, dict(newer, security=None)]]:
            with patch.object(checker, 'fetch', return_value=releases):
                with self.assertRaises(ValueError):
                    checker.node_section([], [])
        findings = []
        with patch.object(checker, 'fetch', return_value=[current, newer]):
            checker.node_section([], findings)
        self.assertEqual(len(findings), 1)

    def test_daily_lookup_failure_preserves_other_results(self):
        def lookup(url, payload=None):
            if url == 'https://registry.npmjs.org/npm/latest':
                return b'{"version":"999.0.0"}'
            raise TimeoutError('upstream offline')

        with patch.object(checker, 'get', side_effect=lookup), \
                patch.object(checker, 'npm', return_value={}), \
                patch.object(checker, 'tags', side_effect=TimeoutError('git offline')), \
                patch('sys.argv', ['release-check.py']), \
                patch('sys.stdout', new_callable=io.StringIO) as output:
            self.assertEqual(checker.main(), 2)
            self.assertIn('upstream offline', output.getvalue())
            self.assertIn('git offline', output.getvalue())
            self.assertIn('→ 999.0.0', output.getvalue())

    def test_security_report(self):
        node = (checker.ROOT / 'default-agent/.node-version').read_text().strip()

        def lookup(url, payload=None):
            if payload:
                return {'results': [{} for _ in payload['queries']]}
            if 'nodejs.org' in url:
                return [{'version': 'v999.0.0-alpha', 'security': True},
                        {'version': 'v999.0.0', 'security': False},
                        {'version': 'v' + node, 'security': False}]
            raise ValueError('ordinary upstream offline')

        finding = {'sample': {'severity': 'low', 'via': ['dependency']}}
        for reports, expected in [([{}, {}, {}, {}], 0), ([finding, {}, {}, {}], 1),
                                  ([ValueError('offline'), finding, {}, {}], 2)]:
            with self.subTest(expected=expected), patch.object(checker, 'fetch', side_effect=lookup), \
                    patch.object(checker, 'npm', side_effect=reports) as npm, \
                    patch('sys.argv', ['release-check.py', '--security-only']), \
                    patch('sys.stdout', new_callable=io.StringIO) as output:
                self.assertEqual(checker.main(), expected)
                self.assertIn('→ 999.0.0', output.getvalue())
                self.assertNotIn('alpha', output.getvalue())
                self.assertTrue(all(call.args[1] == 'audit' for call in npm.call_args_list))
                if expected:
                    self.assertIn('**low**', output.getvalue())
                if expected == 2:
                    self.assertIn('offline', output.getvalue())


if __name__ == '__main__':
    unittest.main()
