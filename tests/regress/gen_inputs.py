#!/usr/bin/env python3
"""Synthetic inputs that put data exactly one 16 MiB dictionary apart, so a
window-sized distance is the obvious choice for an encoder.
usage: python3 -I gen_inputs.py OUTDIR"""
import math
import os
import random
import struct
import sys

M = 1 << 20


def pixels(n, seed, width=64):
    r = random.Random(seed)
    out = bytearray()
    x = y = 0
    while len(out) < n:
        for c in range(3):
            v = 128 + 90 * math.sin(x / (7.0 + c * 3) + y / 9.0)
            out.append(int(v + r.randrange(-6, 7)) & 255)
        x += 1
        if x == width:
            x = 0
            y += 1
    return bytes(out[:n])


def dxt5(n, seed):
    r = random.Random(seed)
    out = bytearray()
    i = 0
    while len(out) < n:
        g = int(16 + 12 * math.sin(i / 13.0))
        c0 = (g << 11) | ((g * 2) << 5) | g
        c1 = max(0, c0 - 0x0821 * r.randrange(1, 3))
        col = struct.pack('<HH', c0, c1) + bytes(
            r.choice((0x55, 0, 0xAA, 0xFF, 5, 80)) for _ in range(4))
        a = 200 + r.randrange(-8, 9)
        out += bytes((a, a - 20))
        out += bytes(r.choice((0, 0x49, 0x92, 0x24)) for _ in range(6))
        out += col
        i += 1
    return bytes(out[:n])


def repeat_edited(make, n, k, m):
    """A, zeros up to 16 MiB, then A with m bytes at k replaced."""
    a = make(n, 11)
    return a + bytes(16 * M - n) + a[:k] + make(n, 12)[k:k + m] + a[k + m:]


def straddle():
    r = random.Random(9)
    x = bytes(r.randrange(1, 256) for _ in range(200))
    d = bytearray(32 * M + 200)
    d[16 * M:16 * M + 200] = x
    d[32 * M - 3:32 * M + 5] = b'a' * 8
    d[32 * M + 5:32 * M + 200] = x[5:]
    return bytes(d)


def main():
    out = sys.argv[1]
    for name, data in (
            ('tail_raw24', repeat_edited(pixels, 1500, 900, 48)),
            ('tail_dxt5', repeat_edited(dxt5, 4096, 2048, 72)),
            ('straddle_copy', straddle())):
        with open(os.path.join(out, name), 'wb') as f:
            f.write(data)


if __name__ == '__main__':
    main()
