"""Bound the already-built Swift suite even when a test ignores cancellation.

One test runs by itself, after the others. Its 64 MB message holds up the network
threads every test shares, long enough on a CI runner to fail other tests'
connections, which have five seconds to open. Every test still runs, once.
"""
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time

LIMIT = 150  # seconds, for everything together
ALONE = r'^ServerTests\.theLargestContentFitsInOneMessage\(\)'


def unfinished(events):
    # The console can buffer the last block of results until the process exits.
    # Use the test runner's individual events, tolerating an interrupted write.
    pending = set()
    for line in events.read_bytes().splitlines():
        try:
            event = json.loads(line)['payload']
        except (ValueError, KeyError):
            continue
        test = event.get('testID')
        if not isinstance(test, str):
            continue
        if event.get('kind') == 'testStarted':
            pending.add(test)
        elif event.get('kind') == 'testEnded':
            pending.discard(test)
    return sorted(pending)


def run(command, deadline, **options):
    """The command's exit code and output. A timeout or keyboard interrupt also stops the runners it started."""
    with subprocess.Popen(command, start_new_session=True, **options) as tests:
        try:
            output, _ = tests.communicate(timeout=max(0, deadline - time.monotonic()))
            return tests.returncode, output
        finally:
            if tests.poll() is None:
                os.killpg(tests.pid, signal.SIGKILL)


def main(args):
    deadline = time.monotonic() + LIMIT
    with tempfile.TemporaryDirectory() as folder:
        events = Path(folder) / 'events.jsonl'
        try:
            status, listed = run(['swift', 'test', 'list', '--skip-build', *args], deadline, stdout=subprocess.PIPE, text=True)
            if status:
                print('The Swift tests could not be listed.', file=sys.stderr)
                return status
            # The two runs select by one pattern, so together they are every test once. A
            # pattern that matched none would leave a run of nothing, which passes.
            tests = listed.split('\n')[:-1]
            alone = [test for test in tests if re.search(ALONE, test)]
            if len(alone) != 1:
                print(f'{ALONE} must name one of the {len(tests)} Swift tests; it names {len(alone)}.', file=sys.stderr)
                return 1
            print(f'{len(tests)} Swift tests: {len(tests) - 1} together, then {alone[0]} alone.', flush=True)
            failed = 0
            for selection in ('--skip', '--filter'):
                events.unlink(missing_ok=True)
                status, _ = run(['swift', 'test', '--skip-build', '--event-stream-output-path', str(events),
                                 selection, ALONE, *args], deadline)
                failed = failed or status
            return failed
        except subprocess.TimeoutExpired as stopped:
            print(f'Swift tests exceeded {LIMIT} seconds, in: {" ".join(stopped.cmd)}\nTests without a finish event:', file=sys.stderr)
            if events.exists():
                for test in unfinished(events):
                    print(test, file=sys.stderr)
            return 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
