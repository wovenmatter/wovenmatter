"""Bound the already-built Swift suite even when a test ignores cancellation."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile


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


def main(args):
    with tempfile.TemporaryDirectory() as folder:
        events = Path(folder) / 'events.jsonl'
        command = ['swift', 'test', '--skip-build', '--event-stream-output-path', str(events), *args]
        with subprocess.Popen(command, start_new_session=True) as tests:
            try:
                return tests.wait(timeout=150)
            except subprocess.TimeoutExpired:
                print('Swift tests exceeded 150 seconds. Tests without a finish event:', file=sys.stderr)
                if events.exists():
                    for test in unfinished(events):
                        print(test, file=sys.stderr)
                return 1
            finally:
                # A timeout or keyboard interrupt must also stop the runners.
                if tests.poll() is None:
                    os.killpg(tests.pid, signal.SIGKILL)


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
