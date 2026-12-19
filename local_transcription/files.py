"""Safe file writes, and a lock per meeting.

A write goes to a temp file in the same folder, is flushed to disk, then
swapped in with os.replace, so a crash or a full disk never leaves half a
file behind. meeting_lock keeps two edits to the same meeting from racing.
"""

import contextlib
import os
import tempfile
import threading
from pathlib import Path


def temp_path(path):
    """A fresh temp file beside path (same folder, so os.replace is atomic)."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    os.close(fd)
    return Path(tmp)


def atomic_write_bytes(path, data):
    path = Path(path)
    if path.is_symlink():
        # write through a link to the file it points at, rather than replacing the link
        path = path.resolve()
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        # mkstemp makes the file 0600; keep the usual mode for new files,
        # and the old file's mode when replacing one
        try:
            mode = path.stat().st_mode & 0o777
        except FileNotFoundError:
            umask = os.umask(0)
            os.umask(umask)
            mode = 0o666 & ~umask
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp)
        raise


def atomic_write_text(path, text):
    atomic_write_bytes(path, text.encode("utf-8"))


_locks = {}
_locks_guard = threading.Lock()


@contextlib.contextmanager
def meeting_lock(meeting_id):
    """Hold the meeting's lock (re-entrant, so nested edits don't deadlock)."""
    with _locks_guard:
        lock = _locks.setdefault(str(meeting_id), threading.RLock())
    with lock:
        yield
