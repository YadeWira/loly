"""Edit the manifest of a solid (version 4) .llyc and re-seal its SHA-256 and
trailer, so that the edited fields reach the validator.

The stored manifest is compressed; LOLY (environment) is the binary used to
decompress and compress it.

    solid_reseal.py IN OUT set OFFSET WIDTH VALUE   manifest field, 4 or 8 bytes
    solid_reseal.py IN OUT prefix OFFSET WIDTH VALUE  stored 16-byte prefix
    solid_reseal.py IN OUT entry N FIELD VALUE      FIELD: size off block method
    solid_reseal.py IN OUT block N FIELD VALUE      FIELD: off stored raw
    solid_reseal.py IN OUTDIR fuzz SEED COUNT       COUNT random mutants
"""
import hashlib
import os
import random
import struct
import subprocess
import sys
import tempfile

HEADER, FIXED = 104, 124


def codec(command, data):
    with tempfile.TemporaryDirectory() as d:
        src, dst = os.path.join(d, 'in.bin'), os.path.join(d, 'out.bin')
        open(src, 'wb').write(data)
        extra = ['--threads=1'] if command == 'a' else []
        subprocess.run([os.environ['LOLY'], command, src, '-o', dst, '-q'] + extra,
                       check=True)
        return open(dst, 'rb').read()


def pack(man):
    return b'LMZ1' + struct.pack('<IQ', 0, len(man)) + codec('a', bytes(man))


def load(path):
    b = bytearray(open(path, 'rb').read())
    t = len(b) - 80
    assert bytes(b[t:t + 8]) == b'LLYCEOF4'
    mo, ms = struct.unpack_from('<QQ', b, t + 8)
    stored = bytes(b[mo:mo + ms])
    assert stored[:4] == b'LMZ1'
    return b[:mo], bytearray(codec('x', stored[16:])), bytearray(b[t:])


def save(path, payload, man, trailer, stored=None):
    man = pack(man) if stored is None else stored
    struct.pack_into('<QQQ', trailer, 8, len(payload), len(man),
                     len(payload) + len(man) + 80)
    trailer[40:72] = hashlib.sha256(man).digest()
    open(path, 'wb').write(bytes(payload) + bytes(man) + bytes(trailer))


def layout(man):
    """(offset of the block table, offsets of the file entries)"""
    n = struct.unpack_from('<I', man, 4)[0]
    plen, vlen = struct.unpack_from('<II', man, 68)
    nb = struct.unpack_from('<I', man, 96)[0]
    table = HEADER + plen + vlen
    pos, files = table + 24 * nb, []
    for _ in range(n):
        kind, nlen = struct.unpack_from('<II', man, pos)
        epl, evl = struct.unpack_from('<II', man, pos + 76)
        meta, target = struct.unpack_from('<II', man, pos + 112)
        if kind == 0 and struct.unpack_from('<Q', man, pos + 8)[0]:
            files.append(pos)
        pos += FIXED + nlen + epl + evl + meta + target
    assert pos == len(man)
    return table, files


def put(buf, off, width, value):
    struct.pack_into('<I' if width == 4 else '<Q', buf, off,
                     value % (1 << (8 * width)))


def main():
    src, out, mode = sys.argv[1:4]
    payload, man, trailer = load(src)
    if mode == 'prefix':
        off, width, value = (int(x, 0) for x in sys.argv[4:7])
        stored = bytearray(pack(man))
        put(stored, off, width, value)
        save(out, payload, None, trailer, bytes(stored))
        return
    if mode == 'set':
        off, width, value = (int(x, 0) for x in sys.argv[4:7])
        put(man, off, width, value)
    elif mode in ('entry', 'block'):
        n, field, value = int(sys.argv[4]), sys.argv[5], int(sys.argv[6], 0)
        table, files = layout(man)
        if mode == 'entry':
            off, width = {'size': (8, 8), 'off': (16, 8), 'block': (24, 8),
                          'method': (32, 4)}[field]
            put(man, files[n] + off, width, value)
        else:
            put(man, table + 24 * n + {'off': 0, 'stored': 8, 'raw': 16}[field],
                8, value)
    elif mode == 'fuzz':
        rng = random.Random(int(sys.argv[4]))
        table, files = layout(man)
        fields = [(0, 4), (4, 4), (68, 4), (72, 4), (80, 4), (84, 4), (96, 4)]
        nb = struct.unpack_from('<I', man, 96)[0]
        fields += [(table + 24 * i + 8 * k, 8) for i in range(nb) for k in range(3)]
        fields += [(e + o, w) for e in files[:8]
                   for o, w in ((0, 4), (4, 4), (8, 8), (16, 8), (24, 8), (32, 4),
                                (112, 4), (116, 4))]
        os.makedirs(out, exist_ok=True)
        packed = pack(man)
        for i in range(int(sys.argv[5])):
            p, m, t = bytearray(payload), bytearray(man), bytearray(trailer)
            for _ in range(rng.choice((1, 1, 1, 2, 3, 6))):
                what = rng.random()
                if what < 0.55:
                    off, width = rng.choice(fields)
                    old = struct.unpack_from('<I' if width == 4 else '<Q', m, off)[0]
                    put(m, off, width, rng.choice((
                        0, 1, old + 1, old - 1, old * 2, len(m), len(p), 0x7fffffff,
                        0xffffffff, 1 << 62, (1 << 64) - 1, rng.getrandbits(64))))
                elif what < 0.75:
                    m[rng.randrange(len(m))] ^= 1 << rng.randrange(8)
                elif what < 0.9:
                    p[rng.randrange(32, len(p))] ^= 1 << rng.randrange(8)
                else:
                    del m[rng.randrange(len(m)):]
                    break
            path = os.path.join(out, 'm%d.llyc' % i)
            if rng.random() < 0.25:      # damage the compressed manifest itself
                s = bytearray(packed)
                for _ in range(rng.choice((1, 1, 3, 20))):
                    s[rng.randrange(len(s))] ^= 1 << rng.randrange(8)
                if rng.random() < 0.3:
                    del s[rng.randrange(17, len(s)):]
                save(path, p, None, t, bytes(s))
            else:
                save(path, p, m, t)
            if rng.random() < 0.05:      # and some plain truncations
                data = open(path, 'rb').read()
                open(path, 'wb').write(data[:rng.randrange(len(data))])
        return
    else:
        sys.exit('unknown mode')
    save(out, payload, man, trailer)


main()
