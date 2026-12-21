#!/usr/bin/env python3
"""Deterministic differential fuzz campaign for lolz v22c4b.

Generates random small inputs (random, zeros, repeats, small alphabet, text,
structured records, raw 8/16/24/32-bit rasters, small DXT1/DXT3/DXT5 textures,
mixed) and random safe/valid option sets, packs them with the reference
packer through tools/oracle/oracle.sh (Wine, flock-serialized by the wrapper),
decodes the resulting stream with tools/ref/lolz_refdec.py (python3 -I), and
compares output byte-for-byte with the original input.

Usage:
  python3 -I tests/extra/fuzz_diff.py                  # 100 cases, fixed seed
  python3 -I tests/extra/fuzz_diff.py --cases 60
  python3 -I tests/extra/fuzz_diff.py --seed 140014 --work-dir /tmp/wp14

Failing inputs/streams and a meta.json (with reproduction commands) are saved
under <work-dir>/fails/<case-id>/; a JSON report is written to
<work-dir>/fuzz_diff_report.json.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import random
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
DEFAULT_ORACLE = REPO_ROOT / "tools" / "oracle" / "oracle.sh"
DEFAULT_REFDEC = REPO_ROOT / "tools" / "ref" / "lolz_refdec.py"
DEFAULT_WORK_DIR = Path(
    "/mnt/IA_LAB/agentes/loly/work/wp14"
    if Path("/mnt/IA_LAB/agentes/loly/work").is_dir()
    else "/tmp/loly-wp14"
)
DEFAULT_SEED = 140014


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def shake(label: str, n: int) -> bytes:
    if n <= 0:
        return b""
    return hashlib.shake_256(label.encode("utf-8")).digest(n)


# ---------------------------------------------------------------------------
# deterministic content generators
# ---------------------------------------------------------------------------

_WORDS = (
    "the quick brown fox jumps over lazy dog lorem ipsum dolor sit amet "
    "consectetur adipiscing elit sed do eiusmod tempor incididunt ut labore "
    "et dolore magna aliqua enim ad minim veniam quis nostrud exercitation "
    "ullamco laboris nisi aliquip ex ea commodo consequat duis aute irure "
    "in reprehenderit voluptate velit esse cillum fugiat nulla pariatur "
    "excepteur sint occaecat cupidatat non proident sunt culpa qui officia "
    "deserunt mollit anim id est laborum alpha beta gamma delta epsilon zeta"
).split()


def gen_text(n: int, rng: random.Random) -> bytes:
    out = bytearray()
    lineno = rng.randrange(1, 1000)
    seed = rng.getrandbits(31)
    while len(out) < n:
        x = ((lineno + 1) * 2654435761 + seed * 0x9E3779B9) & 0xFFFFFFFF
        words = []
        for _ in range(rng.randrange(3, 12)):
            x = (x * 1664525 + 1013904223) & 0xFFFFFFFF
            words.append(_WORDS[(x >> 16) % len(_WORDS)])
        out += ("%06d: " % lineno + " ".join(words) + "\n").encode("ascii")
        lineno += 1
    return bytes(out[:n])


def gen_structured(n: int, rng: random.Random) -> bytes:
    out = bytearray()
    tag = bytes(rng.choice(b"LOLYREC_STRUCT0") for _ in range(16))
    i = rng.randrange(0, 16)
    seed = rng.getrandbits(16)
    while len(out) < n:
        out += struct.pack(
            "<IIII16s",
            i & 0xFFFFFFFF,
            (i * 3 + seed) & 7,
            (i * 37 + 0x1234ABCD) & 0xFFFFFFFF,
            (0x100 + i) & 0xFFFFFFFF,
            tag,
        )
        i += 1
    return bytes(out[:n])


def gen_repeats(n: int, rng: random.Random, key: str) -> bytes:
    kind = rng.randrange(4)
    if kind == 0:
        return bytes([rng.randrange(256)]) * n
    if kind == 1:
        p = rng.choice([2, 3, 4, 5, 7, 8, 12, 16, 24, 32, 64, 128])
        pat = shake(key + ":pat", p)
        return (pat * ((n + p - 1) // p))[:n]
    if kind == 2:
        # repeated blocks with a small varying counter
        q = rng.choice([8, 16, 32, 64, 128, 256])
        base = bytearray(shake(key + ":blk", q))
        out = bytearray()
        c = 0
        while len(out) < n:
            blk = bytearray(base)
            if len(blk) >= 4:
                struct.pack_into("<I", blk, 0, c * 2654435761 & 0xFFFFFFFF)
            out += blk
            c += 1
        return bytes(out[:n])
    # repeated prefix separated by runs of zeros / one byte
    a = rng.choice([1, 16, 64, 256, 512])
    b = rng.choice([1, 8, 45, 300])
    seg = shake(key + ":seg", a)
    fill = bytes([rng.randrange(256)]) * b
    out = bytearray()
    while len(out) < n:
        out += seg + fill
    return bytes(out[:n])


def gen_small_alpha(n: int, rng: random.Random, key: str) -> bytes:
    k = rng.choice([2, 3, 4, 5, 8, 16, 32, 64])
    alpha = bytes(sorted(rng.sample(range(256), k)))
    raw = shake(key + ":alpha", n)
    return bytes(alpha[b % k] for b in raw)


def gen_mixed(n: int, rng: random.Random, key: str) -> bytes:
    if n <= 0:
        return b""
    cuts = sorted(rng.sample(range(1, n), min(4, max(0, n - 1)))) if n > 1 else []
    edges = [0] + cuts + [n]
    out = bytearray()
    for i in range(len(edges) - 1):
        m = edges[i + 1] - edges[i]
        if m <= 0:
            continue
        k = i % 5
        if k == 0:
            out += b"\x00" * m
        elif k == 1:
            out += gen_text(m, rng)
        elif k == 2:
            out += shake(key + ":r%d" % i, m)
        elif k == 3:
            out += gen_structured(m, rng)
        else:
            out += bytes([0x5A]) * m
    return bytes(out)


def gen_raw(width: int, height: int, bpp: int, rng: random.Random) -> bytes:
    buf = bytearray()
    ox = rng.randrange(1, 7)
    oy = rng.randrange(1, 7)
    px = rng.randrange(1, 5)
    py = rng.randrange(1, 5)
    for y in range(height):
        for x in range(width):
            r = (x * px + ox) & 255
            g = (y * py + oy) & 255
            b = (x + y + ox * oy) & 255
            if bpp == 1:
                buf.append((x * 2 + y // 2 + (x * y) % 17 + ox) & 255)
            elif bpp == 2:
                v = (((x // 2) + ox) << 8) | ((y * 2 + x + oy) & 255)
                buf += struct.pack("<H", v)
            elif bpp == 3:
                buf += bytes((r, g, b))
            else:
                a = 255 if (x + y + ox) & 3 else 128
                buf += bytes((r, g, b, a))
    return bytes(buf)


def _rgb565(r: int, g: int, b: int) -> int:
    return ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3)


def _from565(c: int):
    return (
        ((c >> 11) & 31) * 255 // 31,
        ((c >> 5) & 63) * 255 // 63,
        (c & 31) * 255 // 31,
    )


def _color_block(img, bx: int, by: int, w: int) -> bytes:
    pix = [img[(by + y) * w + (bx + x)] for y in range(4) for x in range(4)]
    rs = [p[0] for p in pix]
    gs = [p[1] for p in pix]
    bs = [p[2] for p in pix]
    c0 = _rgb565(max(rs), max(gs), max(bs))
    c1 = _rgb565(min(rs), min(gs), min(bs))
    if c0 < c1:
        c0, c1 = c1, c0
    if c0 == c1:
        c1 = max(0, c0 - 1)
    p0 = _from565(c0)
    p1 = _from565(c1)
    pal = [
        p0,
        p1,
        ((2 * p0[0] + p1[0]) // 3, (2 * p0[1] + p1[1]) // 3, (2 * p0[2] + p1[2]) // 3),
        ((p0[0] + 2 * p1[0]) // 3, (p0[1] + 2 * p1[1]) // 3, (p0[2] + 2 * p1[2]) // 3),
    ]
    bits = 0
    for i, p in enumerate(pix):
        best = min(
            range(4),
            key=lambda j: (p[0] - pal[j][0]) ** 2
            + (p[1] - pal[j][1]) ** 2
            + (p[2] - pal[j][2]) ** 2,
        )
        bits |= best << (2 * i)
    return struct.pack("<HHI", c0, c1, bits)


def gen_dxt(width: int, height: int, kind: int, rng: random.Random) -> bytes:
    """kind: 1=DXT1, 3=DXT3 (explicit alpha), 5=DXT5."""
    ox = rng.randrange(1, 6)
    oy = rng.randrange(1, 6)
    img = [
        ((x * 2 + ox) & 255, (y * 2 + oy) & 255, (x + y) & 255)
        for y in range(height)
        for x in range(width)
    ]
    alpha = [(x * 2 + y + ox) & 255 for y in range(height) for x in range(width)]
    out = bytearray()
    for by in range(0, height, 4):
        for bx in range(0, width, 4):
            if kind == 5:
                ap = [alpha[(by + y) * width + (bx + x)] for y in range(4) for x in range(4)]
                a0 = max(ap)
                a1 = min(ap)
                if a0 == a1 and a0 > 0:
                    a1 = a0 - 1
                if a0 > a1:
                    vals = [a0, a1] + [((7 - i) * a0 + i * a1) // 7 for i in range(1, 7)]
                else:
                    vals = [a0, a1] + [((5 - i) * a0 + i * a1) // 5 for i in range(1, 5)] + [0, 255]
                abits = 0
                for i, a in enumerate(ap):
                    best = min(range(8), key=lambda j: abs(a - vals[j]))
                    abits |= best << (3 * i)
                out += bytes([a0, a1]) + abits.to_bytes(6, "little")
            elif kind == 3:
                abits = bytearray(8)
                for y in range(4):
                    for x in range(4):
                        idx = y * 4 + x
                        a = ((bx + x) + 2 * (by + y) + ox + oy) & 15
                        if a == 0:
                            a = 1
                        if idx & 1:
                            abits[idx >> 1] |= a << 4
                        else:
                            abits[idx >> 1] |= a
                out += abits
            out += _color_block(img, bx, by, width)
    return bytes(out)


CONTENT_CLASSES = [
    "zeros", "random", "repeats", "small_alpha", "text", "structured",
    "mixed", "raw8", "raw16", "raw24", "raw32", "dxt1", "dxt3", "dxt5",
]

_TINY_SIZES = [1, 2, 3, 4, 5, 7, 8, 15, 16, 17, 31, 32, 33, 63, 64, 65,
               100, 127, 128, 129, 255, 256, 257, 511, 512, 513, 1000, 1024,
               2048, 4096]
_TINY_WEIGHTS = [1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
                2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 1, 1]


def make_content(cls: str, case_rng: random.Random, key: str):
    """Returns (data, params)."""
    if cls == "zeros":
        n = case_rng.choices([1, 15, 16, 63, 64, 100, 1000, 4096, 16384],
                             [2, 2, 2, 2, 2, 2, 2, 2, 1])[0]
        return b"\x00" * n, {"size": n}
    if cls == "random":
        n = case_rng.choices(_TINY_SIZES, _TINY_WEIGHTS)[0]
        if n > 4096 and case_rng.random() < 0.7:
            n = case_rng.choice(_TINY_SIZES[:24])
        return shake(key + ":random", n), {"size": n}
    if cls == "repeats":
        n = case_rng.choices(_TINY_SIZES, _TINY_WEIGHTS)[0]
        return gen_repeats(n, case_rng, key), {"size": n}
    if cls == "small_alpha":
        n = case_rng.choices(_TINY_SIZES, _TINY_WEIGHTS)[0]
        return gen_small_alpha(n, case_rng, key), {"size": n}
    if cls == "text":
        n = case_rng.choices(_TINY_SIZES, _TINY_WEIGHTS)[0]
        return gen_text(n, case_rng), {"size": n}
    if cls == "structured":
        n = case_rng.choices(_TINY_SIZES, _TINY_WEIGHTS)[0]
        return gen_structured(n, case_rng), {"size": n}
    if cls == "mixed":
        n = case_rng.choices([16, 64, 100, 256, 1000, 4096, 8192], [1, 2, 2, 2, 2, 2, 1])[0]
        return gen_mixed(n, case_rng, key), {"size": n}
    if cls.startswith("raw"):
        bpp = int(cls[3:]) // 8
        w = case_rng.choice([8, 12, 16, 24, 32, 48, 64])
        maxpix = 4096 // bpp
        hmax = max(1, min(64, maxpix // w))
        h = case_rng.randint(1, hmax)
        return gen_raw(w, h, bpp, case_rng), {"width": w, "height": h, "size": w * h * bpp}
    if cls in ("dxt1", "dxt3", "dxt5"):
        kind = {"dxt1": 1, "dxt3": 3, "dxt5": 5}[cls]
        w = case_rng.choice([4, 8, 16, 24, 32, 64])
        maxbytes = 4096
        maxblocks = maxbytes // (16 if kind != 1 else 8)
        maxdim = int((maxblocks * 16) ** 0.5) // 4 * 4
        maxdim = max(4, min(maxdim, 64))
        h = case_rng.choice([4, 8, 16, 24, 32, 64])
        while (w // 4) * (h // 4) * (16 if kind != 1 else 8) > maxbytes:
            h = max(4, h // 2)
        data = gen_dxt(w, h, kind, case_rng)
        return data, {"width": w, "height": h, "size": len(data)}
    raise ValueError(cls)


# ---------------------------------------------------------------------------
# safe/valid option palette
# ---------------------------------------------------------------------------


def make_options(cls: str, case_rng: random.Random, data_size: int):
    opts = []
    # Dictionary size is always explicit (parser stores MB>>4, clamped by size).
    opts.append(case_rng.choice(["-d16m", "-d16m", "-d32m", "-d64m", "-d128m"]))
    # Block size option is accepted for tiny files and clamped by validation.
    if case_rng.random() < 0.35:
        opts.append(case_rng.choice(["-mtb2m", "-mtb4m", "-mtb6m", "-mtb8m"]))
    # Execution mode / thread count.
    mode = case_rng.choices(["mtt0", "mtt0_explicit", "mtt1"],
                            [0.55, 0.25, 0.20])[0]
    if mode == "mtt1":
        opts.append("-mtt1")
        mt = case_rng.choices([1, 2, 3, 4], [6, 2, 1, 1])[0]
        opts.append("-mt%d" % mt)
        # ldmf is forced off in mtt1; optionally pass -ldmf0 explicitly
        if case_rng.random() < 0.4:
            opts.append("-ldmf0")
    else:
        if mode == "mtt0_explicit":
            opts.append("-mtt0")
        mt = case_rng.choices([1, 2, 3, 4, 8], [5, 3, 1, 1, 1])[0]
        if mt > 1 and data_size < 64:
            mt = 1
        opts.append("-mt%d" % mt)
        # ldmf option family
        if case_rng.random() < 0.35:
            opts.append("-ldmf0")
        else:
            if case_rng.random() < 0.35:
                opts.append("-ldmf1")
            if case_rng.random() < 0.6:
                opts.append("-ldl%d" % case_rng.randint(5, 12))
            if case_rng.random() < 0.4:
                opts.append("-lde%d" % case_rng.randint(0, 2))
            if case_rng.random() < 0.4:
                opts.append("-ldc%d" % case_rng.randint(0, 9))
    # Detection toggle.
    dt = case_rng.choices([None, "-dt1", "-dt0"], [0.55, 0.15, 0.30])[0]
    if dt:
        opts.append(dt)
    # Context mixer.
    if case_rng.random() < 0.45:
        opts.append(case_rng.choice(["-cm0", "-cm1"]))
    # Position context (affects dt0 streams; accepted always).
    if case_rng.random() < 0.35:
        opts.append("-pc%d" % case_rng.randint(0, 4))
    # Parser / fast-bytes knobs (kept small for speed).
    if case_rng.random() < 0.20:
        opts.append("-tt%d" % case_rng.choice([1, 2, 4, 8, 16]))
    if case_rng.random() < 0.15:
        if case_rng.random() < 0.5:
            opts.append("-fba%d" % case_rng.choice([0, 64, 256, 1024, 4096]))
        else:
            opts.append("-fbb%d" % case_rng.choice([64, 256, 1024]))
    if case_rng.random() < 0.08:
        opts.append("-x%d" % case_rng.choice([0, 1, 2]))
        opts.append("-al%d" % case_rng.choice([0, 1]))
    if case_rng.random() < 0.08:
        oh = case_rng.choice([8, 9, 10, 12, 14])
        opts.append("-oh%d" % oh)
        opts.append("-os%d" % case_rng.randint(0, min(oh, 10)))
    if case_rng.random() < 0.10:
        opts.append("-mc%d" % case_rng.choice([2, 4, 16, 32, 128, 1023]))
        opts.append("-rmc%d" % case_rng.choice([2, 4, 16, 32, 128, 1023]))
    if case_rng.random() < 0.10:
        opts.append("-ac%d" % case_rng.choice([0, 1]))
    # Model context knobs (safe documented ranges).
    if case_rng.random() < 0.15:
        opts.append("-bc%d" % case_rng.randint(0, 6))
        opts.append("-bm%d" % case_rng.randint(0, 6))
        opts.append("-blo%d" % case_rng.randint(0, 8))
        opts.append("-bll%d" % case_rng.randint(0, 8))
        opts.append("-blr%d" % case_rng.randint(0, 6))
    # DXT model selectors (dmX 0..3, dmY 0..4).
    if cls in ("dxt1", "dxt3", "dxt5"):
        if case_rng.random() < 0.75:
            opts.append("-dm%d%d" % (case_rng.randint(0, 3), case_rng.randint(0, 4)))
    elif case_rng.random() < 0.12:
        opts.append("-dm%d%d" % (case_rng.randint(0, 3), case_rng.randint(0, 4)))
    # Raw-graphic model selectors (X 0..2, Y 0..1 -> gm 0..5).
    if cls.startswith("raw"):
        if case_rng.random() < 0.75:
            opts.append("-gm%d%d" % (case_rng.randint(0, 2), case_rng.randint(0, 1)))
    elif case_rng.random() < 0.10:
        opts.append("-gm%d%d" % (case_rng.randint(0, 2), case_rng.randint(0, 1)))
    # Explicit no-op defaults occasionally (rt0/lm0 are the working modes).
    if case_rng.random() < 0.08:
        opts.append("-rt0")
    if case_rng.random() < 0.08:
        opts.append("-lm0")
    # Deduplicate? Keep first occurrence per option family key as generated.
    # Shuffle option order (packer parses argv order-independently).
    case_rng.shuffle(opts)
    return opts


def header_summary(data: bytes):
    if len(data) < 9:
        return {}
    w0, w1 = struct.unpack_from("<II", data, 0)
    b8 = data[8]
    return {        "hdr9": data[:9].hex(),
        "bm": w0 & 0xF,
        "bc": (w0 >> 4) & 0xF,
        "bll": (w0 >> 8) & 0xF,
        "blr": (w0 >> 12) & 0xF,
        "blo": (w0 >> 16) & 0xF,
        "pc": (w0 >> 20) & 7,
        "dmY": (w0 >> 23) & 7,
        "dmX": (w0 >> 26) & 7,
        "cm": (w0 >> 30) & 1,
        "mtt": (w0 >> 31) & 1,
        "rd": w1 & 0xFF,
        "lm": (w1 >> 8) & 7,
        "rt": (w1 >> 11) & 3,
        "dict": (w1 >> 13) & 0x7F,
        "mt": ((w1 >> 20) & 0xF) + 1,
        "blockcode": (w1 >> 24) & 0xFF,
        "ldmf": b8 & 1,
        "gm": (b8 >> 1) & 7,
    }


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--seed", type=int, default=DEFAULT_SEED)
    ap.add_argument("--cases", type=int, default=100)
    ap.add_argument("--oracle", default=str(DEFAULT_ORACLE))
    ap.add_argument("--refdec", default=str(DEFAULT_REFDEC))
    ap.add_argument("--decoder-cmd", default=None,
                    help="decoder template; tokens <in> and <out> are replaced "
                         "(default: python3 -I tools/ref/lolz_refdec.py <in> <out>)")
    ap.add_argument("--work-dir", default=str(DEFAULT_WORK_DIR))
    ap.add_argument("--pack-timeout", type=float, default=120.0)
    ap.add_argument("--decode-timeout", type=float, default=60.0)
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args(argv)

    work_dir = Path(args.work_dir)
    fails_dir = work_dir / "fails"
    work_dir.mkdir(parents=True, exist_ok=True)
    fails_dir.mkdir(parents=True, exist_ok=True)
    oracle = Path(args.oracle)
    refdec = Path(args.refdec)
    if not oracle.is_file():
        ap.error("oracle script not found: %s" % oracle)
    if not refdec.is_file():
        ap.error("reference decoder not found: %s" % refdec)
    if args.decoder_cmd is None:
        decoder_template = "%s -I %s <in> <out>" % (
            shlex.quote(sys.executable), shlex.quote(str(refdec)))
    else:
        decoder_template = args.decoder_cmd
    if "<in>" not in decoder_template or "<out>" not in decoder_template:
        ap.error("--decoder-cmd template must contain both <in> and <out>")
    dec_tokens = shlex.split(decoder_template)

    def build_dec_cmd(in_path: Path, out_path: Path):
        return [t.replace("<in>", str(in_path)).replace("<out>", str(out_path))
                for t in dec_tokens]

    main_rng = random.Random(args.seed)
    # Deterministic content-class deck guaranteeing every class appears.
    deck = []
    while len(deck) < args.cases:
        batch = list(CONTENT_CLASSES)
        main_rng.shuffle(batch)
        deck.extend(batch)
    deck = deck[:args.cases]

    t0 = time.time()
    results = []
    passed = 0
    failed = 0
    class_counts = {}
    option_family_counts = {}
    errors = []

    for idx, cls in enumerate(deck):
        case_id = "fz_%04d" % idx
        case_rng = random.Random((args.seed * 1000003 + idx) & 0xFFFFFFFF)
        key = "loly-wp14-fuzz:%d:%d:%s" % (args.seed, idx, cls)
        data, params = make_content(cls, case_rng, key)
        opts = make_options(cls, case_rng, len(data))
        class_counts[cls] = class_counts.get(cls, 0) + 1
        for o in opts:
            fam = o[:4] if o.startswith(("-ld", "-mt", "-dt", "-dm", "-gm",
                                         "-pc", "-cm")) else o[:3]
            option_family_counts[fam] = option_family_counts.get(fam, 0) + 1
        case_info = {
            "id": case_id,
            "content_class": cls,
            "input_size": len(data),
            "input_sha256": sha256(data),
            "params": params,
            "options": opts,
            "status": "running",
        }
        packed_bytes = None
        got_bytes = None
        with tempfile.TemporaryDirectory(prefix="loly-wp14-diff-") as td:
            tdir = Path(td)
            inp = tdir / "input.bin"
            packed = tdir / "packed.lolz"
            out = tdir / "output.bin"
            inp.write_bytes(data)
            pack_cmd = [str(oracle), "pack", "input.bin", "packed.lolz"] + opts
            try:
                pr = subprocess.run(
                    pack_cmd, cwd=tdir, stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT, timeout=args.pack_timeout,
                )
            except subprocess.TimeoutExpired:
                case_info.update(status="fail", reason="pack timeout")
                pr = None
            if pr is not None:
                if pr.returncode != 0 or not packed.is_file():
                    tail = pr.stdout.decode("utf-8", "replace")[-500:]
                    case_info.update(
                        status="fail",
                        reason="pack exited %d%s" % (
                            pr.returncode, "" if packed.is_file() else " (no stream)"),
                        pack_output_tail=tail,
                    )
                else:
                    stream = packed.read_bytes()
                    packed_bytes = stream
                    case_info["stream_size"] = len(stream)
                    case_info["stream_sha256"] = sha256(stream)
                    case_info["header"] = header_summary(stream)
                    dec_cmd = build_dec_cmd(packed, out)
                    try:
                        dr = subprocess.run(
                            dec_cmd, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, timeout=args.decode_timeout,
                        )
                    except subprocess.TimeoutExpired:
                        case_info.update(status="fail", reason="decode timeout")
                        dr = None
                    if dr is not None:
                        stderr_txt = dr.stderr.decode("utf-8", "replace")
                        stdout_txt = dr.stdout.decode("utf-8", "replace")
                        if stdout_txt or stderr_txt:
                            case_info["decode_stdout"] = stdout_txt[:500]
                            case_info["decode_stderr"] = stderr_txt[:2000]
                        if "Traceback (most recent call last)" in stderr_txt:
                            case_info.update(
                                status="fail",
                                reason="reference decoder uncaught traceback",
                            )
                        elif dr.returncode != 0:
                            case_info.update(
                                status="fail",
                                reason="decode exited %d: %s" % (
                                    dr.returncode, stderr_txt.strip()[:300]),
                            )
                        elif not out.is_file():
                            case_info.update(
                                status="fail",
                                reason="decode rc=0 but no output file",
                            )
                        else:
                            got = out.read_bytes()
                            got_bytes = got
                            if got == data:
                                case_info["status"] = "pass"
                            else:
                                case_info.update(
                                    status="fail",
                                    reason="output mismatch (got %d bytes, want %d)"
                                    % (len(got), len(data)),
                                    output_size=len(got),
                                    output_sha256=sha256(got),
                                )
            if case_info["status"] == "pass":
                passed += 1
                if not args.quiet:
                    print("[%4d/%d] %s PASS %-12s %5dB  %s" % (
                        idx + 1, args.cases, case_id, cls, len(data),
                        " ".join(opts)))
            else:
                failed += 1
                # Save failure artifacts for reproduction.
                fdir = fails_dir / case_id
                if fdir.exists():
                    shutil.rmtree(fdir)
                fdir.mkdir(parents=True)
                (fdir / "input.bin").write_bytes(data)
                if packed_bytes is not None:
                    (fdir / "packed.lolz").write_bytes(packed_bytes)
                if got_bytes is not None:
                    (fdir / "got.bin").write_bytes(got_bytes)
                repro = [
                    "cd %s && %s pack input.bin repro.lolz %s" % (
                        fdir, oracle, " ".join(opts)),
                ]
                if args.decoder_cmd is None:
                    repro.append("cd %s && python3 -I %s packed.lolz out.bin" % (
                        fdir, refdec))
                else:
                    repro.append(" ".join(shlex.quote(t) for t in build_dec_cmd(
                        fdir / "packed.lolz", fdir / "out.bin")))
                repro.append("cmp %s %s" % (fdir / "input.bin", fdir / "out.bin"))
                case_info["repro"] = repro
                case_info["fail_dir"] = str(fdir)
                (fdir / "meta.json").write_text(
                    json.dumps(case_info, indent=2) + "\n")
                errors.append({
                    "id": case_id, "reason": case_info["reason"],
                    "options": opts, "fail_dir": str(fdir), "repro": repro,
                })
                if not args.quiet:
                    print("[%4d/%d] %s FAIL %-12s %5dB  %s :: %s" % (
                        idx + 1, args.cases, case_id, cls, len(data),
                        " ".join(opts), case_info["reason"]))
        results.append(case_info)

    elapsed = time.time() - t0
    report = {
        "tool": "tests/extra/fuzz_diff.py",
        "seed": args.seed,
        "cases": args.cases,
        "passed": passed,
        "failed": failed,
        "elapsed_seconds": round(elapsed, 2),
        "oracle": str(oracle),
        "refdec": str(refdec),
        "decoder_template": decoder_template,
        "content_class_counts": class_counts,
        "option_family_counts": option_family_counts,
        "failures": errors,
        "results": results,
    }
    report_path = work_dir / "fuzz_diff_report.json"
    report_path.write_text(json.dumps(report, indent=2) + "\n")
    print("SUMMARY seed=%d cases=%d pass=%d fail=%d elapsed=%.1fs report=%s" % (
        args.seed, args.cases, passed, failed, elapsed, report_path))
    if errors:
        print("FAILURES:")
        for e in errors:
            print("  %s: %s" % (e["id"], e["reason"]))
            for cmd in e["repro"]:
                print("    repro: %s" % cmd)
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
