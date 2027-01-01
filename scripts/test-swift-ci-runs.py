"""Offline regression tests for test-swift-ci.py, with a stand-in for swift."""
import contextlib
import importlib.util
import io
import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('swift_ci', Path(__file__).with_name('test-swift-ci.py'))
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)

LARGE = 'ServerTests.theLargestContentFitsInOneMessage()'
# Notes how it was called, lists $TESTS, and ends each run as $SKIP or $FILTER says.
SWIFT = """#!/bin/sh
echo "$*" >> "$CALLS"
case "$*" in
  *" list "*) printf '%s' "$TESTS"; exit "${LIST:-0}" ;;
  *--skip\\ *) how="$SKIP" ;;
  *) how="$FILTER" ;;
esac
while [ "$1" != --event-stream-output-path ]; do shift; done
[ "$how" != hang ] || { echo '{"payload":{"kind":"testStarted","testID":"stuck"}}' > "$2"; sleep 30; }
exit "${how:-0}"
"""


class SwiftRunTests(unittest.TestCase):
    def check(self, tests=('ServerTests.a()', LARGE, 'LibrarySyncTests.b()'), **how):
        with tempfile.TemporaryDirectory() as folder:
            swift, calls = Path(folder) / 'swift', Path(folder) / 'calls'
            swift.write_text(SWIFT)
            swift.chmod(0o755)
            environment = {'PATH': f'{folder}:/usr/bin:/bin', 'CALLS': str(calls), 'TESTS': ''.join(test + '\n' for test in tests), **how}
            errors = io.StringIO()
            with patch.dict(os.environ, environment), contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(errors):
                status = runner.main(['--package-path', 'server'])
            return status, calls.read_text().splitlines(), errors.getvalue()

    def test_every_test_runs_once_with_the_given_flags(self):
        status, calls, _ = self.check()
        self.assertEqual(status, 0)
        self.assertEqual(calls[0], 'test list --skip-build --package-path server')
        self.assertEqual([call.split('events.jsonl ')[1] for call in calls[1:]],
                         [f'{selection} {runner.ALONE} --package-path server' for selection in ('--skip', '--filter')])

    def test_a_failure_in_either_run_fails_and_both_still_run(self):
        for how, expected in (({'SKIP': '3'}, 3), ({'FILTER': '4'}, 4), ({'SKIP': '3', 'FILTER': '4'}, 3)):
            status, calls, _ = self.check(**how)
            self.assertEqual((status, len(calls)), (expected, 3))

    def test_nothing_runs_unless_exactly_one_test_is_alone(self):
        for tests in ((), ('ServerTests.a()',), (LARGE, LARGE), ('ServerTests.theLargestContentFitsInOneMessageToo()',)):
            status, calls, errors = self.check(tests)
            self.assertEqual((status, len(calls)), (1, 1))
            self.assertIn('must name one', errors)
        self.assertEqual(self.check(LIST='5')[0], 5)

    def test_both_runs_share_one_limit_and_name_what_was_running(self):
        for how, calls_made in (({'SKIP': 'hang'}, 2), ({'FILTER': 'hang'}, 3)):
            start = time.monotonic()
            with patch.object(runner, 'LIMIT', 2):
                status, calls, errors = self.check(**how)
            self.assertLess(time.monotonic() - start, 10)
            self.assertEqual((status, len(calls)), (1, calls_made))
            self.assertIn('exceeded 2 seconds', errors)
            self.assertIn('stuck', errors)


if __name__ == '__main__':
    unittest.main()
