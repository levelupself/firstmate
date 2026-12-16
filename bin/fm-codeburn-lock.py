#!/usr/bin/env python3
"""Internal stable-inode ingest lock for fm-codeburn-sessions.mjs.

Python's standard-library flock works on Linux and macOS, without requiring
the Linux-only flock CLI. Never unlink this file: an abandoned kernel lock is
released by process exit. Exec preserves ownership across the Node worker and
its scanner, including when the requesting parent exits.
Arguments: lock-path deadline-ms node-bin worker-module store-source min-start-ms.
"""
import errno
import fcntl
import os
import sys
import time


def main():
    lock, deadline, node, worker, source, min_start = sys.argv[1:]
    deadline = float(deadline)
    fd = os.open(lock, os.O_RDWR | os.O_CREAT, 0o600)
    while True:
        remaining = deadline / 1000 - time.time()
        if remaining <= 0:
            raise TimeoutError(f"codeburn sessions scan held past this read's budget ({lock})")
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except OSError as error:
            if error.errno not in (errno.EACCES, errno.EAGAIN):
                raise
            time.sleep(min(0.05, remaining))
    os.set_inheritable(fd, True)
    os.execv(node, [node, worker, '--locked-scan', source, min_start, str(deadline), str(fd)])


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        sys.exit(f"codeburn scan lock: {error}")
