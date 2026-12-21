#!/usr/bin/env python3
"""Deterministic differential-test corpus generator for lolz v22c4b.

This script defines:
  * deterministic synthetic inputs (contents and sizes),
  * oracle-packed fixtures (original lolz v22c4b packer under Wine),
  * deterministic derived fixtures (trailing bytes, missing terminator,
    truncations and header/field corruptions following docs/re/stream-format.md),
  * manifest.json / manifest.tsv metadata (hashes, options, features).

It never modifies the reference binaries.  Oracle packing is always done with
explicit options (never relying on oracle.sh's default when options are given).

Typical use:
  tests/gen_corpus.py --build-core         # (re)build committed fixtures
  tests/gen_corpus.py --build-large        # (re)build transient large fixtures
  tests/gen_corpus.py --emit-input ID PATH # materialize one deterministic input
  tests/gen_corpus.py --verify-manifest    # check hashes / derived fixtures

Large fixtures live under the transient work directory
(default /mnt/IA_LAB/agentes/loly/work/wp10/corpus, override --work-dir or
$LOLY_TEST_WORK); only their metadata lives in the committed manifest.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
DEFAULT_ORACLE = REPO_ROOT / "tools" / "oracle" / "oracle.sh"
DEFAULT_FIXTURES_DIR = SCRIPT_DIR / "fixtures"
DEFAULT_WORK_DIR = Path(
    os.environ.get("LOLY_TEST_WORK", "/mnt/IA_LAB/agentes/loly/work/wp10/corpus")
)

DEFAULT_OPTIONS = ["-mt1", "-d16m"]
MANIFEST_VERSION = 1

# ---------------------------------------------------------------------------
# Hashing / deterministic primitives
# ---------------------------------------------------------------------------


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def prng_bytes(label: str, n: int) -> bytes:
    """Deterministic pseudo-random bytes (SHAKE-256, stable across hosts)."""
    if n <= 0:
        return b""
    return hashlib.shake_256(label.encode("utf-8")).digest(n)


# ---------------------------------------------------------------------------
# Deterministic content generators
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
    tag = b"LOLYREC_STRUCT01"
    assert len(tag) == 16
    i = 0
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


def gen_exe(n: int) -> bytes:
    """Synthetic PE/EXE-like bytes (DOS/PE headers + x86-like call/ret code)."""
    hdr = bytearray(0x200)
    hdr[0:2] = b"MZ"
    struct.pack_into("<I", hdr, 0x3C, 0x80)
    hdr[0x80:0x84] = b"PE\x00\x00"
    struct.pack_into("<HHIIIHH", hdr, 0x84, 0x8664, 1, 0, 0, 0, 0xF0, 0x2022)
    struct.pack_into("<H", hdr, 0x98, 0x20B)
    struct.pack_into("<I", hdr, 0xA8, 0x1000)
    hdr[0x160:0x188] = b"kernel32.dll\x00GetProcAddress\x00LoadLibraryA\x00"
    if n <= len(hdr):
        return bytes(hdr[:n])
    out = bytearray(hdr)
    i = 0
    while len(out) < n:
        rel = (i * 73 + 17) & 0xFFFFFFFF
        out += (
            b"\x48\x89\xe5\x48\x83\xec\x20\xe8"
            + struct.pack("<I", rel)
            + b"\x48\x83\xc4\x20\xc3"
        )
        i += 1
    return bytes(out[:n])


def gen_elf(n: int) -> bytes:
    """Synthetic ELF64/X86-64-like bytes."""
    hdr = bytearray(0x200)
    hdr[0:8] = b"\x7fELF\x02\x01\x01\x00"
    struct.pack_into("<HHI", hdr, 16, 2, 0x3E, 1)
    struct.pack_into("<Q", hdr, 24, 0x400000)  # e_entry
    struct.pack_into("<Q", hdr, 32, 0x40)  # e_phoff
    struct.pack_into("<HHH", hdr, 52, 0x40, 0x38, 0)
    hdr[0x120:0x140] = b"loly synthetic elf64\x00"
    if n <= len(hdr):
        return bytes(hdr[:n])
    out = bytearray(hdr)
    i = 0
    while len(out) < n:
        rel = (i * 91 + 5) & 0xFFFFFFFF
        out += (
            b"\x55\x48\x89\xe5\xe8"
            + struct.pack("<I", rel)
            + b"\x90\x5d\xc3\x0f\x1f\x44\x00\x00"
        )
        i += 1
    return bytes(out[:n])


def gen_mixed(n: int) -> bytes:
    """Concatenate deterministic sections (zeros/text/structured/random/etc)."""
    if n <= 0:
        return b""
    proportions = [
        ("zeros", 25),
        ("text", 20),
        ("structured", 20),
        ("random", 15),
        ("onebyte", 10),
        ("exe", 10),
    ]
    sizes = [(name, (n * p) // 100) for name, p in proportions]
    used = sum(sz for _, sz in sizes)
    # Assign any floor rounding remainder to the zeros section.
    sizes[0] = (sizes[0][0], sizes[0][1] + (n - used))
    pieces = []
    for name, sz in sizes:
        if sz <= 0:
            continue
        if name == "zeros":
            pieces.append(b"\x00" * sz)
        elif name == "text":
            pieces.append(gen_text(sz, seed=41))
        elif name == "structured":
            pieces.append(gen_structured(sz, seed=43))
        elif name == "random":
            pieces.append(prng_bytes("loly-corpus-v1:mixed:random", sz))
        elif name == "onebyte":
            pieces.append(bytes([0x5A]) * sz)
        elif name == "exe":
            pieces.append(gen_exe(sz))
    data = b"".join(pieces)
    assert len(data) == n
    return data


def gen_raw8(width: int, height: int) -> bytes:
    buf = bytearray(width * height)
    k = 0
    for y in range(height):
        for x in range(width):
            buf[k] = (x * 2 + y // 2 + (x * y) % 17) & 0xFF
            k += 1
    return bytes(buf)


def gen_raw16(width: int, height: int) -> bytes:
    buf = bytearray()
    for y in range(height):
        for x in range(width):
            v = ((x // 2) << 8) | ((y * 2 + x) & 0xFF)
            buf += struct.pack("<H", v)
    return bytes(buf)


def gen_raw24(width: int, height: int) -> bytes:
    buf = bytearray()
    for y in range(height):
        for x in range(width):
            buf += bytes([(x * 2) & 255, (y * 2) & 255, (x + y) & 255])
    return bytes(buf)


def gen_raw32(width: int, height: int) -> bytes:
    buf = bytearray()
    for y in range(height):
        for x in range(width):
            buf += bytes([(x * 2) & 255, (y * 2) & 255, (x + y) & 255, 255])
    return bytes(buf)


# --- synthetic DXT1 / DXT5 (real block structure, encoded from smooth images) ---


def _rgb565(r: int, g: int, b: int) -> int:
    return ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3)


def _from565(c: int):
    return (
        ((c >> 11) & 31) * 255 // 31,
        ((c >> 5) & 63) * 255 // 63,
        (c & 31) * 255 // 31,
    )


def _encode_dxt1(img, w: int, h: int) -> bytes:
    assert w % 4 == 0 and h % 4 == 0
    out = bytearray()
    for by in range(0, h, 4):
        for bx in range(0, w, 4):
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
                (
                    (2 * p0[0] + p1[0]) // 3,
                    (2 * p0[1] + p1[1]) // 3,
                    (2 * p0[2] + p1[2]) // 3,
                ),
                (
                    (p0[0] + 2 * p1[0]) // 3,
                    (p0[1] + 2 * p1[1]) // 3,
                    (p0[2] + 2 * p1[2]) // 3,
                ),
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
            out += struct.pack("<HHI", c0, c1, bits)
    return bytes(out)


def _encode_dxt5(img, alpha, w: int, h: int) -> bytes:
    assert w % 4 == 0 and h % 4 == 0
    out = bytearray()
    for by in range(0, h, 4):
        for bx in range(0, w, 4):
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
                (
                    (2 * p0[0] + p1[0]) // 3,
                    (2 * p0[1] + p1[1]) // 3,
                    (2 * p0[2] + p1[2]) // 3,
                ),
                (
                    (p0[0] + 2 * p1[0]) // 3,
                    (p0[1] + 2 * p1[1]) // 3,
                    (p0[2] + 2 * p1[2]) // 3,
                ),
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
            ap = [alpha[(by + y) * w + (bx + x)] for y in range(4) for x in range(4)]
            a0 = max(ap)
            a1 = min(ap)
            if a0 == a1 and a0 > 0:
                a1 = a0 - 1
            if a0 > a1:
                vals = [a0, a1] + [
                    ((7 - i) * a0 + i * a1) // 7 for i in range(1, 7)
                ]
            else:
                vals = [a0, a1] + [
                    ((5 - i) * a0 + i * a1) // 5 for i in range(1, 5)
                ] + [0, 255]
            abits = 0
            for i, a in enumerate(ap):
                best = min(range(8), key=lambda j: abs(a - vals[j]))
                abits |= best << (3 * i)
            ahdr = bytes([a0, a1]) + abits.to_bytes(6, "little")
            out += ahdr + struct.pack("<HHI", c0, c1, bits)
    return bytes(out)


def gen_dxt1(width: int = 256, height: int = 256) -> bytes:
    img = [
        ((x * 2) & 255, (y * 2) & 255, (x + y) & 255)
        for y in range(height)
        for x in range(width)
    ]
    return _encode_dxt1(img, width, height)


def gen_dxt5(width: int = 128, height: int = 128) -> bytes:
    img = [
        ((x * 2) & 255, (y * 2) & 255, (x + y) & 255)
        for y in range(height)
        for x in range(width)
    ]
    alpha = [(x * 2) & 255 for y in range(height) for x in range(width)]
    return _encode_dxt5(img, alpha, width, height)


def _dds_header(w: int, h: int, payload_size: int, fourcc: bytes = b"DXT1") -> bytes:
    hdr = bytearray(128)
    hdr[0:4] = b"DDS "
    struct.pack_into("<I", hdr, 4, 124)
    struct.pack_into("<I", hdr, 8, 0x0002100F)
    struct.pack_into("<I", hdr, 12, h)
    struct.pack_into("<I", hdr, 16, w)
    struct.pack_into("<I", hdr, 20, payload_size)
    struct.pack_into("<I", hdr, 28, 1)
    hdr[84:88] = fourcc
    struct.pack_into("<I", hdr, 108, 0x1000)
    return bytes(hdr)


def gen_dds_dxt1(width: int = 128, height: int = 128) -> bytes:
    body = gen_dxt1(width, height)
    return _dds_header(width, height, len(body), b"DXT1") + body


def gen_ldmf_long(prefix_size: int = 1 << 20, zeros_size: int = 19 << 20) -> bytes:
    r = prng_bytes("loly-corpus-v1:ldmf_long:prefix", prefix_size)
    return r + b"\x00" * zeros_size + r


_CONTENT_FUNCS = {
    "raw8": lambda p: gen_raw8(p["width"], p["height"]),
    "raw16": lambda p: gen_raw16(p["width"], p["height"]),
    "raw24": lambda p: gen_raw24(p["width"], p["height"]),
    "raw32": lambda p: gen_raw32(p["width"], p["height"]),
    "dxt1": lambda p: gen_dxt1(p.get("width", 256), p.get("height", 256)),
    "dxt5": lambda p: gen_dxt5(p.get("width", 128), p.get("height", 128)),
    "dds_dxt1": lambda p: gen_dds_dxt1(p.get("width", 128), p.get("height", 128)),
    "ldmf_long": lambda p: gen_ldmf_long(
        p.get("prefix_size", 1 << 20), p.get("zeros_size", 19 << 20)
    ),
}


def gen_content(spec: dict) -> bytes:
    content = spec["content"]
    n = spec["size"]
    params = spec.get("params", {})
    if content == "zeros":
        data = b"\x00" * n
    elif content == "onebyte":
        data = bytes([params.get("byte", 0xAA)]) * n
    elif content == "text":
        data = gen_text(n, seed=params.get("seed", 1))
    elif content == "random":
        data = prng_bytes("loly-corpus-v1:" + params.get("label", "random"), n)
    elif content == "structured":
        data = gen_structured(n, seed=params.get("seed", 1))
    elif content == "exe":
        data = gen_exe(n)
    elif content == "elf":
        data = gen_elf(n)
    elif content == "mixed":
        data = gen_mixed(n)
    elif content in _CONTENT_FUNCS:
        data = _CONTENT_FUNCS[content](params)
    else:
        raise ValueError("unknown content type: %r" % content)
    if len(data) != n:
        raise ValueError(
            "content %s generated %d bytes, spec says %d" % (content, len(data), n)
        )
    return data


# ---------------------------------------------------------------------------
# Input specs (tier core = committed; tier large = generated in work dir)
# ---------------------------------------------------------------------------

INPUT_SPECS = []


def I(iid, tier, content, size, params=None, notes=""):
    INPUT_SPECS.append(
        {
            "id": iid,
            "tier": tier,
            "content": content,
            "size": size,
            "params": params or {},
            "notes": notes,
        }
    )


# --- size sweep (zeros; 0-byte input included for documentation) ---
I("zero_0", "core", "zeros", 0,
  notes="0-byte input: default ldmf1 packer crash (exit 5), but -ldmf0 and -mtt1 pack valid 0-byte-output streams")
I("zero_1", "core", "zeros", 1)
I("zero_2", "core", "zeros", 2)
I("zero_15", "core", "zeros", 15)
I("zero_16", "core", "zeros", 16)
I("zero_63", "core", "zeros", 63)
I("zero_64", "core", "zeros", 64)
I("zero_100", "core", "zeros", 100)
I("zero_4k", "core", "zeros", 4096)
I("zero_16k", "core", "zeros", 16384)
I("zero_64k", "core", "zeros", 65536)

# --- content types ---
I("onebyte_16k", "core", "onebyte", 16384, {"byte": 0xA5})
I("text_16k", "core", "text", 16384, {"seed": 3})
I("text_64k", "core", "text", 65536, {"seed": 5})
I("random_16k", "core", "random", 16384, {"label": "random16k"})
I("random_64k", "core", "random", 65536, {"label": "random64k"})
I("structured_16k", "core", "structured", 16384, {"seed": 7})
I("structured_64k", "core", "structured", 65536, {"seed": 9})
I("exe_16k", "core", "exe", 16384)
I("elf_16k", "core", "elf", 16384)
I("mixed_64k", "core", "mixed", 65536)
I("raw8_32k", "core", "raw8", 32768, {"width": 64, "height": 512})
I("raw16_32k", "core", "raw16", 32768, {"width": 128, "height": 128})
I("raw24_48k", "core", "raw24", 49152, {"width": 128, "height": 128})
I("raw32_64k", "core", "raw32", 65536, {"width": 128, "height": 128})
I("dxt1_32k", "core", "dxt1", 32768, {"width": 256, "height": 256})
I("dxt5_16k", "core", "dxt5", 16384, {"width": 128, "height": 128})
I("dds_dxt1_8320", "core", "dds_dxt1", 8320, {"width": 128, "height": 128})

# --- large transient inputs ---
I("big_2m1_zeros", "large", "zeros", 2097153)
I("big_6m_mixed", "large", "mixed", 6291456)
I("big_16m1_zeros", "large", "zeros", 16777217)
I("big_ldmf_long", "large", "ldmf_long", 22020096,
  {"prefix_size": 1 << 20, "zeros_size": 19 << 20},
  notes="1 MiB random + 19 MiB zeros + same 1 MiB random at 20 MiB distance; ldmf active with -d16m")


# ---------------------------------------------------------------------------
# Fixture specs
# ---------------------------------------------------------------------------

FIXTURE_SPECS = []


def F(fid, input_id, options, tier="core", features=(), notes="", quick=False,
      expect="exact"):
    FIXTURE_SPECS.append(
        {
            "id": fid,
            "tier": tier,
            "input": input_id,
            "options": list(options),
            "source": "oracle",
            "expect": expect,
            "kind": "valid",
            "features": list(features),
            "notes": notes,
            "quick": quick,
        }
    )


def S8(anchor, offset, value):
    return {"op": "set_u8", "anchor": anchor, "offset": offset, "value": value}


def S32(anchor, offset, value):
    return {"op": "set_u32le", "anchor": anchor, "offset": offset, "value": value}


def X8(anchor, offset, mask):
    return {"op": "xor_u8", "anchor": anchor, "offset": offset, "mask": mask}


def TRUNC(anchor, offset):
    return {"op": "truncate_at", "anchor": anchor, "offset": offset}


def TAIL(n):
    return {"op": "remove_tail", "n": n}


def APPEND(hexstr):
    return {"op": "append", "hex": hexstr}


def M(fid, base, ops, expect="fail", features=(), notes="", quick=False):
    FIXTURE_SPECS.append(
        {
            "id": fid,
            "tier": "core",
            "base": base,
            "mutation": list(ops),
            "source": "mutation",
            "expect": expect,
            "kind": "edge" if expect == "exact" else "malformed",
            "features": list(features),
            "notes": notes,
            "quick": quick,
        }
    )


def ML(fid, base, ops, expect="fail", features=(), notes="", quick=False):
    FIXTURE_SPECS.append(
        {
            "id": fid,
            "tier": "large",
            "base": base,
            "mutation": list(ops),
            "source": "mutation",
            "expect": expect,
            "kind": "edge" if expect == "exact" else "malformed",
            "features": list(features),
            "notes": notes,
            "quick": False,
        }
    )


# ----- core valid fixtures: size sweep -----
F("core_sz_0_zero_ldmf0", "zero_0", ["-mt1", "-d16m", "-ldmf0"],
  features=["size:0", "empty-input", "option:-ldmf0", "no-ldmf-blob"],
  notes="0-byte input with -ldmf0 packs to 23 bytes; oracle decodes to 0-byte output; default ldmf1 (-mt1 -d16m) crashes the packer",
  quick=True)
F("core_sz_0_zero_mtt1", "zero_0", ["-mt1", "-d16m", "-mtt1"],
  features=["size:0", "empty-input", "option:-mtt1", "framing:mtt1", "no-ldmf-blob"],
  notes="0-byte input with -mtt1 (ldmf forced off) packs to 15 bytes; oracle decodes to 0-byte output",
  quick=True)
F("core_sz_0_zero_mt2_ldmf0", "zero_0", ["-mt2", "-d16m", "-ldmf0"],
  features=["size:0", "empty-input", "option:-ldmf0", "multi-stream"],
  notes="0-byte input, 2 streams, -ldmf0: 33-byte stream with two stream headers; oracle decodes to 0-byte output")
F("core_sz_1_zero", "zero_1", DEFAULT_OPTIONS, features=["size-sweep", "ldmf1"],
  notes="smallest non-empty input; header size class n<=63", quick=True)
F("core_sz_2_zero", "zero_2", DEFAULT_OPTIONS, features=["size-sweep", "ldmf1"])
F("core_sz_15_zero", "zero_15", DEFAULT_OPTIONS, features=["size-sweep", "ldmf1"])
F("core_sz_16_zero", "zero_16", DEFAULT_OPTIONS, features=["size-sweep", "ldmf1"])
F("core_sz_63_zero", "zero_63", DEFAULT_OPTIONS, features=["size-sweep", "ldmf1"])
F("core_sz_64_zero", "zero_64", DEFAULT_OPTIONS, features=["size-sweep", "ldmf1"],
  notes="size class 64..16383 boundary; matches WP3 z64_default sample",
  quick=True)
F("core_sz_100_zero", "zero_100", DEFAULT_OPTIONS, features=["size-sweep", "ldmf1"])
F("core_sz_4k_zero", "zero_4k", DEFAULT_OPTIONS, features=["size-sweep", "ldmf1"])
F("core_sz_16k_zero", "zero_16k", DEFAULT_OPTIONS, features=["size-sweep", "ldmf1"],
  notes="size class >=16384 boundary", quick=True)
F("core_sz_64k_zero", "zero_64k", DEFAULT_OPTIONS, features=["size-sweep", "ldmf1"])

# ----- core valid fixtures: content types (default options) -----
F("core_content_onebyte_16k", "onebyte_16k", DEFAULT_OPTIONS,
  features=["content:onebyte", "ldmf1"])
F("core_content_text_16k", "text_16k", DEFAULT_OPTIONS,
  features=["content:text", "ldmf1"])
F("core_content_text_64k", "text_64k", DEFAULT_OPTIONS,
  features=["content:text", "ldmf1"], quick=True)
F("core_content_random_16k", "random_16k", DEFAULT_OPTIONS,
  features=["content:random", "raw-stored-path", "ldmf1"])
F("core_content_random_64k", "random_64k", DEFAULT_OPTIONS,
  features=["content:random", "raw-stored-path", "ldmf1"], quick=True)
F("core_content_structured_16k", "structured_16k", DEFAULT_OPTIONS,
  features=["content:structured", "ldmf1"])
F("core_content_structured_64k", "structured_64k", DEFAULT_OPTIONS,
  features=["content:structured", "ldmf1"], quick=True)
F("core_content_exe_16k", "exe_16k", DEFAULT_OPTIONS,
  features=["content:exe-like", "ldmf1"], quick=True)
F("core_content_elf_16k", "elf_16k", DEFAULT_OPTIONS,
  features=["content:elf-like", "ldmf1"])
F("core_content_mixed_64k", "mixed_64k", DEFAULT_OPTIONS,
  features=["content:mixed", "multi-chunk", "ldmf1"],
  notes="zeros/text/structured/random/onebyte/exe sections; multi-chunk detection",
  quick=True)
F("core_content_raw8_32k", "raw8_32k", DEFAULT_OPTIONS,
  features=["content:raw8", "detection:type1-raw8", "ldmf1"],
  notes="expected chunks type 1 (raw 8-bit) with width hint segments")
F("core_content_raw16_32k", "raw16_32k", DEFAULT_OPTIONS,
  features=["content:raw16", "detection:type2-raw16", "ldmf1"],
  notes="expected chunk type 2 (raw 16-bit)", quick=True)
F("core_content_raw24_48k", "raw24_48k", DEFAULT_OPTIONS,
  features=["content:raw24", "detection:type3-raw24", "ldmf1"],
  notes="expected chunk type 3 (raw 24-bit)")
F("core_content_raw32_64k", "raw32_64k", DEFAULT_OPTIONS,
  features=["content:raw32", "detection:type4-raw32", "ldmf1"],
  notes="expected chunk type 4 (raw 32-bit)")
F("core_content_dxt1_32k", "dxt1_32k", DEFAULT_OPTIONS,
  features=["content:dxt1", "detection:type5-dxt1", "ldmf1"],
  notes="synthetic 256x256 DXT1 blocks encoded from smooth image; expected chunk type 5",
  quick=True)
F("core_content_dxt5_16k", "dxt5_16k", DEFAULT_OPTIONS,
  features=["content:dxt5", "detection:type7-dxt5", "aux-width-hint", "ldmf1"],
  notes="synthetic 128x128 DXT5 blocks; expected chunk type 7 with width hint",
  quick=True)
F("core_content_dds_dxt1_8320", "dds_dxt1_8320", DEFAULT_OPTIONS,
  features=["content:dds-dxt1", "detection:type5-dxt1", "ldmf1"],
  notes="128-byte DDS-like header + 128x128 DXT1 body; chunk type 5 includes header")

# ----- core valid fixtures: options matrix -----
F("opt_mixed64k_ldmf0", "mixed_64k", ["-mt1", "-d16m", "-ldmf0"],
  features=["option:-ldmf0", "no-ldmf-blob", "multi-chunk"])
F("opt_mixed64k_ldmf1", "mixed_64k", ["-mt1", "-d16m", "-ldmf1"],
  features=["option:-ldmf1", "ldmf-blob", "multi-chunk"])
F("opt_mixed64k_mtt1", "mixed_64k", ["-mt1", "-d16m", "-mtt1"],
  features=["option:-mtt1", "framing:mtt1", "no-ldmf-blob"], quick=True,
  notes="independent-block mode1 framing; ldmf forced off")
F("opt_mixed64k_mt2_mtt0_mtb2m", "mixed_64k",
  ["-mt2", "-mtt0", "-mtb2m", "-d16m"],
  features=["option:-mt2", "option:-mtt0", "option:-mtb2m", "multi-stream", "round-robin-records"])
F("opt_mixed64k_mt4", "mixed_64k", ["-mt4", "-d16m"],
  features=["option:-mt4", "multi-stream", "thread-count-encoding"])
F("opt_mixed64k_mt8", "mixed_64k", ["-mt8", "-d16m"],
  features=["option:-mt8", "multi-stream", "thread-count-encoding"])
F("opt_mixed64k_dt0", "mixed_64k", ["-mt1", "-d16m", "-dt0"],
  features=["option:-dt0", "detection-off", "chunk-type:0x3e"], quick=True)
F("opt_mixed64k_cm0", "mixed_64k", ["-mt1", "-d16m", "-cm0"],
  features=["option:-cm0", "model-variant:cm0"], quick=True)
F("opt_mixed64k_cm1", "mixed_64k", ["-mt1", "-d16m", "-cm1"],
  features=["option:-cm1", "model-variant:cm1"])
F("opt_mixed64k_ldl5", "mixed_64k", ["-mt1", "-d16m", "-ldl5"],
  features=["option:-ldl", "ldmf-blob"])
F("opt_mixed64k_lde2", "mixed_64k", ["-mt1", "-d16m", "-lde2"],
  features=["option:-lde", "ldmf-blob"])
F("opt_mixed64k_ldc9", "mixed_64k", ["-mt1", "-d16m", "-ldc9"],
  features=["option:-ldc", "ldmf-blob"])
F("opt_mixed64k_lm1", "mixed_64k", ["-mt1", "-d16m", "-lm1"],
  features=["option:-lm", "model-variant:lm1"],
  expect="safe",
  notes="literal model lm=1; original decoder page-faults (Wine rc=5); safe accepts clean rejection or exact decode")
F("opt_mixed64k_lm4", "mixed_64k", ["-mt1", "-d16m", "-lm4"],
  features=["option:-lm", "model-variant:lm4"],
  expect="safe",
  notes="literal model lm=4; original decoder page-faults (Wine rc=5); safe accepts clean rejection or exact decode")
F("opt_mixed64k_pc4", "mixed_64k", ["-mt1", "-d16m", "-pc4"],
  features=["option:-pc", "header:pc"])
F("opt_mixed64k_dt0_pc0", "mixed_64k", ["-mt1", "-d16m", "-dt0", "-pc0"],
  features=["option:-dt0", "option:-pc0", "detection-off", "model-variant:pc0"])
F("opt_mixed64k_bmodels", "mixed_64k",
  ["-mt1", "-d16m", "-bc0", "-bm1", "-blo2", "-bll3", "-blr1"],
  features=["option:-bc", "option:-bm", "option:-blo", "option:-bll", "option:-blr",
            "model-context-shifts"])
F("opt_zero64k_cm0", "zero_64k", ["-mt1", "-d16m", "-cm0"],
  features=["option:-cm0", "model-variant:cm0", "zeros"])
F("opt_text64k_rt1", "text_64k", ["-mt1", "-d16m", "-rt1"],
  features=["option:-rt1", "header:rt"],
  expect="safe",
  notes="rolz mode rt=1; original decoder page-faults on text_64k (a mixed_64k probe hung); safe accepts clean rejection or exact decode")
F("opt_text64k_parser", "text_64k",
  ["-mt1", "-d16m", "-tt2", "-mc32", "-oh10", "-os8"],
  features=["option:-tt", "option:-mc", "option:-oh", "option:-os", "parser-params"])
F("opt_structured64k_ac1_x2_fbb", "structured_64k",
  ["-mt1", "-d16m", "-ac1", "-x2", "-fbb256"],
  features=["option:-ac", "option:-x", "option:-fbb", "encoder-only-params"])
F("opt_dxt1_32k_dm04", "dxt1_32k", ["-mt1", "-d16m", "-dm04"],
  features=["option:-dmXY", "header:dmX=0,dmY=4", "detection:type5-dxt1"])
F("opt_dxt1_32k_dm23", "dxt1_32k", ["-mt1", "-d16m", "-dm23"],
  features=["option:-dmXY", "header:dmX=2,dmY=3", "detection:type5-dxt1"])
F("opt_dxt1_32k_dt0", "dxt1_32k", ["-mt1", "-d16m", "-dt0"],
  features=["option:-dt0", "detection-off", "dxt-data-without-detect"])
F("opt_dxt1_32k_dt1", "dxt1_32k", ["-mt1", "-d16m", "-dt1"],
  features=["option:-dt1", "detection-on", "detection:type5-dxt1"])
F("opt_dxt5_16k_dm32", "dxt5_16k", ["-mt1", "-d16m", "-dm32"],
  features=["option:-dmXY", "header:dmX=3,dmY=2", "detection:type7-dxt5"])
F("opt_raw16_32k_dt0", "raw16_32k", ["-mt1", "-d16m", "-dt0"],
  features=["option:-dt0", "detection-off", "chunk-type:0x3e"], quick=True)
F("opt_raw16_32k_dt1", "raw16_32k", ["-mt1", "-d16m", "-dt1"],
  features=["option:-dt1", "detection-on", "detection:type2-raw16"])
F("opt_raw16_32k_gm01", "raw16_32k", ["-mt1", "-d16m", "-gm01"],
  features=["option:-gmXY", "header:gm=01", "detection:type2-raw16"])
F("opt_raw16_32k_gm21", "raw16_32k", ["-mt1", "-d16m", "-gm21"],
  features=["option:-gmXY", "header:gm=21", "detection:type2-raw16"])
F("opt_raw8_32k_gm10", "raw8_32k", ["-mt1", "-d16m", "-gm10"],
  features=["option:-gmXY", "header:gm=10", "detection:type1-raw8"])
F("opt_raw24_48k_gm11", "raw24_48k", ["-mt1", "-d16m", "-gm11"],
  features=["option:-gmXY", "header:gm=11", "detection:type3-raw24"])
F("opt_raw32_64k_gm20", "raw32_64k", ["-mt1", "-d16m", "-gm20"],
  features=["option:-gmXY", "header:gm=20", "detection:type4-raw32"])
F("opt_random64k_mtt1", "random_64k", ["-mt1", "-d16m", "-mtt1"],
  features=["option:-mtt1", "framing:mtt1", "raw-stored-path"])

# ----- core derived fixtures (edge tolerances + malformed) -----
# Edge cases from WP3: trailing bytes ignored; 1-3 missing terminator bytes tolerated.
M("edge_z64_append_1_zero", "core_sz_64_zero", [APPEND("00")], expect="exact",
  features=["trailing-bytes", "tolerated-by-original"], quick=False,
  notes="WP3: append 1 zero byte after terminator; decoder ignores it")
M("edge_z64_append_4_abcd", "core_sz_64_zero", [APPEND("41424344")], expect="exact",
  features=["trailing-bytes", "tolerated-by-original"], quick=True,
  notes="WP3: append 'ABCD' after terminator; output identical")
M("edge_z64_append_ff", "core_sz_64_zero", [APPEND("ff")], expect="exact",
  features=["trailing-bytes", "tolerated-by-original"],
  notes="WP3: append 0xff after terminator; output identical")
M("edge_z64_term_missing1", "core_sz_64_zero", [TAIL(1)], expect="exact",
  features=["missing-terminator-bytes", "tolerated-by-original"],
  notes="WP3: remove 1 of 4 terminator zero bytes; decoder still succeeds")
M("edge_z64_term_missing2", "core_sz_64_zero", [TAIL(2)], expect="exact",
  features=["missing-terminator-bytes", "tolerated-by-original"], quick=True)
M("edge_z64_term_missing3", "core_sz_64_zero", [TAIL(3)], expect="exact",
  features=["missing-terminator-bytes", "tolerated-by-original"])

# Truncations of the 47-byte zero64 default stream (layout: 9 settings, N+blob to 20,
# A u16 at 20, V u32 at 22, H at 26..33, L at 33..37, data 37..43, term 43..47).
for _n in (0, 1, 4, 9, 12, 20, 26, 33, 36, 40, 42):
    M("mal_z64_trunc%d" % _n, "core_sz_64_zero", [TRUNC("file_start", _n)],
      expect="fail", features=["truncation", "malformed"],
      notes="truncated zero64 stream at %d bytes; candidate must error cleanly" % _n,
      quick=(_n in (20, 36, 42)))
M("mal_z64_term1", "core_sz_64_zero", [S32("terminator", 0, 1)],
  expect="fail", features=["footer", "malformed"],
  notes="terminator u32 changed 0 -> 1 (original hangs looking for another record); candidate must error",
  quick=True)
M("mal_z64_termff", "core_sz_64_zero", [S32("terminator", 0, 0xFFFFFFFF)],
  expect="fail", features=["footer", "malformed"],
  notes="terminator u32 changed to 0xffffffff; candidate must error cleanly")
M("mal_z64_A0", "core_sz_64_zero", [S8("A", 0, 0)],
  expect="fail", features=["field-corruption", "malformed"],
  notes="common header A (u16) low byte -> 0; WP3 original page-faults",
  quick=True)
M("mal_z64_dcode0", "core_sz_64_zero", [S8("settings", 5, 0)],
  expect="fail", features=["field-corruption", "malformed"],
  notes="settings byte5 0x20 -> 0 (dcode field 1 -> 0); WP3 original crashes")
M("mal_z64_mt2", "core_sz_64_zero", [S8("settings", 6, 0x10)],
  expect="fail", features=["field-corruption", "thread-count", "malformed"],
  notes="settings byte6 mt-1 nibble 0 -> 1 (declares 2 streams on 1-stream payload); WP3 crash")
M("mal_z64_ldmf_off", "core_sz_64_zero", [S8("settings", 8, 0)],
  expect="fail", features=["field-corruption", "ldmf-flag", "malformed"],
  notes="byte8 bit0 1 -> 0 while ldmf blob bytes remain; WP3 original times out")
M("mal_z64_V0", "core_sz_64_zero", [S32("V", 0, 0)],
  expect="fail", features=["field-corruption", "H-length", "malformed"],
  notes="H length V -> 0; H stream empty/missing rANS state; original crashes")
M("mal_z64_V1", "core_sz_64_zero", [S32("V", 0, 1)],
  expect="fail", features=["field-corruption", "H-length", "malformed"],
  notes="H length V -> 1 (< 4-byte initial rANS state); candidate must error")
M("mal_z64_V100", "core_sz_64_zero", [S32("V", 0, 100)],
  expect="fail", features=["field-corruption", "H-length", "malformed"],
  notes="H length V -> 100 (extends past end of stream); candidate must error")
M("mal_z64_Hfirst_xor", "core_sz_64_zero", [X8("H_start", 0, 1)],
  expect="safe", features=["bitstream-corruption", "malformed"],
  notes="H first byte (rANS state) xor 1; WP3 original crashes; candidate must not crash/hang and must error or decode exactly")
M("mal_z64_N0", "core_sz_64_zero", [S32("file_start", 9, 0)],
  expect="fail", features=["field-corruption", "ldmf-blob-length", "malformed"],
  notes="ldmf blob length N 7 -> 0; header shifts into blob bytes; candidate must error")
M("mal_z64_N100", "core_sz_64_zero", [S32("file_start", 9, 100)],
  expect="fail", features=["field-corruption", "ldmf-blob-length", "malformed"],
  notes="ldmf blob length N 7 -> 100 (past EOF); candidate must error")
M("mal_z64_L100", "core_sz_64_zero", [S32("L0", 0, 100)],
  expect="fail", features=["field-corruption", "record-length", "malformed"],
  notes="first data record length L -> 100 (past EOF); WP3 original times out; candidate must error")
M("mal_z64_Lhuge", "core_sz_64_zero", [S32("L0", 0, 0xFFFFFFFF)],
  expect="fail", features=["field-corruption", "record-length", "malformed"],
  notes="record length L -> 0xffffffff; candidate must reject safely")
M("mal_garbage_16", "core_sz_64_zero",
  [TRUNC("file_start", 0), APPEND(prng_bytes("loly-corpus-v1:garbage16", 16).hex())],
  expect="fail", features=["garbage-input", "malformed"],
  notes="16 bytes of deterministic garbage; original exits 0 with 0-byte output; candidate must error cleanly")
M("mal_garbage_64", "core_sz_64_zero",
  [TRUNC("file_start", 0), APPEND(prng_bytes("loly-corpus-v1:garbage64", 64).hex())],
  expect="fail", features=["garbage-input", "malformed"],
  notes="64 bytes of deterministic garbage; candidate must error cleanly")

# Mixed 64 KiB stream (multi-chunk, 16725-ish bytes) corruptions.
M("mal_mixed_trunc_H", "core_content_mixed_64k", [TRUNC("H_start", 2)],
  expect="fail", features=["truncation", "malformed"],
  notes="truncate inside H substream (2 bytes kept); candidate must error cleanly")
M("mal_mixed_trunc_data", "core_content_mixed_64k", [TAIL(5)],
  expect="fail", features=["truncation", "malformed"],
  notes="remove last 5 bytes (partial data + missing terminator); WP3 WP3 hang class; candidate must error",
  quick=True)
M("mal_mixed_Lhuge", "core_content_mixed_64k", [S32("L0", 0, 0xFFFFFFFF)],
  expect="fail", features=["field-corruption", "record-length", "malformed"],
  notes="record length L -> 0xffffffff; candidate must reject safely")
M("mal_mixed_term1", "core_content_mixed_64k", [S32("terminator", 0, 1)],
  expect="fail", features=["footer", "malformed"],
  notes="terminator u32 0 -> 1; candidate must error cleanly")
M("mal_mixed_mt2", "core_content_mixed_64k", [S8("settings", 6, 0x10)],
  expect="fail", features=["field-corruption", "thread-count", "malformed"],
  notes="mt-1 nibble 0 -> 1 on 1-stream complex stream; WP3 original crashes")
M("mal_mixed_zero_b0", "core_content_mixed_64k", [S8("settings", 0, 0)],
  expect="safe", features=["field-corruption", "models", "malformed"], quick=True,
  notes="settings byte0 -> 0 (model fields bm/bc); WP3 original page-faults; candidate must no-crash/hang and error or exact")
M("mal_mixed_zero_b1", "core_content_mixed_64k", [S8("settings", 1, 0)],
  expect="safe", features=["field-corruption", "models", "malformed"],
  notes="settings byte1 -> 0 (bll/blr); WP3 original page-faults")
M("mal_mixed_zero_b2", "core_content_mixed_64k", [S8("settings", 2, 0)],
  expect="safe", features=["field-corruption", "models", "malformed"],
  notes="settings byte2 -> 0 (blo/pc/dmY); WP3 original page-faults")
M("mal_mixed_zero_b3", "core_content_mixed_64k", [S8("settings", 3, 0)],
  expect="safe", features=["field-corruption", "models", "malformed"],
  notes="settings byte3 -> 0 (dmX/reserved/cm/mtt); WP3 original page-faults")
M("mal_mixed_dcode0", "core_content_mixed_64k", [S8("settings", 5, 0)],
  expect="safe", features=["field-corruption", "window-class", "malformed"],
  notes="settings byte5 0x20 -> 0 (dcode 1 -> 0); WP3 original page-faults")
M("mal_mixed_gmflip", "core_content_mixed_64k", [S8("settings", 8, 0x09)],
  expect="safe", features=["field-corruption", "raw-graphic-model", "malformed"],
  notes="byte8 0x01 -> 0x09 (gm 0 -> 4) on payload encoded for gm=0; WP3 original crashes")
M("mal_mixed_blobflip", "core_content_mixed_64k", [X8("blob_start", 0, 0xFF)],
  expect="safe", features=["ldmf-blob-corruption", "malformed"],
  notes="flip all bits of first ldmf blob byte; WP3 original page-faults on mixed")
M("mal_mixed_V0", "core_content_mixed_64k", [S32("V", 0, 0)],
  expect="fail", features=["field-corruption", "H-length", "malformed"],
  notes="H length V -> 0 on complex stream; candidate must error")
M("mal_mixed_N0", "core_content_mixed_64k", [S32("file_start", 9, 0)],
  expect="safe", features=["field-corruption", "ldmf-blob-length", "malformed"],
  notes="ldmf blob length N -> 0 on mixed stream; original crashes; candidate no-crash/hang, error or exact")
M("mal_mixed_Hfirst_xor", "core_content_mixed_64k", [X8("H_start", 0, 1)],
  expect="safe", features=["bitstream-corruption", "malformed"],
  notes="H first byte xor 1 on complex stream; candidate must not crash/hang")

# ----- large transient valid fixtures -----
F("big_2m1_zeros_default", "big_2m1_zeros", DEFAULT_OPTIONS, tier="large",
  features=["size:>2MiB", "size-2MiB+1", "block-code-1", "ldmf1"],
  notes="just over 2 MiB; block-size code becomes 1")
F("big_2m1_zeros_mt2_mtb2m", "big_2m1_zeros",
  ["-mt2", "-mtt0", "-mtb2m", "-d16m"], tier="large",
  features=["size:>2MiB", "multi-stream", "chunk-rounding", "option:-mtb2m"])

F("big_6m_mixed_default", "big_6m_mixed", DEFAULT_OPTIONS, tier="large",
  features=["size:6MiB", "content:mixed", "multi-chunk", "ldmf1"])
F("big_6m_mixed_mt1_mtb2m", "big_6m_mixed",
  ["-mt1", "-d16m", "-mtb2m"], tier="large",
  features=["size:6MiB", "multi-block", "option:-mtb2m"],
  notes="3 blocks of 2 MiB in one stream")
F("big_6m_mixed_mt2_mtb2m", "big_6m_mixed",
  ["-mt2", "-mtt0", "-mtb2m", "-d16m"], tier="large",
  features=["size:6MiB", "multi-stream", "multi-block", "round-robin-records"],
  notes="2 streams with 3 MiB chunks, each split into 2 MiB + 1 MiB blocks")

F("big_16m1_zeros_default", "big_16m1_zeros", DEFAULT_OPTIONS, tier="large",
  features=["size:>16MiB", "multi-block", "block-code-3"],
  notes="16 MiB + 1 byte; default -d16m splits 8+8+1 MiB blocks")
F("big_16m1_zeros_mtt1", "big_16m1_zeros",
  ["-mt1", "-d16m", "-mtt1"], tier="large",
  features=["size:>16MiB", "option:-mtt1", "framing:mtt1", "multi-block-inline"],
  notes="mtt1 mode: independent blocks 16 MiB + 1 MiB, inline V/H/L per block")
F("big_16m1_zeros_mt2", "big_16m1_zeros",
  ["-mt2", "-d16m"], tier="large",
  features=["size:>16MiB", "multi-stream", "multi-block"],
  notes="2 streams, balanced chunks, 8 MiB block class")

F("big_ldmf_long_default", "big_ldmf_long", DEFAULT_OPTIONS, tier="large",
  features=["size:21MiB", "ldmf1", "ldmf-active", "long-distance-repeat", "A=0x11"],
  notes="1 MiB random + 19 MiB zeros + same 1 MiB at 20 MiB; ldmf match blob active")
F("big_ldmf_long_ldmf0", "big_ldmf_long",
  ["-mt1", "-d16m", "-ldmf0"], tier="large",
  features=["size:21MiB", "option:-ldmf0", "no-ldmf-blob", "long-distance-repeat"])
F("big_ldmf_long_lde2", "big_ldmf_long",
  ["-mt1", "-d16m", "-lde2"], tier="large",
  features=["size:21MiB", "ldmf1", "option:-lde", "ldmf-active"])
F("big_ldmf_long_ldl12", "big_ldmf_long",
  ["-mt1", "-d16m", "-ldl12"], tier="large",
  features=["size:21MiB", "ldmf1", "option:-ldl", "ldmf-active"])
F("big_ldmf_long_ldc9", "big_ldmf_long",
  ["-mt1", "-d16m", "-ldc9"], tier="large",
  features=["size:21MiB", "ldmf1", "option:-ldc", "ldmf-active"])
F("big_ldmf_long_mt2", "big_ldmf_long",
  ["-mt2", "-mtt0", "-d16m"], tier="large",
  features=["size:21MiB", "multi-stream", "ldmf1", "per-stream-blobs"])

# ----- large transient malformed fixtures -----
ML("mal_big_ldmf_blobxor", "big_ldmf_long_default", [X8("blob_start", 1, 0xFF)],
   expect="fail", features=["ldmf-blob-corruption", "malformed", "ldmf-active"],
   notes="flip bits in ldmf-active blob byte 1; WP3 original returns exit 255 with 0-byte output")
ML("mal_big_16m1_mtt1_flagoff", "big_16m1_zeros_mtt1",
   [X8("settings", 3, 0x80)],
   expect="fail", features=["field-corruption", "framing:mtt1", "malformed"],
   notes="clear mtt1 bit31 on mtt1 stream; WP3 original writes first block then times out")
ML("mal_big_6m_blockcode7", "big_6m_mixed_mt1_mtb2m",
   [S8("settings", 7, 0x07)],
   expect="safe", features=["field-corruption", "block-size-code", "malformed"],
   notes="block-size code 0 -> 7 (16 MiB block) on 6 MiB 3-block stream; WP3 original crashes")


# ---------------------------------------------------------------------------
# Manifest / build machinery
# ---------------------------------------------------------------------------


def input_spec_map():
    return {s["id"]: s for s in INPUT_SPECS}


def fixture_spec_map():
    return {s["id"]: s for s in FIXTURE_SPECS}


def compute_anchors(data: bytes) -> dict:
    """Anchor offsets for the common mt1/mtt0 ldmf1-or-ldmf0 stream layout."""
    a = {"file_start": 0, "file_end": len(data), "settings": 0}
    if len(data) < 9:
        return a
    pos = 9
    if data[8] & 1:
        if len(data) < 13:
            return a
        n = struct.unpack_from("<I", data, 9)[0]
        a["blob_start"] = 13
        a["blob_end"] = 13 + n
        pos = 13 + n
    else:
        a["blob_start"] = 13
        a["blob_end"] = 9
        pos = 9
    a["A"] = pos
    a["A_hi"] = pos + 1
    a["V"] = pos + 2
    if len(data) >= pos + 6:
        v = struct.unpack_from("<I", data, pos + 2)[0]
        a["H_start"] = pos + 6
        a["H_end"] = pos + 6 + v
        a["L0"] = pos + 6 + v
        a["data_start"] = pos + 10 + v
        a["terminator"] = len(data) - 4
    return a


def apply_mutation(data: bytes, ops: list) -> bytes:
    buf = bytearray(data)
    for op in ops:
        kind = op["op"]
        if kind == "append":
            buf += bytes.fromhex(op["hex"])
            continue
        if kind == "remove_tail":
            n = int(op["n"])
            if n < 0 or n > len(buf):
                raise ValueError("bad remove_tail n=%r on len %d" % (n, len(buf)))
            del buf[len(buf) - n :]
            continue
        a = compute_anchors(bytes(buf))
        anchor = op.get("anchor", "file_start")
        if anchor not in a:
            raise ValueError("anchor %r unavailable for op %r (len %d)" % (anchor, op, len(buf)))
        off = int(op.get("offset", 0))
        pos = a[anchor] + off
        if kind == "truncate_at":
            if pos < 0 or pos > len(buf):
                raise ValueError("bad truncate_at pos=%d len=%d" % (pos, len(buf)))
            del buf[pos:]
            continue
        if kind == "set_u8":
            if pos < 0 or pos >= len(buf):
                raise ValueError("bad set_u8 pos=%d len=%d" % (pos, len(buf)))
            buf[pos] = int(op["value"]) & 0xFF
        elif kind == "xor_u8":
            if pos < 0 or pos >= len(buf):
                raise ValueError("bad xor_u8 pos=%d len=%d" % (pos, len(buf)))
            buf[pos] ^= int(op["mask"]) & 0xFF
        elif kind == "set_u16le":
            if pos < 0 or pos + 2 > len(buf):
                raise ValueError("bad set_u16le pos=%d len=%d" % (pos, len(buf)))
            struct.pack_into("<H", buf, pos, int(op["value"]) & 0xFFFF)
        elif kind == "set_u32le":
            if pos < 0 or pos + 4 > len(buf):
                raise ValueError("bad set_u32le pos=%d len=%d" % (pos, len(buf)))
            struct.pack_into("<I", buf, pos, int(op["value"]) & 0xFFFFFFFF)
        else:
            raise ValueError("unknown mutation op: %r" % kind)
    return bytes(buf)


def describe_ops(ops: list) -> str:
    parts = []
    for op in ops:
        k = op["op"]
        if k == "append":
            parts.append("append(%d bytes)" % (len(op["hex"]) // 2))
        elif k == "remove_tail":
            parts.append("remove_tail(%d)" % op["n"])
        elif k == "truncate_at":
            parts.append("truncate_at(%s%+d)" % (op.get("anchor", "file_start"), op.get("offset", 0)))
        elif k == "set_u8":
            parts.append("set_u8(%s%+d=%d)" % (op["anchor"], op["offset"], op["value"]))
        elif k == "set_u32le":
            parts.append("set_u32le(%s%+d=%d)" % (op["anchor"], op["offset"], op["value"]))
        elif k == "xor_u8":
            parts.append("xor_u8(%s%+d,0x%02x)" % (op["anchor"], op["offset"], op["mask"]))
        else:
            parts.append(k)
    return ", ".join(parts)


def run_oracle_pack(oracle: Path, data: bytes, options: list, timeout: int = 600) -> bytes:
    with tempfile.TemporaryDirectory(prefix="loly-gen-") as td:
        inp = Path(td) / "in.bin"
        outp = Path(td) / "out.lolz"
        inp.write_bytes(data)
        cmd = [str(oracle), "pack", "in.bin", "out.lolz"] + list(options)
        t0 = time.time()
        res = subprocess.run(
            cmd,
            cwd=td,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=timeout,
        )
        dt = time.time() - t0
        if res.returncode != 0 or not outp.exists():
            raise RuntimeError(
                "oracle pack failed rc=%d cmd=%r output=%r"
                % (res.returncode, cmd, res.stdout[-500:])
            )
        data_out = outp.read_bytes()
        print(
            "  oracle pack %-42s %s  %d -> %d bytes  (%.1fs)"
            % (" ".join(options), "", len(data), len(data_out), dt),
            file=sys.stderr,
        )
        return data_out


ORACLE_CRASH_OPTIONS = ("-dt0", "-lm1", "-lm2", "-lm3", "-lm4", "-rt1")


def apply_oracle_unpack_metadata(entry: dict, spec: dict) -> None:
    """Record observed original-decoder defects for option-gated streams.

    The original packer accepts these options and emits streams, but its
    decoder (cls-lolz_x64.exe under Wine) page-faults (rc=5) or hangs on them:
      - -dt0   : chunk type 0x3e (no-detection pseudo type) has no decoder row;
      - -lm1..4: literal-model modes allocate/use unsupported model buffers;
      - -rt1   : rolz mode (text stream page-faults; one mixed probe hung).
    The packed streams are still genuine packer outputs.  oracle_ref.sh skips
    the original unpack check for these entries; loly is expected to decode
    them (exact) or, for the non-required lm/rt variants, reject cleanly (safe).
    """
    hit = [o for o in ORACLE_CRASH_OPTIONS if o in spec.get("options", [])]
    if not hit:
        entry["oracle_unpack"] = ""
        return
    entry["oracle_unpack"] = "crash"
    what = ", ".join(hit)
    if entry.get("expect") == "exact":
        extra = (
            "original decoder page-faults (Wine rc=5) on %s stream; "
            "expected decoding is the input" % what
        )
    else:
        extra = (
            "original decoder page-faults (Wine rc=5) on %s stream; "
            "candidate may cleanly reject or decode exactly, never crash/hang" % what
        )
    notes = entry.get("notes", "")
    if "original decoder" not in notes:
        entry["notes"] = (notes + "; " + extra) if notes else extra


def load_manifest(fixtures_dir: Path) -> dict:
    path = fixtures_dir / "manifest.json"
    if path.exists():
        return json.loads(path.read_text())
    return {
        "version": MANIFEST_VERSION,
        "generator": "tests/gen_corpus.py",
        "oracle": "tools/oracle/oracle.sh",
        "large_root_default": str(DEFAULT_WORK_DIR),
        "inputs": {},
        "fixtures": [],
    }


def write_manifest(fixtures_dir: Path, manifest: dict) -> None:
    fixtures_dir.mkdir(parents=True, exist_ok=True)
    inputs = manifest.get("inputs", {})
    manifest["inputs"] = {k: inputs[k] for k in sorted(inputs)}
    manifest["fixtures"] = sorted(manifest.get("fixtures", []), key=lambda e: e["id"])
    manifest["version"] = MANIFEST_VERSION
    manifest["generator"] = "tests/gen_corpus.py"
    manifest["oracle"] = "tools/oracle/oracle.sh"
    manifest["large_root_default"] = str(DEFAULT_WORK_DIR)

    (fixtures_dir / "manifest.json").write_text(
        json.dumps(manifest, indent=2, sort_keys=True) + "\n"
    )

    columns = [
        "id",
        "tier",
        "kind",
        "expect",
        "oracle_unpack",
        "input",
        "input_size",
        "options",
        "source",
        "packed_root",
        "packed_path",
        "packed_size",
        "packed_sha256",
        "expected_sha256",
        "expected_size",
        "quick",
        "features",
        "notes",
    ]
    lines = ["\t".join(columns)]
    for e in manifest["fixtures"]:
        row = {
            "id": e["id"],
            "tier": e["tier"],
            "kind": e["kind"],
            "expect": e["expect"],
            "oracle_unpack": e.get("oracle_unpack", ""),
            "input": e["input"],
            "input_size": e["input_size"],
            "options": " ".join(e.get("options", [])),
            "source": e.get("source", ""),
            "packed_root": e.get("packed_root", ""),
            "packed_path": e.get("packed_path", ""),
            "packed_size": e.get("packed_size", ""),
            "packed_sha256": e.get("packed_sha256", ""),
            "expected_sha256": e.get("expected_sha256", ""),
            "expected_size": e.get("expected_size", ""),
            "quick": "1" if e.get("quick") else "",
            "features": ",".join(e.get("features", [])),
            "notes": e.get("notes", "").replace("\t", " ").replace("\n", " "),
        }
        lines.append("\t".join(str(row[c]) for c in columns))
    (fixtures_dir / "manifest.tsv").write_text("\n".join(lines) + "\n")


def auto_features(spec: dict, inp: dict) -> list:
    feats = []
    feats.append("content:" + inp["content"])
    feats.append("size:%d" % inp["size"])
    if spec.get("options"):
        feats.append("options:" + " ".join(spec["options"]))
    feats.extend(spec.get("features", []))
    return list(dict.fromkeys(feats))


def build_tier(
    tier: str,
    fixtures_dir: Path,
    work_dir: Path,
    oracle: Path,
):
    manifest = load_manifest(fixtures_dir)
    existing_entries = {e["id"]: e for e in manifest.get("fixtures", [])}
    existing_inputs = manifest.get("inputs", {})
    specs_by_id = fixture_spec_map()
    input_map = input_spec_map()

    tier_specs = [s for s in FIXTURE_SPECS if s["tier"] == tier]
    if not tier_specs:
        return
    if tier == "core":
        packed_dir = fixtures_dir / "packed"
        inputs_dir = fixtures_dir / "inputs"
        packed_root = "fixtures"
    else:
        packed_dir = work_dir / "packed"
        inputs_dir = None
        packed_root = "large"
    packed_dir.mkdir(parents=True, exist_ok=True)
    if inputs_dir is not None:
        inputs_dir.mkdir(parents=True, exist_ok=True)

    # Determine needed input ids for this tier (valid fixtures + base chains).
    needed_inputs = set()
    for s in tier_specs:
        if s["source"] == "oracle":
            needed_inputs.add(s["input"])
        elif s["source"] == "mutation":
            b = specs_by_id[s["base"]]
            while b["source"] != "oracle":
                b = specs_by_id[b["base"]]
            needed_inputs.add(b["input"])

    # Cache generated input bytes per needed input.
    input_data = {}
    input_meta = {}
    for iid in sorted(needed_inputs):
        spec = input_map[iid]
        data = gen_content(spec)
        input_data[iid] = data
        meta = {
            "tier": tier,
            "content": spec["content"],
            "size": len(data),
            "sha256": sha256_bytes(data),
            "params": spec.get("params", {}),
            "path": None,
            "notes": spec.get("notes", ""),
        }
        if tier == "core":
            p = inputs_dir / (iid + ".bin")
            p.write_bytes(data)
            meta["path"] = "inputs/" + iid + ".bin"
        input_meta[iid] = meta
        print(
            "input %-24s %8d bytes sha256=%s"
            % (iid, len(data), meta["sha256"][:16]),
            file=sys.stderr,
        )

    # Also record zero_0 metadata for core (not packed by oracle).
    if tier == "core":
        for spec in INPUT_SPECS:
            if spec["tier"] != "core":
                continue
            if spec["id"] in input_meta:
                continue
            data = gen_content(spec)
            p = inputs_dir / (spec["id"] + ".bin")
            p.write_bytes(data)
            input_meta[spec["id"]] = {
                "tier": "core",
                "content": spec["content"],
                "size": len(data),
                "sha256": sha256_bytes(data),
                "params": spec.get("params", {}),
                "path": "inputs/" + spec["id"] + ".bin",
                "notes": spec.get("notes", ""),
            }

    # Build valid fixtures first (oracle), then mutations (may reference bases).
    ordered = [s for s in tier_specs if s["source"] == "oracle"] + [
        s for s in tier_specs if s["source"] == "mutation"
    ]
    built = dict(existing_entries)
    for spec in ordered:
        fid = spec["id"]
        if spec["source"] == "oracle":
            iid = spec["input"]
            data = input_data[iid]
            if not spec["options"]:
                raise ValueError("fixture %s has no options" % fid)
            print("packing %s (%s, %s)" % (fid, iid, " ".join(spec["options"])), file=sys.stderr)
            packed = run_oracle_pack(oracle, data, spec["options"])
            out_path = packed_dir / (fid + ".lolz")
            out_path.write_bytes(packed)
            inmeta = input_meta[iid]
            entry = {
                "id": fid,
                "tier": tier,
                "kind": spec.get("kind", "valid"),
                "expect": spec.get("expect", "exact"),
                "source": "oracle",
                "input": iid,
                "input_sha256": inmeta["sha256"],
                "input_size": inmeta["size"],
                "options": list(spec["options"]),
                "packed_root": packed_root,
                "packed_path": "packed/" + fid + ".lolz",
                "packed_sha256": sha256_bytes(packed),
                "packed_size": len(packed),
                "expected_sha256": inmeta["sha256"],
                "expected_size": inmeta["size"],
                "quick": bool(spec.get("quick", False)),
                "features": auto_features(spec, input_map[iid]),
                "notes": spec.get("notes", ""),
                "oracle_unpack": "",
            }
            # Observed original-decoder defects (dt0/lm/rt streams): see helper.
            apply_oracle_unpack_metadata(entry, spec)
        elif spec["source"] == "mutation":
            base = spec["base"]
            if base not in built or built[base].get("packed_sha256") is None:
                raise ValueError("mutation %s base %s not built yet" % (fid, base))
            base_entry = built[base]
            base_path = (
                fixtures_dir / base_entry["packed_path"]
                if base_entry["packed_root"] == "fixtures"
                else work_dir / base_entry["packed_path"]
            )
            base_bytes = base_path.read_bytes()
            packed = apply_mutation(base_bytes, spec["mutation"])
            out_path = packed_dir / (fid + ".lolz")
            out_path.write_bytes(packed)
            iid = base_entry["input"]
            inmeta = input_meta.get(iid)
            if inmeta is None:
                # Base might be from another tier; reuse stored input metadata.
                stored = existing_entries.get(base)
                if stored is None:
                    raise ValueError("cannot resolve input metadata for base %r" % base)
                in_sha = stored["input_sha256"]
                in_size = stored["input_size"]
            else:
                in_sha = inmeta["sha256"]
                in_size = inmeta["size"]
            inp_spec = input_map[iid]
            entry = {
                "id": fid,
                "tier": tier,
                "kind": spec.get("kind", "malformed"),
                "expect": spec.get("expect", "fail"),
                "source": "mutation",
                "base": base,
                "mutation": spec["mutation"],
                "mutation_description": describe_ops(spec["mutation"]),
                "input": iid,
                "input_sha256": in_sha,
                "input_size": in_size,
                "options": base_entry.get("options", []),
                "base_options": base_entry.get("options", []),
                "packed_root": packed_root,
                "packed_path": "packed/" + fid + ".lolz",
                "packed_sha256": sha256_bytes(packed),
                "packed_size": len(packed),
                "expected_sha256": in_sha,
                "expected_size": in_size,
                "quick": bool(spec.get("quick", False)),
                "features": auto_features(spec, inp_spec) + ["base:" + base],
                "notes": spec.get("notes", ""),
                "oracle_unpack": base_entry.get("oracle_unpack", ""),
            }
            entry["features"] = list(dict.fromkeys(entry["features"]))
        else:
            raise ValueError("unknown fixture source: %r" % spec["source"])
        built[fid] = entry
        print(
            "  -> %s packed=%d sha256=%s"
            % (fid, entry["packed_size"], entry["packed_sha256"][:16]),
            file=sys.stderr,
        )

    # Update manifest: replace all entries of this tier and preserve other tiers.
    keep = [e for e in manifest.get("fixtures", []) if e.get("tier") != tier]
    new_entries = [e for e in built.values() if e.get("tier") == tier]
    manifest["fixtures"] = keep + new_entries

    inputs_meta = dict(existing_inputs)
    for iid, meta in input_meta.items():
        inputs_meta[iid] = meta
    # Keep input specs metadata for all known inputs (even unused large),
    # computing hashes lazily is expensive; only record those actually built.
    if tier == "core":
        # Ensure every core input spec has metadata (including zero_0).
        for spec in INPUT_SPECS:
            if spec["tier"] == "core" and spec["id"] not in inputs_meta:
                data = gen_content(spec)
                p = inputs_dir / (spec["id"] + ".bin")
                p.write_bytes(data)
                inputs_meta[spec["id"]] = {
                    "tier": "core",
                    "content": spec["content"],
                    "size": len(data),
                    "sha256": sha256_bytes(data),
                    "params": spec.get("params", {}),
                    "path": "inputs/" + spec["id"] + ".bin",
                    "notes": spec.get("notes", ""),
                }
    manifest["inputs"] = inputs_meta
    write_manifest(fixtures_dir, manifest)
    print(
        "wrote manifest: %d fixtures total (%d in %s tier)"
        % (len(manifest["fixtures"]), len(new_entries), tier),
        file=sys.stderr,
    )


def resolve_fixture_file(entry: dict, fixtures_dir: Path, work_dir: Path) -> Path:
    root = fixtures_dir if entry.get("packed_root") == "fixtures" else work_dir
    return root / entry["packed_path"]


def verify_manifest(
    fixtures_dir: Path, work_dir: Path, include_large: bool = False
) -> int:
    manifest = load_manifest(fixtures_dir)
    errors = []
    entries_by_id = {e["id"]: e for e in manifest.get("fixtures", [])}
    inputs = manifest.get("inputs", {})
    checked = 0
    for entry in manifest.get("fixtures", []):
        if entry.get("tier") == "large" and not include_large:
            continue
        fid = entry["id"]
        checked += 1
        p = resolve_fixture_file(entry, fixtures_dir, work_dir)
        if not p.exists():
            errors.append("%s: packed file missing: %s" % (fid, p))
            continue
        data = p.read_bytes()
        if len(data) != entry["packed_size"]:
            errors.append(
                "%s: packed size mismatch (%d != %d)" % (fid, len(data), entry["packed_size"])
            )
        if sha256_bytes(data) != entry["packed_sha256"]:
            errors.append("%s: packed sha256 mismatch" % fid)
        # Input file hash for committed inputs.
        inp = inputs.get(entry["input"])
        if inp and inp.get("path"):
            ip = fixtures_dir / inp["path"]
            if not ip.exists():
                errors.append("%s: input file missing: %s" % (fid, ip))
            else:
                idata = ip.read_bytes()
                if len(idata) != inp["size"] or sha256_bytes(idata) != inp["sha256"]:
                    errors.append("%s: input file %s hash/size mismatch" % (fid, ip))
                if sha256_bytes(idata) != entry["expected_sha256"]:
                    errors.append("%s: expected_sha256 != input sha" % fid)
        # Recompute mutations from base.
        if entry.get("source") == "mutation":
            base = entry["base"]
            be = entries_by_id.get(base)
            if not be:
                errors.append("%s: base %r missing from manifest" % (fid, base))
                continue
            bp = resolve_fixture_file(be, fixtures_dir, work_dir)
            if not bp.exists():
                if be.get("tier") == "large" and not include_large:
                    continue
                errors.append("%s: base packed missing: %s" % (fid, bp))
                continue
            try:
                redo = apply_mutation(bp.read_bytes(), entry["mutation"])
            except Exception as exc:  # noqa: BLE001
                errors.append("%s: mutation replay failed: %s" % (fid, exc))
                continue
            if redo != data:
                errors.append("%s: mutation replay differs from committed packed bytes" % fid)
    # Check every built fixture references a known input.
    for entry in manifest.get("fixtures", []):
        if entry.get("tier") == "large" and not include_large:
            continue
        if entry["input"] not in inputs:
            errors.append("%s: input metadata missing for %s" % (entry["id"], entry["input"]))
    if errors:
        for e in errors:
            print("ERROR: " + e, file=sys.stderr)
        print("verify-manifest: %d checked, %d errors" % (checked, len(errors)), file=sys.stderr)
        return 1
    print("verify-manifest: %d fixture(s) checked, OK" % checked)
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--build-core", action="store_true", help="(re)build committed core fixtures via oracle")
    ap.add_argument("--build-large", action="store_true", help="(re)build large transient fixtures via oracle")
    ap.add_argument("--build-all", action="store_true", help="build core then large")
    ap.add_argument("--verify-manifest", action="store_true", help="verify hashes and derived fixtures")
    ap.add_argument("--include-large", action="store_true", help="include large fixtures in verify-manifest")
    ap.add_argument("--emit-input", nargs=2, metavar=("INPUT_ID", "PATH"),
                    help="write one deterministic input to PATH")
    ap.add_argument("--emit-fixture", nargs=2, metavar=("FIXTURE_ID", "PATH"),
                    help="write one fixture's packed bytes (oracle pack / replay mutation) to PATH")
    ap.add_argument("--list", action="store_true", help="list input and fixture specs")
    ap.add_argument("--fixtures-dir", default=str(DEFAULT_FIXTURES_DIR))
    ap.add_argument("--work-dir", default=str(DEFAULT_WORK_DIR))
    ap.add_argument("--oracle", default=str(DEFAULT_ORACLE))
    args = ap.parse_args()

    fixtures_dir = Path(args.fixtures_dir)
    work_dir = Path(args.work_dir)
    oracle = Path(args.oracle)

    if args.list:
        print("== inputs ==")
        for s in INPUT_SPECS:
            print("%-8s %-24s %-12s %d" % (s["tier"], s["id"], s["content"], s["size"]))
        print("== fixtures ==")
        for s in FIXTURE_SPECS:
            if s["source"] == "oracle":
                print("%-8s %-42s %-24s %s" % (
                    s["tier"], s["id"], s["input"], " ".join(s["options"])))
            else:
                print("%-8s %-42s %-24s base=%s (%s) expect=%s" % (
                    s["tier"], s["id"], "(derived)", s["base"],
                    describe_ops(s["mutation"]), s["expect"]))
        print("inputs=%d fixtures=%d" % (len(INPUT_SPECS), len(FIXTURE_SPECS)))
        return 0

    if args.emit_input:
        iid, path = args.emit_input
        spec = input_spec_map().get(iid)
        if spec is None:
            print("unknown input id: %s" % iid, file=sys.stderr)
            return 2
        data = gen_content(spec)
        Path(path).parent.mkdir(parents=True, exist_ok=True)
        Path(path).write_bytes(data)
        print("%s\t%d\t%s" % (iid, len(data), sha256_bytes(data)))
        return 0

    if args.emit_fixture:
        fid, path = args.emit_fixture
        manifest = load_manifest(fixtures_dir)
        entries = {e["id"]: e for e in manifest.get("fixtures", [])}
        if fid not in entries:
            print("unknown fixture id: %s" % fid, file=sys.stderr)
            return 2
        entry = entries[fid]
        if entry.get("source") == "mutation":
            base = entry["base"]
            be = entries.get(base)
            if be is None:
                print("base fixture %s missing from manifest" % base, file=sys.stderr)
                return 2
            bp = resolve_fixture_file(be, fixtures_dir, work_dir)
            if not bp.exists():
                print("base packed file missing: %s" % bp, file=sys.stderr)
                return 2
            packed = apply_mutation(bp.read_bytes(), entry["mutation"])
        else:
            # Re-pack via oracle from deterministic input.
            spec = fixture_spec_map().get(fid)
            if spec is None:
                print("fixture spec %s missing" % fid, file=sys.stderr)
                return 2
            iid = spec["input"]
            data = gen_content(input_spec_map()[iid])
            packed = run_oracle_pack(oracle, data, spec["options"])
        Path(path).parent.mkdir(parents=True, exist_ok=True)
        Path(path).write_bytes(packed)
        print("%s\t%d\t%s" % (fid, len(packed), sha256_bytes(packed)))
        return 0

    if args.verify_manifest:
        return verify_manifest(fixtures_dir, work_dir, include_large=args.include_large)

    did = False
    if args.build_all or args.build_core:
        build_tier("core", fixtures_dir, work_dir, oracle)
        did = True
    if args.build_all or args.build_large:
        build_tier("large", fixtures_dir, work_dir, oracle)
        did = True
    if not did:
        ap.print_help()
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
