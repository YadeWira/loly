#!/usr/bin/env python3
"""Deterministic encoder differential/robustness fuzz campaign for loly.

This tool drives a configurable encoder command (default ``build/loly a``) on
deterministically generated inputs and option combinations, then checks every
stream with up to three decoders:

  * ``build/loly x`` (C/FPC decoder)
  * an external Python decoder given by ``--refdec`` (optional; none shipped)
  * ``tools/oracle/oracle.sh unpack`` (original v22c4b decoder under Wine,
    on a selected subset by default or all cases with ``--oracle``)

It also checks input immutability, non-empty/valid streams, clean exit codes,
timeouts/crashes, leftover ``.loly-tmp-*`` files, determinism (same input and
options encoded twice), and a small set of encoder CLI smoke checks
(``--dry-run``, ``--json``/``--stats`` parsing, default naming, overwrite
policy, option spellings, stale temp cleanup, and signal cleanup).

All code is Python 3 stdlib only and is intended to run with ``python3 -I``.
Failures are saved with exact reproducible artifacts under
``<work-dir>/fails/<case-id>/``.  A JSON report and text summary are written
under ``<work-dir>/``.

Typical usage:

  python3 -I tests/extra/encode_fuzz.py --seed 230023 --cases 120
  python3 -I tests/extra/encode_fuzz.py --quick --no-oracle
  python3 -I tests/extra/encode_fuzz.py --loly /path/to/new/loly --cases 80
  python3 -I tests/extra/encode_fuzz.py --encoder-cmd 'newenc a -q -f <opts> -o <out> <in>'
  python3 -I tests/extra/encode_fuzz.py --oracle --cases 5 --no-edge
  python3 -I tests/extra/encode_fuzz.py --no-edge --no-cli --oracle-cases 0 --no-determinism
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import random
import shlex
import shutil
import signal
import statistics
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
DEFAULT_LOLY = REPO_ROOT / "build" / "loly"
DEFAULT_REFDEC = os.environ.get("LOLY_REFDEC") or None
DEFAULT_ORACLE = REPO_ROOT / "tools" / "oracle" / "oracle.sh"
DEFAULT_WORK_DIR = Path(
    "/mnt/IA_LAB/agentes/loly/work/wp23"
    if Path("/mnt/IA_LAB/agentes/loly/work").is_dir()
    else "/tmp/loly-wp23"
)
DEFAULT_SEED = 230023
DEFAULT_CASES = 120
DEFAULT_ORACLE_CASES = 24
DEFAULT_TIMEOUT = 60.0
DEFAULT_ORACLE_TIMEOUT = 60.0
MAX_ARTIFACT_INPUT = 32 * 1024 * 1024
MAX_LOG_CHARS = 4000
TEMP_PREFIX = ".loly-tmp-"

MiB = 1024 * 1024
KiB = 1024

CONTENT_CLASSES = [
    "zeros",
    "onebyte",
    "repeats",
    "small_alpha",
    "text_like",
    "random",
    "structured",
    "elf_like",
    "pe_like",
    "dxt1_like",
    "dxt5_like",
    "raw8",
    "raw16",
    "raw24",
    "raw32",
    "mixed",
]

TINY_SIZES = [
    0, 1, 2, 3, 4, 7, 8, 15, 16, 17, 31, 32, 33, 63, 64, 65,
    100, 127, 128, 129, 255, 256, 257, 511, 512, 513, 1000, 1023, 1024,
    1025, 2047, 2048, 4095, 4096, 8191, 8192,
]
MEDIUM_SIZES = [
    16383, 16384, 16385, 32768, 32769, 65535, 65536, 65537,
    131072, 262144, 524288, 524289,
]
LARGE_SIZES = [
    1048575, 1048576, 1048577, 2097151, 2097152, 2097153,
]

WORDS = (
    "the quick brown fox jumps over lazy dog lorem ipsum dolor sit amet "
    "consectetur adipiscing elit sed do eiusmod tempor incididunt ut labore "
    "et dolore magna aliqua enim ad minim veniam quis nostrud exercitation "
    "ullamco laboris nisi aliquip ex ea commodo consequat duis aute irure "
    "in reprehenderit voluptate velit esse cillum fugiat nulla pariatur "
    "excepteur sint occaecat cupidatat non proident sunt culpa qui officia "
    "deserunt mollit anim id est laborum alpha beta gamma delta epsilon zeta "
    "loly lolz compression stream chunk header token match literal rans"
).split()


# ---------------------------------------------------------------------------
# small helpers
# ---------------------------------------------------------------------------


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def stable_seed(value: str) -> int:
    return int.from_bytes(hashlib.sha256(value.encode("utf-8")).digest()[:8], "little")


def rng_for(value: str) -> random.Random:
    return random.Random(stable_seed(value))


def shake_bytes(label: str, n: int) -> bytes:
    if n <= 0:
        return b""
    return hashlib.shake_256(label.encode("utf-8")).digest(n)


def truncate_text(text: str, limit: int = MAX_LOG_CHARS) -> str:
    if len(text) <= limit:
        return text
    return text[:limit] + f"\n... <truncated {len(text) - limit} chars>"


def utc_iso() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def elapsed_ms_since(start: float) -> float:
    return round((time.perf_counter() - start) * 1000.0, 3)


def round_opt(value, ndigits=6):
    if value is None:
        return None
    if isinstance(value, float):
        if not isinstance(value, float) or not (value == value) or value in (float("inf"), float("-inf")):
            return None
        return round(value, ndigits)
    return value


def signal_label(returncode: int):
    if returncode >= 0:
        return None
    try:
        return signal.Signals(-returncode).name
    except Exception:
        return f"SIG{-returncode}"


def find_temp_leftovers(root: Path):
    found = []
    if not root.exists():
        return found
    for dirpath, dirnames, filenames in os.walk(root):
        for name in list(dirnames) + list(filenames):
            if name.startswith(TEMP_PREFIX):
                rel = os.path.relpath(os.path.join(dirpath, name), root)
                found.append(rel.replace(os.sep, "/"))
    return sorted(found)


def decode_utf8(data: bytes) -> str:
    return data.decode("utf-8", errors="replace")


def run_argv(argv, cwd=None, timeout=60.0):
    """Run argv without a shell; capture output, timeout/signal cleanly."""
    cmd = [str(x) for x in argv]
    started = time.perf_counter()
    result = {
        "argv": cmd,
        "returncode": None,
        "timed_out": False,
        "signal": None,
        "elapsed_ms": 0.0,
        "stdout": "",
        "stderr": "",
    }
    try:
        proc = subprocess.Popen(
            cmd,
            cwd=str(cwd) if cwd is not None else None,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
    except OSError as exc:
        result["returncode"] = 127
        result["stderr"] = f"spawn failed: {exc}"
        result["elapsed_ms"] = elapsed_ms_since(started)
        return result
    try:
        out_b, err_b = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        result["timed_out"] = True
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass
        try:
            out_b, err_b = proc.communicate(timeout=10.0)
        except Exception:
            out_b, err_b = b"", b""
        result["returncode"] = proc.returncode
        result["signal"] = signal_label(proc.returncode) if proc.returncode is not None else None
        result["stdout"] = decode_utf8(out_b or b"")
        result["stderr"] = decode_utf8(err_b or b"")
        result["elapsed_ms"] = elapsed_ms_since(started)
        return result
    result["returncode"] = proc.returncode
    result["signal"] = signal_label(proc.returncode)
    result["stdout"] = decode_utf8(out_b or b"")
    result["stderr"] = decode_utf8(err_b or b"")
    result["elapsed_ms"] = elapsed_ms_since(started)
    return result


def first_diff_offset(path_a: Path, path_b: Path, limit: int):
    if limit <= 0:
        return 0 if os.path.getsize(path_a) != os.path.getsize(path_b) else None
    off = 0
    remaining = limit
    try:
        with open(path_a, "rb") as fa, open(path_b, "rb") as fb:
            while remaining > 0:
                n = min(1 << 20, remaining)
                a = fa.read(n)
                b = fb.read(n)
                if a != b:
                    m = min(len(a), len(b))
                    for i in range(m):
                        if a[i] != b[i]:
                            return off + i
                    return off + m
                if not a:
                    break
                off += len(a)
                remaining -= len(a)
    except OSError:
        return None
    return None


def compare_to_input(input_path: Path, input_size: int, input_sha: str, got_path: Path):
    res = {
        "exists": False,
        "regular": False,
        "out_bytes": None,
        "sha256": None,
        "match": False,
        "first_diff": None,
        "error": None,
    }
    try:
        st = os.stat(got_path)
    except OSError as exc:
        res["error"] = "missing output" if isinstance(exc, FileNotFoundError) else f"stat failed: {exc}"
        return res
    res["exists"] = True
    res["regular"] = os.path.isfile(got_path)
    if not res["regular"]:
        res["error"] = "output is not a regular file"
        return res
    res["out_bytes"] = st.st_size
    try:
        res["sha256"] = sha256_file(got_path)
    except OSError as exc:
        res["error"] = f"read failed: {exc}"
        return res
    if st.st_size == input_size:
        try:
            match = True
            res["first_diff"] = first_diff_offset(input_path, got_path, input_size)
            match = res["first_diff"] is None
        except OSError as exc:
            res["error"] = f"compare failed: {exc}"
            return res
    else:
        match = False
        common = min(input_size, st.st_size)
        res["first_diff"] = first_diff_offset(input_path, got_path, common)
        if res["first_diff"] is None:
            res["first_diff"] = common
    res["match"] = bool(match and st.st_size == input_size and res["sha256"] == input_sha)
    return res


def files_identical(path_a: Path, path_b: Path):
    info = {
        "a_size": None,
        "b_size": None,
        "a_sha256": None,
        "b_sha256": None,
        "identical": False,
        "first_diff": None,
    }
    for key, p in (("a_size", path_a), ("b_size", path_b)):
        try:
            info[key] = os.path.getsize(p)
        except OSError:
            return info
    try:
        info["a_sha256"] = sha256_file(path_a)
        info["b_sha256"] = sha256_file(path_b)
    except OSError:
        return info
    if info["a_size"] == info["b_size"]:
        info["first_diff"] = first_diff_offset(path_a, path_b, info["a_size"])
    else:
        common = min(info["a_size"], info["b_size"])
        info["first_diff"] = first_diff_offset(path_a, path_b, common)
        if info["first_diff"] is None:
            info["first_diff"] = common
    info["identical"] = (
        info["a_size"] == info["b_size"] and info["a_sha256"] == info["b_sha256"]
    )
    return info


def parse_json_lines(stdout: str):
    lines = [line for line in stdout.splitlines() if line.strip()]
    objs = []
    for line in lines:
        objs.append(json.loads(line))
    return objs


# ---------------------------------------------------------------------------
# deterministic content generators
# ---------------------------------------------------------------------------


def gen_zeros(n: int, rng: random.Random, key: str) -> bytes:
    return b"\x00" * max(0, n)


def gen_onebyte(n: int, rng: random.Random, key: str) -> bytes:
    if n <= 0:
        return b""
    val = rng.choice([0x00, 0xA5, 0x5A, 0xFF, 0x7F, 0x80])
    return bytes([val]) * n


def gen_small_alpha(n: int, rng: random.Random, key: str) -> bytes:
    if n <= 0:
        return b""
    k = rng.choice([2, 3, 4, 5, 8, 16, 32, 64])
    alpha = bytes(sorted(rng.sample(range(256), k)))
    table = bytes(alpha[i % k] for i in range(256))
    return shake_bytes(key + ":alpha", n).translate(table)


def gen_random(n: int, rng: random.Random, key: str) -> bytes:
    return shake_bytes(key + ":random", max(0, n))


def gen_repeats(n: int, rng: random.Random, key: str) -> bytes:
    if n <= 0:
        return b""
    if n >= 512 * KiB:
        # Keep large repeat cases fast to decode with the pure-Python refdec:
        # avoid the per-block counter variant (many short matches/literals).
        kinds = [0, 1, 3]
    else:
        kinds = [0, 1, 2, 3]
    kind = rng.choice(kinds)
    if kind == 0:
        return bytes([rng.randrange(256)]) * n
    if kind == 1:
        p = rng.choice([2, 3, 4, 5, 7, 8, 12, 16, 24, 32, 64, 128, 256, 512])
        pat = shake_bytes(key + ":repeat", p)
        return (pat * ((n + p - 1) // p))[:n]
    if kind == 2:
        q_choices = [16, 24, 32, 48, 64, 96, 128, 256, 512, 1024]
        if n > 65536:
            q_choices = [q for q in q_choices if q >= 64]
        q = rng.choice(q_choices)
        base = bytearray(shake_bytes(key + ":block", q))
        out = bytearray()
        c = 0
        pack = struct.pack_into
        while len(out) < n:
            blk = bytearray(base)
            if len(blk) >= 4:
                pack("<I", blk, len(out) % max(1, len(blk) - 4),
                     (c * 2654435761 + 0x12345678) & 0xFFFFFFFF)
            out += blk
            c += 1
        return bytes(out[:n])
    a = rng.choice([1, 8, 16, 64, 256, 512])
    b = rng.choice([1, 8, 45, 300, 1024])
    seg = shake_bytes(key + ":seg", a)
    fill = bytes([rng.randrange(256)]) * b
    unit = seg + fill
    return (unit * ((n + len(unit) - 1) // len(unit)))[:n]


def gen_text_like(n: int, rng: random.Random, key: str) -> bytes:
    if n <= 0:
        return b""
    out = bytearray()
    lineno = rng.randrange(1, 100000)
    x = rng.getrandbits(32)
    word_count = len(WORDS)
    while len(out) < n:
        x = (x * 1664525 + 1013904223) & 0xFFFFFFFF
        nw = 3 + (x % 10)
        parts = [f"{lineno:06d}: "]
        for _ in range(nw):
            x = (x * 1664525 + 1013904223) & 0xFFFFFFFF
            parts.append(WORDS[(x >> 12) % word_count])
            parts.append(" ")
        parts.append("\n")
        out += "".join(parts).encode("ascii")
        lineno += 1
    return bytes(out[:n])


def gen_structured(n: int, rng: random.Random, key: str) -> bytes:
    if n <= 0:
        return b""
    out = bytearray()
    tag = bytes(rng.choice(b"LOLYREC_STRUCT0") for _ in range(16))
    i = rng.randrange(0, 32)
    seed = rng.getrandbits(16)
    rec = struct.Struct("<IIII16s")
    while len(out) < n:
        out += rec.pack(
            i & 0xFFFFFFFF,
            (i * 3 + seed) & 7,
            (i * 37 + 0x1234ABCD) & 0xFFFFFFFF,
            (0x100 + i) & 0xFFFFFFFF,
            tag,
        )
        i += 1
    return bytes(out[:n])


def _x86_code_block(counter: int) -> bytes:
    b = bytearray()
    start = len(b)
    rel = (counter * 19 + 0x40) & 0xFFFF
    b += bytes((
        0x55, 0x48, 0x89, 0xE5, 0x48, 0x83, 0xEC, 0x20,
        0x48, 0x8B, 0x45, counter & 0xFF, 0xE8, rel & 0xFF, (rel >> 8) & 0xFF, 0, 0,
        0x48, 0x89, 0xC7, 0xE8, (rel + 7) & 0xFF, ((rel + 7) >> 8) & 0xFF, 0, 0,
        0x48, 0x83, 0xC4, 0x20, 0x5D, 0xC3, 0x90, 0x90,
    ))
    # A few RIP-relative loads and a conditional branch, varied by counter.
    for j in range(4):
        off = (counter * 13 + j * 29) & 0xFF
        b += bytes((0x48, 0x8B, 0x05, off, 0x00, 0x00, 0x00, 0x75,
                    (off ^ 0x5A) & 0xFF, 0x90, 0x90))
    while len(b) < 128:
        b.append(0xCC)
    return bytes(b)


def gen_elf_like(n: int, rng: random.Random, key: str) -> bytes:
    if n <= 0:
        return b""
    hdr = bytearray(64)
    hdr[0:4] = b"\x7fELF"
    hdr[4] = 2  # ELFCLASS64
    hdr[5] = 1  # little endian
    hdr[6] = 1  # EV_CURRENT
    hdr[16:18] = struct.pack("<H", rng.choice([2, 3]))
    hdr[18:20] = struct.pack("<H", rng.choice([0x3E, 0xB7]))
    hdr[20:24] = struct.pack("<I", 1)
    hdr[24:32] = struct.pack("<Q", rng.randrange(0x1000, 0xFFFFFFF0) & ~0xFFF)
    hdr[32:40] = struct.pack("<Q", 64)
    hdr[40:48] = struct.pack("<Q", rng.randrange(0x1000, 0xFFFFFFF0) & ~0xFFF)
    hdr[52:54] = struct.pack("<H", 64)
    hdr[58:60] = struct.pack("<H", 56)
    hdr[60:62] = struct.pack("<H", 4)
    out = bytearray(hdr[:n])
    code0 = _x86_code_block(rng.randrange(256))
    section_names = b"\\x00.text\\x00.rodata\\x00.data\\x00.symtab\\x00.strtab\\x00.shstrtab\\x00"
    c = 0
    while len(out) < n:
        if len(out) < 512:
            out += shake_bytes(key + f":hdr:{len(out)}", rng.randrange(32, 128))
        elif (c % 17) == 16:
            out += section_names
        elif (c % 13) == 12:
            out += b"\\x00" * rng.randrange(16, 256)
        else:
            blk = bytearray(code0)
            if len(blk) >= 16:
                struct.pack_into("<I", blk, 8, (len(out) * 3 + c * 17) & 0xFFFFFFFF)
                struct.pack_into("<I", blk, 12, (len(out) + 0x1000) & 0xFFFFFFFF)
            out += blk
        c += 1
    return bytes(out[:n])


def gen_pe_like(n: int, rng: random.Random, key: str) -> bytes:
    if n <= 0:
        return b""
    dos = bytearray(64)
    dos[0:2] = b"MZ"
    pe_off = 0x80
    struct.pack_into("<I", dos, 0x3C, pe_off)
    out = bytearray()
    out += dos
    while len(out) < pe_off:
        out += shake_bytes(key + f":dos:{len(out)}", pe_off - len(out))
    pe = bytearray()
    pe += b"PE\\x00\\x00"
    pe += struct.pack("<HHIIIHH", rng.choice([0x8664, 0x14C]), 1,
                      rng.randrange(0x40000000, 0x50000000), 0, 0, 0xE0, 0x2022)
    pe += struct.pack("<H", 0x20B)
    pe += b"\\x00" * (0xE0 - len(pe))
    out += pe
    code0 = _x86_code_block(rng.randrange(256))
    names = b"kernel32.dll\\x00GetProcAddress\\x00LoadLibraryA\\x00VirtualAlloc\\x00"
    c = 0
    while len(out) < n:
        if len(out) < 1024:
            out += shake_bytes(key + f":pehdr:{len(out)}", rng.randrange(32, 96))
        elif (c % 19) == 18:
            out += names
        elif (c % 11) == 10:
            out += b"\\x00" * rng.randrange(8, 256)
        else:
            blk = bytearray(code0)
            if len(blk) >= 16:
                struct.pack_into("<I", blk, 8, (len(out) + c * 31) & 0xFFFFFFFF)
                struct.pack_into("<I", blk, 12, (len(out) + 0x2000) & 0xFFFFFFFF)
            out += blk
        c += 1
    return bytes(out[:n])


def _raw_tile(width: int, height: int, bpp: int, rng: random.Random) -> bytes:
    ox = rng.randrange(1, 8)
    oy = rng.randrange(1, 8)
    px = rng.randrange(1, 7)
    py = rng.randrange(1, 7)
    out = bytearray()
    if bpp == 1:
        for y in range(height):
            for x in range(width):
                out.append((x * px + y * py + (x * y) % 17 + ox) & 0xFF)
    elif bpp == 2:
        for y in range(height):
            for x in range(width):
                v = (((x // 2 + ox) << 8) | ((y * 2 + x + oy) & 0xFF))
                out += struct.pack("<H", v)
    elif bpp == 3:
        for y in range(height):
            for x in range(width):
                out += bytes(((x * px + ox) & 0xFF, (y * py + oy) & 0xFF,
                              (x + y + ox * oy) & 0xFF))
    else:
        for y in range(height):
            for x in range(width):
                a = 255 if (x + y + ox) & 3 else 128
                out += bytes(((x * px + ox) & 0xFF, (y * py + oy) & 0xFF,
                              (x + y + ox * oy) & 0xFF, a))
    return bytes(out)


def gen_raw(n: int, rng: random.Random, key: str, bpp: int) -> bytes:
    if n <= 0:
        return b""
    width = {1: 64, 2: 64, 3: 48, 4: 48}[bpp]
    height = {1: 128, 2: 64, 3: 32, 4: 32}[bpp]
    tile = _raw_tile(width, height, bpp, rng)
    return (tile * ((n + len(tile) - 1) // len(tile)))[:n]


def _dxt1_block(bx: int, by: int, ox: int, oy: int):
    r0 = (bx * 7 + ox) & 0x1F
    g0 = (by * 9 + oy) & 0x3F
    b0 = (bx * 3 + by * 5 + ox) & 0x1F
    r1 = (r0 + 5) & 0x1F
    g1 = (g0 + 3) & 0x3F
    b1 = (b0 + 2) & 0x1F
    c0 = (r0 << 11) | (g0 << 5) | b0
    c1 = (r1 << 11) | (g1 << 5) | b1
    if c0 < c1:
        c0, c1 = c1, c0
    if c0 == c1:
        c1 = (c0 - 1) & 0xFFFF
    bits = 0
    for i in range(16):
        x = i & 3
        y = (i >> 2) & 3
        idx = (x + y + ox + (bx >> 1) + (by >> 1)) & 3
        bits |= idx << (2 * i)
    return struct.pack("<HHI", c0, c1, bits)


def gen_dxt(n: int, rng: random.Random, key: str, kind: int) -> bytes:
    if n <= 0:
        return b""
    bsize = 8 if kind == 1 else 16
    tile_blocks = 512 if kind == 1 else 512
    tile = bytearray()
    ox = rng.randrange(0, 31)
    oy = rng.randrange(0, 63)
    for b in range(tile_blocks):
        bx = b & 31
        by = b >> 5
        color = _dxt1_block(bx, by, ox, oy)
        if kind == 1:
            tile += color
        else:
            if kind == 5:
                a0 = (0xF0 + ((bx + ox) & 0xF)) & 0xFF
                a1 = (0x10 + ((by + oy) & 0xF)) & 0xFF
                abits = 0
                for i in range(16):
                    idx = ((i & 3) + ((i >> 2) * 2) + bx + by + ox) & 7
                    abits |= idx << (3 * i)
                alpha = bytes((a0, a1)) + abits.to_bytes(6, "little")
            else:  # DXT3 explicit 4-bit alpha
                alpha = bytearray(8)
                for i in range(16):
                    a = ((i & 3) + ((i >> 2) * 2) + bx + ox + oy) & 0xF
                    if a == 0:
                        a = 1
                    if i & 1:
                        alpha[i >> 1] |= a << 4
                    else:
                        alpha[i >> 1] |= a
                alpha = bytes(alpha)
            tile += alpha + color
    return (bytes(tile) * ((n + len(tile) - 1) // len(tile)))[:n]


def gen_mixed(n: int, rng: random.Random, key: str) -> bytes:
    if n <= 0:
        return b""
    classes = ["zeros", "text_like", "random", "structured", "elf_like",
               "raw8", "dxt1_like", "repeats"]
    rng.shuffle(classes)
    cuts = sorted(rng.sample(range(1, n), min(len(classes) - 1, max(0, n - 1)))) if n > 1 else []
    edges = [0] + cuts + [n]
    out = bytearray()
    large = n > 256 * KiB
    for i in range(len(edges) - 1):
        m = edges[i + 1] - edges[i]
        if m <= 0:
            continue
        cls = classes[i % len(classes)]
        if large:
            # Preserve every content type in the mixture but keep incompressible
            # literal runs short so the pure-Python refdec stays fast on large
            # boundary cases.  Fill the remainder with cheap repeating data.
            interesting = min(m, 8192 if cls == "random" else 32768)
            out += make_content(cls, interesting, rng, key + f":mixed:{i}:head")
            rest = m - interesting
            if rest > 0:
                fill_cls = "zeros" if (i & 1) == 0 else "repeats"
                out += make_content(fill_cls, rest, rng, key + f":mixed:{i}:fill")
        else:
            out += make_content(cls, m, rng, key + f":mixed:{i}")
    return bytes(out[:n])


def gen_raw_repeat(n: int, rng: random.Random, key: str) -> bytes:
    """Incompressible 2 MiB chunk, zeros chunk, then repeat of the first chunk.

    For the standard 6 MiB edge case this yields three 2 MiB chunks in one
    block: the first falls back to raw type 0x3f, the second is coded LZ, and
    the third repeats the first (testing raw-fallback rollback/ring state with
    subsequent coded chunks in the same record).
    """
    if n <= 0:
        return b""
    block_len = min(2 * MiB, n)
    block = shake_bytes(key + ":raw-repeat-block", block_len)
    out = bytearray()
    out += block
    if len(out) < n:
        zero_len = min(block_len, n - len(out))
        out += b"\x00" * zero_len
    if len(out) < n:
        repeat_len = min(block_len, n - len(out))
        out += block[:repeat_len]
    if len(out) < n:
        out += b"\x00" * (n - len(out))
    return bytes(out[:n])


def gen_dict_wrap(n: int, rng: random.Random, key: str) -> bytes:
    """Input with a small block repeated at/after the 16 MiB dict boundary.

    Layout (for the standard n = 16 MiB + 128 KiB): 64 KiB deterministic
    block at offset 0, zeros up to 16 MiB, the block repeated at offset 16 MiB
    (distance exactly 16 MiB) and again at 16 MiB + 64 KiB (distance just
    beyond the 16M dictionary).  The block is small enough that the Python
    reference decoder remains fast while the encoder still exercises the
    dictionary ring cap/wrap.
    """
    if n <= 0:
        return b""
    block_len = min(64 * KiB, n)
    block = shake_bytes(key + ":dict-block", block_len)
    out = bytearray(n)  # zeros in the middle
    out[:block_len] = block
    for off in (16 * MiB, 16 * MiB + block_len, 17 * MiB):
        if off + block_len <= n:
            out[off:off + block_len] = block
    return bytes(out)


def make_content(cls: str, n: int, rng: random.Random, key: str) -> bytes:
    if cls == "zeros":
        return gen_zeros(n, rng, key)
    if cls == "onebyte":
        return gen_onebyte(n, rng, key)
    if cls == "repeats":
        return gen_repeats(n, rng, key)
    if cls == "small_alpha":
        return gen_small_alpha(n, rng, key)
    if cls == "text_like":
        return gen_text_like(n, rng, key)
    if cls == "random":
        return gen_random(n, rng, key)
    if cls == "structured":
        return gen_structured(n, rng, key)
    if cls == "elf_like":
        return gen_elf_like(n, rng, key)
    if cls == "pe_like":
        return gen_pe_like(n, rng, key)
    if cls == "dxt1_like":
        return gen_dxt(n, rng, key, 1)
    if cls == "dxt5_like":
        return gen_dxt(n, rng, key, 5)
    if cls == "raw8":
        return gen_raw(n, rng, key, 1)
    if cls == "raw16":
        return gen_raw(n, rng, key, 2)
    if cls == "raw24":
        return gen_raw(n, rng, key, 3)
    if cls == "raw32":
        return gen_raw(n, rng, key, 4)
    if cls == "mixed":
        return gen_mixed(n, rng, key)
    if cls == "raw_repeat":
        return gen_raw_repeat(n, rng, key)
    if cls == "dict_wrap":
        return gen_dict_wrap(n, rng, key)
    raise ValueError("unknown content class: " + cls)


# ---------------------------------------------------------------------------
# case and option schedules
# ---------------------------------------------------------------------------


def make_random_options(rng: random.Random, index: int) -> list:
    opts = []
    if rng.random() < 0.78:
        level = rng.choices([1, 2, 3, 4, 5], [2, 1, 2, 1, 1])[0]
        opts.append(f"--level={level}")
    if rng.random() < 0.55:
        opts.append("--dict=" + rng.choice(["16M", "32M", "64M", "128M", "256M"]))
    if rng.random() < 0.52:
        opts.append("--block-size=" + rng.choice(["2M", "4M", "8M", "16M"]))
    lmode = None
    if rng.random() < 0.48:
        lmode = rng.choice([0, 1])
        opts.append(f"--lmode={lmode}")
    if rng.random() < 0.36:
        opts.append("--parser-paths=" + rng.choice(["1", "2", "3", "4", "8", "16"]))
    if rng.random() < 0.48:
        val = rng.choices(["on", "off", "1", "0"], [3, 3, 1, 1])[0]
        opts.append("--ldmf=" + val)
        if rng.random() < 0.55:
            opts.append("--ldmf-min-len=" + str(rng.randint(5, 12)))
        if rng.random() < 0.55:
            opts.append("--ldmf-memory=" + str(rng.randint(0, 9)))
        if rng.random() < 0.55:
            opts.append("--ldmf-parser=" + str(rng.randint(0, 2)))
    if rng.random() < 0.62:
        val = rng.choices(["on", "off", "1", "0"], [3, 3, 1, 1])[0]
        opts.append("--detect=" + val)
    if rng.random() < 0.36:
        opts.append("--threads=" + rng.choice(["1", "2"]))
    if rng.random() < 0.24:
        opts.append("--no-verify")
    if rng.random() < 0.22:
        oh = rng.choice([8, 9, 10, 11, 12, 13, 14])
        os_ = rng.randint(0, oh)
        opts.extend([f"--oh={oh}", f"--os={os_}"])
    if rng.random() < 0.22:
        if rng.random() < 0.5:
            opts.append("--fba=" + str(rng.choice([0, 64, 256, 1024, 4096])))
            if rng.random() < 0.25:
                opts.append("--fbb=" + str(rng.choice([0, 64, 256, 1024, 4096])))
        else:
            opts.append("--fbb=" + str(rng.choice([0, 64, 256, 1024, 4096])))
            if rng.random() < 0.25:
                opts.append("--fba=" + str(rng.choice([0, 64, 256, 1024, 4096])))
    rng.shuffle(opts)
    return opts


def make_fuzz_specs(num_cases: int, seed: int) -> list:
    schedule_rng = rng_for(f"{seed}:schedule")
    classes = CONTENT_CLASSES[:]
    schedule_rng.shuffle(classes)
    big_schedule = [
        ("zeros", 2 * MiB - 1),
        ("mixed", 2 * MiB),
        ("repeats", 2 * MiB + 1),
        ("dxt1_like", 1 * MiB - 1),
        ("random", 1 * MiB),
        ("onebyte", 1 * MiB + 1),
    ]
    specs = []
    for i in range(num_cases):
        cid = f"fz_{i:04d}"
        key = f"{seed}:fz:{i:04d}"
        crng = rng_for(key)
        tags = []
        if i < len(classes):
            cls = classes[i]
            size = schedule_rng.choice(TINY_SIZES)
            tags.append("size:tiny")
        elif i < 2 * len(classes):
            cls = classes[i - len(classes)]
            size = schedule_rng.choice(MEDIUM_SIZES)
            tags.append("size:medium")
        elif i < 2 * len(classes) + len(big_schedule):
            cls, size = big_schedule[i - 2 * len(classes)]
            tags.append("size:boundary")
        else:
            cls = classes[i % len(classes)]
            r = schedule_rng.random()
            if r < 0.55:
                size = schedule_rng.choice(TINY_SIZES)
                tags.append("size:tiny")
            elif r < 0.90:
                size = schedule_rng.choice(MEDIUM_SIZES)
                tags.append("size:medium")
            else:
                if cls in ("zeros", "onebyte", "repeats", "random", "mixed",
                           "dxt1_like", "dxt5_like"):
                    size = schedule_rng.choice(LARGE_SIZES)
                    tags.append("size:large")
                else:
                    size = schedule_rng.choice(MEDIUM_SIZES)
                    tags.append("size:medium")
        options = make_random_options(crng, i)
        specs.append({
            "id": cid,
            "source": "fuzz",
            "content": cls,
            "size": int(size),
            "key": key,
            "options": options,
            "tags": tags,
            "recipe": {
                "generator": "encode_fuzz.py deterministic content",
                "seed": seed,
                "case_id": cid,
                "content": cls,
                "size": int(size),
                "case_key": key,
            },
        })
    return specs


def make_edge_specs(seed: int) -> list:
    specs = []

    def add(cid, content, size, options, tags=None):
        key = f"{seed}:edge:{cid}"
        specs.append({
            "id": cid,
            "source": "edge",
            "content": content,
            "size": int(size),
            "key": key,
            "options": list(options),
            "tags": list(tags or []),
            "recipe": {
                "generator": "encode_fuzz.py deterministic content",
                "seed": seed,
                "case_id": cid,
                "content": content,
                "size": int(size),
                "case_key": key,
                "edge_case": True,
            },
        })

    # Empty / 1 B / tiny header-size boundaries.
    add("edge_empty_default", "zeros", 0, [], ["boundary:0", "empty"])
    add("edge_empty_lmode1", "zeros", 0, ["--lmode=1", "--no-verify"],
        ["boundary:0", "empty", "lmode:1"])
    add("edge_1_zero_default", "zeros", 1, [], ["boundary:1"])
    add("edge_1_zero_lmode1", "zeros", 1,
        ["--lmode=1", "--dict=16M", "--block-size=2M", "--no-verify"],
        ["boundary:1", "lmode:1"])
    for sz in (2, 15, 16, 63, 64, 65, 100):
        add(f"edge_sz_{sz}_zero", "zeros", sz, ["--no-verify"],
            [f"boundary:{sz}", "small-size-sweep"])

    # 2 MiB boundary +/- 1 and exact; random raw-fallback at 2 MiB.
    add("edge_2m_exact_zero_bs2m", "zeros", 2 * MiB,
        ["--level=2", "--dict=16M", "--block-size=2M", "--lmode=0", "--no-verify"],
        ["boundary:2MiB", "block-size:2M"])
    add("edge_2m_minus1_mixed_bs2m", "mixed", 2 * MiB - 1,
        ["--dict=16M", "--block-size=2M", "--lmode=0", "--no-verify"],
        ["boundary:2MiB-1", "block-size:2M"])
    add("edge_2m_plus1_mixed_bs2m", "mixed", 2 * MiB + 1,
        ["--dict=64M", "--block-size=2M", "--lmode=0", "--detect=off", "--no-verify"],
        ["boundary:2MiB+1", "block-size:2M", "multi-block"])
    add("edge_2m_plus1_zero_lmode1_bs2m", "zeros", 2 * MiB + 1,
        ["--dict=16M", "--block-size=2M", "--lmode=1", "--no-verify"],
        ["boundary:2MiB+1", "block-size:2M", "multi-block", "lmode:1"])
    add("edge_2m_exact_random_fallback", "random", 2 * MiB,
        ["--dict=16M", "--block-size=2M", "--lmode=0", "--no-verify"],
        ["boundary:2MiB", "random-fallback"])

    # 4 MiB boundary.
    add("edge_4m_exact_repeats_lmode1_bs4m", "repeats", 4 * MiB,
        ["--dict=16M", "--block-size=4M", "--lmode=1", "--no-verify"],
        ["boundary:4MiB", "block-size:4M", "lmode:1"])
    add("edge_4m_minus1_mixed_bs4m", "mixed", 4 * MiB - 1,
        ["--dict=32M", "--block-size=4M", "--lmode=0", "--no-verify"],
        ["boundary:4MiB-1", "block-size:4M"])
    add("edge_4m_plus1_zero_bs2m", "zeros", 4 * MiB + 1,
        ["--dict=16M", "--block-size=2M", "--lmode=0", "--no-verify"],
        ["boundary:4MiB+1", "block-size:2M", "multi-block"])

    # 8 MiB boundary.
    add("edge_8m_exact_zero_default", "zeros", 8 * MiB, [],
        ["boundary:8MiB", "default-options"])
    add("edge_8m_minus1_repeats_dict16m", "repeats", 8 * MiB - 1,
        ["--dict=16M", "--no-verify"], ["boundary:8MiB-1"])
    add("edge_8m_plus1_zero_lmode1_bs2m", "zeros", 8 * MiB + 1,
        ["--dict=16M", "--block-size=2M", "--lmode=1", "--no-verify"],
        ["boundary:8MiB+1", "block-size:2M", "lmode:1"])

    # 16 MiB boundary.
    add("edge_16m_exact_zero_level1", "zeros", 16 * MiB,
        ["--level=1", "--no-verify"], ["boundary:16MiB", "level:1"])
    add("edge_16m_minus1_repeats_dict16m_bs2m", "repeats", 16 * MiB - 1,
        ["--dict=16M", "--block-size=2M", "--lmode=0", "--no-verify"],
        ["boundary:16MiB-1", "dict-wrap"])
    add("edge_16m_plus1_zero_lmode1_dict16m_bs2m", "zeros", 16 * MiB + 1,
        ["--dict=16M", "--block-size=2M", "--lmode=1", "--no-verify"],
        ["boundary:16MiB+1", "dict-wrap", "lmode:1"])

    # Raw-fallback chunk rollback followed by coded and repeated chunks in one
    # shared stream/block (6 MiB: random 2 MiB + zeros 2 MiB + same random 2 MiB).
    add("edge_6m_raw2m_zeros2m_repeat2m_bs8m", "raw_repeat", 6 * MiB,
        ["--dict=16M", "--block-size=8M", "--lmode=0", "--no-verify"],
        ["raw-fallback", "chunk-rollback", "multi-chunk", "repeat"])

    # > 16 MiB with 16M dict: 64 KiB block repeated at/after the 16 MiB boundary.
    add("edge_dict_wrap_16m128k_dict16m_bs2m", "dict_wrap", 16 * MiB + 128 * KiB,
        ["--dict=16M", "--block-size=2M", "--lmode=0", "--detect=off",
         "--parser-paths=4", "--no-verify"],
        ["dict-wrap", "multi-block", "detect:off"])

    # Synthetic texture/raster/executable/text/binary edge classes.
    add("edge_dxt1_like_64k_level4", "dxt1_like", 65536,
        ["--level=4", "--dict=64M", "--block-size=4M", "--detect=off", "--no-verify"],
        ["content:dxt1", "level:4"])
    add("edge_dxt5_like_64k_level5_lmode1", "dxt5_like", 65536,
        ["--level=5", "--dict=16M", "--block-size=2M", "--lmode=1",
         "--detect=on", "--no-verify"],
        ["content:dxt5", "level:5", "lmode:1"])
    add("edge_raw8_32k_detect_off", "raw8", 32768,
        ["--detect=off", "--dict=16M", "--no-verify"], ["content:raw8"])
    add("edge_raw16_64k_level1_lmode1", "raw16", 65536,
        ["--level=1", "--lmode=1", "--dict=16M", "--block-size=2M", "--no-verify"],
        ["content:raw16", "level:1", "lmode:1"])
    add("edge_raw24_48k_ldmf_opts", "raw24", 49152,
        ["--ldmf=on", "--ldmf-min-len=5", "--ldmf-memory=9",
         "--ldmf-parser=2", "--no-verify"], ["content:raw24", "ldmf-options"])
    add("edge_raw32_64k_threads2", "raw32", 65536,
        ["--threads=2", "--parser-paths=8", "--no-verify"],
        ["content:raw32", "threads:2"])
    add("edge_text_like_64k_level3", "text_like", 65536, [],
        ["content:text", "level:default"])
    add("edge_structured_64k_level2", "structured", 65536,
        ["--level=2", "--no-verify"], ["content:structured", "level:2"])
    add("edge_elf_like_64k_level4", "elf_like", 65536,
        ["--level=4", "--parser-paths=8", "--no-verify"],
        ["content:elf", "level:4"])
    add("edge_pe_like_64k_level5", "pe_like", 65536,
        ["--level=5", "--threads=2", "--no-verify"],
        ["content:pe", "level:5", "threads:2"])
    add("edge_random_64k_fallback", "random", 65536,
        ["--detect=off", "--no-verify"], ["content:random", "random-fallback"])
    add("edge_small_alpha_64k_detect_on", "small_alpha", 65536,
        ["--detect=on", "--dict=64M", "--no-verify"],
        ["content:small-alpha", "detect:on"])
    add("edge_onebyte_16k", "onebyte", 16384, [], ["content:onebyte"])

    # Option-preset matrix on a small mixed/text input.
    for level in range(1, 6):
        opts = [f"--level={level}", "--no-verify"]
        if level in (2, 4):
            opts.append("--lmode=1")
        if level == 5:
            opts.append("--detect=off")
        add(f"edge_opts_level{level}", "mixed", 32768, opts,
            [f"level:{level}", "option-matrix"])
    add("edge_opts_all_lmode1", "mixed", 32768,
        ["--level=2", "--dict=16M", "--block-size=2M", "--lmode=1",
         "--parser-paths=1", "--ldmf=on", "--ldmf-min-len=5",
         "--ldmf-memory=0", "--ldmf-parser=0", "--detect=off",
         "--oh=8", "--os=0", "--fba=0", "--fbb=256", "--threads=2",
         "--no-verify"], ["option-matrix", "lmode:1", "detect:off"])
    add("edge_opts_all_lmode0", "text_like", 32768,
        ["--level=5", "--dict=256M", "--block-size=8M", "--lmode=0",
         "--parser-paths=16", "--ldmf=off", "--ldmf-min-len=12",
         "--ldmf-memory=9", "--ldmf-parser=2", "--detect=on",
         "--oh=14", "--os=14", "--fba=4096", "--threads=1", "--no-verify"],
        ["option-matrix", "lmode:0", "detect:on"])
    return specs


def detect_off_requested(options: list) -> bool:
    value = None
    i = 0
    while i < len(options):
        tok = options[i]
        if tok.startswith("--detect="):
            value = tok.split("=", 1)[1]
        elif tok == "--detect" and i + 1 < len(options):
            value = options[i + 1]
            i += 1
        i += 1
    return value is not None and value in ("off", "0")


def select_oracle_cases(specs: list, limit):
    """Choose a deterministic, content-stratified subset (or all if limit is None)."""
    if limit is None:
        return {s["id"] for s in specs}
    limit = max(0, int(limit))
    if limit == 0:
        return set()
    # Wine oracle is slow, so default subset prefers small/moderate inputs.
    eligible = [s for s in specs if s["size"] <= 256 * KiB]
    selected = []
    selected_ids = set()

    def take(spec):
        if spec["id"] in selected_ids or len(selected) >= limit:
            return
        selected_ids.add(spec["id"])
        selected.append(spec)

    by_id = {s["id"]: s for s in specs}
    priority = [
        "edge_empty_default",
        "edge_empty_lmode1",
        "edge_1_zero_default",
        "edge_1_zero_lmode1",
        "edge_sz_64_zero",
        "edge_dxt1_like_64k_level4",
        "edge_dxt5_like_64k_level5_lmode1",
        "edge_raw8_32k_detect_off",
        "edge_raw16_64k_level1_lmode1",
        "edge_raw24_48k_ldmf_opts",
        "edge_raw32_64k_threads2",
        "edge_random_64k_fallback",
        "edge_elf_like_64k_level4",
        "edge_pe_like_64k_level5",
        "edge_text_like_64k_level3",
        "edge_structured_64k_level2",
        "edge_small_alpha_64k_detect_on",
        "edge_opts_all_lmode1",
        "edge_opts_all_lmode0",
    ]
    for pid in priority:
        s = by_id.get(pid)
        if s is not None and s["size"] <= 256 * KiB:
            take(s)
    if len(selected) < limit:
        # Round-robin by content class over remaining eligible cases.
        by_class = {}
        for s in eligible:
            by_class.setdefault(s["content"], []).append(s)
        class_names = sorted(by_class)
        progress = True
        while len(selected) < limit and progress:
            progress = False
            for cn in class_names:
                bucket = by_class[cn]
                while bucket:
                    s = bucket.pop(0)
                    if s["id"] not in selected_ids:
                        take(s)
                        progress = True
                        break
                if len(selected) >= limit:
                    break
    if len(selected) < limit:
        # Last resort: include larger cases if explicitly asked for many.
        for s in specs:
            if len(selected) >= limit:
                break
            take(s)
    return selected_ids


# ---------------------------------------------------------------------------
# command construction and case evaluation
# ---------------------------------------------------------------------------


class Context:
    def __init__(self, args):
        self.args = args
        self.loly = Path(args.loly).resolve() if args.loly else DEFAULT_LOLY
        self.refdec = Path(args.refdec).resolve() if args.refdec else None
        self.oracle_script = Path(args.oracle_script).resolve() if args.oracle_script else DEFAULT_ORACLE
        self.work_dir = Path(args.work_dir).resolve() if args.work_dir else DEFAULT_WORK_DIR
        self.timeout = float(args.timeout)
        self.oracle_timeout = float(args.oracle_timeout)
        self.keep_cases = bool(args.keep_cases)
        self.python = sys.executable or shutil.which("python3") or "python3"
        self.encoder_template = args.encoder_cmd
        self.decoder_template = args.decoder_cmd
        self.loly_exists = self.loly.is_file() and os.access(self.loly, os.X_OK)

    def encoder_argv(self, spec, input_path: Path, output_path: Path):
        opts = list(spec.get("options", []))
        if self.encoder_template:
            tokens = shlex.split(self.encoder_template)
            out = []
            for tok in tokens:
                if tok == "<opts>":
                    out.extend(opts)
                elif tok == "<in>":
                    out.append(str(input_path))
                elif tok == "<out>":
                    out.append(str(output_path))
                elif tok == "<loly>":
                    out.append(str(self.loly))
                else:
                    out.append(tok)
            return out
        return [str(self.loly), "a", "-q", "-f"] + opts + [
            "-o", str(output_path), str(input_path)
        ]

    def decoder_argv(self, stream_path: Path, output_path: Path):
        if self.decoder_template:
            tokens = shlex.split(self.decoder_template)
            out = []
            for tok in tokens:
                if tok == "<in>":
                    out.append(str(stream_path))
                elif tok == "<out>":
                    out.append(str(output_path))
                elif tok == "<loly>":
                    out.append(str(self.loly))
                else:
                    out.append(tok)
            return out
        return [str(self.loly), "x", "-q", "-f", "-o", str(output_path), str(stream_path)]

    def refdec_argv(self, stream_path: Path, output_path: Path):
        return [self.python, "-I", str(self.refdec), str(stream_path), str(output_path)]

    def oracle_argv(self, cwd: Path):
        return [str(self.oracle_script), "unpack", "packed.lolz", "out.bin"]


def stage_result_record(kind: str, run: dict, output_info=None, extra=None):
    rec = {
        "checked": True,
        "argv": run["argv"],
        "returncode": run["returncode"],
        "timed_out": run["timed_out"],
        "signal": run["signal"],
        "elapsed_ms": run["elapsed_ms"],
        "stdout": truncate_text(run["stdout"]),
        "stderr": truncate_text(run["stderr"]),
    }
    if output_info is not None:
        rec["output"] = output_info
    if extra:
        rec.update(extra)
    return rec


def add_failure(record: dict, code: str, detail=None):
    item = {"code": code}
    if detail is not None:
        item["detail"] = detail
    record["failures"].append(item)


def add_warning(record: dict, code: str, detail=None):
    item = {"code": code}
    if detail is not None:
        item["detail"] = detail
    record["warnings"].append(item)


def save_failure_artifacts(ctx: Context, case_dir: Path, record: dict, leftovers: list):
    fail_dir = ctx.work_dir / "fails" / record["id"]
    if fail_dir.exists():
        shutil.rmtree(fail_dir, ignore_errors=True)
    fail_dir.mkdir(parents=True, exist_ok=True)
    input_path = case_dir / "input.bin"
    saved = []
    if input_path.exists():
        size = input_path.stat().st_size
        if size <= MAX_ARTIFACT_INPUT:
            shutil.copy2(input_path, fail_dir / "input.bin")
            saved.append("input.bin")
        else:
            # Huge edge input: still preserve exact recipe in meta.json and save
            # a sha256; scratch budget avoids storing >32 MiB copies here.
            record["failure_notes"] = record.get("failure_notes", [])
            record["failure_notes"].append(
                f"input.bin not copied ({size} B > {MAX_ARTIFACT_INPUT} B); "
                "rebuild using recipe + case_key"
            )
    for name in (
        "stream.lolz", "stream2.lolz",
        "dec_loly.bin", "dec_refdec.bin",
        "loly.stdout", "loly.stderr",
        "refdec.stdout", "refdec.stderr",
        "oracle.stdout", "oracle.stderr",
        "encode.stdout", "encode.stderr",
        "encode2.stdout", "encode2.stderr",
        "oracle/out.bin",
    ):
        src = case_dir / name
        if src.exists() and src.is_file():
            dst = fail_dir / name
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)
            saved.append(name)
    if leftovers:
        ldir = fail_dir / "leftovers"
        ldir.mkdir(exist_ok=True)
        for rel in leftovers:
            src = case_dir / rel
            dst = ldir / rel
            try:
                if src.is_file():
                    dst.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(src, dst)
                    saved.append("leftovers/" + rel)
                elif src.is_dir():
                    dst.mkdir(parents=True, exist_ok=True)
            except OSError:
                pass
    meta = {
        "case": record,
        "saved_files": saved,
        "reproduce": {
            "loly": str(ctx.loly),
            "refdec": str(ctx.refdec) if ctx.refdec else None,
            "oracle": str(ctx.oracle_script),
            "encoder_template": ctx.encoder_template,
            "decoder_template": ctx.decoder_template,
            "note": "input.bin (when saved) is byte-identical to the failing input; "
                    "commands are in case.<stage>.argv; see repro.sh / repro.txt",
        },
    }
    meta_path = fail_dir / "meta.json"
    meta_path.write_text(json.dumps(meta, indent=2), encoding="utf-8")
    # Plain text commands with the original arguments.
    lines = ["# Failing case " + record["id"], ""]
    for stage in ("encode", "determinism", "loly_decode", "refdec_decode", "oracle_decode"):
        st = record.get(stage) or {}
        argv = st.get("argv")
        if argv:
            lines.append(f"# {stage}:")
            lines.append(shlex.join(argv))
            if st.get("stderr"):
                lines.append("# stderr: " + st["stderr"].splitlines()[0])
            lines.append("")
    (fail_dir / "repro.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
    # Executable convenient repro when input.bin was saved and default loly path works.
    if (fail_dir / "input.bin").exists() and ctx.loly_exists and not ctx.encoder_template:
        qloly = shlex.quote(str(ctx.loly))
        qref = shlex.quote(str(ctx.refdec or ""))
        qoracle = shlex.quote(str(ctx.oracle_script))
        opts = shlex.join(record.get("options", []))
        script_lines = [
            "#!/bin/sh",
            "set -u",
            "HERE=$(CDPATH= cd -- \"$(dirname -- \"$0\")\" && pwd)",
            "cd \"$HERE\" || exit 1",
            f"LOLY={qloly}",
            f"REFDEC={qref}",
            f"ORACLE={qoracle}",
            f"\"$LOLY\" a -q -f {opts} -o repro.lolz input.bin",
            "echo \"encoder rc=$?\"",
            "\"$LOLY\" x -q -f -o repro.loly.bin repro.lolz || true",
            "if [ -f repro.loly.bin ]; then cmp input.bin repro.loly.bin && echo 'loly decode: exact'; fi",
            f"[ -z \"$REFDEC\" ] || \"{shlex.quote(ctx.python)}\" -I \"$REFDEC\" repro.lolz repro.refdec.bin || true",
            "if [ -f repro.refdec.bin ]; then cmp input.bin repro.refdec.bin && echo 'refdec: exact'; fi",
            "rm -rf repro.oracle && mkdir -p repro.oracle && cp repro.lolz repro.oracle/packed.lolz",
            "(cd repro.oracle && \"$ORACLE\" unpack packed.lolz out.bin) || true",
            "if [ -f repro.oracle/out.bin ]; then cmp input.bin repro.oracle/out.bin && echo 'oracle: exact'; fi",
        ]
        repro_sh = fail_dir / "repro.sh"
        repro_sh.write_text("\n".join(script_lines) + "\n", encoding="utf-8")
        try:
            repro_sh.chmod(0o755)
        except OSError:
            pass
    record["failure_dir"] = str(fail_dir)
    return fail_dir


def process_case(ctx: Context, spec: dict, run_root: Path, oracle_selected: bool):
    case_dir = run_root / spec["id"]
    case_dir.mkdir(parents=True, exist_ok=True)
    input_path = case_dir / "input.bin"
    record = {
        "id": spec["id"],
        "source": spec["source"],
        "content": spec["content"],
        "size": spec["size"],
        "input_sha256": None,
        "options": list(spec["options"]),
        "tags": list(spec.get("tags", [])),
        "recipe": spec.get("recipe"),
        "oracle_selected": bool(oracle_selected),
        "failures": [],
        "warnings": [],
        "verdict": "FAIL",
        "failure_dir": None,
        "temp_leftovers": [],
    }
    # Deterministically generate and save input.
    gen_rng = rng_for(spec["key"])
    data = make_content(spec["content"], spec["size"], gen_rng, spec["key"])
    if len(data) != spec["size"]:
        # Generator truncation/rounding bug in tool itself; flag and still use data.
        record["input_generation_error"] = f"generated {len(data)} B for requested {spec['size']} B"
    input_path.write_bytes(data)
    del data
    input_size = input_path.stat().st_size
    input_sha = sha256_file(input_path)
    record["input_sha256"] = input_sha
    record["in_bytes"] = input_size
    record["metrics"] = {
        "in_bytes": input_size,
        "stream_bytes": None,
        "ratio": None,
        "ratio_pct": None,
        "overhead": None,
    }
    if record.get("input_generation_error"):
        add_failure(record, "tool_input_generation_size_mismatch",
                    record["input_generation_error"])

    stream_path = case_dir / "stream.lolz"
    stream2_path = case_dir / "stream2.lolz"
    enc_run = None
    enc2_run = None

    # --- encode ------------------------------------------------------------
    argv = ctx.encoder_argv(spec, input_path, stream_path)
    t0 = time.perf_counter()
    enc_run = run_argv(argv, cwd=case_dir, timeout=ctx.timeout)
    enc_record = stage_result_record("encode", enc_run)
    enc_record["stream_exists"] = stream_path.exists()
    enc_record["stream_regular"] = stream_path.is_file() if stream_path.exists() else False
    stream_size = stream_path.stat().st_size if stream_path.is_file() else None
    stream_sha = sha256_file(stream_path) if stream_path.is_file() and stream_size is not None else None
    enc_record["stream_bytes"] = stream_size
    enc_record["stream_sha256"] = stream_sha
    enc_record["input_unchanged"] = (sha256_file(input_path) == input_sha)
    record["encode"] = enc_record
    record["encode_wall_ms"] = elapsed_ms_since(t0)

    enc_ok = True
    if enc_run["timed_out"]:
        add_failure(record, "encoder_timeout", f"{enc_run['elapsed_ms']} ms")
        enc_ok = False
    elif enc_run["returncode"] is not None and enc_run["returncode"] < 0:
        add_failure(record, "encoder_crash_signal",
                    f"signal {enc_run['signal']} rc={enc_run['returncode']}")
        enc_ok = False
    elif enc_run["returncode"] != 0:
        add_failure(record, "encoder_exit", f"exit code {enc_run['returncode']}")
        if enc_run["returncode"] == 3:
            add_failure(record, "encoder_internal_error", enc_run["stderr"][:300])
        enc_ok = False
    if not enc_record["stream_exists"]:
        add_failure(record, "encoder_no_output")
        enc_ok = False
    elif not enc_record["stream_regular"]:
        add_failure(record, "encoder_output_not_regular")
        enc_ok = False
    elif stream_size == 0:
        add_failure(record, "encoder_empty_stream", "stream file is 0 bytes")
        enc_ok = False
    if not enc_record["input_unchanged"]:
        add_failure(record, "input_modified", "input bytes changed during encode")
        enc_ok = False
    if enc_ok and enc_run["returncode"] == 0:
        if enc_run["stdout"].strip():
            add_warning(record, "encoder_unexpected_stdout", enc_run["stdout"][:200])
        if enc_run["stderr"].strip():
            add_warning(record, "encoder_unexpected_stderr", enc_run["stderr"][:200])
    if enc_run["returncode"] not in (0,) and stream_path.exists():
        add_failure(record, "encoder_left_output_on_error", str(stream_path.name))

    if stream_size is not None:
        record["metrics"]["stream_bytes"] = stream_size
        if input_size > 0:
            ratio = stream_size / input_size
            record["metrics"]["ratio"] = round(ratio, 6)
            record["metrics"]["ratio_pct"] = round(ratio * 100.0, 3)
        record["metrics"]["overhead"] = stream_size - input_size

    # --- determinism (second encode with same input/options) ---------------
    det_enabled = not ctx.args.no_determinism
    det_checked = False
    det_identical = None
    det_record = {"checked": False}
    if det_enabled and enc_ok and stream_path.is_file() and stream_size and stream_size > 0:
        det_checked = True
        argv2 = ctx.encoder_argv(spec, input_path, stream2_path)
        t0 = time.perf_counter()
        enc2_run = run_argv(argv2, cwd=case_dir, timeout=ctx.timeout)
        det_record = stage_result_record("determinism", enc2_run)
        det_record["checked"] = True
        det_record["stream2_exists"] = stream2_path.is_file()
        det_record["stream2_bytes"] = stream2_path.stat().st_size if stream2_path.is_file() else None
        det_record["input_unchanged"] = (sha256_file(input_path) == input_sha)
        record["determinism"] = det_record
        record["determinism_wall_ms"] = elapsed_ms_since(t0)
        if enc2_run["timed_out"]:
            add_failure(record, "determinism_encoder_timeout", f"{enc2_run['elapsed_ms']} ms")
            det_identical = False
        elif enc2_run["returncode"] is not None and enc2_run["returncode"] < 0:
            add_failure(record, "determinism_encoder_crash_signal",
                        f"signal {enc2_run['signal']} rc={enc2_run['returncode']}")
            det_identical = False
        elif enc2_run["returncode"] != 0:
            add_failure(record, "determinism_encoder_exit",
                        f"exit code {enc2_run['returncode']}")
            det_identical = False
        elif not det_record["stream2_exists"]:
            add_failure(record, "determinism_encoder_no_output")
            det_identical = False
        else:
            cmp = files_identical(stream_path, stream2_path)
            det_record["comparison"] = cmp
            det_identical = cmp["identical"]
            if not det_identical:
                add_failure(record, "nondeterministic_stream",
                            f"first diff at {cmp.get('first_diff')}")
        if not det_record["input_unchanged"]:
            add_failure(record, "input_modified_during_determinism_encode")
    else:
        det_record = {
            "checked": False,
            "reason": "disabled" if not det_enabled else "encoder_failed_or_no_stream",
        }
        record["determinism"] = det_record
        record["determinism_wall_ms"] = None
    record["determinism_checked"] = det_checked
    record["determinism_identical"] = det_identical

    # --- loly decode -------------------------------------------------------
    dec_loly_path = case_dir / "dec_loly.bin"
    if enc_ok and stream_path.is_file() and stream_size:
        run = run_argv(ctx.decoder_argv(stream_path, dec_loly_path), cwd=case_dir,
                       timeout=ctx.timeout)
        info = compare_to_input(input_path, input_size, input_sha, dec_loly_path)
        rec = stage_result_record("loly_decode", run, info)
        record["loly_decode"] = rec
        if run["timed_out"]:
            add_failure(record, "loly_timeout", f"{run['elapsed_ms']} ms")
        elif run["returncode"] is not None and run["returncode"] < 0:
            add_failure(record, "loly_crash_signal",
                        f"signal {run['signal']} rc={run['returncode']}")
        elif run["returncode"] != 0:
            add_failure(record, "loly_exit", f"exit code {run['returncode']}")
        if not info["exists"]:
            add_failure(record, "loly_no_output", info.get("error"))
        elif run["returncode"] == 0 and not info["match"]:
            add_failure(record, "loly_mismatch",
                        f"out_bytes={info.get('out_bytes')} first_diff={info.get('first_diff')}")
        if run["returncode"] != 0 and info["exists"]:
            add_failure(record, "loly_left_output_on_error")
    else:
        record["loly_decode"] = {"checked": False, "reason": "encoder_failed_or_no_stream"}

    # --- refdec decode -----------------------------------------------------
    dec_ref_path = case_dir / "dec_refdec.bin"
    if ctx.refdec and enc_ok and stream_path.is_file() and stream_size:
        run = run_argv(ctx.refdec_argv(stream_path, dec_ref_path), cwd=case_dir,
                       timeout=ctx.timeout)
        info = compare_to_input(input_path, input_size, input_sha, dec_ref_path)
        rec = stage_result_record("refdec_decode", run, info)
        record["refdec_decode"] = rec
        if run["timed_out"]:
            add_failure(record, "refdec_timeout", f"{run['elapsed_ms']} ms")
        elif run["returncode"] is not None and run["returncode"] < 0:
            add_failure(record, "refdec_crash_signal",
                        f"signal {run['signal']} rc={run['returncode']}")
        elif run["returncode"] != 0:
            add_failure(record, "refdec_exit", f"exit code {run['returncode']}")
            if "Traceback (most recent call last)" in run["stderr"]:
                add_failure(record, "refdec_traceback", run["stderr"][-300:])
        if not info["exists"]:
            add_failure(record, "refdec_no_output", info.get("error"))
        elif run["returncode"] == 0 and not info["match"]:
            add_failure(record, "refdec_mismatch",
                        f"out_bytes={info.get('out_bytes')} first_diff={info.get('first_diff')}")
        if run["returncode"] != 0 and info["exists"]:
            add_failure(record, "refdec_left_output_on_error")
    else:
        record["refdec_decode"] = {"checked": False, "reason": "encoder_failed_or_no_stream" if ctx.refdec else "no_refdec"}

    # --- original oracle decode (selected subset / --oracle) ---------------
    if oracle_selected and enc_ok and stream_path.is_file() and stream_size:
        oracle_dir = case_dir / "oracle"
        oracle_dir.mkdir(parents=True, exist_ok=True)
        shutil.copy2(stream_path, oracle_dir / "packed.lolz")
        run = run_argv(ctx.oracle_argv(oracle_dir), cwd=oracle_dir,
                       timeout=ctx.oracle_timeout)
        oracle_out = oracle_dir / "out.bin"
        info = compare_to_input(input_path, input_size, input_sha, oracle_out)
        rec = stage_result_record("oracle_decode", run, info)
        record["oracle_decode"] = rec
        oracle_fail = None
        if run["timed_out"]:
            oracle_fail = ("oracle_timeout", f"{run['elapsed_ms']} ms")
        elif run["returncode"] is not None and run["returncode"] < 0:
            oracle_fail = ("oracle_crash_signal",
                           f"signal {run['signal']} rc={run['returncode']}")
        elif run["returncode"] != 0:
            oracle_fail = ("oracle_exit", f"exit code {run['returncode']}")
        if oracle_fail is None and not info["exists"]:
            oracle_fail = ("oracle_no_output", info.get("error"))
        if oracle_fail is None and run["returncode"] == 0 and not info["match"]:
            oracle_fail = ("oracle_mismatch",
                           f"out_bytes={info.get('out_bytes')} first_diff={info.get('first_diff')}")
        if oracle_fail is None and run["returncode"] != 0 and info["exists"]:
            oracle_fail = ("oracle_left_output_on_error", None)
        if oracle_fail:
            code, detail = oracle_fail
            # Known original-decoder defect: type-0x3e (detect off) streams
            # crash/hang the original cls-lolz decoder. Only when loly+refdec
            # both passed and the failure is not a wrong-output mismatch.
            loly_ok = not any(f["code"].startswith("loly_") for f in record["failures"])
            ref_ok = not any(f["code"].startswith("refdec_") for f in record["failures"])
            if detect_off_requested(spec["options"]) and loly_ok and ref_ok and code != "oracle_mismatch":
                add_warning(record, "oracle_known_detect_off_defect",
                            f"{code}: {detail}" if detail else code)
            else:
                add_failure(record, code, detail)
    elif oracle_selected:
        record["oracle_decode"] = {"checked": False, "reason": "encoder_failed_or_no_stream"}
    else:
        record["oracle_decode"] = {"checked": False, "selected": False}

    # --- final checks: temp leftovers, metrics, verdict --------------------
    leftovers = find_temp_leftovers(case_dir)
    record["temp_leftovers"] = leftovers
    if leftovers:
        add_failure(record, "temp_leftover", ", ".join(leftovers[:20]))
    if record["failures"]:
        record["verdict"] = "FAIL"
    elif record["warnings"]:
        record["verdict"] = "WARN"
    else:
        record["verdict"] = "PASS"
    record["pass"] = record["verdict"] in ("PASS", "WARN")

    if record["verdict"] == "FAIL":
        save_failure_artifacts(ctx, case_dir, record, leftovers)
    if not ctx.keep_cases:
        shutil.rmtree(case_dir, ignore_errors=True)
    return record


# ---------------------------------------------------------------------------
# encoder CLI smoke checks
# ---------------------------------------------------------------------------


def cli_result(cid, name, errors, observed):
    return {
        "id": cid,
        "name": name,
        "ok": not errors,
        "status": "PASS" if not errors else "FAIL",
        "errors": errors,
        "observed": observed,
    }


def cli_check_dry_run(ctx, base_dir):
    cid = "cli_dry_run_no_files"
    d = base_dir / cid
    d.mkdir(parents=True, exist_ok=True)
    errors = []
    observed = {}
    inp = d / "in.bin"
    inp.write_bytes((b"dry-run payload 0123456789\n" * 100))
    sha = sha256_file(inp)
    out = d / "dry.lolz"
    run = run_argv([str(ctx.loly), "a", "-q", "--dry-run", "--stats", "--json",
                    "-o", str(out), str(inp)], cwd=d, timeout=ctx.timeout)
    observed["returncode"] = run["returncode"]
    observed["elapsed_ms"] = run["elapsed_ms"]
    if run["returncode"] != 0:
        errors.append(f"exit code {run['returncode']}")
    if run["timed_out"]:
        errors.append("timeout")
    objs = None
    try:
        objs = parse_json_lines(run["stdout"])
    except Exception as exc:
        errors.append(f"JSON parse failed: {exc}")
    if objs is not None:
        observed["json_objects"] = len(objs)
        if len(objs) != 2:
            errors.append(f"expected 2 JSON lines, got {len(objs)}")
        else:
            per, summary = objs
            if not per.get("ok"):
                errors.append("per-file ok is not true")
            if per.get("command") != "a":
                errors.append("command != a")
            if per.get("dry_run") is not True:
                errors.append("dry_run flag missing/not true")
            if per.get("in_bytes") != len(inp.read_bytes()):
                errors.append("in_bytes mismatch")
            if not isinstance(per.get("out_bytes"), int) or per.get("out_bytes", 0) <= 0:
                errors.append("out_bytes missing or not positive")
            stats = per.get("stats")
            if not isinstance(stats, dict):
                errors.append("stats object missing")
            else:
                for k in ("codec_ms", "verify_ms", "write_ms", "total_ms"):
                    if not isinstance(stats.get(k), (int, float)):
                        errors.append(f"stats.{k} missing/not numeric")
                if stats.get("verify_ms", 1) != 0:
                    errors.append("dry-run verify_ms is not zero")
            if summary.get("summary", {}).get("exit_code") != 0:
                errors.append("summary exit_code != 0")
            if summary.get("summary", {}).get("ok") != 1:
                errors.append("summary ok != 1")
    if out.exists():
        errors.append("dry-run created output file")
    if sha256_file(inp) != sha:
        errors.append("input modified")
    left = find_temp_leftovers(d)
    if left:
        errors.append("temp leftovers: " + ", ".join(left))
    observed["temp_leftovers"] = left
    observed["stdout"] = truncate_text(run["stdout"])
    observed["stderr"] = truncate_text(run["stderr"])
    if not ctx.keep_cases:
        shutil.rmtree(d, ignore_errors=True)
    return cli_result(cid, "dry-run creates no files, JSON/stats parse", errors, observed)


def cli_check_json_stats(ctx, base_dir):
    cid = "cli_json_stats"
    d = base_dir / cid
    d.mkdir(parents=True, exist_ok=True)
    errors = []
    observed = {}
    inp = d / "in.bin"
    inp.write_bytes((b"json stats payload 0123456789 abcdef\n" * 80))
    sha = sha256_file(inp)
    out = d / "out.lolz"
    run = run_argv([str(ctx.loly), "a", "-q", "-f", "--stats", "--json",
                    "-o", str(out), str(inp)], cwd=d, timeout=ctx.timeout)
    observed["returncode"] = run["returncode"]
    observed["elapsed_ms"] = run["elapsed_ms"]
    if run["returncode"] != 0:
        errors.append(f"exit code {run['returncode']}")
    if run["timed_out"]:
        errors.append("timeout")
    if run["stdout"].strip():
        try:
            objs = parse_json_lines(run["stdout"])
            if len(objs) != 2:
                errors.append(f"expected 2 JSON lines, got {len(objs)}")
            else:
                per, summary = objs
                if per.get("ok") is not True:
                    errors.append("ok not true")
                if per.get("command") != "a":
                    errors.append("command != a")
                if per.get("output") != str(out):
                    errors.append("output path mismatch")
                if per.get("in_bytes") != inp.stat().st_size:
                    errors.append("in_bytes mismatch")
                if not out.exists() or per.get("out_bytes") != out.stat().st_size:
                    errors.append("out_bytes does not match actual stream size")
                stats = per.get("stats")
                if not isinstance(stats, dict):
                    errors.append("stats missing")
                else:
                    for k in ("codec_ms", "verify_ms", "write_ms", "total_ms"):
                        if not isinstance(stats.get(k), (int, float)) or stats.get(k, -1) < 0:
                            errors.append(f"stats.{k} missing/invalid")
                    if stats.get("total_ms", 0) <= 0:
                        errors.append("stats.total_ms not positive")
                    if stats.get("verify_ms", 0) <= 0:
                        errors.append("stats.verify_ms is zero with verification enabled")
                s = summary.get("summary", {})
                if s.get("command") != "a" or s.get("files") != 1 or s.get("ok") != 1:
                    errors.append("summary fields mismatch")
                if s.get("errors") != 0 or s.get("exit_code") != 0:
                    errors.append("summary errors/exit_code mismatch")
        except Exception as exc:
            errors.append(f"JSON parse failed: {exc}")
    else:
        errors.append("stdout is empty (expected JSON)")
    if not out.is_file():
        errors.append("output missing")
    else:
        dec = d / "dec.bin"
        r2 = run_argv(ctx.decoder_argv(out, dec), cwd=d, timeout=ctx.timeout)
        info = compare_to_input(inp, inp.stat().st_size, sha, dec)
        if r2["returncode"] != 0 or not info["match"]:
            errors.append("decoded output does not match input")
    if sha256_file(inp) != sha:
        errors.append("input modified")
    left = find_temp_leftovers(d)
    if left:
        errors.append("temp leftovers: " + ", ".join(left))
    observed["temp_leftovers"] = left
    observed["stdout"] = truncate_text(run["stdout"])
    if not ctx.keep_cases:
        shutil.rmtree(d, ignore_errors=True)
    return cli_result(cid, "JSON/stats parse and out_bytes agreement", errors, observed)


def cli_check_no_verify_json(ctx, base_dir):
    cid = "cli_no_verify_json"
    d = base_dir / cid
    d.mkdir(parents=True, exist_ok=True)
    errors = []
    observed = {}
    inp = d / "in.bin"
    inp.write_bytes((b"no-verify payload 0123456789\n" * 100))
    sha = sha256_file(inp)
    out = d / "out.lolz"
    run = run_argv([str(ctx.loly), "a", "-q", "-f", "--no-verify", "--stats", "--json",
                    "-o", str(out), str(inp)], cwd=d, timeout=ctx.timeout)
    observed["returncode"] = run["returncode"]
    if run["returncode"] != 0:
        errors.append(f"exit code {run['returncode']}")
    objs = None
    try:
        objs = parse_json_lines(run["stdout"])
    except Exception as exc:
        errors.append(f"JSON parse failed: {exc}")
    if objs is not None:
        if len(objs) != 2:
            errors.append(f"expected 2 JSON lines, got {len(objs)}")
        else:
            per, summary = objs
            stats = per.get("stats", {})
            if not per.get("ok"):
                errors.append("ok not true")
            if stats.get("verify_ms") != 0:
                errors.append("verify_ms != 0 with --no-verify")
            if not out.is_file() or per.get("out_bytes") != out.stat().st_size:
                errors.append("out_bytes mismatch")
    if out.is_file():
        dec = d / "dec.bin"
        r2 = run_argv(ctx.decoder_argv(out, dec), cwd=d, timeout=ctx.timeout)
        info = compare_to_input(inp, inp.stat().st_size, sha, dec)
        if r2["returncode"] != 0 or not info["match"]:
            errors.append("stream not valid after --no-verify")
    else:
        errors.append("output missing")
    left = find_temp_leftovers(d)
    if left:
        errors.append("temp leftovers: " + ", ".join(left))
    observed["stdout"] = truncate_text(run["stdout"])
    observed["stderr"] = truncate_text(run["stderr"])
    if not ctx.keep_cases:
        shutil.rmtree(d, ignore_errors=True)
    return cli_result(cid, "--no-verify accepted and stream valid", errors, observed)


def cli_check_default_naming(ctx, base_dir):
    cid = "cli_default_output_naming"
    d = base_dir / cid
    d.mkdir(parents=True, exist_ok=True)
    errors = []
    observed = {}
    for stem, data in (("sample.bin", b"default naming payload\n" * 50),
                       ("trick.lolz", b"input already ends in .lolz\n" * 40)):
        inp = d / stem
        inp.write_bytes(data)
        sha = sha256_file(inp)
        run = run_argv([str(ctx.loly), "a", "-q", "-f", str(inp)], cwd=d,
                       timeout=ctx.timeout)
        expected = d / (stem + ".lly")
        observed[stem + "_rc"] = run["returncode"]
        if run["returncode"] != 0:
            errors.append(f"{stem}: exit code {run['returncode']}")
        if not expected.is_file():
            errors.append(f"{stem}: expected default output {expected.name} missing")
            continue
        dec = d / (stem + ".dec")
        r2 = run_argv(ctx.decoder_argv(expected, dec), cwd=d, timeout=ctx.timeout)
        info = compare_to_input(inp, len(data), sha, dec)
        if r2["returncode"] != 0 or not info["match"]:
            errors.append(f"{stem}: default output does not decode exact")
    left = find_temp_leftovers(d)
    if left:
        errors.append("temp leftovers: " + ", ".join(left))
    observed["temp_leftovers"] = left
    if not ctx.keep_cases:
        shutil.rmtree(d, ignore_errors=True)
    return cli_result(cid, "default output naming (incl. .lolz input suffix -> .lly)", errors, observed)


def cli_check_force_and_refusal(ctx, base_dir):
    cid = "cli_force_and_refusal"
    d = base_dir / cid
    d.mkdir(parents=True, exist_ok=True)
    errors = []
    observed = {}
    inp = d / "in.bin"
    payload = b"force overwrite payload 0123456789\n" * 80
    inp.write_bytes(payload)
    sha = sha256_file(inp)
    out = d / "out.lolz"
    sentinel = b"SENTINEL-EXISTING-OUTPUT-DO-NOT-TOUCH"
    out.write_bytes(sentinel)
    # Without -f: refuse, leave sentinel unchanged, no temp files.
    r1 = run_argv([str(ctx.loly), "a", "-q", "-o", str(out), str(inp)], cwd=d,
                  timeout=ctx.timeout)
    observed["refuse_rc"] = r1["returncode"]
    observed["refuse_stderr"] = truncate_text(r1["stderr"])
    if r1["returncode"] != 1:
        errors.append(f"refusal exit code {r1['returncode']} != 1")
    if "already exists" not in r1["stderr"]:
        errors.append("refusal stderr lacks 'already exists'")
    if out.read_bytes() != sentinel:
        errors.append("existing output modified without -f")
    left1 = find_temp_leftovers(d)
    if left1:
        errors.append("temp leftovers after refusal: " + ", ".join(left1))
    observed["refuse_temp_leftovers"] = left1
    # With -f: replace and decode exact.
    r2 = run_argv([str(ctx.loly), "a", "-q", "-f", "-o", str(out), str(inp)], cwd=d,
                  timeout=ctx.timeout)
    observed["force_rc"] = r2["returncode"]
    if r2["returncode"] != 0:
        errors.append(f"force exit code {r2['returncode']}")
    if out.read_bytes() == sentinel:
        errors.append("output not replaced with -f")
    if out.is_file():
        dec = d / "dec.bin"
        r3 = run_argv(ctx.decoder_argv(out, dec), cwd=d, timeout=ctx.timeout)
        info = compare_to_input(inp, len(payload), sha, dec)
        if r3["returncode"] != 0 or not info["match"]:
            errors.append("forced output does not decode exact")
    left2 = find_temp_leftovers(d)
    if left2:
        errors.append("temp leftovers after force: " + ", ".join(left2))
    observed["force_temp_leftovers"] = left2
    if not ctx.keep_cases:
        shutil.rmtree(d, ignore_errors=True)
    return cli_result(cid, "-f overwrite and no-clobber refusal", errors, observed)


def cli_check_json_error_shape(ctx, base_dir):
    cid = "cli_json_error_shape"
    d = base_dir / cid
    d.mkdir(parents=True, exist_ok=True)
    errors = []
    observed = {}
    inp = d / "in.bin"
    inp.write_bytes(b"json error shape payload\n" * 50)
    out = d / "out.lolz"
    sentinel = b"EXISTING-SENTINEL"
    out.write_bytes(sentinel)
    run = run_argv([str(ctx.loly), "a", "-q", "--json", "-o", str(out), str(inp)],
                   cwd=d, timeout=ctx.timeout)
    observed["returncode"] = run["returncode"]
    observed["stdout"] = truncate_text(run["stdout"])
    observed["stderr"] = truncate_text(run["stderr"])
    if run["returncode"] != 1:
        errors.append(f"exit code {run['returncode']} != 1")
    try:
        objs = parse_json_lines(run["stdout"])
        if len(objs) != 2:
            errors.append(f"expected 2 JSON lines, got {len(objs)}")
        else:
            per, summary = objs
            if per.get("ok") is not False:
                errors.append("per-file ok is not false")
            if "already exists" not in per.get("error", ""):
                errors.append("per-file error lacks 'already exists'")
            if summary.get("summary", {}).get("exit_code") != 1:
                errors.append("summary exit_code != 1")
            if summary.get("summary", {}).get("errors") != 1:
                errors.append("summary errors != 1")
    except Exception as exc:
        errors.append(f"JSON parse failed: {exc}")
    if out.read_bytes() != sentinel:
        errors.append("existing output modified on JSON error")
    left = find_temp_leftovers(d)
    if left:
        errors.append("temp leftovers: " + ", ".join(left))
    observed["temp_leftovers"] = left
    if not ctx.keep_cases:
        shutil.rmtree(d, ignore_errors=True)
    return cli_result(cid, "JSON error object shape on refusal", errors, observed)


def cli_check_space_options(ctx, base_dir):
    cid = "cli_space_separated_options"
    d = base_dir / cid
    d.mkdir(parents=True, exist_ok=True)
    errors = []
    observed = {}
    inp = d / "in.bin"
    payload = (b"space separated option payload 0123456789\n" * 120)
    inp.write_bytes(payload)
    sha = sha256_file(inp)
    out = d / "out.lolz"
    argv = [
        str(ctx.loly), "a", "-q", "-f",
        "--level", "4", "--dict", "16M", "--block-size", "2M",
        "--lmode", "1", "--parser-paths", "8",
        "--ldmf", "off", "--ldmf-min-len", "5", "--ldmf-memory", "0",
        "--ldmf-parser", "0", "--detect", "off", "--oh", "10", "--os", "5",
        "--fba", "256", "--fbb", "0", "--threads", "2", "--no-verify",
        "-o", str(out), str(inp),
    ]
    run = run_argv(argv, cwd=d, timeout=ctx.timeout)
    observed["returncode"] = run["returncode"]
    observed["stderr"] = truncate_text(run["stderr"])
    if run["returncode"] != 0:
        errors.append(f"exit code {run['returncode']}")
    if not out.is_file():
        errors.append("output missing")
    else:
        dec = d / "dec.bin"
        r2 = run_argv(ctx.decoder_argv(out, dec), cwd=d, timeout=ctx.timeout)
        info = compare_to_input(inp, len(payload), sha, dec)
        if r2["returncode"] != 0 or not info["match"]:
            errors.append("output does not decode exact")
    left = find_temp_leftovers(d)
    if left:
        errors.append("temp leftovers: " + ", ".join(left))
    observed["temp_leftovers"] = left
    if not ctx.keep_cases:
        shutil.rmtree(d, ignore_errors=True)
    return cli_result(cid, "space-separated option values accepted", errors, observed)


def cli_check_stale_temps(ctx, base_dir):
    cid = "cli_stale_temp_cleanup"
    d = base_dir / cid
    d.mkdir(parents=True, exist_ok=True)
    errors = []
    observed = {}
    dead_pid = None
    for pid in range(300000, 1000000):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            dead_pid = pid
            break
        except PermissionError:
            continue
        except OSError:
            dead_pid = pid
            break
    if dead_pid is None:
        if not ctx.keep_cases:
            shutil.rmtree(d, ignore_errors=True)
        return {
            "id": cid,
            "name": "stale .loly-tmp cleanup (--clean-temps)",
            "ok": True,
            "status": "SKIP",
            "errors": [],
            "observed": {"reason": "no dead pid found"},
        }
    inp = d / "in.bin"
    inp.write_bytes(b"stale temp cleanup payload\n" * 80)
    sha = sha256_file(inp)
    out = d / "out.lolz"
    stale = d / f"{TEMP_PREFIX}{dead_pid}-2"
    live = d / f"{TEMP_PREFIX}{os.getpid()}-0"
    fresh = d / f"{TEMP_PREFIX}{dead_pid}-1"
    stale.write_bytes(b"stale-dead-old\n")
    live.write_bytes(b"live-old\n")
    fresh.write_bytes(b"dead-fresh\n")
    old_time = time.time() - 3 * 3600
    for p in (stale, live):
        os.utime(p, (old_time, old_time))
    run = run_argv([str(ctx.loly), "a", "-q", "-f", "--clean-temps", "--stats", "--json",
                    "-o", str(out), str(inp)], cwd=d, timeout=ctx.timeout)
    observed["returncode"] = run["returncode"]
    observed["stdout"] = truncate_text(run["stdout"])
    observed["stderr"] = truncate_text(run["stderr"])
    if run["returncode"] != 0:
        errors.append(f"exit code {run['returncode']}")
    try:
        objs = parse_json_lines(run["stdout"])
        if len(objs) != 2:
            errors.append(f"expected 2 JSON lines, got {len(objs)}")
        else:
            summary = objs[1].get("summary", {})
            if summary.get("temps_removed") != 1:
                errors.append(f"temps_removed={summary.get('temps_removed')} != 1")
    except Exception as exc:
        errors.append(f"JSON parse failed: {exc}")
    observed["stale_removed"] = not stale.exists()
    observed["live_preserved"] = live.exists()
    observed["fresh_preserved"] = fresh.exists()
    if stale.exists():
        errors.append("stale dead-pid old temp was not removed")
    if not live.exists():
        errors.append("live-pid old temp was removed")
    if not fresh.exists():
        errors.append("fresh dead-pid temp was removed")
    if out.is_file():
        dec = d / "dec.bin"
        r2 = run_argv(ctx.decoder_argv(out, dec), cwd=d, timeout=ctx.timeout)
        info = compare_to_input(inp, inp.stat().st_size, sha, dec)
        if r2["returncode"] != 0 or not info["match"]:
            errors.append("output does not decode exact")
    else:
        errors.append("output missing")
    if not ctx.keep_cases:
        shutil.rmtree(d, ignore_errors=True)
    return cli_result(cid, "stale .loly-tmp cleanup (--clean-temps)", errors, observed)


def cli_check_signal_cleanup(ctx, base_dir):
    cid = "cli_signal_temp_cleanup"
    d = base_dir / cid
    d.mkdir(parents=True, exist_ok=True)
    errors = []
    observed = {}
    inp = d / "in.bin"
    # 16 MiB random input takes long enough under the encoder to signal reliably.
    inp.write_bytes(shake_bytes("signal-cleanup-input", 16 * MiB))
    sha = sha256_file(inp)
    out = d / "out.lolz"
    proc = None
    try:
        proc = subprocess.Popen(
            [str(ctx.loly), "a", "-q", "-f", "-o", str(out), str(inp)],
            cwd=str(d),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
        temp_seen = None
        deadline = time.time() + 8.0
        while time.time() < deadline:
            if proc.poll() is not None:
                break
            temps = [p for p in d.iterdir() if p.name.startswith(TEMP_PREFIX)]
            if temps:
                temp_seen = temps[0].name
                break
            time.sleep(0.01)
        observed["temp_seen"] = temp_seen
        if temp_seen is None:
            if proc.poll() is not None:
                errors.append(f"process exited before temp appeared (rc={proc.returncode})")
            else:
                errors.append("temporary file was not observed before timeout")
        if proc.poll() is None:
            proc.send_signal(signal.SIGTERM)
        try:
            out_b, err_b = proc.communicate(timeout=20.0)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except Exception:
                proc.kill()
            out_b, err_b = proc.communicate()
            errors.append("process did not stop within 20 s after SIGTERM")
        observed["returncode"] = proc.returncode
        observed["stderr"] = truncate_text(decode_utf8(err_b or b""))
        if proc.returncode != 143:
            errors.append(f"exit code {proc.returncode} != 143 (128+SIGTERM)")
        if out.exists():
            errors.append("output published despite SIGTERM")
        left = find_temp_leftovers(d)
        observed["temp_leftovers"] = left
        if left:
            errors.append("temp leftovers after SIGTERM: " + ", ".join(left))
        if sha256_file(inp) != sha:
            errors.append("input modified")
    except Exception as exc:
        errors.append(f"signal test setup/run failed: {exc}")
        if proc is not None and proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except Exception:
                pass
    if not ctx.keep_cases:
        shutil.rmtree(d, ignore_errors=True)
    return cli_result(cid, "SIGTERM abort cleans temp and exits 143", errors, observed)


CLI_CHECKS = [
    cli_check_dry_run,
    cli_check_json_stats,
    cli_check_no_verify_json,
    cli_check_default_naming,
    cli_check_force_and_refusal,
    cli_check_json_error_shape,
    cli_check_space_options,
    cli_check_stale_temps,
    cli_check_signal_cleanup,
]


# ---------------------------------------------------------------------------
# summaries and reports
# ---------------------------------------------------------------------------


def timing_stats(values):
    vals = [v for v in values if isinstance(v, (int, float))]
    if not vals:
        return {"count": 0, "total_ms": 0.0, "mean_ms": None,
                "median_ms": None, "max_ms": None, "min_ms": None}
    return {
        "count": len(vals),
        "total_ms": round(sum(vals), 3),
        "mean_ms": round(statistics.mean(vals), 3),
        "median_ms": round(statistics.median(vals), 3),
        "max_ms": round(max(vals), 3),
        "min_ms": round(min(vals), 3),
    }


def compute_summary(cases, cli_checks, elapsed_s, planned_cases, loly_path):
    run_cases = len(cases)
    passed = sum(1 for c in cases if c["verdict"] == "PASS")
    warned = sum(1 for c in cases if c["verdict"] == "WARN")
    failed = sum(1 for c in cases if c["verdict"] == "FAIL")
    by_source = {}
    for c in cases:
        src = c["source"]
        by_source.setdefault(src, {"total": 0, "pass": 0, "warn": 0, "fail": 0})
        by_source[src]["total"] += 1
        if c["verdict"] == "PASS":
            by_source[src]["pass"] += 1
        elif c["verdict"] == "WARN":
            by_source[src]["warn"] += 1
        else:
            by_source[src]["fail"] += 1
    fail_by_code = {}
    fail_by_stage = {"encoder": 0, "determinism": 0, "loly": 0, "refdec": 0, "oracle": 0, "temp": 0}
    for c in cases:
        for f in c["failures"]:
            code = f["code"]
            fail_by_code[code] = fail_by_code.get(code, 0) + 1
            if code.startswith("encoder_") or code.startswith("input_modified"):
                stage = "encoder"
            elif code.startswith("determinism_") or code == "nondeterministic_stream":
                stage = "determinism"
            elif code.startswith("loly_") or code.startswith("loly"):
                stage = "loly"
            elif code.startswith("refdec_"):
                stage = "refdec"
            elif code.startswith("oracle_"):
                stage = "oracle"
            elif code.startswith("temp_"):
                stage = "temp"
            else:
                stage = "other"
            fail_by_stage[stage] = fail_by_stage.get(stage, 0) + 1
    warn_by_code = {}
    for c in cases:
        for w in c["warnings"]:
            code = w["code"]
            warn_by_code[code] = warn_by_code.get(code, 0) + 1

    encode_fail_count = sum(
        1 for c in cases
        if any(f["code"].startswith("encoder_") or f["code"].startswith("input_modified")
               for f in c["failures"])
    )
    crashes = 0
    timeouts = 0
    input_modified_cases = 0
    temp_leak_cases = sum(1 for c in cases if c["temp_leftovers"])
    for c in cases:
        if any(f["code"].startswith("input_modified") for f in c["failures"]):
            input_modified_cases += 1
        for st_name in ("encode", "determinism", "loly_decode", "refdec_decode", "oracle_decode"):
            st = c.get(st_name) or {}
            if not st.get("checked"):
                continue
            if st.get("timed_out"):
                timeouts += 1
            if st.get("returncode") is not None and st.get("returncode") < 0:
                crashes += 1

    oracle_records = [c for c in cases if c.get("oracle_decode", {}).get("checked")]
    oracle_pass = sum(
        1 for c in oracle_records
        if not any(f["code"].startswith("oracle_") for f in c["failures"])
        and not any(w["code"].startswith("oracle_") for w in c["warnings"])
        and c["oracle_decode"].get("output", {}).get("match")
    )
    oracle_fail = sum(
        1 for c in oracle_records
        if any(f["code"].startswith("oracle_") for f in c["failures"])
    )
    oracle_warn = sum(
        1 for c in oracle_records
        if any(w["code"].startswith("oracle_") for w in c["warnings"])
    )
    det_checked = sum(1 for c in cases if c.get("determinism_checked"))
    det_identical = sum(1 for c in cases if c.get("determinism_identical") is True)
    det_diff = [c["id"] for c in cases if c.get("determinism_identical") is False]

    total_in = sum(c.get("in_bytes", 0) for c in cases)
    total_stream = sum(
        c.get("metrics", {}).get("stream_bytes") or 0 for c in cases
    )
    nonempty_cases = [c for c in cases if c.get("in_bytes", 0) > 0]
    total_in_nonempty = sum(c["in_bytes"] for c in nonempty_cases)
    total_stream_nonempty = sum(
        c.get("metrics", {}).get("stream_bytes") or 0 for c in nonempty_cases
    )
    aggregate_ratio = (total_stream / total_in) if total_in > 0 else None

    ratio_entries = []
    for c in cases:
        m = c.get("metrics", {})
        if c.get("in_bytes", 0) > 0 and m.get("ratio") is not None and m.get("stream_bytes") is not None:
            ratio_entries.append({
                "id": c["id"],
                "source": c["source"],
                "content": c["content"],
                "size": c["in_bytes"],
                "stream_bytes": m["stream_bytes"],
                "ratio": m["ratio"],
                "ratio_pct": m["ratio_pct"],
                "overhead": m["overhead"],
                "options": c["options"],
            })
    worst_overall = sorted(ratio_entries, key=lambda x: (-x["ratio"], x["id"]))[:10]
    worst_large = sorted(
        [x for x in ratio_entries if x["size"] >= 64 * KiB],
        key=lambda x: (-x["ratio"], x["id"]),
    )[:10]
    best_overall = sorted(ratio_entries, key=lambda x: (x["ratio"], x["id"]))[:10]
    ratios = [x["ratio"] for x in ratio_entries]
    ratio_stats = {
        "min": round(min(ratios), 6) if ratios else None,
        "median": round(statistics.median(ratios), 6) if ratios else None,
        "max": round(max(ratios), 6) if ratios else None,
    }

    cli_pass = sum(1 for c in cli_checks if c.get("status") == "PASS")
    cli_fail = sum(1 for c in cli_checks if c.get("status") == "FAIL")
    cli_skip = sum(1 for c in cli_checks if c.get("status") == "SKIP")

    enc_times = [c.get("encode_wall_ms") for c in cases if c.get("encode") and not c["encode"].get("timed_out")]
    det_times = [c.get("determinism_wall_ms") for c in cases if c.get("determinism_wall_ms") is not None]
    loly_times = [c.get("loly_decode", {}).get("elapsed_ms") for c in cases
                  if (c.get("loly_decode") or {}).get("checked")]
    ref_times = [c.get("refdec_decode", {}).get("elapsed_ms") for c in cases
                 if (c.get("refdec_decode") or {}).get("checked")]
    oracle_times = [c.get("oracle_decode", {}).get("elapsed_ms") for c in cases
                    if (c.get("oracle_decode") or {}).get("checked")]
    enc_total_s = sum(v for v in enc_times if isinstance(v, (int, float))) / 1000.0
    throughput_mb_s = (total_in / MiB / enc_total_s) if enc_total_s > 0 else None

    failures_detail = [
        {"id": c["id"], "failures": c["failures"], "failure_dir": c.get("failure_dir"),
         "source": c["source"], "content": c["content"], "size": c["in_bytes"],
         "options": c["options"]}
        for c in cases if c["verdict"] == "FAIL"
    ]
    warnings_detail = [
        {"id": c["id"], "warnings": c["warnings"], "source": c["source"],
         "content": c["content"], "size": c["in_bytes"], "options": c["options"]}
        for c in cases if c["warnings"]
    ]

    return {
        "cases_planned": planned_cases,
        "cases_run": run_cases,
        "passed": passed,
        "warned": warned,
        "failed": failed,
        "pass_rate_pct": round(100.0 * passed / run_cases, 3) if run_cases else None,
        "by_source": by_source,
        "fail_by_stage": fail_by_stage,
        "fail_by_code": fail_by_code,
        "warn_by_code": warn_by_code,
        "encoder_failures": encode_fail_count,
        "crashes": crashes,
        "timeouts": timeouts,
        "input_modified_cases": input_modified_cases,
        "temp_leak_cases": temp_leak_cases,
        "determinism": {
            "checked": det_checked,
            "identical": det_identical,
            "different": len(det_diff),
            "different_ids": det_diff,
        },
        "oracle": {
            "checked": len(oracle_records),
            "pass": oracle_pass,
            "fail": oracle_fail,
            "warn_known_defect": oracle_warn,
            "skipped": len(cases) - len(oracle_records),
        },
        "cli": {
            "total": len(cli_checks),
            "pass": cli_pass,
            "fail": cli_fail,
            "skip": cli_skip,
        },
        "totals": {
            "input_bytes": total_in,
            "stream_bytes": total_stream,
            "aggregate_ratio": round(aggregate_ratio, 6) if aggregate_ratio is not None else None,
            "aggregate_ratio_pct": round(aggregate_ratio * 100.0, 3) if aggregate_ratio is not None else None,
            "overhead": total_stream - total_in,
            "input_bytes_nonempty": total_in_nonempty,
            "stream_bytes_nonempty": total_stream_nonempty,
            "aggregate_ratio_nonempty": round(total_stream_nonempty / total_in_nonempty, 6)
            if total_in_nonempty else None,
            "overhead_nonempty": total_stream_nonempty - total_in_nonempty,
        },
        "ratios": ratio_stats,
        "worst_ratios": worst_overall,
        "worst_ratios_ge_64k": worst_large,
        "best_ratios": best_overall,
        "timings_ms": {
            "encoder_first": timing_stats(enc_times),
            "encoder_determinism": timing_stats(det_times),
            "loly_decode": timing_stats(loly_times),
            "refdec_decode": timing_stats(ref_times),
            "oracle_decode": timing_stats(oracle_times),
        },
        "encode_throughput_mb_s": round(throughput_mb_s, 3) if throughput_mb_s is not None else None,
        "wall_elapsed_s": round(elapsed_s, 3),
        "failures": failures_detail,
        "warnings": warnings_detail,
        "loly": str(loly_path),
    }


def format_summary_text(summary, report_path, summary_path):
    s = summary
    lines = []
    lines.append("ENCODE FUZZ SUMMARY")
    lines.append("===================")
    lines.append(
        f"encode cases: {s['cases_run']}/{s['cases_planned']} run "
        f"({s['passed']} PASS, {s['warned']} WARN, {s['failed']} FAIL)"
        + (f" pass_rate={s['pass_rate_pct']}%" if s["pass_rate_pct"] is not None else "")
    )
    for src, d in sorted(s["by_source"].items()):
        lines.append(f"  source {src}: total={d['total']} pass={d['pass']} warn={d['warn']} fail={d['fail']}")
    lines.append(
        "failures by stage: "
        + ", ".join(f"{k}={v}" for k, v in sorted(s["fail_by_stage"].items()))
    )
    if s["fail_by_code"]:
        lines.append(
            "failure codes: "
            + ", ".join(f"{k}={v}" for k, v in sorted(s["fail_by_code"].items()))
        )
    if s["warn_by_code"]:
        lines.append(
            "warning codes: "
            + ", ".join(f"{k}={v}" for k, v in sorted(s["warn_by_code"].items()))
        )
    o = s["oracle"]
    lines.append(
        f"original oracle: checked={o['checked']} pass={o['pass']} fail={o['fail']} "
        f"warn_known_defect={o['warn_known_defect']} skipped={o['skipped']}"
    )
    d = s["determinism"]
    lines.append(
        f"determinism: checked={d['checked']} identical={d['identical']} "
        f"different={d['different']}" + (f" ids={d['different_ids']}" if d["different_ids"] else "")
    )
    lines.append(
        f"robustness: encoder_failures={s['encoder_failures']} crashes={s['crashes']} "
        f"timeouts={s['timeouts']} input_modified_cases={s['input_modified_cases']} "
        f"temp_leak_cases={s['temp_leak_cases']}"
    )
    c = s["cli"]
    lines.append(f"CLI checks: total={c['total']} pass={c['pass']} fail={c['fail']} skip={c['skip']}")
    t = s["totals"]
    lines.append(
        f"totals: input={t['input_bytes']} B stream={t['stream_bytes']} B "
        f"aggregate_ratio={t['aggregate_ratio']} ({t['aggregate_ratio_pct']}%) "
        f"overhead={t['overhead']} B"
    )
    lines.append(f"ratio distribution (nonempty): {s['ratios']}")
    lines.append(f"encode throughput: {s['encode_throughput_mb_s']} MiB/s (first encodes, wall incl. verify)")
    tm = s["timings_ms"]
    for key in ("encoder_first", "encoder_determinism", "loly_decode", "refdec_decode", "oracle_decode"):
        st = tm[key]
        lines.append(
            f"timing {key}: count={st['count']} total={st['total_ms']} ms "
            f"mean={st['mean_ms']} median={st['median_ms']} max={st['max_ms']} ms"
        )
    lines.append(f"wall elapsed: {s['wall_elapsed_s']} s")
    lines.append("")
    lines.append("Worst ratios (all nonempty):")
    if s["worst_ratios"]:
        for x in s["worst_ratios"]:
            lines.append(
                f"  {x['id']} {x['source']}/{x['content']} in={x['size']} B "
                f"stream={x['stream_bytes']} B ratio={x['ratio']} ({x['ratio_pct']}%) "
                f"overhead={x['overhead']} B"
            )
    else:
        lines.append("  (none)")
    lines.append("Worst ratios (>=64 KiB):")
    if s["worst_ratios_ge_64k"]:
        for x in s["worst_ratios_ge_64k"]:
            lines.append(
                f"  {x['id']} {x['source']}/{x['content']} in={x['size']} B "
                f"stream={x['stream_bytes']} B ratio={x['ratio']} ({x['ratio_pct']}%)"
            )
    else:
        lines.append("  (none)")
    if s["failures"]:
        lines.append("")
        lines.append(f"Failures ({len(s['failures'])}):")
        for f in s["failures"]:
            codes = ", ".join(x["code"] for x in f["failures"])
            lines.append(
                f"  {f['id']} ({f['source']}/{f['content']} {f['size']} B) "
                f"options={f['options']} codes=[{codes}] dir={f['failure_dir']}"
            )
    else:
        lines.append("Failures: none")
    if s["warnings"]:
        lines.append("")
        lines.append(f"Warnings ({len(s['warnings'])}):")
        for w in s["warnings"]:
            codes = ", ".join(x["code"] for x in w["warnings"])
            lines.append(f"  {w['id']} codes=[{codes}]")
    lines.append("")
    lines.append(f"JSON report: {report_path}")
    lines.append(f"Summary text: {summary_path}")
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------


def build_arg_parser():
    p = argparse.ArgumentParser(
        description="Deterministic encoder differential/robustness fuzz campaign for loly.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    p.add_argument("--loly", default=str(DEFAULT_LOLY),
                   help=f"loly binary for encoder and loly decoder (default: {DEFAULT_LOLY})")
    p.add_argument("--encoder-cmd", default=None,
                   help="custom encoder command template (shlex); placeholders <in>, <out>, <opts>, <loly>; "
                        "default: '<loly> a -q -f <opts> -o <out> <in>'")
    p.add_argument("--decoder-cmd", default=None,
                   help="custom loly decoder command template (shlex); placeholders <in> (stream), <out>, <loly>; "
                        "default: '<loly> x -q -f -o <out> <in>'")
    p.add_argument("--refdec", default=DEFAULT_REFDEC,
                   help="external Python decoder script (default: $LOLY_REFDEC; unset = skip)")
    p.add_argument("--oracle-script", default=str(DEFAULT_ORACLE),
                   help=f"original decoder oracle wrapper (default: {DEFAULT_ORACLE})")
    p.add_argument("--work-dir", default=str(DEFAULT_WORK_DIR),
                   help=f"scratch/report/failure root (default: {DEFAULT_WORK_DIR})")
    p.add_argument("--json-out", default=None,
                   help="JSON report path (default: <work-dir>/encode_fuzz_report.json)")
    p.add_argument("--summary-out", default=None,
                   help="summary text path (default: <work-dir>/encode_fuzz_summary.txt)")
    p.add_argument("--seed", type=int, default=DEFAULT_SEED,
                   help=f"deterministic seed (default: {DEFAULT_SEED})")
    p.add_argument("--cases", type=int, default=DEFAULT_CASES,
                   help=f"number of random fuzz cases (default: {DEFAULT_CASES}; 0 allowed)")
    p.add_argument("--no-edge", action="store_true",
                   help="skip the fixed edge/boundary stress suite")
    p.add_argument("--no-cli", action="store_true",
                   help="skip encoder CLI smoke checks")
    p.add_argument("--quick", action="store_true",
                   help="shortcut: --cases 20 --no-edge --no-oracle --no-determinism")
    p.add_argument("--oracle", action="store_true",
                   help="verify every encode case with the original Wine oracle "
                        "(default: deterministic subset of --oracle-cases)")
    p.add_argument("--no-oracle", action="store_true",
                   help="disable original Wine oracle verification")
    p.add_argument("--oracle-cases", type=int, default=None,
                   help=f"number of cases for oracle subset (default: {DEFAULT_ORACLE_CASES} "
                        "unless --oracle/--no-oracle); 0 disables")
    p.add_argument("--no-determinism", action="store_true",
                   help="skip second encode determinism comparison")
    p.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT,
                   help=f"per-command timeout in seconds for encode/loly/refdec (default: {DEFAULT_TIMEOUT})")
    p.add_argument("--oracle-timeout", type=float, default=DEFAULT_ORACLE_TIMEOUT,
                   help=f"per-command timeout for Wine oracle (default: {DEFAULT_ORACLE_TIMEOUT})")
    p.add_argument("--fail-fast", action="store_true",
                   help="stop after the first failing encode case (CLI checks summarized separately)")
    p.add_argument("--keep-cases", action="store_true",
                   help="keep all per-case scratch directories (default: clean successful cases)")
    p.add_argument("--quiet", action="store_true",
                   help="suppress per-case progress lines, print only summary")
    return p


def main(argv=None):
    parser = build_arg_parser()
    args = parser.parse_args(argv)
    if args.oracle and args.no_oracle:
        parser.error("--oracle and --no-oracle are mutually exclusive")
    if args.quick:
        args.cases = 20
        args.no_edge = True
        args.no_oracle = True
        args.no_determinism = True
    if args.cases < 0 or args.cases > 10000:
        parser.error("--cases must be between 0 and 10000")
    if args.oracle_cases is not None and args.oracle_cases < 0:
        parser.error("--oracle-cases must be >= 0")
    if args.timeout <= 0 or args.oracle_timeout <= 0:
        parser.error("timeouts must be positive")
    if args.encoder_cmd:
        try:
            enc_tokens = shlex.split(args.encoder_cmd)
        except ValueError as exc:
            parser.error(f"--encoder-cmd is not valid shell-style syntax: {exc}")
        if "<opts>" not in enc_tokens:
            parser.error("--encoder-cmd must contain an <opts> token so case options are passed")
    if args.decoder_cmd:
        try:
            dec_tokens = shlex.split(args.decoder_cmd)
        except ValueError as exc:
            parser.error(f"--decoder-cmd is not valid shell-style syntax: {exc}")
        if "<in>" not in dec_tokens or "<out>" not in dec_tokens:
            parser.error("--decoder-cmd must contain <in> and <out> tokens")

    ctx = Context(args)
    if not ctx.loly_exists:
        print(f"ERROR: loly binary not found or not executable: {ctx.loly}", file=sys.stderr)
        return 2
    if ctx.refdec and not ctx.refdec.is_file():
        print(f"ERROR: reference decoder not found: {ctx.refdec}", file=sys.stderr)
        return 2
    if args.no_determinism is False and ctx.encoder_template is None:
        pass

    work_dir = ctx.work_dir
    work_dir.mkdir(parents=True, exist_ok=True)
    report_path = Path(args.json_out).resolve() if args.json_out else work_dir / "encode_fuzz_report.json"
    summary_path = Path(args.summary_out).resolve() if args.summary_out else work_dir / "encode_fuzz_summary.txt"
    report_path.parent.mkdir(parents=True, exist_ok=True)
    summary_path.parent.mkdir(parents=True, exist_ok=True)

    # Resolve oracle count: --oracle => all cases (unless explicit subset),
    # --no-oracle => 0, else default subset count.
    if args.no_oracle:
        oracle_limit = 0
    elif args.oracle:
        oracle_limit = args.oracle_cases  # None means all
    elif args.oracle_cases is not None:
        oracle_limit = args.oracle_cases
    else:
        oracle_limit = DEFAULT_ORACLE_CASES

    specs = []
    if args.cases:
        specs.extend(make_fuzz_specs(args.cases, args.seed))
    if not args.no_edge:
        specs.extend(make_edge_specs(args.seed))
    oracle_ids = select_oracle_cases(specs, oracle_limit)
    for s in specs:
        s["oracle_selected"] = s["id"] in oracle_ids

    # Capture loly version/binary identity for reproducibility.
    loly_version = None
    if ctx.loly_exists:
        vr = run_argv([str(ctx.loly), "--version"], cwd=REPO_ROOT, timeout=10.0)
        loly_version = {
            "returncode": vr["returncode"],
            "stdout": truncate_text(vr["stdout"], 1000),
            "stderr": truncate_text(vr["stderr"], 1000),
        }
    try:
        loly_sha = sha256_file(ctx.loly)
    except OSError:
        loly_sha = None

    run_root = Path(tempfile.mkdtemp(prefix="run-", dir=str(work_dir)))
    started = time.perf_counter()
    started_iso = utc_iso()
    cases = []
    cli_checks = []
    print(f"encode_fuzz: seed={args.seed} cases_specs={len(specs)} "
          f"oracle_selected={len(oracle_ids)} loly={ctx.loly}", flush=True)
    try:
        if not args.no_cli:
            if not args.quiet:
                print(f"encode_fuzz: running {len(CLI_CHECKS)} CLI smoke checks", flush=True)
            for check_fn in CLI_CHECKS:
                try:
                    res = check_fn(ctx, run_root)
                except Exception as exc:
                    res = {
                        "id": check_fn.__name__,
                        "name": check_fn.__name__,
                        "ok": False,
                        "status": "FAIL",
                        "errors": [f"check raised {type(exc).__name__}: {exc}"],
                        "observed": {},
                    }
                cli_checks.append(res)
                if not args.quiet:
                    print(f"  CLI {res['status']} {res['id']}: {res['name']}", flush=True)
                    if res.get("errors"):
                        for e in res["errors"]:
                            print(f"      error: {e}", flush=True)
        if specs:
            if not args.quiet:
                print(f"encode_fuzz: running {len(specs)} encode cases", flush=True)
            for idx, spec in enumerate(specs, 1):
                selected = spec["id"] in oracle_ids
                rec = process_case(ctx, spec, run_root, selected)
                cases.append(rec)
                if not args.quiet:
                    status = rec["verdict"]
                    metrics = rec["metrics"]
                    ratio = metrics.get("ratio")
                    ratio_s = "" if ratio is None else f" ratio={ratio:.4f}"
                    extra = ""
                    if rec["failures"]:
                        extra = " reasons=" + ",".join(f["code"] for f in rec["failures"])
                    if rec["warnings"]:
                        extra += " warnings=" + ",".join(w["code"] for w in rec["warnings"])
                    print(
                        f"[{idx:03d}/{len(specs):03d}] {status} {rec['id']} "
                        f"{rec['source']}/{rec['content']} {rec['size']}B "
                        f"opts={len(rec['options'])} stream={metrics.get('stream_bytes')}"
                        f"{ratio_s}{extra}",
                        flush=True,
                    )
                elif rec["verdict"] == "FAIL":
                    print(f"FAIL {rec['id']} {rec['failures']}", flush=True)
                if args.fail_fast and rec["verdict"] == "FAIL":
                    print(f"encode_fuzz: --fail-fast stopping after {rec['id']}", flush=True)
                    break
    finally:
        if not ctx.keep_cases:
            shutil.rmtree(run_root, ignore_errors=True)
        else:
            print(f"encode_fuzz: kept scratch cases at {run_root}", flush=True)
    elapsed_s = time.perf_counter() - started

    # Build report record only after running (so start time accurate).
    summary = compute_summary(cases, cli_checks, elapsed_s, len(specs), ctx.loly)
    report = {
        "tool": "tests/extra/encode_fuzz.py",
        "report_version": 1,
        "started_at_utc": started_iso,
        "finished_at_utc": utc_iso(),
        "seed": args.seed,
        "settings": {
            "cases_requested": args.cases,
            "edge_enabled": not args.no_edge,
            "cli_enabled": not args.no_cli,
            "oracle_limit": oracle_limit,
            "oracle_enabled": bool(oracle_ids),
            "determinism_enabled": not args.no_determinism,
            "fail_fast": bool(args.fail_fast),
            "keep_cases": bool(ctx.keep_cases),
            "timeout_s": ctx.timeout,
            "oracle_timeout_s": ctx.oracle_timeout,
            "loly": str(ctx.loly),
            "encoder_template": ctx.encoder_template,
            "decoder_template": ctx.decoder_template,
            "refdec": str(ctx.refdec) if ctx.refdec else None,
            "oracle_script": str(ctx.oracle_script),
            "python": ctx.python,
            "platform": platform.platform(),
            "python_version": sys.version,
            "loly_binary_sha256": loly_sha,
            "loly_version": loly_version,
        },
        "summary": summary,
        "cases": cases,
        "cli_checks": cli_checks,
    }
    report_path.write_text(json.dumps(report, indent=2), encoding="utf-8")
    summary_text = format_summary_text(summary, report_path, summary_path)
    summary_path.write_text(summary_text + "\n", encoding="utf-8")
    print()
    print(summary_text)
    failed_cases = sum(1 for c in cases if c["verdict"] == "FAIL")
    failed_cli = sum(1 for c in cli_checks if c.get("status") == "FAIL")
    return 1 if (failed_cases or failed_cli) else 0


if __name__ == "__main__":
    sys.exit(main())
