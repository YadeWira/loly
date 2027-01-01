"""Write a .llyc holding only directories and symlinks, including ones the
writer would never store.

    manifest_craft.py BASE OUT ENTRY...

BASE is a --metadata=full container; its manifest header is reused.  Entries:
    d:NAME          directory
    l:NAME:TARGET   symlink
    x:NAME          directory whose extended attribute value length has the
                    top bit set
    many:COUNT      COUNT directories in descending name order
"""
import hashlib
import struct
import sys


def entry(kind, name, target=b'', meta=b''):
    fixed = bytearray(124)
    struct.pack_into('<II', fixed, 0, kind, len(name))
    if kind == 2:
        fixed[40:72] = hashlib.sha256(target).digest()
    struct.pack_into('<II', fixed, 112, len(meta), len(target))
    return bytes(fixed) + name + meta + target


def main():
    base = open(sys.argv[1], 'rb').read()
    trailer = base[-80:]
    assert trailer[:8] == b'LLYCEOF3'
    mo, ms = struct.unpack_from('<QQ', trailer, 8)
    head = bytearray(base[mo:mo + ms][:96])
    plen, vlen = struct.unpack_from('<II', head, 68)
    head += base[mo + 96:mo + 96 + plen + vlen]
    entries = []
    for spec in sys.argv[3:]:
        what, _, rest = spec.partition(':')
        if what == 'd':
            entries.append(entry(1, rest.encode()))
        elif what == 'l':
            name, target = rest.split(':', 1)
            entries.append(entry(2, name.encode(), target.encode()))
        elif what == 'x':
            blob = struct.pack('<II', 6, 0x80000000) + b'user.a'
            entries.append(entry(1, rest.encode(), meta=blob))
        elif what == 'many':
            entries += [entry(1, b'n%07d' % i)
                        for i in range(int(rest) - 1, -1, -1)]
        else:
            sys.exit('unknown entry ' + spec)
    struct.pack_into('<I', head, 4, len(entries))
    man = bytes(head) + b''.join(entries)
    out = base[:mo] + man + b'LLYCEOF3' + struct.pack(
        '<QQQQ', mo, len(man), mo + len(man) + 80, len(entries))
    out += hashlib.sha256(man).digest() + struct.pack('<Q', 0)
    open(sys.argv[2], 'wb').write(out)


main()
