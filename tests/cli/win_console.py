#!/usr/bin/env python3
"""Windows console text written from the codec worker threads, under wine.

Usage: win_console.py LOLY_EXE   (skips when wine is not installed)

The progress callbacks run on threads the C core starts.  There the RTL text
files used to keep the console codepage, so the heavy bar (and file names
outside the codepage) reached the console as '?'.
"""
import fcntl, os, pty, random, re, select, shutil, struct, subprocess, sys
import tempfile, termios, time

NAME = 'dir_\u00f1_\u0416'           # U+0416 is not in codepage 850


def main():
    if not shutil.which('wine'):
        print('win_console: SKIP (no wine)')
        return 0
    with tempfile.TemporaryDirectory() as tmp:
        work = os.path.join(tmp, 'work')
        os.makedirs(os.path.join(work, NAME))
        os.makedirs(os.path.join(work, 'sub'))
        shutil.copy(sys.argv[1], os.path.join(work, 'loly.exe'))
        rnd = random.Random(2)
        words = [''.join(rnd.choice('abcdefghij') for _ in range(rnd.randint(2, 8)))
                 for _ in range(4000)]
        with open(os.path.join(work, NAME, 'sample.txt'), 'w') as f:
            for _ in range(80000):
                f.write(' '.join(rnd.choice(words) for _ in range(12)) + '\n')
        env = dict(os.environ, WINEPREFIX=os.path.join(tmp, 'prefix'),
                   WINEDLLOVERRIDES='explorer.exe,winex11.drv=d',
                   WINEDEBUG='-all', WT_SESSION='test')
        env.pop('DISPLAY', None)
        env.pop('NO_COLOR', None)
        try:
            out, status = run(work, env)
        finally:
            subprocess.run(['wineserver', '-k'], env=env)
    text = re.sub(r'\x1b\[[0-9;?]*[A-Za-z]', '', out.decode('utf-8', 'replace'))
    errors = []
    if status != 0:
        errors.append('exit status %s' % status)
    if '\u2501' not in text:
        errors.append('no heavy bar in the output')
    if '?' in text:
        errors.append("%d '?' in the output" % text.count('?'))
    if 'sub\\out\\' not in text or 'sub/out' in text:
        errors.append('mixed separators in the extraction folder')
    for e in errors:
        print('win_console: FAIL: ' + e)
    if not errors:
        print('win_console: OK')
    return 1 if errors else 0


def run(work, env):
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(work)
        os.execvpe('wine', ['wine', 'cmd', '/c',
                   'chcp 850 >nul && loly.exe a -th 4 -1 --solid=512M -o out.llyc '
                   + NAME + ' && loly.exe x -o sub/out out.llyc'], env)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', 30, 100, 0, 0))
    out, status, end = b'', None, time.time() + 300
    while time.time() < end:
        if select.select([fd], [], [], 1)[0]:
            try:
                data = os.read(fd, 65536)
            except OSError:
                data = b''
            if not data:
                break
            out += data
        else:
            done, st = os.waitpid(pid, os.WNOHANG)
            if done:
                status = os.waitstatus_to_exitcode(st)
                break
    if status is None:
        if time.time() >= end:
            os.kill(pid, 9)
        status = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
    return out, status


sys.exit(main())
