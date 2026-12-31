"""Offline release policy tests. No GitHub, provider, signing or build calls."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('release', SCRIPTS / 'release.py')
job = importlib.util.module_from_spec(spec)
spec.loader.exec_module(job)
SHA = 'b' * 40
OLD = 'a' * 40
STATE = ('v0.6.9', OLD, 17, 'v0.7.0', SHA)
NOTES = """[![Download Woven Matter for Apple silicon](https://img.shields.io/badge/Download-Woven_Matter_for_Apple_silicon-000000?logo=apple&logoColor=white)](https://github.com/wovenmatter/wovenmatter/releases/download/v0.7.0/WovenMatter_0.7.0_arm64.dmg)

## New features

- Export a note.

## Improvements and fixes

- Search now finds archived notes.
- Fixed a crash when reopening a project.

[Full changelog](https://github.com/wovenmatter/wovenmatter/compare/v0.6.9...v0.7.0)

## How to update

Go to Settings > Updates to check for and install the update."""


class Policy(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.notes = Path(temp.name) / 'notes.md'
        self.notes.write_text(NOTES)
        self.enter(patch.dict(os.environ, HOME=temp.name))
        self.run_command = self.enter(patch.object(job, 'run'))
        self.output = self.enter(patch.object(job, 'output'))
        self.enter(patch.object(job.os, 'chdir'))
        self.enter(patch.object(job.time, 'sleep'))

    def enter(self, context):
        self.addCleanup(context.stop)
        return context.start()

    def invoke(self, *args):
        with patch.object(sys, 'argv', ['runner', *args]):
            job.main()

    def test_versions(self):
        for tag, next_tag in [('v0.6.8', 'v0.6.9'), ('v0.6.9', 'v0.7.0'),
                              ('v0.9.9', 'v0.10.0'), ('v0.99.9', 'v0.100.0')]:
            self.assertEqual(job.successor(tag), next_tag)
        for tag in ('v1.0.0', 'v0.3.10', 'beta'):
            self.assertRaises(SystemExit, job.successor, tag)

    def test_notes(self):
        parts = NOTES.split('\n\n')
        for middle in ([], parts[1:3], parts[3:5], parts[1:5]):
            job.validate_notes('\n\n'.join(parts[:1] + middle + parts[-3:]), STATE[0], STATE[3])
        for body in ('Intro\n\n' + NOTES, NOTES.replace('- Export a note.', ''),
                     NOTES.replace('v0.7.0', 'latest'), NOTES.replace('New features', 'Highlights')):
            self.assertRaises(SystemExit, job.validate_notes, body, STATE[0], STATE[3])

    def test_conflicts(self):
        latest = dict(id=17, tag_name=STATE[0], draft=False, prerelease=False, published_at='today')
        def inspect(extra='', drafts=None, draft_id=None):
            self.output.side_effect = [SHA, '', '', '', json.dumps(latest),
                                       json.dumps([[latest] + (drafts or [])]),
                                       f'{OLD} refs/tags/v0.6.9\n' + extra, '', '']
            return job.inspect_state(SHA, draft_id)
        self.assertEqual(inspect(), STATE)
        self.assertRaises(SystemExit, inspect, f'{OLD} refs/tags/v0.7.0')
        self.assertRaises(SystemExit, inspect, f'{SHA} refs/tags/v0.5.0')
        historical = dict(draft=True, id=8, tag_name='v0.3.0-build547')
        current = dict(draft=True, id=9, tag_name=STATE[3], target_commitish=SHA,
                       prerelease=False, body=job.PLACEHOLDER)
        self.assertEqual(inspect(drafts=[historical]), STATE)
        self.assertRaises(SystemExit, inspect, '', [historical, current])

        # After shipping, only this run's draft may be published.
        ref = f'{SHA} refs/tags/{STATE[3]}'
        self.assertEqual(inspect(ref, [historical, current], 9), STATE)
        for drafts in ([historical], [current, dict(current, id=10)], [dict(current, id=10)],
                       [dict(current, target_commitish=OLD)], [dict(current, body='changed')]):
            with self.subTest(drafts=drafts):
                self.assertRaises(SystemExit, inspect, ref, drafts, 9)

    def test_security(self):
        self.enter(patch.object(Path, 'read_text', return_value='--security-only'))
        for codes in ([0], [1], [2, 0], [2, 2], [3]):
            results = [subprocess.CompletedProcess([], code, 'assessment') for code in codes]
            with patch.object(subprocess, 'run', side_effect=results) as check:
                if codes[-1] > 1:
                    self.assertRaises(SystemExit, job.security)
                else:
                    self.assertEqual(job.security(), (codes[-1], 'assessment'))
                self.assertEqual(check.call_count, len(codes))
                self.assertEqual(check.call_args.args[0][-1], '--security-only')

    def test_plan_and_triage(self):
        self.output.return_value = SHA
        inspect = self.enter(patch.object(job, 'inspect_state', return_value=STATE))
        security = self.enter(patch.object(job, 'security', return_value=(1, 'report')))
        execute = self.enter(patch.object(job, 'execute'))
        token = hashlib.sha256(json.dumps([STATE, 1, 'report']).encode()).hexdigest()
        args = ['execute', '--notes', str(self.notes), '--plan', token]
        self.assertRaises(SystemExit, self.invoke, *args)
        args.append('--triaged-nonblocking')
        security.return_value = (1, 'changed')
        self.assertRaises(SystemExit, self.invoke, *args)
        execute.assert_not_called()
        security.return_value = (1, 'report')
        self.invoke(*args)
        execute.assert_called_once_with(STATE, NOTES)
        inspect.return_value = (STATE[0], SHA, *STATE[2:])
        security.reset_mock()
        self.invoke('plan')
        security.assert_not_called()

    def test_clean_plan_publishes_without_an_extra_flag(self):
        self.output.return_value = SHA
        self.enter(patch.object(job, 'inspect_state', return_value=STATE))
        self.enter(patch.object(job, 'security', return_value=(0, 'clean')))
        execute = self.enter(patch.object(job, 'execute'))
        token = hashlib.sha256(json.dumps([STATE, 0, 'clean']).encode()).hexdigest()
        self.invoke('execute', '--notes', str(self.notes), '--plan', token)
        execute.assert_called_once_with(STATE, NOTES)

    def test_retry_waits_for_the_fixed_commit(self):
        failed = dict(headSha=OLD, status='completed', conclusion='failure')
        success = dict(headSha=SHA, status='completed', conclusion='success')
        self.output.side_effect = [json.dumps([failed]), json.dumps([success, failed])]
        job.wait_for_signing(STATE[3], SHA)
        self.assertEqual(self.output.call_count, 2)
        self.output.side_effect = [json.dumps([success, dict(failed, conclusion='success')])]
        self.assertRaises(SystemExit, job.wait_for_signing, STATE[3], SHA)

    def test_guard(self):
        self.enter(patch.object(job, 'inspect_state', return_value=STATE))
        os.environ['WOVEN_RELEASE_STATE'] = json.dumps([STATE, 9, hashlib.sha256(NOTES.encode()).hexdigest()])
        args = ['guard', '--tag', STATE[3], '--sha', SHA, '--notes', str(self.notes)]
        self.invoke(*args)
        for index in (2, 4):
            changed = args.copy()
            changed[index] += '0'
            self.assertRaises(SystemExit, self.invoke, *changed)
        self.notes.write_text(NOTES + ' changed')
        self.assertRaises(SystemExit, self.invoke, *args)

    def test_execution(self):
        self.enter(patch.object(job, 'inspect_state', return_value=STATE))
        self.enter(patch.object(job, 'refs', return_value={STATE[3]: SHA}))
        self.output.return_value = json.dumps([dict(headSha=SHA, status='completed', conclusion='success')])
        def fake(*args):
            if args[1] == 'ship':
                work = Path(os.environ['WOVEN_RELEASE_WORK'])
                work.mkdir()
                (work / 'draft-id').write_text('9')
        self.run_command.side_effect = fake
        job.execute(STATE, NOTES)
        self.assertEqual([c.args[1] for c in self.run_command.call_args_list],
                         ['build', 'ship', '--verify-only', '--notes'])
        self.assertEqual(os.environ['WOVEN_RELEASE_SHA'], SHA)
        self.output.return_value = json.dumps([dict(headSha=SHA, status='completed', conclusion='failure')])
        self.assertRaises(SystemExit, job.wait_for_signing, STATE[3], SHA)

    def test_failed_build_deregisters_owned_worktree(self):
        def fail(*args):
            source = Path(os.environ['WOVEN_RELEASE_WORK']) / 'source'
            source.mkdir(parents=True)
            (source / '.git').touch()
            raise RuntimeError('failed build')
        self.run_command.side_effect = fail
        self.assertRaises(RuntimeError, job.execute, STATE, NOTES)
        self.output.assert_called_once_with('git', 'worktree', 'remove', '--force',
                                            os.environ['WOVEN_RELEASE_WORK'] + '/source')

    def test_annotated_and_lightweight_tags(self):
        self.output.return_value = (f'{OLD} refs/tags/v0.7.0^{{}}\n'
                                    f'{SHA} refs/tags/v0.7.0\n{SHA} refs/tags/v0.6.9')
        self.assertEqual(job.refs(), {'v0.7.0': OLD, 'v0.6.9': SHA})

    def test_existing_build_directory_is_untouched(self):
        root = self.notes.parent
        scripts = root / 'scripts'
        scripts.mkdir()
        for name in ('git', 'gh', 'check-release-access.sh'):
            stub = scripts / name
            stub.write_text('#!/bin/sh\necho "$*" >> "$HOME/calls"\nexit 1\n')
            stub.chmod(0o755)
        for name in ('cut-release.sh', 'release-lock.py'):
            (scripts / name).write_bytes((SCRIPTS / name).read_bytes())
        work = root / 'existing'
        work.mkdir()
        sentinel = work / 'keep'
        sentinel.touch()
        env = dict(HOME=str(root), PATH=f'{scripts}:/usr/bin:/bin',
                   WOVEN_RELEASE_WORK=str(work), WOVEN_RELEASE_SHA=SHA)
        result = subprocess.run(['bash', str(scripts / 'cut-release.sh'), 'build', '0.7.0'],
                                env=env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b'existing', result.stderr)
        self.assertTrue(sentinel.is_file())
        self.assertFalse((root / 'calls').exists())

        # The first build operation is local and uses the exact commit release.py checked.
        work = root / 'fresh'
        env['WOVEN_RELEASE_WORK'] = str(work)
        result = subprocess.run(['bash', str(scripts / 'cut-release.sh'), 'build', '0.7.0'],
                                env=env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((root / 'calls').read_text().splitlines(),
                         [f'-C {root.resolve()} worktree add --detach {work}/source {SHA}'])

    def test_ship_waits_for_its_draft_and_verified_assets(self):
        root = self.notes.parent
        scripts = root / 'scripts'
        scripts.mkdir()
        for name in ('cut-release.sh', 'release-lock.py'):
            (scripts / name).write_bytes((SCRIPTS / name).read_bytes())
        upload = root / 'upload'
        upload.mkdir()
        archive = upload / 'WovenMatter-unsigned.zip'
        archive.write_bytes(b'build')
        record = upload / 'unsigned-input.json'
        record.write_text(json.dumps(dict(source_revision=SHA, version='0.7.0',
                                          sha256=hashlib.sha256(archive.read_bytes()).hexdigest())))
        def stub(name, body):
            path = scripts / name
            path.write_text('#!/bin/sh\nset -eu\n' + body)
            path.chmod(0o755)

        stub('check-release-access.sh', 'echo access >> "$HOME/gh-log"')
        stub('git', 'echo "$*" >> "$HOME/git-log"')
        stub('sleep', 'test "$1" = 5')
        stub('gh', r'''
echo "$1 $2" >> "$HOME/gh-log"
case "$1 $2" in
  "api repos/wovenmatter/wovenmatter/releases") echo "$CREATE" ;;
  "release upload")
    test "$#" = 5
    test "$3" = v0.7.0
    test "$4" = "$HOME/upload/WovenMatter-unsigned.zip"
    test "$5" = "$HOME/upload/unsigned-input.json"
    test "$FAIL_UPLOAD" = no ;;
  "release view")
    test "$3" = v0.7.0
    n=$(grep -c '^release view' "$HOME/gh-log")
    response=$(sed -n "${n}p" "$HOME/views")
    case "$response" in
      missing) echo "release not found" >&2; exit 1 ;;
      denied) echo "access denied" >&2; exit 1 ;;
      *) echo "$response" ;;
    esac ;;
  *) exit 1 ;;
esac
''')
        created = dict(id=73, tag_name=STATE[3], target_commitish=SHA, draft=True, prerelease=False, assets=[])
        empty = dict(databaseId=73, tagName=STATE[3], targetCommitish=SHA, isDraft=True,
                     isPrerelease=False, assets=[])
        app, metadata = [dict(name=file.name, state='uploaded',
                              digest='sha256:' + hashlib.sha256(file.read_bytes()).hexdigest())
                         for file in (archive, record)]
        complete = dict(empty, assets=[metadata, app])

        def check(views, *, success=False, upload=False, fail_upload=False, create=created):
            git_log, gh_log = root / 'git-log', root / 'gh-log'
            git_log.write_text('')
            gh_log.write_text('')
            draft_id = root / 'draft-id'
            draft_id.unlink(missing_ok=True)
            # The first lookup is the existing-release check, before creation.
            (root / 'views').write_text('missing\n' + ''.join(
                (v if isinstance(v, str) else json.dumps(v)) + '\n' for v in views))
            env = dict(HOME=str(root), PATH=f'{scripts}:/usr/bin:/bin', WOVEN_RELEASE_WORK=str(root),
                       WOVEN_RELEASE_SHA=SHA, CREATE=json.dumps(create), FAIL_UPLOAD='yes' if fail_upload else 'no')
            result = subprocess.run(['bash', str(scripts / 'cut-release.sh'), 'ship', '0.7.0'],
                                    env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode == 0, success, result.stderr)
            self.assertEqual(draft_id.read_text().strip() if draft_id.exists() else None,
                             '73' if create['draft'] else None)
            calls = gh_log.read_text()
            self.assertEqual(calls.splitlines()[:2], ['access', 'release view'])
            self.assertEqual(calls.count('api '), 1)
            self.assertEqual(calls.count('release view'), 1 + len(views))
            self.assertEqual(calls.count('release upload'), int(upload))
            self.assertEqual(' tag -a ' in git_log.read_text(), success)
            self.assertEqual(' push ' in git_log.read_text(), success)

        starting = dict(empty, assets=[dict(app, state='starter', digest=None)])
        check(['missing', empty, 'missing', starting, dict(empty, assets=[app]),
               dict(empty, assets=[app, dict(metadata, digest=None)]), complete], success=True, upload=True)
        check([], create=dict(created, draft=False))
        check(['missing'] * 13)
        check(['denied'])
        for change in (dict(databaseId=74), dict(isDraft=False), dict(isPrerelease=True),
                       dict(targetCommitish=OLD), dict(tagName=STATE[0]), dict(assets=[app])):
            with self.subTest(change=change):
                check([dict(empty, **change)])
        check([empty], upload=True, fail_upload=True)
        for assets in ([dict(app, state='starter')], [dict(app, digest='wrong')], [app, app], [dict(app, name='other')]):
            with self.subTest(assets=assets):
                check([empty, dict(empty, assets=assets)], upload=True)
        check([empty, dict(complete, databaseId=74)], upload=True)
        check([empty] + ['missing'] * 13, upload=True)
        check([empty] + [starting] * 13, upload=True)

    def test_lock_and_publication_state(self):
        lock = [sys.executable, str(SCRIPTS / 'release-lock.py')]
        result = subprocess.run(lock + [sys.executable, '-c',
            'import os, subprocess, sys; del os.environ["WOVEN_RELEASE_FD"]; '
            'sys.exit(subprocess.call(sys.argv[1:]))', *lock, 'true'], capture_output=True)
        self.assertIn(b'Another desktop release', result.stderr)
        env = dict(HOME=os.environ['HOME'], PATH='/usr/bin:/bin')
        result = subprocess.run(['bash', str(SCRIPTS / 'publish-release.sh'), '--notes',
                                 str(self.notes), STATE[3], SHA], env=env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b'Run scripts/release.py execute', result.stderr)


if __name__ == '__main__':
    unittest.main()
