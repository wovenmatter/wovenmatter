"""Offline regression tests for verify-js-payload.py."""
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('payload', Path(__file__).with_name('verify-js-payload.py'))
payload = importlib.util.module_from_spec(spec)
spec.loader.exec_module(payload)


class PayloadTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.resources, self.source = Path(folder.name) / 'Resources', Path(folder.name) / 'checkout'
        for project in payload.PROJECTS:
            self.lock(project, {'node_modules/a': {'version': '1.0.0'},
                                'node_modules/a/node_modules/@b/c': {'version': '2.0.0'},
                                'node_modules/alias': {'version': '3.0.0', 'name': '@b/renamed'},
                                'node_modules/build': {'version': '1.0.0', 'dev': True},
                                'node_modules/extra': {'version': '1.0.0', 'optional': True},
                                'node_modules/@openai/codex-linux-x64': {'version': '1.0.0', 'optional': True}})
            self.package(project, 'node_modules/a', 'a', '1.0.0')
            self.package(project, 'node_modules/a/node_modules/@b/c', '@b/c', '2.0.0')
            self.package(project, 'node_modules/alias', '@b/renamed', '3.0.0')

    def lock(self, project, packages):
        root = {'dependencies': {'a': '>=1.0.0', 'alias': 'npm:@b/renamed@>=3.0.0'}}
        packages['node_modules/a']['dependencies'] = {'@b/c': '2.0.0'}
        for place in (self.resources, self.source):
            folder = place / project
            folder.mkdir(parents=True, exist_ok=True)
            (folder / 'package.json').write_text(json.dumps(root))
            (folder / 'package-lock.json').write_text(json.dumps({'packages': {'': root, **packages}}))

    def package(self, project, key, name, version):
        folder = self.resources / project / key
        folder.mkdir(parents=True, exist_ok=True)
        (folder / 'package.json').write_text(json.dumps({'name': name, 'version': version}))

    def problems(self):
        return payload.check(self.resources, self.source)[0]

    def test_a_payload_that_matches_its_lockfiles(self):
        problems, packages = payload.check(self.resources, self.source)
        self.assertEqual(problems, [])
        self.assertEqual(len(packages), 9)

    def test_what_is_not_audited_is_refused(self):
        self.package('adapters', 'node_modules/tar', 'tar', '7.5.24')
        self.package('channels', 'node_modules/a', 'a', '0.9.0')
        (self.resources / 'default-agent/node_modules/a/node_modules/@b/c/package.json').unlink()
        self.assertEqual(self.problems(), [
            'default-agent: node_modules/a/node_modules/@b/c has no readable package.json',
            'channels: node_modules/a is 0.9.0; its lockfile has 1.0.0',
            'adapters: node_modules/tar is not in its lockfile'])

    def test_what_its_lockfile_has_but_the_audit_omits_is_refused(self):
        self.package('default-agent', 'node_modules/build', 'build', '1.0.0')
        self.package('adapters', 'node_modules/extra', 'extra', '1.0.0')
        self.assertEqual(self.problems(), ['default-agent: node_modules/build is in its lockfile but does not ship',
                                           'adapters: node_modules/extra is in its lockfile but does not ship'])

    def test_another_package_in_its_place_is_refused(self):
        self.package('channels', 'node_modules/a', 'impostor', '1.0.0')
        self.package('channels', 'node_modules/alias', 'alias', '3.0.0')
        self.assertEqual(self.problems(), ['channels: node_modules/a is impostor; its lockfile has a',
                                           'channels: node_modules/alias is alias; its lockfile has @b/renamed'])

    def test_a_lockfile_other_than_the_audited_one_is_refused(self):
        # A payload whose own lockfile agrees with the extra package it carries.
        staged = self.resources / 'adapters/package-lock.json'
        lock = json.loads(staged.read_text())
        lock['packages']['node_modules/added'] = {'version': '1.0.0'}
        staged.write_text(json.dumps(lock))
        self.package('adapters', 'node_modules/added', 'added', '1.0.0')
        (self.resources / 'channels/package.json').write_text('{}')
        (self.resources / 'default-agent/package-lock.json').unlink()
        self.assertEqual(self.problems(), ['default-agent: no package-lock.json', 'channels: package.json is not the committed one',
                                           'adapters: package-lock.json is not the committed one',
                                           'adapters: node_modules/added is not in its lockfile'])

    def test_a_missing_package_is_refused(self):
        (self.resources / 'adapters/node_modules/a/node_modules/@b/c/package.json').unlink()
        (self.resources / 'adapters/node_modules/a/node_modules/@b/c').rmdir()
        self.assertEqual(self.problems(), ['adapters: node_modules/a/node_modules/@b/c is missing'])

    def test_package_managers_and_vendor_builds_are_refused(self):
        # As earlier builds and Linux installs had it, outside the runtimes' own packages.
        stale = self.resources / 'default-agent/lib/npm/bin'
        stale.mkdir(parents=True)
        (stale / 'npm-cli.js').touch()
        (self.resources / 'node/lib/node_modules/npm').mkdir(parents=True)
        self.package('adapters', 'node_modules/@openai/codex-linux-x64', '@openai/codex-linux-x64', '1.0.0')
        (self.resources / 'adapters/node_modules/a/tool').write_bytes(bytes.fromhex('7f454c46'))
        found = '\n'.join(self.problems())
        for line in ['default-agent/lib: a package manager', 'default-agent/lib/npm/bin/npm-cli.js: a package manager',
                     'node/lib/node_modules/npm: a package manager',
                     "adapters/node_modules/@openai/codex-linux-x64: a vendor's CLI build",
                     'adapters/node_modules/a/tool: native code']:
            self.assertIn(line, found)


if __name__ == '__main__':
    unittest.main()
