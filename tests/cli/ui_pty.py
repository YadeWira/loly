#!/usr/bin/env python3
"""The terminal layout of a, x and t, on a pseudo-terminal (Unix only).

Usage: ui_pty.py path-to-loly work-directory
"""
import fcntl
import os
import pty
import re
import struct
import subprocess
import sys
import termios
import unicodedata

BINARY, WORK = sys.argv[1], sys.argv[2]
SGR = re.compile(r'\x1b\[[0-9;]*m')
ESCAPE = re.compile(r'\x1b\[[0-9;]*[A-Za-z]')


def run(args, cols=80, **env):
    """Exit code and everything written to the terminal."""
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, cols, 0, 0))
    environ = dict(os.environ, LANG='C.UTF-8', TERM='xterm')
    environ.pop('LC_ALL', None)
    environ.pop('LC_CTYPE', None)
    environ.pop('NO_COLOR', None)
    environ.update(env)
    proc = subprocess.Popen([BINARY] + args, stdout=slave, stderr=slave,
                            env=environ)
    os.close(slave)
    data = b''
    while True:
        try:
            chunk = os.read(master, 65536)
        except OSError:
            break
        if not chunk:
            break
        data += chunk
    os.close(master)
    return proc.wait(), data.decode('utf-8').replace('\r\n', '\n')


def check(condition, label, text):
    if not condition:
        sys.exit('ui_pty: %s\n%r' % (label, text[-2000:]))


def fits(text, cols, label):
    for part in ESCAPE.sub('', text).replace('\r', '\n').split('\n'):
        width = sum(2 if unicodedata.east_asian_width(c) in 'WF' else
                    0 if unicodedata.combining(c) else 1 for c in part)
        check(width < cols, label + ': line of %d columns' % width, part)


def seconds(clock):
    """A figure of the time row and the most it can fall short by."""
    if clock.endswith('s'):
        return float(clock[:-1]), 0.1
    value = 0
    for part in clock.split(':'):
        value = value * 60 + int(part)
    return value, 1.0


def adds_up(text, label):
    """The parts of each time row make up its total."""
    clock = r'(\d+\.\ds|[\d:]+)'
    plain = SGR.sub('', text)
    for row in re.finditer(r'  time +%s +\(([^)]*)\)' % clock, plain):
        total, slack = seconds(row.group(1))
        parts = [p.split() for p in row.group(2).split('\u00b7')]
        check(all(len(p) == 2 for p in parts), label + ': time row', row.group())
        figures = [seconds(p[1]) for p in parts]
        # parts are cut short, never rounded up; under 0.1 s they are left out
        short = total - sum(f[0] for f in figures)
        check(-slack < short < slack + sum(f[1] for f in figures) + 0.5,
              label + ': parts do not make the total', row.group())


def main():
    name = os.path.join(WORK, 'ui donn\u00e9es-\u65e5\u672c.bin')
    with open(name, 'wb') as f:
        f.write(b'abcdefgh' * 100000)
    pack, back = name + '.lly', name + '.out'
    other = os.path.join(WORK, 'ui other.bin')
    with open(other, 'wb') as f:
        f.write(b'other data ' * 1000)
    add = ['a', '--level=1', '-f', name]

    code, text = run(add)
    check(code == 0, 'a exit', text)
    for word in ('compress \u00b7 level 1 \u00b7 auto threads', 'Compressing',
                 '\u2714', '  size       781 KiB \u2192 ', 'saves ', '  time',
                 '  memory', 'byte-for-byte ok', '\x1b[32m', '\x1b[36m'):
        check(word in text, 'a lacks %r' % word, text)
    check('file(s)' not in text, 'a: count line for one good file', text)
    adds_up(text, 'a')

    for extra, env in ((['--no-color'], {}), ([], {'NO_COLOR': '1'})):
        code, text = run(add + extra, **env)
        check(code == 0 and not SGR.search(text) and '\u2714' in text,
              'no color %r %r' % (extra, env), text)

    code, text = run(add, LANG='C')
    check(code == 0 and 'OK ' in SGR.sub('', text) and ' -> ' in text and
          '\u2714' not in text and '\u2501' not in text and
          '\u00b7' not in text, 'ASCII fallback', text)

    code, text = run(add, TERM='dumb')
    check(code == 0 and '\x1b' not in text and ': OK  ' in text,
          'dumb terminal', text)

    code, text = run(['x', '-f', '--no-sync', '-o', back, pack])
    check(code == 0 and 'Extracting' in text and '\u2714' in text, 'x', text)
    check('verified' not in text, 'x: a raw stream has no checksum', text)
    adds_up(text, 'x')

    code, text = run(['t', pack])
    check(code == 0 and 'Testing' in text and 'decoded' in text, 't', text)

    code, text = run(['a', '--level=1', '-f', '--osrep', name])
    check(code == 0 and 'OSREP' in text and 'SHA-256 ok' in text,
          'filtered a', text)
    adds_up(text, 'filtered a')
    folder = os.path.join(WORK, 'ui folder')
    os.makedirs(folder, exist_ok=True)
    for i in range(3):
        with open(os.path.join(folder, 'f%d' % i), 'wb') as f:
            f.write(bytes(range(256)) * 4000)
    code, text = run(['a', '--level=1', '-f', '--solid', '-o', folder + '.llyc',
                      folder])
    check(code == 0, 'solid a', text)
    code, text = run(['x', '-f', '-o', folder + '.x/', folder + '.llyc'])
    check(code == 0 and '.x/\n' in SGR.sub('', text) and
          '.x//' not in text, 'x of a folder: one separator', text)
    adds_up(text, 'solid x')
    code, text = run(['t', name + '.llyc'])
    check(code == 0 and 'SHA-256 ok' in text, 'container t', text)

    code, text = run(['a', '--level=1', '-f', name, other])
    check(code == 0 and text.count('\u2714') == 2 and 'total' in text and
          '2 ok' in text, 'several files', text)

    for cols in (80, 40, 24):
        for args in (add, ['a', '--level=1', '-f', name, other]):
            code, text = run(args, cols=cols)
            check(code == 0, 'narrow exit', text)
            fits(text, cols, '%d columns' % cols)

    code, text = run(add + ['--stats'], cols=40)
    check(code == 0 and '  stats' in text, '--stats', text)
    fits(text, 40, '--stats at 40 columns')

    code, text = run(add, cols=20)
    check(code == 0 and 'byte-for-byte' in text, '20 columns: cut value', text)
    fits(text, 20, '20 columns')

    code, text = run(add, cols=7)
    check(code == 0 and 'Compressing' not in text, 'block under 10 columns', text)

    code, text = run(['t', pack, back + '.none'])
    check('total' not in text, 'no total block after a failure', text)
    code, text = run(['t', pack, pack])
    check(code == 0 and 'total' in text and 'memory' in text,
          'totals of t', text)

    code, text = run(add + ['-q'])
    check(code == 0 and text == '', '-q is silent', text)
    code, text = run(add + ['--json', '--no-progress'])
    check(code == 0 and text.startswith('{') and '\x1b' not in text,
          '--json is JSON only', text)


main()
