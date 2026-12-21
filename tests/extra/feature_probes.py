#!/usr/bin/env python3
"""Feature-gap probes for the lolz v22c4b reference decoder.

Deterministically generates inputs and option combinations not covered by the
committed fixtures, packs them with the original packer via
tools/oracle/oracle.sh, decodes the streams with tools/ref/lolz_refdec.py
(python3 -I), and compares the output byte-for-byte with the input.

Probe groups:
  block_boundary  - 2/4/6 MiB -/+ 1 with -mtb2m/4m/6m
  mtt0            - mt2/mt4 uneven remainders and tiny remainder
  mtt1            - mtt1 -mt2 small uneven; mtt1 >16MiB multi-block
  ldmf            - repeat-length threshold stream with ldl5/8/12, lde0/1/2,
                    ldc0/1/9
  dtw             - -dtw0/1 with raw8/16/24/32 images
  dxt             - nonzero-alpha synthetic DXT3 (type 6) and DXT1/DXT5 with
                    dmXY selector values
  empty_small     - empty/1-byte inputs with -ldmf0, -cm0/-cm1
  cm              - -cm0/-cm1 on mixed/raw8/dxt1
  rt              - explicit -rt0
  pc              - -pc0..4 with -dt1 and -dt0 (and DXT)
  gm              - -gm00..-gm21 on raw8/16/24/32 images

Usage:
  python3 -I tests/extra/feature_probes.py
  python3 -I tests/extra/feature_probes.py --only ldmf,pc
  python3 -I tests/extra/feature_probes.py --decoder-cmd "build/loly x <in> <out>"
  python3 -I tests/extra/feature_probes.py --emit-input PROBE_ID OUT.bin

Probe streams and small inputs are saved under <work-dir>/probes/; a JSON
report is written to <work-dir>/probes/probe_report.json.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import shlex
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
MIB = 1024 * 1024


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def shake(label: str, n: int) -> bytes:
    if n <= 0:
        return b""
    return hashlib.shake_256(label.encode()).digest(n)


_WORDS = (
    "the quick brown fox jumps over lazy dog lorem ipsum dolor sit amet "
    "consectetur adipiscing elit sed do eiusmod tempor incididunt ut labore "
    "et dolore magna aliqua enim ad minim veniam quis nostrud exercitation "
    "ullamco laboris nisi aliquip ex ea commodo consequat duis aute irure "
    "in reprehenderit voluptate velit esse cillum fugiat nulla pariatur "
    "excepteur sint occaecat cupidatat non proident sunt culpa qui officia "
    "deserunt mollit anim id est laborum alpha beta gamma delta epsilon zeta"
).split()


def gen_text(n: int, seed: int = 1) -> bytes:
    out = bytearray()
    lineno = 0
    while len(out) < n:
        x = ((lineno + 1) * 2654435761 + seed * 0x9E3779B9) & 0xFFFFFFFF
        words = []
        for _ in range(9):
            x = (x * 1664525 + 1013904223) & 0xFFFFFFFF
            words.append(_WORDS[(x >> 16) % len(_WORDS)])
        out += ("%06d: " % lineno + " ".join(words) + "\n").encode("ascii")
        lineno += 1
    return bytes(out[:n])


def gen_structured(n: int, seed: int = 1) -> bytes:
    out = bytearray()
    tag = b"LOLYPROBE_STRUCT"
    i = 0
    while len(out) < n:
        out += struct.pack("<IIII16s", i, (i * 3 + seed) & 7,
                           (i * 37 + 0x1234ABCD) & 0xFFFFFFFF, 0x100 + i, tag)
        i += 1
    return bytes(out[:n])


def gen_mixed(n: int, seed: int = 1) -> bytes:
    # Similar section layout to tests/gen_corpus.py mixed content.
    proportions = [("zeros", 25), ("text", 20), ("structured", 20),
                   ("random", 15), ("onebyte", 10), ("exe", 10)]
    sizes = [(name, (n * p) // 100) for name, p in proportions]
    used = sum(sz for _, sz in sizes)
    sizes[0] = (sizes[0][0], sizes[0][1] + (n - used))
    pieces = []
    for name, sz in sizes:
        if sz <= 0:
            continue
        if name == "zeros":
            pieces.append(b"\x00" * sz)
        elif name == "text":
            pieces.append(gen_text(sz, seed + 40))
        elif name == "structured":
            pieces.append(gen_structured(sz, seed + 42))
        elif name == "random":
            pieces.append(shake("probe-mixed:%d:random" % seed, sz))
        elif name == "onebyte":
            pieces.append(bytes([0x5A]) * sz)
        else:
            hdr = bytearray(0x200)
            hdr[0:2] = b"MZ"
            struct.pack_into("<I", hdr, 0x3C, 0x80)
            hdr[0x80:0x84] = b"PE\x00\x00"
            body = bytes(hdr)
            k = 0
            while len(body) < sz:
                body += b"\x48\x89\xe5\xe8" + struct.pack(
                    "<I", (k * 73 + 17) & 0xFFFFFFFF) + b"\xc3"
                k += 1
            pieces.append(body[:sz])
    data = b"".join(pieces)
    assert len(data) == n
    return data


def gen_raw(width: int, height: int, bpp: int, seed: int = 0) -> bytes:
    buf = bytearray()
    ox = seed % 5
    oy = (seed * 3) % 5
    for y in range(height):
        for x in range(width):
            if bpp == 1:
                buf.append((x * 2 + y // 2 + (x * y) % 17 + ox) & 255)
            elif bpp == 2:
                v = (((x // 2) + ox) << 8) | ((y * 2 + x + oy) & 255)
                buf += struct.pack("<H", v)
            elif bpp == 3:
                buf += bytes(((x * 2 + ox) & 255, (y * 2 + oy) & 255,
                              (x + y + seed) & 255))
            else:
                buf += bytes(((x * 2 + ox) & 255, (y * 2 + oy) & 255,
                              (x + y + seed) & 255, 255))
    return bytes(buf)


def _rgb565(r, g, b):
    return ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3)


def _from565(c):
    return (((c >> 11) & 31) * 255 // 31, ((c >> 5) & 63) * 255 // 63,
            (c & 31) * 255 // 31)


def gen_dxt(width: int, height: int, kind: int, seed: int = 0) -> bytes:
    img = [((x * 2 + seed) & 255, (y * 2 + seed * 3) & 255,
            (x + y + seed) & 255) for y in range(height) for x in range(width)]
    alpha = [(x * 2 + y + seed * 5) & 255
             for y in range(height) for x in range(width)]
    out = bytearray()
    for by in range(0, height, 4):
        for bx in range(0, width, 4):
            if kind == 5:
                ap = [alpha[(by + y) * width + (bx + x)]
                      for y in range(4) for x in range(4)]
                a0, a1 = max(ap), min(ap)
                if a0 == a1 and a0 > 0:
                    a1 = a0 - 1
                if a0 > a1:
                    vals = [a0, a1] + [((7 - i) * a0 + i * a1) // 7
                                       for i in range(1, 7)]
                else:
                    vals = [a0, a1] + [((5 - i) * a0 + i * a1) // 5
                                       for i in range(1, 5)] + [0, 255]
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
                        a = ((bx + x) + 2 * (by + y) + seed + 3) & 15
                        if a == 0:
                            a = 1
                        if idx & 1:
                            abits[idx >> 1] |= a << 4
                        else:
                            abits[idx >> 1] |= a
                out += abits
            pix = [img[(by + y) * width + (bx + x)]
                   for y in range(4) for x in range(4)]
            rs = [p[0] for p in pix]
            gs = [p[1] for p in pix]
            bs = [p[2] for p in pix]
            c0 = _rgb565(max(rs), max(gs), max(bs))
            c1 = _rgb565(min(rs), min(gs), min(bs))
            if c0 < c1:
                c0, c1 = c1, c0
            if c0 == c1:
                c1 = max(0, c0 - 1)
            p0, p1 = _from565(c0), _from565(c1)
            pal = [p0, p1,
                   ((2 * p0[0] + p1[0]) // 3, (2 * p0[1] + p1[1]) // 3,
                    (2 * p0[2] + p1[2]) // 3),
                   ((p0[0] + 2 * p1[0]) // 3, (p0[1] + 2 * p1[1]) // 3,
                    (p0[2] + 2 * p1[2]) // 3)]
            bits = 0
            for i, p in enumerate(pix):
                best = min(range(4), key=lambda j:
                           (p[0] - pal[j][0]) ** 2 + (p[1] - pal[j][1]) ** 2
                           + (p[2] - pal[j][2]) ** 2)
                bits |= best << (2 * i)
            out += struct.pack("<HHI", c0, c1, bits)
    return bytes(out)


LDMF_THRESHOLD_LENS = [64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384]


def gen_ldmf_threshold() -> bytes:
    """17 MB input: repeated random slices of 64..16384 bytes at >16 MiB distance."""
    src = shake("loly-wp14-ldmf-threshold-src", 65536)
    slices = []
    pos = 0
    for L in LDMF_THRESHOLD_LENS:
        slices.append((L, pos, src[pos:pos + L]))
        pos += L
    dest0 = 16 * MIB + MIB
    data = bytearray(src)
    data += b"\x00" * (dest0 - len(data))
    for _, _, seg in slices:
        data += seg + b"\x00" * 4096
    return bytes(data)


def materialize(recipe: dict):
    kind = recipe["kind"]
    if kind == "zeros":
        return b"\x00" * recipe["size"]
    if kind == "bytes":
        return bytes.fromhex(recipe["hex"])
    if kind == "mixed":
        return gen_mixed(recipe["size"], recipe.get("seed", 1))
    if kind == "text":
        return gen_text(recipe["size"], recipe.get("seed", 1))
    if kind == "raw":
        return gen_raw(recipe["width"], recipe["height"], recipe["bpp"],
                       recipe.get("seed", 0))
    if kind == "dxt":
        return gen_dxt(recipe["width"], recipe["height"], recipe["dxt_kind"],
                       recipe.get("seed", 0))
    if kind == "ldmf_threshold":
        return gen_ldmf_threshold()
    raise ValueError(kind)


# ---------------------------------------------------------------------------
# probe definitions
# ---------------------------------------------------------------------------

PROBES = []


def P(pid, group, recipe, options, notes=""):
    PROBES.append({"id": pid, "group": group, "recipe": recipe,
                   "options": list(options), "notes": notes})


def build_probes():
    # Block boundary sizes with explicit -mtb.
    for label, mtb, base in (("2m", "2m", 2 * MIB), ("4m", "4m", 4 * MIB),
                             ("6m", "6m", 6 * MIB)):
        for delta, tag in ((-1, "minus1"), (1, "plus1")):
            P("blk_%s_%s_mtb%s" % (label, tag, mtb), "block_boundary",
              {"kind": "zeros", "size": base + delta},
              ["-mt1", "-d16m", "-mtb" + mtb])

    # mtt0 with uneven remainders.
    P("mtt0_mt2_uneven_1001", "mtt0",
      {"kind": "mixed", "size": 1001, "seed": 11},
      ["-mt2", "-mtt0", "-mtb2m", "-d16m"])
    P("mtt0_mt4_uneven_4099", "mtt0",
      {"kind": "mixed", "size": 4099, "seed": 12},
      ["-mt4", "-mtt0", "-mtb2m", "-d16m"])
    P("mtt0_mt4_tiny_5", "mtt0",
      {"kind": "bytes", "hex": b"LOLY!".hex()},
      ["-mt4", "-mtt0", "-d16m"])

    # mtt1.
    P("mtt1_mt2_small_1001", "mtt1",
      {"kind": "mixed", "size": 1001, "seed": 13},
      ["-mt1", "-d16m", "-mtt1", "-mt2"])
    P("mtt1_mt1_multi_16m_128", "mtt1",
      {"kind": "zeros", "size": 16 * MIB + 128},
      ["-mt1", "-d16m", "-mtt1"],
      notes="two inline blocks (16 MiB + 128 B); packer ~20 s")

    # ldmf repeat-length threshold and option variants.
    P("ldmf_threshold_default", "ldmf",
      {"kind": "ldmf_threshold"},
      ["-mt1", "-d16m", "-ldmf1", "-lde0"],
      notes="repeats of 64..16384 B at >16 MiB distance; default ldl8/lde0/ldc1")
    P("ldmf_threshold_ldl5_lde1_ldc0", "ldmf",
      {"kind": "ldmf_threshold"},
      ["-mt1", "-d16m", "-ldmf1", "-ldl5", "-lde1", "-ldc0"])
    P("ldmf_threshold_ldl12_lde2_ldc9", "ldmf",
      {"kind": "ldmf_threshold"},
      ["-mt1", "-d16m", "-ldmf1", "-ldl12", "-lde2", "-ldc9"])

    # -dtw0/1 with raw image patterns.
    raw_recipes = {
        8: {"kind": "raw", "width": 64, "height": 64, "bpp": 1, "seed": 1},
        16: {"kind": "raw", "width": 64, "height": 32, "bpp": 2, "seed": 2},
        24: {"kind": "raw", "width": 32, "height": 32, "bpp": 3, "seed": 3},
        32: {"kind": "raw", "width": 32, "height": 32, "bpp": 4, "seed": 4},
    }
    for bpp, rec in raw_recipes.items():
        for w in (0, 1):
            P("dtw%d_raw%d" % (w, bpp), "dtw", rec,
              ["-mt1", "-d16m", "-dtw%d" % w])

    # DXT type 6 (DXT3 explicit alpha) and selector matrix.
    dxt3_rec = {"kind": "dxt", "width": 128, "height": 128, "dxt_kind": 3, "seed": 7}
    P("dxt3_type6_default", "dxt", dxt3_rec, ["-mt1", "-d16m"],
      notes="nonzero 4-bit explicit alpha; expect detection type 6")
    for dm in ("00", "10", "20"):
        P("dxt3_type6_dm%s" % dm, "dxt", dxt3_rec,
          ["-mt1", "-d16m", "-dm" + dm])
    dxt1_rec = {"kind": "dxt", "width": 64, "height": 64, "dxt_kind": 1, "seed": 5}
    for dm in ("00", "10", "20", "34"):
        P("dxt1_dm%s" % dm, "dxt", dxt1_rec,
          ["-mt1", "-d16m", "-dm" + dm])
    dxt5_rec = {"kind": "dxt", "width": 64, "height": 64, "dxt_kind": 5, "seed": 9}
    for dm in ("30", "31", "32", "33", "34", "04", "14", "24"):
        P("dxt5_dm%s" % dm, "dxt", dxt5_rec,
          ["-mt1", "-d16m", "-dm" + dm])

    # Empty / 1-byte files under -ldmf0 and cm variants.
    P("empty_ldmf0", "empty_small", {"kind": "zeros", "size": 0},
      ["-mt1", "-d16m", "-ldmf0"])
    P("empty_ldmf0_cm0", "empty_small", {"kind": "zeros", "size": 0},
      ["-mt1", "-d16m", "-ldmf0", "-cm0"])
    P("one_byte_zero_ldmf0", "empty_small", {"kind": "zeros", "size": 1},
      ["-mt1", "-d16m", "-ldmf0"])
    P("one_byte_zero_ldmf0_cm0", "empty_small", {"kind": "zeros", "size": 1},
      ["-mt1", "-d16m", "-ldmf0", "-cm0"])
    P("one_byte_a5_ldmf0", "empty_small", {"kind": "bytes", "hex": "a5"},
      ["-mt1", "-d16m", "-ldmf0"])
    P("one_byte_a5_ldmf0_cm1", "empty_small", {"kind": "bytes", "hex": "a5"},
      ["-mt1", "-d16m", "-ldmf0", "-cm1"])
    P("one_byte_a5_mtt1", "empty_small", {"kind": "bytes", "hex": "a5"},
      ["-mt1", "-d16m", "-mtt1"])

    # cm0 / cm1 on content classes.
    P("cm0_mixed_1000", "cm", {"kind": "mixed", "size": 1000, "seed": 21},
      ["-mt1", "-d16m", "-cm0"])
    P("cm1_mixed_1000", "cm", {"kind": "mixed", "size": 1000, "seed": 21},
      ["-mt1", "-d16m", "-cm1"])
    P("cm0_raw8", "cm", raw_recipes[8], ["-mt1", "-d16m", "-cm0"])
    P("cm1_raw8", "cm", raw_recipes[8], ["-mt1", "-d16m", "-cm1"])
    P("cm0_dxt1", "cm", dxt1_rec, ["-mt1", "-d16m", "-cm0"])
    P("cm1_dxt1", "cm", dxt1_rec, ["-mt1", "-d16m", "-cm1"])

    # explicit -rt0
    P("rt0_mixed_2000", "rt", {"kind": "mixed", "size": 2000, "seed": 31},
      ["-mt1", "-d16m", "-rt0"])

    # -pc0..4 with dt1 and dt0 (plus DXT).
    pc_mixed = {"kind": "mixed", "size": 1000, "seed": 41}
    for p in range(5):
        P("pc%d_dt1" % p, "pc", pc_mixed,
          ["-mt1", "-d16m", "-dt1", "-pc%d" % p])
    for p in range(5):
        P("pc%d_dt0" % p, "pc", pc_mixed,
          ["-mt1", "-d16m", "-dt0", "-pc%d" % p],
          notes="dt0 type 0x3e literal-only path with position-context mask")
    P("pc0_dt1_dxt1", "pc", dxt1_rec, ["-mt1", "-d16m", "-dt1", "-pc0"])
    P("pc4_dt1_dxt1", "pc", dxt1_rec, ["-mt1", "-d16m", "-dt1", "-pc4"])

    # -gmXY values on raw 8/16/24/32.
    for bpp, rec in raw_recipes.items():
        for gm in ("00", "01", "10", "11", "20", "21"):
            P("gm%s_raw%d" % (gm, bpp), "gm", rec,
              ["-mt1", "-d16m", "-gm" + gm])


def parse_settings_local(data: bytes):
    if len(data) < 9:
        return {}
    w0, w1 = struct.unpack_from("<II", data, 0)
    b8 = data[8]
    return {
        "bm": w0 & 0xF, "bc": (w0 >> 4) & 0xF, "bll": (w0 >> 8) & 0xF,
        "blr": (w0 >> 12) & 0xF, "blo": (w0 >> 16) & 0xF,
        "pc": (w0 >> 20) & 7, "dmY": (w0 >> 23) & 7,
        "dmX": (w0 >> 26) & 7, "cm": (w0 >> 30) & 1,
        "mtt": (w0 >> 31) & 1, "rd": w1 & 0xFF, "lm": (w1 >> 8) & 7,
        "rt": (w1 >> 11) & 3, "dict": (w1 >> 13) & 0x7F,
        "mt": ((w1 >> 20) & 0xF) + 1, "blockcode": (w1 >> 24) & 0xFF,
        "ldmf": b8 & 1, "gm": (b8 >> 1) & 7, "hdr9": data[:9].hex(),
    }


def summarize_stream(data: bytes):
    """Best-effort framing summary (mtt0/mtt1) for probe reports."""
    s = parse_settings_local(data)
    out = {"settings": s}
    if len(data) < 9:
        return out
    pos = 9
    try:
        if s.get("mtt") == 0:
            S = s.get("mt", 1)
            blobs, hdrs = [], []
            for _ in range(S):
                blob_len = None
                if s.get("ldmf"):
                    blob_len = struct.unpack_from("<I", data, pos)[0]
                    pos += 4
                    blob = data[pos:pos + blob_len]
                    pos += blob_len
                    blobs.append({"N": blob_len, "head": blob.hex()[:64]})
                A, V = struct.unpack_from("<HI", data, pos)
                pos += 6
                pos += V
                hdrs.append({"A": A, "V": V})
            recs = []
            while pos + 4 <= len(data):
                L = struct.unpack_from("<I", data, pos)[0]
                pos += 4
                if L == 0:
                    break
                recs.append(L)
                if L > len(data) - pos:
                    break
                pos += L
            out.update({"streams": S, "blobs": blobs, "headers": hdrs,
                        "records": recs, "trailing": len(data) - pos})
        else:
            Ag = struct.unpack_from("<H", data, pos)[0] if pos + 2 <= len(data) else None
            pos = min(len(data), pos + 2)
            blocks = []
            while pos + 4 <= len(data):
                V = struct.unpack_from("<I", data, pos)[0]
                pos += 4
                if V == 0:
                    break
                pos += V
                if pos + 4 > len(data):
                    break
                L = struct.unpack_from("<I", data, pos)[0]
                pos += 4
                if L > len(data) - pos:
                    blocks.append({"V": V, "L": L, "truncated": True})
                    break
                blocks.append({"V": V, "L": L})
                pos += L
            out.update({"mtt1_global_A": Ag, "blocks": blocks,
                        "trailing": len(data) - pos})
    except (struct.error, IndexError) as e:
        out["summary_error"] = str(e)
    return out


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--oracle", default=str(DEFAULT_ORACLE))
    ap.add_argument("--refdec", default=str(DEFAULT_REFDEC))
    ap.add_argument("--decoder-cmd", default=None,
                    help="decoder template; tokens <in> and <out> are replaced "
                         "(default: python3 -I tools/ref/lolz_refdec.py <in> <out>)")
    ap.add_argument("--work-dir", default=str(DEFAULT_WORK_DIR))
    ap.add_argument("--only", default="", help="comma-separated group/id substrings")
    ap.add_argument("--pack-timeout", type=float, default=300.0)
    ap.add_argument("--decode-timeout", type=float, default=180.0)
    ap.add_argument("--emit-input", nargs=2, metavar=("ID", "PATH"),
                    help="materialize one probe input and exit")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args(argv)

    build_probes()
    by_id = {p["id"]: p for p in PROBES}
    if args.emit_input:
        pid, path = args.emit_input
        if pid not in by_id:
            ap.error("unknown probe id: %s" % pid)
        data = materialize(by_id[pid]["recipe"])
        Path(path).write_bytes(data)
        print("wrote %s (%d bytes, sha256 %s)" % (path, len(data), sha256(data)))
        return 0

    filters = [f.strip() for f in args.only.split(",") if f.strip()]
    selected = []
    for p in PROBES:
        if filters and not any(f in p["id"] or f == p["group"] for f in filters):
            continue
        selected.append(p)
    if not selected:
        ap.error("no probes selected")

    work_dir = Path(args.work_dir)
    probes_dir = work_dir / "probes"
    streams_dir = probes_dir / "streams"
    inputs_dir = probes_dir / "inputs"
    fails_dir = probes_dir / "fails"
    for d in (streams_dir, inputs_dir, fails_dir):
        d.mkdir(parents=True, exist_ok=True)
    oracle = Path(args.oracle)
    refdec = Path(args.refdec)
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

    results = []
    passed = failed = 0
    group_stats = {}
    t0 = time.time()
    for idx, probe in enumerate(selected):
        pid = probe["id"]
        data = materialize(probe["recipe"])
        res = {
            "id": pid, "group": probe["group"],
            "options": probe["options"], "recipe": probe["recipe"],
            "notes": probe.get("notes", ""),
            "input_size": len(data), "input_sha256": sha256(data),
            "input_saved": False, "stream_saved": False,
        }
        gs = group_stats.setdefault(probe["group"], {"total": 0, "pass": 0, "fail": 0})
        gs["total"] += 1
        if len(data) <= 32768:
            inp_saved = inputs_dir / (pid + ".bin")
            inp_saved.write_bytes(data)
            res["input_saved"] = str(inp_saved)
        fail_stream = None
        fail_got = None
        with tempfile.TemporaryDirectory(prefix="loly-wp14-probe-") as td:
            tdir = Path(td)
            (tdir / "input.bin").write_bytes(data)
            pack_cmd = [str(oracle), "pack", "input.bin", "stream.lolz"] + probe["options"]
            tp0 = time.time()
            try:
                pr = subprocess.run(pack_cmd, cwd=tdir, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT,
                                    timeout=args.pack_timeout)
            except subprocess.TimeoutExpired:
                pr = None
                res.update(status="fail", reason="pack timeout")
            res["pack_seconds"] = round(time.time() - tp0, 2)
            if pr is not None:
                res["pack_rc"] = pr.returncode
                stream_path = tdir / "stream.lolz"
                if pr.returncode != 0 or not stream_path.is_file():
                    res.update(status="fail",
                               reason="pack exited %d" % pr.returncode,
                               pack_output_tail=pr.stdout.decode("utf-8", "replace")[-400:])
                else:
                    stream = stream_path.read_bytes()
                    fail_stream = stream
                    res["stream_size"] = len(stream)
                    res["stream_sha256"] = sha256(stream)
                    res["framing"] = summarize_stream(stream)
                    saved_stream = streams_dir / (pid + ".lolz")
                    saved_stream.write_bytes(stream)
                    res["stream_saved"] = str(saved_stream)
                    td0 = time.time()
                    dec_cmd = build_dec_cmd(stream_path, tdir / "out.bin")
                    try:
                        dr = subprocess.run(
                            dec_cmd, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, timeout=args.decode_timeout)
                    except subprocess.TimeoutExpired:
                        dr = None
                        res.update(status="fail", reason="decode timeout")
                    res["decode_seconds"] = round(time.time() - td0, 2)
                    if dr is not None:
                        stderr = dr.stderr.decode("utf-8", "replace")
                        stdout = dr.stdout.decode("utf-8", "replace")
                        res["decode_rc"] = dr.returncode
                        if stdout:
                            res["decode_stdout"] = stdout[:500]
                        if stderr:
                            res["decode_stderr"] = stderr[:2000]
                        out_path = tdir / "out.bin"
                        if "Traceback (most recent call last)" in stderr:
                            res.update(status="fail", reason="uncaught traceback")
                        elif dr.returncode != 0:
                            res.update(status="fail",
                                       reason="decode exited %d: %s" % (
                                           dr.returncode, stderr.strip()[:300]))
                        elif not out_path.is_file():
                            res.update(status="fail", reason="decode rc=0 without output")
                        else:
                            got = out_path.read_bytes()
                            fail_got = got
                            if got == data:
                                res["status"] = "pass"
                            else:
                                res.update(status="fail",
                                           reason="output mismatch (got %d, want %d)"
                                           % (len(got), len(data)),
                                           got_size=len(got),
                                           got_sha256=sha256(got))
        if res.get("status") == "pass":
            passed += 1
            gs["pass"] += 1
            if not args.quiet:
                fr = res.get("framing", {})
                extra = ""
                if fr.get("blobs") is not None:
                    extra = "blobN=%s recs=%s" % (
                        [b["N"] for b in fr["blobs"]], fr.get("records"))
                elif fr.get("blocks") is not None:
                    extra = "blocks=%s" % ([b["L"] for b in fr["blocks"]],)
                print("[%3d/%d] PASS %-38s %-7s in=%-7d stream=%-7d %s" % (
                    idx + 1, len(selected), pid, probe["group"],
                    len(data), res.get("stream_size", 0), extra))
        else:
            failed += 1
            gs["fail"] += 1
            repro = []
            if res.get("input_saved"):
                repro.append("%s pack %s /tmp/repro.lolz %s" % (
                    oracle, res["input_saved"], " ".join(probe["options"])))
            else:
                repro.append("python3 -I %s --emit-input %s /tmp/%s.bin" % (
                    Path(__file__).resolve(), pid, pid))
                repro.append("%s pack /tmp/%s.bin /tmp/repro.lolz %s" % (
                    oracle, pid, " ".join(probe["options"])))
            if args.decoder_cmd is None:
                repro.append("python3 -I %s %s /tmp/repro.out" % (
                    refdec, res.get("stream_saved", "stream.lolz")))
            else:
                repro.append(" ".join(shlex.quote(t) for t in build_dec_cmd(
                    Path(res.get("stream_saved", "stream.lolz")),
                    Path("/tmp/repro.out"))))
            res["repro"] = repro
            fdir = fails_dir / pid
            fdir.mkdir(parents=True, exist_ok=True)
            if fail_stream is not None:
                (fdir / "stream.lolz").write_bytes(fail_stream)
            if fail_got is not None and len(fail_got) <= 65536:
                (fdir / "got.bin").write_bytes(fail_got)
            if len(data) <= 32768:
                (fdir / "input.bin").write_bytes(data)
            (fdir / "meta.json").write_text(json.dumps(res, indent=2) + "\n")
            res["fail_dir"] = str(fdir)
            print("[%3d/%d] FAIL %-38s %-7s %s" % (
                idx + 1, len(selected), pid, probe["group"], res.get("reason")))
            for cmd in repro:
                print("    repro: %s" % cmd)
        results.append(res)

    elapsed = time.time() - t0
    report = {
        "tool": "tests/extra/feature_probes.py",
        "oracle": str(oracle),
        "refdec": str(refdec),
        "decoder_template": decoder_template,
        "selected_count": len(selected),
        "passed": passed,
        "failed": failed,
        "elapsed_seconds": round(elapsed, 2),
        "group_stats": group_stats,
        "results": results,
    }
    report_path = probes_dir / "probe_report.json"
    report_path.write_text(json.dumps(report, indent=2) + "\n")
    print("SUMMARY probes=%d pass=%d fail=%d elapsed=%.1fs report=%s" % (
        len(selected), passed, failed, elapsed, report_path))
    if failed:
        print("FAILED PROBES: %s" % ", ".join(
            r["id"] for r in results if r.get("status") != "pass"))
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
