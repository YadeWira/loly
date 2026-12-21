#!/usr/bin/env python3
"""Tiny limit-setting exec wrapper used by run_mutation_fuzz.py.

Usage: python3 -I _exec_limited.py <max_fsize_bytes|0> <max_as_mb|0> -- <cmd...>

Sets RLIMIT_FSIZE/RLIMIT_AS/RLIMIT_CORE and then execs <cmd...>, so the
candidate decoder replaces this process (exit code and signals are the
decoder's own, and timeout handling kills the decoder directly).
"""
import os
import resource
import sys


def main(argv):
    if len(argv) < 5 or argv[3] != "--":
        sys.stderr.write("usage: _exec_limited.py <fsize> <as_mb> -- <cmd...>\n")
        return 2
    max_fsize = int(argv[1])
    max_as_mb = int(argv[2])
    cmd = argv[4:]
    try:
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    except (ValueError, OSError):
        pass
    if max_fsize > 0:
        try:
            resource.setrlimit(resource.RLIMIT_FSIZE, (max_fsize, max_fsize))
        except (ValueError, OSError):
            pass
    if max_as_mb > 0:
        lim = max_as_mb * 1024 * 1024
        try:
            resource.setrlimit(resource.RLIMIT_AS, (lim, lim))
        except (ValueError, OSError):
            pass
    try:
        os.execvp(cmd[0], cmd)
    except OSError as e:
        sys.stderr.write("exec failed: %s\n" % e)
        return 127


if __name__ == "__main__":
    sys.exit(main(sys.argv))
