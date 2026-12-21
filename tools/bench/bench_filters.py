#!/usr/bin/env python3
"""Benchmark loly container dedup filters (OSREP / SREP) against raw .lly.

Stdlib-only, deterministic generator + measurement harness.  It compares the
current loly encoder (no filter, raw .lly stream) with the .llyc filter
pipeline (embedded OSREP, external SREP) on committed fixture inputs and
representative generated large inputs:

  * stored size / ratio of the resulting file (.lly or .llyc),
  * encode wall time (filter + lolz encode),
  * decode wall time (lolz decode + inverse filter + publish) and byte-exact
    round-trip verification,
  * `loly t` manifest/stream verification,
  * `loly a --json --stats` per-file timing/metadata fields.

Raw `.lly` output bytes are never changed by filters; filtered regular files
become single-entry version-2 `.llyc` containers.  No source, fixture, or
reference binary is modified; streams are saved under <work-dir>/streams for
inspection, decoded outputs are removed after verification.

Authoritative summary and caveats: docs/FILTERS-BENCH.md.

Examples:
  tools/bench/bench_filters.py --list
  tools/bench/bench_filters.py --srep-path /home/forum/git/ytool/srep64
  tools/bench/bench_filters.py --corpus quick --no-srep
  tools/bench/bench_filters.py --filter '^gen_' --corpus generated
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
DEFAULT_LOLY = REPO_ROOT / "build" / "loly"
DEFAULT_FIXTURES = REPO_ROOT / "tests" / "fixtures" / "inputs"
DEFAULT_SREP = Path("/home/forum/git/ytool/srep64")
DEFAULT_WORK_DIR = Path(
    os.environ.get("LOLY_FILTERS_BENCH_WORK", "/tmp/loly-filters-bench")
)

# ---------------------------------------------------------------------------
# Deterministic corpus generators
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


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def prng_bytes(label: str, n: int) -> bytes:
    if n <= 0:
        return b""
    return hashlib.shake_256(label.encode("utf-8")).digest(n)


def gen_text(n: int, seed: int = 1) -> bytes:
    """Deterministic word/line text (matches tests/gen_corpus.py style)."""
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


def gen_raw32(width: int, height: int) -> bytes:
    buf = bytearray()
    for y in range(height):
        for x in range(width):
            buf += bytes([(x * 2) & 255, (y * 2) & 255, (x + y) & 255, 255])
    return bytes(buf)


def _rgb565(r: int, g: int, b: int) -> int:
    return ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3)


def _from565(c: int):
    return (
        ((c >> 11) & 31) * 255 // 31,
        ((c >> 5) & 63) * 255 // 63,
        (c & 31) * 255 // 31,
    )


def gen_dxt1(width: int = 256, height: int = 256) -> bytes:
    """DXT1-like blocks from a smooth synthetic image (8 B per 4x4 block)."""
    img = [
        ((x * 2) & 255, (y * 2) & 255, (x + y) & 255)
        for y in range(height)
        for x in range(width)
    ]
    out = bytearray()
    for by in range(0, height, 4):
        for bx in range(0, width, 4):
            pix = [img[(by + y) * width + (bx + x)] for y in range(4) for x in range(4)]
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


def _tile(block: bytes, n: int) -> bytes:
    if not block:
        raise ValueError("empty tile")
    q, r = divmod(n, len(block))
    return block * q + block[:r]


def build_generated(name: str) -> bytes:
    """Materialize one generated large test case by name."""
    MiB = 1 << 20
    if name == "gen_rep_far_48m":
        # 48 MiB: a 16 MiB base (256 KiB PRNG/asset tile tiled 64x, giving
        # near repeats) repeated 3x, so copies sit 16 MiB and 32 MiB apart.
        tile = prng_bytes("loly-filters-v1:far-tile", 256 << 10)
        base = _tile(tile, 16 * MiB)
        return base * 3
    if name == "gen_near_rep_16m":
        # 16 MiB: mixed structured/raw/text 4 KiB record repeated 4096x;
        # highly repetitive with short-distance (near) matches only.
        rec = (
            gen_structured(2048, seed=7)
            + gen_text(1024, seed=9)
            + _tile(gen_raw32(64, 64), 1024)
        )
        assert len(rec) == 4096
        return _tile(rec, 16 * MiB)
    if name == "gen_text_2m":
        # 2 MiB non-repetitive deterministic text (few long exact repeats).
        return gen_text(2 * MiB, seed=1)
    if name == "gen_dxt_8m":
        # 8 MiB DXT1-like blocks: one 32 KiB DXT tile of a 256x256 image
        # repeated 256x.
        tile = gen_dxt1(256, 256)
        assert len(tile) == 32768
        return _tile(tile, 8 * MiB)
    if name == "gen_raw_8m":
        # 8 MiB raw 32-bit raster: one 64 KiB 128x128 RGBA tile repeated 128x.
        tile = gen_raw32(128, 128)
        assert len(tile) == 65536
        return _tile(tile, 8 * MiB)
    if name == "gen_random_8m":
        return prng_bytes("loly-filters-v1:random8m", 8 * MiB)
    raise KeyError(f"unknown generated case {name}")


GENERATED_SPECS = [
    ("gen_rep_far_48m", "far+near repeats 48 MiB", 48 << 20),
    ("gen_near_rep_16m", "near repeats 16 MiB", 16 << 20),
    ("gen_text_2m", "text 2 MiB", 2 << 20),
    ("gen_dxt_8m", "DXT1-like 8 MiB", 8 << 20),
    ("gen_raw_8m", "raw32 raster 8 MiB", 8 << 20),
    ("gen_random_8m", "random 8 MiB", 8 << 20),
]

QUICK_GENERATED = {"gen_rep_far_48m", "gen_text_2m", "gen_dxt_8m", "gen_random_8m"}
QUICK_FIXTURES = {
    "fix_text_64k",
    "fix_mixed_64k",
    "fix_structured_64k",
    "fix_raw32_64k",
    "fix_dxt1_32k",
    "fix_dxt5_16k",
    "fix_random_64k",
    "fix_zero_64k",
    "fix_exe_16k",
    "fix_elf_16k",
}

# ---------------------------------------------------------------------------
# Variants
# ---------------------------------------------------------------------------


def default_variants(srep_path: Path | None):
    variants = [
        {
            "name": "raw_l1",
            "label": "raw loly L1 (threads=1)",
            "args": ["--level=1", "--threads=1"],
            "filter_kind": "none",
        },
        {
            "name": "raw_l3",
            "label": "raw loly L3 (threads=1)",
            "args": ["--level=3", "--threads=1"],
            "filter_kind": "none",
        },
        {
            "name": "osrep_def",
            "label": "OSREP defaults (minlen=512,align=16,block=8M,digest=off)",
            "args": ["--osrep", "--level=3", "--threads=1"],
            "filter_kind": "osrep",
        },
        {
            "name": "osrep_l64_off",
            "label": "OSREP tuned (minlen=64,align=1,block=64K,digest=off)",
            "args": [
                "--osrep=minlen=64,align=1,block=64K,digest=off",
                "--level=3",
                "--threads=1",
            ],
            "filter_kind": "osrep",
        },
        {
            "name": "osrep_l64_on",
            "label": "OSREP tuned (minlen=64,align=1,block=64K,digest=on)",
            "args": [
                "--osrep=minlen=64,align=1,block=64K,digest=on",
                "--level=3",
                "--threads=1",
            ],
            "filter_kind": "osrep",
        },
    ]
    if srep_path is not None:
        sp = str(srep_path)
        variants.append(
            {
                "name": "srep_m3",
                "label": "SREP default -m3",
                "args": [
                    "--srep",
                    f"--srep-path={sp}",
                    "--level=3",
                    "--threads=1",
                ],
                "filter_kind": "srep",
            }
        )
        variants.append(
            {
                "name": "srep_m3_l64",
                "label": "SREP -m3 -l64",
                "args": [
                    "--srep=-m3 -l64",
                    f"--srep-path={sp}",
                    "--level=3",
                    "--threads=1",
                ],
                "filter_kind": "srep",
            }
        )
    return variants


# ---------------------------------------------------------------------------
# Corpus selection / materialization
# ---------------------------------------------------------------------------


def classify_fixture(name: str) -> str:
    stem = name[:-4] if name.endswith(".bin") else name
    if stem.startswith("zero"):
        return "zero"
    if stem.startswith("onebyte"):
        return "onebyte"
    if stem.startswith("text"):
        return "text"
    if stem.startswith("random"):
        return "random"
    if stem.startswith("structured"):
        return "structured"
    if stem.startswith("mixed"):
        return "mixed"
    if stem.startswith(("exe", "elf")):
        return "executable"
    if stem.startswith("raw"):
        return "raw"
    if stem.startswith(("dxt", "dds")):
        return "dxt"
    return "other"


def build_cases(fixtures_dir: Path, corpus: str, name_filter: str | None):
    cases = []
    if corpus in ("full", "fixtures", "quick"):
        if fixtures_dir.is_dir():
            for path in sorted(fixtures_dir.iterdir()):
                if not path.is_file() or not path.name.endswith(".bin"):
                    continue
                stem = path.name[:-4]
                cases.append(
                    {
                        "name": f"fix_{stem}",
                        "group": "fixture",
                        "content": classify_fixture(path.name),
                        "size": path.stat().st_size,
                        "path": path,
                    }
                )
    if corpus in ("full", "generated", "quick"):
        for name, desc, size in GENERATED_SPECS:
            cases.append(
                {
                    "name": name,
                    "group": "generated",
                    "content": desc,
                    "size": size,
                    "path": None,
                }
            )
    if corpus == "quick":
        cases = [
            c
            for c in cases
            if (c["group"] == "fixture" and c["name"] in QUICK_FIXTURES)
            or (c["group"] == "generated" and c["name"] in QUICK_GENERATED)
        ]
    if name_filter:
        rx = re.compile(name_filter, re.IGNORECASE)
        cases = [c for c in cases if rx.search(c["name"])]
    cases.sort(key=lambda c: (0 if c["group"] == "fixture" else 1, c["name"]))
    return cases


def materialize_input(case: dict, work_dir: Path) -> Path:
    if case["path"] is not None:
        return case["path"]
    inp_dir = work_dir / "inputs"
    inp_dir.mkdir(parents=True, exist_ok=True)
    out = inp_dir / f"{case['name']}.bin"
    if out.exists() and out.stat().st_size == case["size"]:
        return out
    data = build_generated(case["name"])
    if len(data) != case["size"]:
        raise RuntimeError(
            f"generator {case['name']} returned {len(data)}, expected {case['size']}"
        )
    tmp = out.with_suffix(".tmp")
    with open(tmp, "wb") as f:
        f.write(data)
    os.replace(tmp, out)
    return out


# ---------------------------------------------------------------------------
# Environment / process helpers
# ---------------------------------------------------------------------------


def run_timed(cmd, timeout: float, cwd=None):
    t0 = time.perf_counter()
    timed_out = False
    try:
        p = subprocess.Popen(
            [str(x) for x in cmd],
            cwd=str(cwd) if cwd else None,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
    except OSError as e:
        return {
            "wall_ms": round((time.perf_counter() - t0) * 1000.0, 3),
            "rc": None,
            "timed_out": False,
            "error": str(e),
            "stdout": "",
            "stderr": "",
        }
    try:
        out, err = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        try:
            os.killpg(p.pid, 9)
        except OSError:
            try:
                p.kill()
            except OSError:
                pass
        out, err = p.communicate()
    dt = time.perf_counter() - t0
    return {
        "wall_ms": round(dt * 1000.0, 3),
        "rc": None if timed_out else p.returncode,
        "timed_out": timed_out,
        "stdout": out.decode("utf-8", "replace"),
        "stderr": err.decode("utf-8", "replace"),
    }


def read_json_first(stdout: str):
    for line in stdout.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            return json.loads(line)
        except json.JSONDecodeError:
            continue
    return None


def cpu_model() -> str:
    try:
        with open("/proc/cpuinfo", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.startswith("model name"):
                    return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return platform.processor() or "unknown"


def mem_total_kib():
    try:
        with open("/proc/meminfo", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("MemTotal:"):
                    return int(line.split()[1])
    except OSError:
        pass
    return None


def loadavg():
    try:
        return list(os.getloadavg())
    except OSError:
        return None


def loly_version(loly: Path):
    res = run_timed([loly, "--version"], timeout=30)
    return {
        "rc": res["rc"],
        "sha256": sha256_file(loly),
        "path": str(loly),
        "banner": res["stdout"].strip().splitlines()[:4],
    }


def probe_srep_banner(srep_path: Path, work_dir: Path):
    """Run the SREP driver on an empty input (how loly probes it)."""
    if srep_path is None or not Path(srep_path).is_file():
        return None
    td = Path(tempfile.mkdtemp(prefix="srep-probe-", dir=str(work_dir)))
    try:
        inp = td / "empty.bin"
        out = td / "empty.sar"
        inp.write_bytes(b"")
        res = run_timed([srep_path, "empty.bin", "empty.sar"], timeout=60, cwd=td)
        banner = None
        for line in (res["stderr"] + "\n" + res["stdout"]).splitlines():
            line = line.strip()
            if "SREP" in line:
                banner = line
                break
        return {
            "path": str(srep_path),
            "sha256": sha256_file(srep_path),
            "rc": res["rc"],
            "banner": banner,
            "wall_ms": res["wall_ms"],
        }
    finally:
        shutil.rmtree(td, ignore_errors=True)


# ---------------------------------------------------------------------------
# One case x variant
# ---------------------------------------------------------------------------


def find_single_output(outdir: Path):
    files = sorted(p for p in outdir.rglob("*") if p.is_file())
    if len(files) != 1:
        return None, [str(p) for p in files]
    return files[0], [str(p) for p in files]


def run_variant(loly: Path, variant: dict, inp: Path, inp_size: int,
                inp_sha: str, stream_path: Path, case_dir: Path,
                timeout: float):
    filtered = variant["filter_kind"] != "none"
    stream_path.parent.mkdir(parents=True, exist_ok=True)
    try:
        stream_path.unlink()
    except FileNotFoundError:
        pass
    case_dir.mkdir(parents=True, exist_ok=True)

    # --- encode ---
    cmd = [
        str(loly),
        "a",
        "--no-verify",
        "--no-sync",
        "--progress=never",
        "-q",
        "--stats",
        "--json",
        "-f",
        "-o",
        str(stream_path),
        *variant["args"],
        str(inp),
    ]
    enc = run_timed(cmd, timeout=timeout)
    rec = {
        "ok": False,
        "filtered": filtered,
        "encode": {
            "cmd": cmd,
            "wall_ms": enc["wall_ms"],
            "rc": enc["rc"],
            "timed_out": enc["timed_out"],
        },
        "errors": [],
    }
    j = read_json_first(enc["stdout"])
    if j is not None:
        rec["encode"]["json"] = {
            k: j.get(k)
            for k in (
                "ok",
                "out_bytes",
                "original_size",
                "stored_bytes",
                "manifest_bytes",
                "container",
                "container_version",
                "entry_count",
                "filter",
                "filter_params",
                "filter_version",
                "stats",
            )
            if k in j
        }
    if enc["rc"] != 0 or enc["timed_out"] or not stream_path.is_file():
        rec["errors"].append(
            {
                "stage": "encode",
                "rc": enc["rc"],
                "timed_out": enc["timed_out"],
                "stderr_tail": enc["stderr"][-1000:],
            }
        )
        return rec

    stream_bytes = stream_path.stat().st_size
    rec["stream_bytes"] = stream_bytes
    rec["stream_sha256"] = sha256_file(stream_path)
    rec["ratio"] = (stream_bytes / inp_size) if inp_size > 0 else None
    rec["ratio_pct"] = (
        100.0 * rec["ratio"] if rec["ratio"] is not None else None
    )
    if j:
        for k in ("filter", "filter_params", "filter_version", "container"):
            if k in j:
                rec[k] = j[k]

    # --- decode + byte-exact verification ---
    out_root = case_dir / ("outdir" if filtered else "out.bin")
    if out_root.exists():
        shutil.rmtree(out_root)
    if filtered:
        out_root.mkdir(parents=True)
        dec_cmd = [
            str(loly),
            "x",
            "--no-sync",
            "--progress=never",
            "-q",
            "--stats",
            "--json",
            "-f",
            "-o",
            str(out_root),
        ]
        if variant["filter_kind"] == "srep":
            dec_cmd.append(f"--srep-path={srep_path_of(variant)}")
        dec_cmd.append(str(stream_path))
    else:
        dec_cmd = [
            str(loly),
            "x",
            "--no-sync",
            "--progress=never",
            "-q",
            "--stats",
            "--json",
            "-f",
            "-o",
            str(out_root),
            str(stream_path),
        ]
    dec = run_timed(dec_cmd, timeout=timeout)
    dec_rec = {
        "cmd": dec_cmd,
        "wall_ms": dec["wall_ms"],
        "rc": dec["rc"],
        "timed_out": dec["timed_out"],
    }
    if dec["rc"] == 0 and not dec["timed_out"]:
        if filtered:
            out_file, all_files = find_single_output(out_root)
            if out_file is None:
                dec_rec["output_files"] = all_files
        else:
            out_file = out_root
            out_file.parent.mkdir(parents=True, exist_ok=True)
        if out_file is not None and out_file.is_file():
            got_size = out_file.stat().st_size
            got_sha = sha256_file(out_file)
            dec_rec["out_bytes"] = got_size
            dec_rec["out_sha256"] = got_sha
            dec_rec["verified"] = got_size == inp_size and got_sha == inp_sha
        else:
            dec_rec["verified"] = False
            dec_rec["error"] = "decoded output missing"
    else:
        dec_rec["verified"] = False
        dec_rec["stderr_tail"] = dec["stderr"][-1000:]
    dj = read_json_first(dec["stdout"])
    if dj is not None:
        dec_rec["json"] = {
            k: dj.get(k)
            for k in (
                "ok",
                "out_bytes",
                "original_size",
                "stored_bytes",
                "filter",
                "filter_params",
                "filter_version",
                "stats",
            )
            if k in dj
        }
    rec["decode"] = dec_rec

    # --- loly t verification (manifest/stream integrity, no write) ---
    t_cmd = [
        str(loly),
        "t",
        "--progress=never",
        "-q",
        "--json",
    ]
    if variant["filter_kind"] == "srep":
        t_cmd.append(f"--srep-path={srep_path_of(variant)}")
    t_cmd.append(str(stream_path))
    tres = run_timed(t_cmd, timeout=timeout)
    tj = read_json_first(tres["stdout"])
    rec["test"] = {
        "cmd": t_cmd,
        "wall_ms": tres["wall_ms"],
        "rc": tres["rc"],
        "timed_out": tres["timed_out"],
        "ok": bool(tres["rc"] == 0 and not tres["timed_out"] and (tj or {}).get("ok")),
    }
    if not rec["test"]["ok"]:
        rec["errors"].append(
            {
                "stage": "t",
                "rc": tres["rc"],
                "timed_out": tres["timed_out"],
                "stderr_tail": tres["stderr"][-1000:],
            }
        )

    rec["ok"] = bool(
        dec_rec.get("verified") and rec["test"]["ok"] and not rec["errors"]
    )
    if not dec_rec.get("verified"):
        rec["errors"].append(
            {
                "stage": "decode",
                "rc": dec_rec["rc"],
                "timed_out": dec_rec["timed_out"],
                "verified": dec_rec.get("verified"),
            }
        )
    shutil.rmtree(case_dir, ignore_errors=True)
    return rec


def srep_path_of(variant: dict) -> str:
    for arg in variant["args"]:
        if arg.startswith("--srep-path="):
            return arg.split("=", 1)[1]
    return ""


# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------


def aggregate(cases_results, variants, group=None):
    out = {}
    for v in variants:
        name = v["name"]
        rows = [
            c["variants"][name]
            for c in cases_results
            if (group is None or c["group"] == group)
            and name in c["variants"]
            and c["variants"][name].get("ok")
        ]
        in_b = sum(c["in_bytes"] for c in cases_results if (group is None or c["group"] == group) and name in c["variants"] and c["variants"][name].get("ok"))
        out[name] = {
            "cases": len(rows),
            "input_bytes": in_b,
            "stream_bytes": sum(r["stream_bytes"] for r in rows),
            "ratio_pct": (
                100.0 * sum(r["stream_bytes"] for r in rows) / in_b if in_b else None
            ),
            "encode_ms": sum(r["encode"]["wall_ms"] for r in rows),
            "decode_ms": sum(r["decode"]["wall_ms"] for r in rows),
            "test_ms": sum(r["test"]["wall_ms"] for r in rows),
        }
    return out


def render_markdown(report) -> str:
    lines = []
    lines.append("# loly filter benchmark report (raw .lly vs OSREP/SREP .llyc)")
    lines.append("")
    meta = report["meta"]
    lines.append(f"- Date (UTC): {meta['date_utc']}")
    lines.append(
        f"- Host: `{meta['hostname']}`, {meta['platform']}, CPU: {meta['cpu']}"
    )
    lines.append(
        f"- Load average (start/end): {meta['load_start']} / {meta['load_end']}"
    )
    lv = meta["loly"]
    lines.append(
        f"- loly: `{lv['path']}` sha256 `{lv['sha256']}`, version: "
        f"`{'; '.join(lv['banner'])}`"
    )
    sr = meta.get("srep")
    if sr:
        lines.append(
            f"- SREP: `{sr['path']}` sha256 `{sr['sha256']}`, banner: `{sr['banner']}`"
        )
    else:
        lines.append("- SREP: not used")
    lines.append(f"- OSREP: {meta.get('osrep_version')}")
    lines.append("")
    for scope in ("all", "fixture", "generated"):
        agg = report["summary"][scope]
        lines.append(f"## Aggregate ({scope})")
        lines.append("")
        lines.append(
            "| variant | cases | input B | stream B | ratio % | encode total Ms | decode total Ms | test total Ms |"
        )
        lines.append("|---|---:|---:|---:|---:|---:|---:|---:|")
        for v in report["config"]["variants"]:
            a = agg[v["name"]]
            if not a["cases"]:
                continue
            ratio = f"{a['ratio_pct']:.3f}" if a["ratio_pct"] is not None else "-"
            lines.append(
                f"| `{v['name']}` ({v['label']}) | {a['cases']} | "
                f"{a['input_bytes']:,} | {a['stream_bytes']:,} | {ratio} | "
                f"{a['encode_ms']:.1f} | {a['decode_ms']:.1f} | {a['test_ms']:.1f} |"
            )
        lines.append("")
    lines.append("## Per-case results")
    lines.append("")
    lines.append(
        "| case | group | input B | variant | stream B | ratio % | enc ms | dec ms | test ms | roundtrip | t | filter | params |"
    )
    lines.append("|---|---|---:|---|---:|---:|---:|---:|---:|---|---|---|---|")
    for c in report["cases"]:
        for v in report["config"]["variants"]:
            r = c["variants"].get(v["name"])
            if not r:
                continue
            ratio = f"{r['ratio_pct']:.3f}" if r.get("ratio_pct") is not None else "-"
            roundtrip = "ok" if r.get("decode", {}).get("verified") else "FAIL"
            tv = "ok" if r.get("test", {}).get("ok") else "FAIL"
            lines.append(
                f"| {c['name']} | {c['group']} | {c['in_bytes']:,} | `{v['name']}` | "
                f"{r.get('stream_bytes', '-')} | {ratio} | "
                f"{r['encode']['wall_ms']:.1f} | {r['decode']['wall_ms']:.1f} | "
                f"{r['test']['wall_ms']:.1f} | {roundtrip} | {tv} | "
                f"{r.get('filter', '-')} | {r.get('filter_params') or '-'} |"
            )
    lines.append("")
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="Benchmark loly OSREP/SREP container filters vs raw .lly",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    ap.add_argument(
        "--corpus",
        default="full",
        choices=["full", "fixtures", "generated", "quick"],
        help="corpus preset",
    )
    ap.add_argument("--filter", default=None, help="regex filter on case names")
    ap.add_argument("--loly", default=str(DEFAULT_LOLY), help="loly binary")
    ap.add_argument(
        "--fixtures-dir",
        default=str(DEFAULT_FIXTURES),
        help="fixtures inputs directory",
    )
    ap.add_argument(
        "--srep-path",
        default=str(DEFAULT_SREP),
        help="external SREP executable for --srep variants",
    )
    ap.add_argument(
        "--no-srep",
        action="store_true",
        help="skip external SREP variants",
    )
    ap.add_argument(
        "--work-dir",
        default=str(DEFAULT_WORK_DIR),
        help="scratch/work directory (inputs, streams, reports)",
    )
    ap.add_argument("--json-out", default=None, help="JSON report path")
    ap.add_argument("--md-out", default=None, help="Markdown report path")
    ap.add_argument(
        "--timeout", type=float, default=600.0, help="per-command timeout (s)"
    )
    ap.add_argument(
        "--list", action="store_true", help="list selected cases and exit"
    )
    args = ap.parse_args(argv)

    loly = Path(args.loly).resolve()
    fixtures_dir = Path(args.fixtures_dir).resolve()
    work_dir = Path(args.work_dir).resolve()
    srep_path = None
    if not args.no_srep:
        srep_path = Path(args.srep_path).resolve()
        if not srep_path.is_file() or not os.access(srep_path, os.X_OK):
            print(
                f"ERROR: SREP driver not found or not executable: {srep_path}\n"
                "Use --srep-path=PATH or --no-srep.",
                file=sys.stderr,
            )
            return 2
    if args.list:
        for c in build_cases(fixtures_dir, args.corpus, args.filter):
            print(f"{c['name']}\t{c['group']}\t{c['content']}\t{c['size']}")
        return 0
    if not loly.is_file():
        print(f"ERROR: loly binary not found: {loly}", file=sys.stderr)
        return 2

    work_dir.mkdir(parents=True, exist_ok=True)
    (work_dir / "streams").mkdir(parents=True, exist_ok=True)
    (work_dir / "tmp").mkdir(parents=True, exist_ok=True)

    variants = default_variants(srep_path)
    cases = build_cases(fixtures_dir, args.corpus, args.filter)
    if not cases:
        print("ERROR: no cases selected", file=sys.stderr)
        return 2
    if args.list:
        for c in cases:
            print(f"{c['name']}\t{c['group']}\t{c['content']}\t{c['size']}")
        return 0

    json_out = Path(args.json_out) if args.json_out else work_dir / "filters_report.json"
    md_out = Path(args.md_out) if args.md_out else work_dir / "filters_report.md"

    osrep_ver = None
    ver_path = REPO_ROOT / "contrib" / "osrep" / "VERSION"
    if ver_path.is_file():
        osrep_ver = ver_path.read_text(encoding="utf-8", errors="replace").strip()

    date_utc = time.strftime("%Y-%m-%d %H:%M:%S UTC", time.gmtime())
    load_start = loadavg()
    meta = {
        "date_utc": date_utc,
        "hostname": socket.gethostname(),
        "platform": platform.platform(),
        "cpu": cpu_model(),
        "nproc": os.cpu_count(),
        "mem_total_kib": mem_total_kib(),
        "python": platform.python_version(),
        "load_start": load_start,
        "loly": loly_version(loly),
        "srep": probe_srep_banner(srep_path, work_dir / "tmp") if srep_path else None,
        "osrep_version": osrep_ver,
        "args": vars(args),
    }
    report = {
        "meta": meta,
        "config": {
            "corpus": args.corpus,
            "filter": args.filter,
            "fixtures_dir": str(fixtures_dir),
            "work_dir": str(work_dir),
            "timeout_s": args.timeout,
            "variants": variants,
        },
        "cases": [],
        "summary": {},
    }

    failures = 0
    t_start = time.perf_counter()
    for idx, case in enumerate(cases, 1):
        cname = case["name"]
        inp = materialize_input(case, work_dir)
        inp_size = inp.stat().st_size
        inp_sha = sha256_file(inp)
        print(
            f"[{idx}/{len(cases)}] {cname} ({inp_size} B, {case['group']})",
            flush=True,
        )
        crec = {
            "name": cname,
            "group": case["group"],
            "content": case["content"],
            "in_bytes": inp_size,
            "in_sha256": inp_sha,
            "variants": {},
        }
        case_tmp = work_dir / "tmp" / f"case-{cname}"
        if case_tmp.exists():
            shutil.rmtree(case_tmp, ignore_errors=True)
        case_tmp.mkdir(parents=True, exist_ok=True)
        for v in variants:
            ext = ".llyc" if v["filter_kind"] != "none" else ".lly"
            stream_path = work_dir / "streams" / cname / f"{v['name']}{ext}"
            r = run_variant(
                loly,
                v,
                inp,
                inp_size,
                inp_sha,
                stream_path,
                case_tmp / f"v-{v['name']}",
                args.timeout,
            )
            crec["variants"][v["name"]] = r
            if not r["ok"]:
                failures += 1
                print(f"    {v['name']}: FAIL {r.get('errors')}", flush=True)
            else:
                ratio = (
                    f"{r['ratio_pct']:.3f}%"
                    if r.get("ratio_pct") is not None
                    else "-"
                )
                print(
                    f"    {v['name']}: {r['stream_bytes']} B ({ratio}), "
                    f"enc {r['encode']['wall_ms']:.1f} ms, "
                    f"dec {r['decode']['wall_ms']:.1f} ms, "
                    f"t {r['test']['wall_ms']:.1f} ms",
                    flush=True,
                )
        shutil.rmtree(case_tmp, ignore_errors=True)
        if sha256_file(inp) != inp_sha:
            print(f"ERROR: input changed during case: {inp}", file=sys.stderr)
            failures += 1
        report["cases"].append(crec)

    report["summary"] = {
        "all": aggregate(report["cases"], variants),
        "fixture": aggregate(report["cases"], variants, "fixture"),
        "generated": aggregate(report["cases"], variants, "generated"),
    }
    report["meta"]["load_end"] = loadavg()
    report["meta"]["wall_seconds"] = round(time.perf_counter() - t_start, 3)
    report["failures"] = failures

    json_out.parent.mkdir(parents=True, exist_ok=True)
    with open(json_out, "w", encoding="utf-8") as f:
        json.dump(report, f, indent=2, sort_keys=True)
        f.write("\n")
    md_out.parent.mkdir(parents=True, exist_ok=True)
    md_out.write_text(render_markdown(report), encoding="utf-8")

    print("")
    print("SUMMARY (all cases):")
    for v in variants:
        a = report["summary"]["all"][v["name"]]
        if not a["cases"]:
            continue
        ratio = f"{a['ratio_pct']:.3f}%" if a["ratio_pct"] is not None else "-"
        print(
            f"  {v['name']:<15} cases={a['cases']:<3} "
            f"stream={a['stream_bytes']:,} B ({ratio}) "
            f"enc={a['encode_ms']:.1f} ms dec={a['decode_ms']:.1f} ms"
        )
    print(
        f"Failures: {failures}; wall: {report['meta']['wall_seconds']:.1f} s; "
        f"JSON: {json_out}; MD: {md_out}"
    )
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
