"""Hold one advisory lock across the Mac's release commands, including children."""
import fcntl
import os
from pathlib import Path
import sys


def acquire():
    folder = Path.home() / 'Library/Caches/WovenMatter'
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / 'desktop-release.lock'
    if 'WOVEN_RELEASE_FD' in os.environ:
        fd = int(os.environ['WOVEN_RELEASE_FD'])
        if not os.path.samestat(os.fstat(fd), path.stat()):
            sys.exit('Invalid inherited release lock')
    else:
        fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit('Another desktop release is running')
    os.set_inheritable(fd, True)
    os.environ['WOVEN_RELEASE_FD'] = str(fd)


if __name__ == '__main__':
    acquire()
    os.execvp(sys.argv[1], sys.argv[1:])
