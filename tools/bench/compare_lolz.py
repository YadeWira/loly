#!/usr/bin/env python3
"""Reproducible benchmark: loly encoder/decoder vs original lolz v22c4b.

Compares local `build/loly` (levels, detection on/off, ldmf on/off,
threads, mtt0/mtt1 modes, or arbitrary per-variant option sets) against the
original Windows binaries driven under Wine through `tools/oracle/oracle.sh`:

  * original packer:    oracle.sh pack <in> <out> [lolz options...]
  * original decoder:   oracle.sh unpack <in.lolz> <out>

Corpus (all deterministic, stdlib only):
  * committed fixture inputs from tests/fixtures/inputs/*.bin (copied/read
    only, never modified);
  * generated inputs (1 MiB text/mixed/zero/repeat/random and 4 MiB
    text/mixed) written into <work-dir>/inputs/.

Metrics recorded per case/variant:
  input_bytes, sha256, stream_bytes, ratio = stream_bytes/input_bytes,
  encode/decode wall time (best of N runs for loly; single run for Wine),
  stream header inspection, round-trip verification, and whether the original
  decoder accepted loly streams.

Outputs JSON and Markdown reports under <work-dir> (or --json-out/--md-out).
Streams are saved under <work-dir>/streams/<case>/<variant>.lolz; transient
decoded outputs and Wine temporary dirs are removed after each case.

This script never modifies reference binaries, repository sources or fixture
inputs, and never commits anything.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
DEFAULT_LOLY = REPO_ROOT / "build" / "loly"
DEFAULT_ORACLE = REPO_ROOT / "tools" / "oracle" / "oracle.sh"
DEFAULT_FIXTURES = REPO_ROOT / "tests" / "fixtures" / "inputs"
DEFAULT_WORK_DIR = Path(os.environ.get("LOLY_BENCH_WORK", "/tmp/loly-bench"))

# ---------------------------------------------------------------------------
# Corpus definitions
# ---------------------------------------------------------------------------

# Generated deterministic cases (name, content kind, size in bytes).
GENERATED_SPECS = [
    ("gen_text_1m", "text", 1 << 20),
    ("gen_mixed_1m", "mixed", 1 << 20),
    ("gen_zero_1m", "zero", 1 << 20),
    ("gen_repeat_1m", "repeated", 1 << 20),
    ("gen_random_1m", "random", 1 << 20),
    ("gen_text_4m", "text", 4 << 20),
    ("gen_mixed_4m", "mixed", 4 << 20),
]

# Curated quick subset (for script smoke tests / fast iterations).
QUICK_CASE_NAMES = [
    "fix_text_64k",
    "fix_mixed_64k",
    "fix_structured_64k",
    "fix_exe_16k",
    "fix_raw32_64k",
    "fix_dxt1_32k",
    "fix_dxt5_16k",
    "fix_random_64k",
    "fix_zero_64k",
    "gen_text_1m",
    "gen_mixed_1m",
    "gen_zero_1m",
    "gen_repeat_1m",
    "gen_random_1m",
]

# Cases paired against the original packer with the default/typical options.
ORACLE_SUBSET_NAMES = [
    "fix_text_64k",
    "fix_mixed_64k",
    "fix_structured_64k",
    "fix_exe_16k",
    "fix_raw32_64k",
    "fix_dxt1_32k",
    "fix_dxt5_16k",
    "fix_random_64k",
    "gen_text_1m",
    "gen_mixed_1m",
    "gen_repeat_1m",
    "gen_zero_1m",
    "gen_mixed_4m",
]

# Representative cases used to cross-check original-decoder acceptance of
# loly streams (EVERY loly variant on these cases).
ORACLE_VERIFY_CASE_NAMES = [
    "fix_text_64k",
    "fix_mixed_64k",
    "fix_raw32_64k",
    "fix_dxt1_32k",
    "gen_text_1m",
    "gen_mixed_1m",
    "gen_mixed_4m",
]

# Original packer variants.  `cases` is either "ORACLE" (all oracle subset
# cases) or an explicit list of case names.
ORACLE_VARIANTS = [
    {
        "name": "orig_default",
        "label": "orig -mt1 -d16m",
        "opts": ["-mt1", "-d16m"],
        "cases": "ORACLE",
    },
    {
        "name": "orig_ldmf0",
        "label": "orig -mt1 -d16m -ldmf0",
        "opts": ["-mt1", "-d16m", "-ldmf0"],
        "cases": "ORACLE",
    },
    {
        "name": "orig_ldmf1",
        "label": "orig -mt1 -d16m -ldmf1",
        "opts": ["-mt1", "-d16m", "-ldmf1"],
        "cases": ["fix_mixed_64k", "gen_mixed_1m"],
    },
    {
        "name": "orig_mtt0_mt3_d64m",
        "label": "orig -mtt0 -mt3 -d64m",
        "opts": ["-mtt0", "-mt3", "-d64m"],
        "cases": ["fix_mixed_64k", "gen_mixed_1m"],
    },
    {
        "name": "orig_mtt1",
        "label": "orig -mtt1 -mt1 -d16m",
        "opts": ["-mtt1", "-mt1", "-d16m"],
        "cases": ["fix_mixed_64k", "fix_text_64k"],
    },
]

# ---------------------------------------------------------------------------
# Deterministic generators (matching the spirit/content of tests/gen_corpus.py)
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


def _gen_text(n: int, seed: int = 1) -> bytes:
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


def _gen_structured(n: int, seed: int = 1) -> bytes:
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


def _gen_exe(n: int) -> bytes:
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


def _prng_bytes(label: str, n: int) -> bytes:
    if n <= 0:
        return b""
    return hashlib.shake_256(label.encode("utf-8")).digest(n)


def _gen_mixed(n: int) -> bytes:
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
    sizes[0] = (sizes[0][0], sizes[0][1] + (n - used))
    pieces = []
    for name, sz in sizes:
        if sz <= 0:
            continue
        if name == "zeros":
            pieces.append(b"\x00" * sz)
        elif name == "text":
            pieces.append(_gen_text(sz, seed=41))
        elif name == "structured":
            pieces.append(_gen_structured(sz, seed=43))
        elif name == "random":
            pieces.append(_prng_bytes("loly-corpus-v1:mixed:random", sz))
        elif name == "onebyte":
            pieces.append(bytes([0x5A]) * sz)
        elif name == "exe":
            pieces.append(_gen_exe(sz))
    data = b"".join(pieces)
    assert len(data) == n
    return data


def _gen_repeated(n: int) -> bytes:
    pat = bytes(((i * 37 + 11) ^ ((i * i) >> 3)) & 0xFF for i in range(61))
    return (pat * ((n + len(pat) - 1) // len(pat)))[:n]


GENERATORS = {
    "text": lambda n: _gen_text(n, seed=1),
    "mixed": _gen_mixed,
    "zero": lambda n: b"\x00" * n,
    "repeated": _gen_repeated,
    "random": lambda n: _prng_bytes("loly-corpus-v1:bench-random", n),
}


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


def build_cases(fixtures_dir: Path, work_dir: Path, corpus: str, name_filter):
    cases = []
    if corpus in ("full", "fixtures", "quick", "oracle"):
        if fixtures_dir.is_dir():
            for path in sorted(fixtures_dir.iterdir()):
                if not path.is_file() or not path.name.endswith(".bin"):
                    continue
                stem = path.name[:-4]
                cases.append(
                    {
                        "name": f"fix_{stem}",
                        "source": "fixture",
                        "content": classify_fixture(path.name),
                        "size": path.stat().st_size,
                        "path": path,
                    }
                )
    if corpus in ("full", "generated", "quick", "oracle"):
        for name, content, size in GENERATED_SPECS:
            cases.append(
                {
                    "name": name,
                    "source": "generated",
                    "content": content,
                    "size": size,
                    "path": None,
                }
            )
    if corpus == "quick":
        wanted = set(QUICK_CASE_NAMES)
        cases = [c for c in cases if c["name"] in wanted]
    elif corpus == "oracle":
        wanted = set(ORACLE_SUBSET_NAMES)
        cases = [c for c in cases if c["name"] in wanted]
    if name_filter:
        rx = re.compile(name_filter, re.IGNORECASE)
        cases = [c for c in cases if rx.search(c["name"])]
    # deterministic ordering: fixtures sorted, then generated in fixed order
    cases.sort(key=lambda c: (0 if c["source"] == "fixture" else 1, c["name"]))
    return cases


def materialize_input(case: dict, work_dir: Path) -> Path:
    path = case["path"]
    if path is not None:
        return path
    inp_dir = work_dir / "inputs"
    inp_dir.mkdir(parents=True, exist_ok=True)
    out = inp_dir / f"{case['name']}.bin"
    if out.exists() and out.stat().st_size == case["size"]:
        return out
    data = GENERATORS[case["content"]](case["size"])
    if len(data) != case["size"]:
        raise RuntimeError(f"generator for {case['name']} returned {len(data)}")
    tmp = out.with_suffix(".tmp")
    with open(tmp, "wb") as f:
        f.write(data)
    os.replace(tmp, out)
    return out


# ---------------------------------------------------------------------------
# Hashing / process helpers
# ---------------------------------------------------------------------------


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def round_ms(seconds: float) -> float:
    return round(seconds * 1000.0, 3)


def run_timed(cmd, cwd=None, timeout=240.0):
    """Run a command with timeout, measuring wall time; returns dict."""
    t0 = time.perf_counter()
    timed_out = False
    try:
        p = subprocess.Popen(
            cmd,
            cwd=str(cwd) if cwd else None,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
    except OSError as e:
        return {
            "ms": round_ms(time.perf_counter() - t0),
            "seconds": time.perf_counter() - t0,
            "rc": None,
            "timed_out": False,
            "error": str(e),
            "stdout_head": "",
            "stdout_tail": "",
            "stderr_tail": str(e),
        }
    try:
        out, err = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except OSError:
            try:
                p.kill()
            except OSError:
                pass
        out, err = p.communicate()
    dt = time.perf_counter() - t0
    return {
        "ms": round_ms(dt),
        "seconds": dt,
        "rc": None if timed_out else p.returncode,
        "timed_out": timed_out,
        "stdout_head": out[:500].decode("utf-8", "replace") if out else "",
        "stdout_tail": out[-2000:].decode("utf-8", "replace") if out else "",
        "stderr_tail": err[-2000:].decode("utf-8", "replace") if err else "",
    }


def link_or_copy(src: Path, dst: Path) -> None:
    try:
        os.link(src, dst)
    except OSError:
        shutil.copyfile(src, dst)


def loly_info(loly: Path, stream: Path, timeout: float):
    """Non-timed stream header inspection via `loly info --json`."""
    res = run_timed([str(loly), "info", "--json", str(stream)], timeout=timeout)
    info = {"ok": False, "rc": res["rc"]}
    if res["timed_out"]:
        return info
    for line in res["stdout_tail"].splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if obj.get("command") == "info":
            info = {
                "ok": bool(obj.get("ok")),
                "format_version": obj.get("format_version"),
                "stored_bytes": obj.get("stored_bytes"),
                "block_size": obj.get("block_size"),
                "dict_size": obj.get("dict_size"),
                "ldmf": obj.get("ldmf"),
                "lmode": obj.get("lmode"),
                "threads": obj.get("threads"),
                "preview": obj.get("preview"),
            }
            break
    return info


# ---------------------------------------------------------------------------
# Benchmark actions
# ---------------------------------------------------------------------------


def encode_loly(loly: Path, variant: dict, inp: Path, stream_path: Path,
                runs: int, timeout: float):
    stream_path.parent.mkdir(parents=True, exist_ok=True)
    try:
        stream_path.unlink()
    except FileNotFoundError:
        pass
    cmd = [
        str(loly), "a", "--no-verify", "--no-sync", "-q", "-f",
        "-o", str(stream_path), *variant["args"], str(inp),
    ]
    times = []
    errors = []
    for i in range(runs):
        res = run_timed(cmd, timeout=timeout)
        if res["timed_out"] or res["rc"] != 0:
            errors.append(
                {
                    "run": i,
                    "rc": res["rc"],
                    "timed_out": res["timed_out"],
                    "stderr_tail": res["stderr_tail"],
                }
            )
            break
        if not stream_path.is_file():
            errors.append({"run": i, "error": "missing output stream"})
            break
        times.append(res["ms"])
    rec = {
        "cmd": cmd,
        "opts": list(variant["args"]),
        "encode_ms": min(times) if times else None,
        "encode_runs_ms": times,
        "ok": bool(times) and not errors,
    }
    if errors:
        rec["errors"] = errors
    if rec["ok"]:
        rec["stream_bytes"] = stream_path.stat().st_size
        rec["stream_sha256"] = sha256_file(stream_path)
        rec["stream_info"] = loly_info(loly, stream_path, timeout)
    return rec


def decode_loly(loly: Path, stream_path: Path, inp_path: Path, inp_size: int,
                inp_sha256: str, tmp_out: Path, runs: int, timeout: float):
    cmd = [
        str(loly), "x", "--no-sync", "-q", "-f", "-o", str(tmp_out),
        str(stream_path),
    ]
    times = []
    errors = []
    for i in range(runs):
        res = run_timed(cmd, timeout=timeout)
        if res["timed_out"] or res["rc"] != 0:
            errors.append(
                {
                    "run": i,
                    "rc": res["rc"],
                    "timed_out": res["timed_out"],
                    "stderr_tail": res["stderr_tail"],
                }
            )
            break
        if not tmp_out.is_file():
            errors.append({"run": i, "error": "missing decoded output"})
            break
        times.append(res["ms"])
    ok = bool(times) and not errors
    verify = None
    if ok:
        out_size = tmp_out.stat().st_size
        out_sha = sha256_file(tmp_out)
        verify = (out_size == inp_size and out_sha == inp_sha256)
        ok = verify
        if not verify:
            errors.append(
                {
                    "error": "decode mismatch",
                    "expected_size": inp_size,
                    "got_size": out_size,
                    "expected_sha256": inp_sha256,
                    "got_sha256": out_sha,
                }
            )
    rec = {
        "cmd": cmd,
        "decode_ms": min(times) if times else None,
        "decode_runs_ms": times,
        "decode_ok": ok,
        "verified": verify,
    }
    if errors:
        rec["errors"] = errors
    return rec


def oracle_pack(oracle: Path, opts: list, inp: Path, stream_path: Path,
                work_dir: Path, timeout: float):
    stream_path.parent.mkdir(parents=True, exist_ok=True)
    try:
        stream_path.unlink()
    except FileNotFoundError:
        pass
    td = Path(tempfile.mkdtemp(prefix="oracle-pack-", dir=str(work_dir / "tmp")))
    try:
        local_in = td / "in.bin"
        link_or_copy(inp, local_in)
        local_out = td / "out.lolz"
        cmd = [str(oracle), "pack", "in.bin", "out.lolz", *opts]
        res = run_timed(cmd, cwd=td, timeout=timeout)
        ok = (not res["timed_out"]) and res["rc"] == 0 and local_out.is_file()
        rec = {
            "cmd": cmd,
            "opts": list(opts),
            "pack_ms": res["ms"],
            "rc": res["rc"],
            "timed_out": res["timed_out"],
            "ok": ok,
        }
        if not ok:
            rec["stdout_tail"] = res["stdout_tail"]
            rec["stderr_tail"] = res["stderr_tail"]
            return rec
        shutil.copyfile(local_out, stream_path)
        rec["stream_bytes"] = stream_path.stat().st_size
        rec["stream_sha256"] = sha256_file(stream_path)
        return rec
    finally:
        shutil.rmtree(td, ignore_errors=True)


def oracle_unpack(oracle: Path, stream_path: Path, inp_path: Path,
                  inp_size: int, inp_sha256: str, work_dir: Path,
                  timeout: float):
    td = Path(tempfile.mkdtemp(prefix="oracle-unpack-", dir=str(work_dir / "tmp")))
    try:
        local_in = td / "in.lolz"
        link_or_copy(stream_path, local_in)
        local_out = td / "out.bin"
        cmd = [str(oracle), "unpack", "in.lolz", "out.bin"]
        res = run_timed(cmd, cwd=td, timeout=timeout)
        ok = (not res["timed_out"]) and res["rc"] == 0 and local_out.is_file()
        verify = None
        got_size = None
        got_sha = None
        if ok:
            got_size = local_out.stat().st_size
            got_sha = sha256_file(local_out)
            verify = (got_size == inp_size and got_sha == inp_sha256)
            ok = verify
        rec = {
            "cmd": cmd,
            "unpack_ms": res["ms"],
            "rc": res["rc"],
            "timed_out": res["timed_out"],
            "ok": ok,
            "verified": verify,
        }
        if verify is not True:
            rec["expected_size"] = inp_size
            rec["got_size"] = got_size
            rec["expected_sha256"] = inp_sha256
            rec["got_sha256"] = got_sha
            if res["stderr_tail"]:
                rec["stderr_tail"] = res["stderr_tail"]
            if res["stdout_tail"]:
                rec["stdout_tail"] = res["stdout_tail"]
        return rec
    finally:
        shutil.rmtree(td, ignore_errors=True)


# ---------------------------------------------------------------------------
# Metadata
# ---------------------------------------------------------------------------


def cpu_model() -> str:
    try:
        with open("/proc/cpuinfo", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.lower().startswith("model name"):
                    return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return platform.processor() or "unknown"


def mem_total_kib() -> int | None:
    try:
        with open("/proc/meminfo", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.startswith("MemTotal:"):
                    return int(line.split()[1])
    except (OSError, ValueError, IndexError):
        pass
    return None


def loadavg() -> str | None:
    try:
        with open("/proc/loadavg", "r", encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return None


def git_head(repo: Path) -> str | None:
    try:
        r = subprocess.run(
            ["git", "-C", str(repo), "rev-parse", "HEAD"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10,
        )
        if r.returncode == 0:
            return r.stdout.decode().strip() or None
    except (OSError, subprocess.SubprocessError):
        pass
    return None


def collect_meta(loly: Path, oracle: Path, oracle_enabled: bool,
                 timeout: float) -> dict:
    meta = {
        "timestamp_utc": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "hostname": platform.node(),
        "platform": platform.platform(),
        "kernel": platform.release(),
        "arch": platform.machine(),
        "cpu_model": cpu_model(),
        "cpu_count": os.cpu_count(),
        "mem_total_kib": mem_total_kib(),
        "python": platform.python_version(),
        "git_head": git_head(REPO_ROOT),
        "loly_path": str(loly),
        "oracle_path": str(oracle),
        "loly_sha256": sha256_file(loly) if loly.is_file() else None,
        "wine_version": None,
        "loly_version": None,
        "oracle_version_banner": None,
        "oracle_wine_baseline_ms": None,
        "oracle_wine_baseline_runs_ms": [],
        "loadavg_start": loadavg(),
        "loadavg_end": None,
    }
    if loly.is_file():
        r = run_timed([str(loly), "--version"], timeout=timeout)
        if r["rc"] == 0:
            meta["loly_version"] = r["stdout_tail"].strip()
    try:
        w = subprocess.run(
            ["wine", "--version"], stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, timeout=15,
        )
        if w.returncode == 0:
            meta["wine_version"] = w.stdout.decode(errors="replace").strip()
    except (OSError, subprocess.SubprocessError):
        pass
    if oracle_enabled and oracle.is_file():
        # Warm up Wine (first invocation is cold) and measure process startup
        # baseline of the original packer banner path.
        runs = []
        banner = None
        for _ in range(2):
            r = run_timed([str(oracle), "version"], timeout=timeout)
            runs.append(r["ms"])
            if r["rc"] == 0 and banner is None and r["stdout_head"]:
                banner = r["stdout_head"].splitlines()[0].strip()
        meta["oracle_wine_baseline_runs_ms"] = runs
        meta["oracle_wine_baseline_ms"] = min(runs) if runs else None
        meta["oracle_version_banner"] = banner
    return meta


# ---------------------------------------------------------------------------
# Summary / comparison computation
# ---------------------------------------------------------------------------


def ratio_or_none(stream_bytes, input_bytes):
    if not input_bytes:
        return None
    return stream_bytes / input_bytes


def median(values):
    if not values:
        return None
    s = sorted(values)
    n = len(s)
    if n % 2:
        return s[n // 2]
    return (s[n // 2 - 1] + s[n // 2]) / 2.0


def summarize(report: dict) -> dict:
    cases = report["cases"]
    loly_variant_names = [v["name"] for v in report["config"]["loly_variants"]]
    oracle_variant_names = [v["name"] for v in report["config"]["oracle_variants"]]

    by_encoder = {}
    for vname in loly_variant_names:
        rows = []
        for c in cases:
            r = c.get("loly", {}).get(vname)
            if r and r.get("ok") and r.get("stream_bytes") is not None:
                rows.append((c, r))
        in_sum = sum(c["in_bytes"] for c, _ in rows)
        out_sum = sum(r["stream_bytes"] for _, r in rows)
        ratios = [
            r["stream_bytes"] / c["in_bytes"]
            for c, r in rows if c["in_bytes"] > 0
        ]
        enc_times = [r["encode_ms"] for _, r in rows if r.get("encode_ms") is not None]
        dec_times = [
            r.get("decode", {}).get("decode_ms")
            for _, r in rows if r.get("decode", {}).get("decode_ms") is not None
        ]
        by_encoder[vname] = {
            "cases": len(rows),
            "cases_total": len(cases),
            "encode_ok": len(rows),
            "decode_ok": sum(
                1 for _, r in rows if r.get("decode", {}).get("decode_ok")
            ),
            "input_bytes": in_sum,
            "stream_bytes": out_sum,
            "ratio": ratio_or_none(out_sum, in_sum),
            "ratio_pct": (100.0 * out_sum / in_sum) if in_sum else None,
            "mean_case_ratio_pct": (
                100.0 * sum(ratios) / len(ratios) if ratios else None
            ),
            "median_case_ratio_pct": (
                100.0 * median(ratios) if ratios else None
            ),
            "encode_total_ms": round(sum(enc_times), 3) if enc_times else None,
            "encode_mean_ms": (
                round(sum(enc_times) / len(enc_times), 3) if enc_times else None
            ),
            "decode_total_ms": round(sum(dec_times), 3) if dec_times else None,
            "decode_mean_ms": (
                round(sum(dec_times) / len(dec_times), 3) if dec_times else None
            ),
        }
    for vname in oracle_variant_names:
        rows = []
        for c in cases:
            r = c.get("oracle", {}).get(vname)
            if r and r.get("ok") and r.get("stream_bytes") is not None:
                rows.append((c, r))
        in_sum = sum(c["in_bytes"] for c, _ in rows)
        out_sum = sum(r["stream_bytes"] for _, r in rows)
        ratios = [
            r["stream_bytes"] / c["in_bytes"]
            for c, r in rows if c["in_bytes"] > 0
        ]
        pack_times = [r["pack_ms"] for _, r in rows]
        unpack_times = [
            r.get("oracle_unpack", {}).get("unpack_ms")
            for _, r in rows
            if r.get("oracle_unpack", {}).get("unpack_ms") is not None
        ]
        by_encoder[vname] = {
            "cases": len(rows),
            "cases_total": len(cases),
            "pack_ok": len(rows),
            "input_bytes": in_sum,
            "stream_bytes": out_sum,
            "ratio": ratio_or_none(out_sum, in_sum),
            "ratio_pct": (100.0 * out_sum / in_sum) if in_sum else None,
            "mean_case_ratio_pct": (
                100.0 * sum(ratios) / len(ratios) if ratios else None
            ),
            "median_case_ratio_pct": (
                100.0 * median(ratios) if ratios else None
            ),
            "pack_total_ms": round(sum(pack_times), 3) if pack_times else None,
            "pack_mean_ms": (
                round(sum(pack_times) / len(pack_times), 3)
                if pack_times else None
            ),
            "oracle_unpack_total_ms": (
                round(sum(unpack_times), 3) if unpack_times else None
            ),
            "oracle_unpack_mean_ms": (
                round(sum(unpack_times) / len(unpack_times), 3)
                if unpack_times else None
            ),
        }

    pairs = {}
    for ov in oracle_variant_names:
        for lv in loly_variant_names:
            rows = []
            for c in cases:
                lr = c.get("loly", {}).get(lv)
                orr = c.get("oracle", {}).get(ov)
                if (
                    lr and lr.get("ok") and lr.get("stream_bytes") is not None
                    and orr and orr.get("ok") and orr.get("stream_bytes") is not None
                ):
                    rows.append((c, lr, orr))
            if not rows:
                continue
            sum_in = sum(c["in_bytes"] for c, _, _ in rows)
            sum_l = sum(lr["stream_bytes"] for _, lr, _ in rows)
            sum_o = sum(orr["stream_bytes"] for _, _, orr in rows)
            ratios = [
                lr["stream_bytes"] / orr["stream_bytes"]
                for _, lr, orr in rows if orr["stream_bytes"]
            ]
            wins = sum(
                1 for _, lr, orr in rows
                if lr["stream_bytes"] < orr["stream_bytes"]
            )
            ties = sum(
                1 for _, lr, orr in rows
                if lr["stream_bytes"] == orr["stream_bytes"]
            )
            losses = len(rows) - wins - ties
            loly_dec = [
                lr.get("decode", {}).get("decode_ms")
                for _, lr, _ in rows
                if lr.get("decode", {}).get("decode_ms") is not None
            ]
            orig_in_loly = [
                orr.get("decode_loly", {}).get("decode_ms")
                for _, _, orr in rows
                if orr.get("decode_loly", {}).get("decode_ms") is not None
            ]
            orig_unpack = [
                orr.get("oracle_unpack", {}).get("unpack_ms")
                for _, _, orr in rows
                if orr.get("oracle_unpack", {}).get("unpack_ms") is not None
            ]
            pairs[f"{lv} / {ov}"] = {
                "cases": len(rows),
                "input_bytes": sum_in,
                "loly_bytes": sum_l,
                "orig_bytes": sum_o,
                "loly_over_orig": (sum_l / sum_o) if sum_o else None,
                "delta_pct": (
                    100.0 * (sum_l - sum_o) / sum_o if sum_o else None
                ),
                "mean_case_loly_over_orig": (
                    sum(ratios) / len(ratios) if ratios else None
                ),
                "loly_smaller": wins,
                "equal": ties,
                "loly_larger": losses,
                "loly_decode_total_ms": round(sum(loly_dec), 3) if loly_dec else None,
                "loly_decode_of_orig_streams_total_ms": (
                    round(sum(orig_in_loly), 3) if orig_in_loly else None
                ),
                "orig_unpack_total_ms": (
                    round(sum(orig_unpack), 3) if orig_unpack else None
                ),
                "case_names": [c["name"] for c, _, _ in rows],
            }

    # Oracle acceptance of loly streams (only on cases where checked).
    acceptance = {}
    for lv in loly_variant_names:
        checked = accepted = rejected = failed = none = 0
        failures = []
        for c in cases:
            lr = c.get("loly", {}).get(lv)
            if not lr or not lr.get("ok"):
                continue
            ou = lr.get("oracle_accept")
            if ou is None:
                continue
            checked += 1
            if ou.get("ok"):
                accepted += 1
            else:
                if ou.get("timed_out") or ou.get("rc") not in (0, None):
                    failed += 1
                else:
                    rejected += 1
                failures.append(
                    {
                        "case": c["name"],
                        "rc": ou.get("rc"),
                        "timed_out": ou.get("timed_out"),
                        "verified": ou.get("verified"),
                    }
                )
        acceptance[lv] = {
            "checked": checked,
            "accepted": accepted,
            "rejected": rejected,
            "failed": failed,
            "failures": failures,
        }
    return {
        "by_encoder": by_encoder,
        "by_pair": pairs,
        "loly_stream_oracle_acceptance": acceptance,
    }


# ---------------------------------------------------------------------------
# Markdown rendering
# ---------------------------------------------------------------------------


def md_table(headers, rows):
    out = ["| " + " | ".join(headers) + " |",
           "|" + "|".join(["---"] * len(headers)) + "|"]
    for row in rows:
        out.append("| " + " | ".join(str(x) for x in row) + " |")
    return "\n".join(out)


def fmt_int(v):
    return "-" if v is None else f"{v}"


def fmt_ms(v):
    if v is None:
        return "-"
    if v >= 1000:
        return f"{v/1000.0:.2f} s"
    return f"{v:.1f} ms"


def fmt_pct(v):
    return "-" if v is None else f"{v:.3f}%"


def render_markdown(report: dict) -> str:
    meta = report["meta"]
    cfg = report["config"]
    summary = report["summary"]
    cases = report["cases"]
    loly_variants = report["config"]["loly_variants"]
    oracle_variants = report["config"]["oracle_variants"]
    loly_names = [v["name"] for v in loly_variants]
    oracle_names = [v["name"] for v in oracle_variants]

    lines = []
    lines.append("# loly vs lolz v22c4b benchmark report")
    lines.append("")
    lines.append(f"- Date (UTC): {meta['timestamp_utc']}")
    lines.append(f"- Host: {meta['hostname']} ({meta['platform']}; {meta['arch']})")
    lines.append(
        f"- CPU: {meta['cpu_model']} ({meta['cpu_count']} logical CPUs)"
    )
    if meta.get("mem_total_kib"):
        lines.append(f"- RAM: {meta['mem_total_kib']/1024/1024:.1f} GiB")
    lines.append(f"- Kernel: {meta['kernel']}")
    lines.append(f"- loly: `{meta.get('loly_path')}`")
    if meta.get("loly_version"):
        lines.append(f"  - version: `{meta['loly_version'].splitlines()[0]}`")
    lines.append(f"- Wine: {meta.get('wine_version')}")
    if meta.get("oracle_version_banner"):
        lines.append(f"- Original banner: `{meta['oracle_version_banner']}`")
    if meta.get("oracle_wine_baseline_ms") is not None:
        lines.append(
            "- Oracle `version` Wine startup baseline (min of 2): "
            f"{fmt_ms(meta['oracle_wine_baseline_ms'])} "
            f"(runs: {meta.get('oracle_wine_baseline_runs_ms')})"
        )
    lines.append(f"- git HEAD: `{meta.get('git_head')}`")
    if meta.get("loadavg_start"):
        lines.append(
            f"- Load average (start/end): `{meta.get('loadavg_start')}` / "
            f"`{meta.get('loadavg_end')}`"
        )
    lines.append("")
    lines.append("## Commands and methodology")
    lines.append("")
    lines.append("```sh")
    lines.append("# loly encode (timed, --no-verify/--no-sync):")
    lines.append("build/loly a --no-verify --no-sync -q -f -o <out.lolz> <variant-opts> <in>")
    lines.append("# loly decode (timed, --no-sync):")
    lines.append("build/loly x --no-sync -q -f -o <out.bin> <stream.lolz>")
    lines.append("# original packer (via Wine, relative paths from scratch cwd):")
    lines.append("tools/oracle/oracle.sh pack in.bin out.lolz <opts>")
    lines.append("# original decoder (via Wine, relative paths from scratch cwd):")
    lines.append("tools/oracle/oracle.sh unpack in.lolz out.bin")
    lines.append("```")
    lines.append("")
    lines.append(
        f"- Corpus preset: `{cfg['corpus']}`; cases: {len(cases)}; "
        f"filter: `{cfg.get('filter') or ''}`."
    )
    lines.append(
        f"- Timing: loly encode/decode = best of {cfg['runs']} runs for inputs "
        f"<= {cfg['large_bytes']} bytes, best of {cfg['runs_large']} run(s) "
        "above that; original packer/decoder = single run under Wine."
    )
    lines.append(
        "- loly timing runs use `--no-verify --no-sync` (encode) and "
        "`--no-sync` (decode), isolating codec + CLI work from round-trip "
        "verification and fsync. Oracle timings include Wine process startup; "
        "see the `version` baseline above."
    )
    lines.append(
        "- Every loly stream is decoded by `loly x` and compared byte-for-byte "
        "with the input; every original stream is decoded by both `loly x` "
        "and `oracle.sh unpack` and compared. Python refdec is not used for "
        "timing."
    )
    lines.append("")
    lines.append("loly variants (options passed to `loly a`):")
    lines.append("")
    for v in loly_variants:
        lines.append(f"- `{v['name']}` ({v['label']}): `{' '.join(v['args'])}`")
    lines.append("")
    if oracle_variants:
        lines.append("original packer variants (`oracle.sh pack` options):")
        lines.append("")
        for v in oracle_variants:
            lines.append(f"- `{v['name']}` ({v['label']}): `{' '.join(v['opts'])}`")
        lines.append("")
    lines.append("## Summary by encoder variant")
    lines.append("")
    rows = []
    for v in loly_variants + oracle_variants:
        s = summary["by_encoder"].get(v["name"])
        if not s:
            continue
        if v["name"] in loly_names:
            rows.append([
                v["label"],
                s["cases"],
                fmt_int(s["input_bytes"]),
                fmt_int(s["stream_bytes"]),
                fmt_pct(s["ratio_pct"]),
                fmt_pct(s.get("median_case_ratio_pct")),
                fmt_ms(s["encode_total_ms"]),
                fmt_ms(s["encode_mean_ms"]),
                fmt_ms(s["decode_total_ms"]),
                fmt_ms(s["decode_mean_ms"]),
            ])
        else:
            rows.append([
                v["label"],
                s["cases"],
                fmt_int(s["input_bytes"]),
                fmt_int(s["stream_bytes"]),
                fmt_pct(s["ratio_pct"]),
                fmt_pct(s.get("median_case_ratio_pct")),
                fmt_ms(s["pack_total_ms"]),
                fmt_ms(s["pack_mean_ms"]),
                fmt_ms(s["oracle_unpack_total_ms"]),
                fmt_ms(s["oracle_unpack_mean_ms"]),
            ])
    lines.append(md_table(
        ["variant", "cases", "input B", "stream B", "ratio", "median case ratio",
         "encode/pack total", "encode/pack mean", "decode/unpack total",
         "decode/unpack mean"],
        rows,
    ))
    lines.append("")
    lines.append("## Paired stream-size comparison (loly vs original)")
    lines.append("")
    rows = []
    for key, p in summary["by_pair"].items():
        rows.append([
            key,
            p["cases"],
            fmt_int(p["loly_bytes"]),
            fmt_int(p["orig_bytes"]),
            f"{p['loly_over_orig']:.4f}" if p["loly_over_orig"] else "-",
            f"{p['delta_pct']:+.2f}%" if p["delta_pct"] is not None else "-",
            f"{p['loly_smaller']}/{p['equal']}/{p['loly_larger']}",
            f"{p['mean_case_loly_over_orig']:.4f}"
            if p["mean_case_loly_over_orig"] else "-",
            fmt_ms(p["loly_decode_total_ms"]),
            fmt_ms(p["loly_decode_of_orig_streams_total_ms"]),
            fmt_ms(p["orig_unpack_total_ms"]),
        ])
    lines.append(md_table(
        ["pair (loly / original)", "cases", "loly B", "orig B", "loly/orig",
         "delta", "smaller/equal/larger", "mean case loly/orig",
         "loly dec of loly streams", "loly dec of orig streams",
         "orig dec of orig streams"],
        rows,
    ))
    lines.append("")
    lines.append("## Per-case loly stream sizes and timings")
    lines.append("")
    rows = []
    for c in cases:
        row = [c["name"], fmt_int(c["in_bytes"])]
        for lv in loly_names:
            lr = c.get("loly", {}).get(lv)
            row.append(
                fmt_int(lr.get("stream_bytes")) if lr and lr.get("ok") else "-"
            )
        for lv in loly_names:
            lr = c.get("loly", {}).get(lv)
            row.append(fmt_ms(lr.get("encode_ms")) if lr and lr.get("ok") else "-")
        for lv in loly_names:
            lr = c.get("loly", {}).get(lv)
            dec = lr.get("decode", {}) if lr else {}
            row.append(fmt_ms(dec.get("decode_ms")) if lr and lr.get("ok") else "-")
        rows.append(row)
    headers = (
        ["case", "input B"]
        + [f"{v['label']} B" for v in loly_variants]
        + [f"{v['label']} enc" for v in loly_variants]
        + [f"{v['label']} dec" for v in loly_variants]
    )
    lines.append(md_table(headers, rows))
    lines.append("")
    lines.append("## Per-case original packer results (oracle subset)")
    lines.append("")
    baseline_name = None
    if "loly_l3" in loly_names:
        baseline_name = "loly_l3"
    else:
        for v in loly_variants:
            if v.get("level") == 3:
                baseline_name = v["name"]
                break
        if baseline_name is None and loly_names:
            baseline_name = loly_names[0]
    baseline_label = next(
        (v["label"] for v in loly_variants if v["name"] == baseline_name),
        baseline_name,
    )
    rows = []
    for c in cases:
        orows = c.get("oracle", {})
        if not orows:
            continue
        base = [
            c["name"],
            fmt_int(c["in_bytes"]),
        ]
        for ov in oracle_names:
            orr = orows.get(ov)
            if ov in ("orig_default", "orig_ldmf0"):
                base.append(
                    fmt_int(orr.get("stream_bytes"))
                    if orr and orr.get("ok") else "-"
                )
                base.append(
                    fmt_ms(orr.get("pack_ms")) if orr and orr.get("ok") else "-"
                )
                ou = orr.get("oracle_unpack", {}) if orr else {}
                base.append(
                    fmt_ms(ou.get("unpack_ms")) if ou.get("ok") else "-"
                )
        base_loly = c.get("loly", {}).get(baseline_name) if baseline_name else None
        od = orows.get("orig_default")
        ol = orows.get("orig_ldmf0")
        if base_loly and base_loly.get("ok") and od and od.get("ok") and od.get("stream_bytes"):
            base.append(
                f"{base_loly['stream_bytes']/od['stream_bytes']:.4f}"
            )
        else:
            base.append("-")
        if base_loly and base_loly.get("ok") and ol and ol.get("ok") and ol.get("stream_bytes"):
            base.append(
                f"{base_loly['stream_bytes']/ol['stream_bytes']:.4f}"
            )
        else:
            base.append("-")
        rows.append(base)
    lines.append(md_table(
        ["case", "input B",
         "orig default B", "pack", "oracle dec",
         "orig ldmf0 B", "pack", "oracle dec",
         f"{baseline_label}/default", f"{baseline_label}/ldmf0"],
        rows,
    ))
    lines.append("")
    lines.append("## Special oracle variants")
    lines.append("")
    rows = []
    for c in cases:
        for v in oracle_variants:
            if v["name"] in ("orig_default", "orig_ldmf0"):
                continue
            orr = c.get("oracle", {}).get(v["name"])
            if not orr:
                continue
            l3 = c.get("loly", {}).get(baseline_name) if baseline_name else None
            ratio = (
                f"{l3['stream_bytes']/orr['stream_bytes']:.4f}"
                if l3 and l3.get("ok") and orr.get("ok")
                and orr.get("stream_bytes") else "-"
            )
            ou = orr.get("oracle_unpack", {})
            rows.append([
                c["name"],
                v["label"],
                fmt_int(orr.get("stream_bytes")) if orr.get("ok") else "-",
                fmt_ms(orr.get("pack_ms")),
                fmt_ms(ou.get("unpack_ms")) if ou.get("ok") else "-",
                ratio,
            ])
    if rows:
        lines.append(md_table(
            ["case", "variant", "stream B", "pack", "oracle dec",
             f"{baseline_label}/orig"],
            rows,
        ))
        lines.append("")
    lines.append("## Original-decoder acceptance of loly streams")
    lines.append("")
    acc = summary["loly_stream_oracle_acceptance"]
    rows = []
    for lv in loly_names:
        a = acc.get(lv, {})
        rows.append([
            lv,
            a.get("checked", 0),
            a.get("accepted", 0),
            a.get("rejected", 0),
            a.get("failed", 0),
            "; ".join(
                f"{f['case']}(rc={f['rc']},timeout={f['timed_out']})"
                for f in a.get("failures", [])
            ) or "-",
        ])
    lines.append(md_table(
        ["loly variant", "checked", "accepted", "rejected", "failed",
         "failures"],
        rows,
    ))
    lines.append("")
    lines.append(
        "Acceptance verification was attempted on representative cases: "
        + ", ".join(ORACLE_VERIFY_CASE_NAMES)
        + "."
    )
    lines.append("")
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def parse_variant_spec(spec: str):
    """Parse NAME=ARGS (shell-like option string) into a variant dict."""
    import shlex
    if "=" not in spec:
        raise argparse.ArgumentTypeError(
            f"variant must be NAME=ARGS: {spec!r}"
        )
    name, argstr = spec.split("=", 1)
    name = name.strip()
    if not name or not re.fullmatch(r"[A-Za-z0-9_.-]+", name):
        raise argparse.ArgumentTypeError(f"invalid variant name: {name!r}")
    try:
        args = shlex.split(argstr)
    except ValueError as e:
        raise argparse.ArgumentTypeError(f"invalid variant args: {e}")
    if not args:
        raise argparse.ArgumentTypeError(f"empty variant args for {name!r}")
    return {"name": name, "args": args}


def parse_label_spec(spec: str):
    if "=" not in spec:
        raise argparse.ArgumentTypeError(
            f"label must be NAME=LABEL: {spec!r}"
        )
    name, label = spec.split("=", 1)
    name = name.strip()
    if not name or not label.strip():
        raise argparse.ArgumentTypeError(f"invalid variant label: {spec!r}")
    return name.strip(), label.strip()


def parse_levels(s: str):
    levels = []
    for part in s.split(","):
        part = part.strip()
        if not part:
            continue
        try:
            lvl = int(part)
        except ValueError:
            raise argparse.ArgumentTypeError(f"invalid level: {part!r}")
        if lvl < 1 or lvl > 5:
            raise argparse.ArgumentTypeError(f"level out of range 1..5: {lvl}")
        if lvl not in levels:
            levels.append(lvl)
    if not levels:
        raise argparse.ArgumentTypeError("empty --levels")
    return levels


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="Benchmark loly vs original lolz v22c4b (Wine oracle).",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    ap.add_argument(
        "--corpus", default="full",
        choices=["full", "quick", "fixtures", "generated", "oracle"],
        help="corpus preset",
    )
    ap.add_argument(
        "--filter", default=None,
        help="regex filter applied to case names (re.search, case-insensitive)",
    )
    ap.add_argument(
        "--levels", default="1,3,5", type=parse_levels,
        help="comma-separated loly levels (1..5)",
    )
    ap.add_argument(
        "--detect-off-level", type=int, default=3, choices=[1, 2, 3, 4, 5],
        help="level used for the --detect=off variant",
    )
    ap.add_argument(
        "--threads", type=int, default=1,
        help="--threads value for the level/dt0/ldmf0 baseline variants "
             "(0 = auto; default 1 keeps the deterministic single-stream "
             "ratio baseline)",
    )
    ap.add_argument(
        "--ldmf-off-level", type=int, default=3, choices=[0, 1, 2, 3, 4, 5],
        help="level used for the --ldmf=off variant (0 disables the variant)",
    )
    ap.add_argument(
        "--mt-level", type=int, default=3, choices=[1, 2, 3, 4, 5],
        help="level used for the multithreaded mtt0/mtt1 variants",
    )
    ap.add_argument(
        "--mt-threads", type=int, default=4,
        help="thread count for the extra mtt0 and mtt1 variants "
             "(0 disables both)",
    )
    ap.add_argument(
        "--variant", action="append", type=parse_variant_spec, default=None,
        metavar="NAME=ARGS",
        help="explicit loly variant, repeatable; overrides --levels/"
             "--detect-off-level/--ldmf-off-level/--mt-* when given",
    )
    ap.add_argument(
        "--variant-label", action="append", type=parse_label_spec,
        default=None, metavar="NAME=LABEL",
        help="override the display label of a loly variant (repeatable)",
    )
    ap.add_argument(
        "--runs", type=int, default=3,
        help="loly timing runs (best) for inputs <= --large-bytes",
    )
    ap.add_argument(
        "--runs-large", type=int, default=1,
        help="loly timing runs (best) for inputs > --large-bytes",
    )
    ap.add_argument(
        "--large-bytes", type=int, default=2 << 20,
        help="input-size threshold for --runs-large",
    )
    ap.add_argument(
        "--timeout", type=float, default=240.0,
        help="per-command timeout in seconds",
    )
    ap.add_argument(
        "--work-dir", default=str(DEFAULT_WORK_DIR),
        help="scratch/work directory (streams and reports)",
    )
    ap.add_argument(
        "--json-out", default=None,
        help="JSON report path (default: <work-dir>/bench_report.json)",
    )
    ap.add_argument(
        "--md-out", default=None,
        help="Markdown report path (default: <work-dir>/bench_report.md)",
    )
    ap.add_argument(
        "--loly", default=str(DEFAULT_LOLY),
        help="loly binary path",
    )
    ap.add_argument(
        "--oracle-sh", default=str(DEFAULT_ORACLE),
        help="oracle wrapper script path (tools/oracle/oracle.sh)",
    )
    ap.add_argument(
        "--fixtures-dir", default=str(DEFAULT_FIXTURES),
        help="fixture inputs directory",
    )
    og = ap.add_mutually_exclusive_group()
    og.add_argument(
        "--oracle", dest="oracle_enabled", action="store_true", default=True,
        help="enable original packer/decoder under Wine (default)",
    )
    og.add_argument(
        "--no-oracle", dest="oracle_enabled", action="store_false",
        help="skip all Wine/oracle work",
    )
    ap.add_argument(
        "--no-oracle-verify", dest="oracle_verify", action="store_false",
        default=True,
        help="skip original-decoder acceptance check of loly streams",
    )
    ap.add_argument(
        "--clean-streams", action="store_true",
        help="delete saved streams after reports are written",
    )
    ap.add_argument(
        "--list", action="store_true",
        help="list selected corpus cases and exit",
    )
    args = ap.parse_args(argv)

    # Validate numeric options.
    if args.runs < 1 or args.runs_large < 1:
        ap.error("--runs/--runs-large must be >= 1")
    if args.timeout <= 0:
        ap.error("--timeout must be > 0")
    if args.threads < 0 or args.threads > 256:
        ap.error("--threads must be 0..256")
    if args.mt_threads < 0 or args.mt_threads > 256:
        ap.error("--mt-threads must be 0..256")
    levels = args.levels
    detect_level = args.detect_off_level
    ldmf_off_level = args.ldmf_off_level
    mt_level = args.mt_level
    mt_threads = args.mt_threads
    base_threads = args.threads
    thread_arg = f"--threads={base_threads}"
    thread_tag = f"t{base_threads}" if base_threads else "auto"
    if args.variant:
        loly_variants = [dict(v) for v in args.variant]
        seen_names = set()
        for v in loly_variants:
            if v["name"] in seen_names:
                ap.error(f"duplicate --variant name: {v['name']}")
            seen_names.add(v["name"])
            v.setdefault("label", f"loly {v['name']}")
            v.setdefault("level", None)
    else:
        loly_variants = []
        for lvl in levels:
            loly_variants.append(
                {
                    "name": f"loly_l{lvl}",
                    "label": f"loly L{lvl} ({thread_tag})",
                    "args": [f"--level={lvl}", thread_arg],
                    "level": lvl,
                }
            )
        loly_variants.append(
            {
                "name": f"loly_l{detect_level}_dt0",
                "label": f"loly L{detect_level} detect-off ({thread_tag})",
                "args": [f"--level={detect_level}", "--detect=off", thread_arg],
                "level": detect_level,
            }
        )
        if ldmf_off_level:
            loly_variants.append(
                {
                    "name": f"loly_l{ldmf_off_level}_ldmf0",
                    "label": f"loly L{ldmf_off_level} ldmf-off ({thread_tag})",
                    "args": [f"--level={ldmf_off_level}", "--ldmf=off",
                             thread_arg],
                    "level": ldmf_off_level,
                }
            )
        if mt_threads:
            loly_variants.append(
                {
                    "name": f"loly_l{mt_level}_t{mt_threads}",
                    "label": f"loly L{mt_level} t{mt_threads} mtt0",
                    "args": [f"--level={mt_level}", f"--threads={mt_threads}"],
                    "level": mt_level,
                }
            )
            loly_variants.append(
                {
                    "name": f"loly_l{mt_level}_mtt1_t{mt_threads}",
                    "label": f"loly L{mt_level} mtt1 t{mt_threads}",
                    "args": [f"--level={mt_level}", "--lmode=1",
                             f"--threads={mt_threads}"],
                    "level": mt_level,
                }
            )
    label_overrides = dict(args.variant_label or [])
    for v in loly_variants:
        if v["name"] in label_overrides:
            v["label"] = label_overrides[v["name"]]
    unknown_labels = sorted(set(label_overrides) - {v["name"] for v in loly_variants})
    if unknown_labels:
        ap.error(f"--variant-label names unknown variant(s): {', '.join(unknown_labels)}")

    loly = Path(args.loly).resolve()
    oracle = Path(args.oracle_sh).resolve()
    fixtures_dir = Path(args.fixtures_dir).resolve()
    work_dir = Path(args.work_dir).resolve()
    if not loly.is_file():
        print(f"ERROR: loly binary not found: {loly}", file=sys.stderr)
        return 2
    if args.oracle_enabled and not oracle.is_file():
        print(f"ERROR: oracle wrapper not found: {oracle}", file=sys.stderr)
        return 2
    work_dir.mkdir(parents=True, exist_ok=True)
    (work_dir / "tmp").mkdir(parents=True, exist_ok=True)
    (work_dir / "streams").mkdir(parents=True, exist_ok=True)

    cases = build_cases(fixtures_dir, work_dir, args.corpus, args.filter)
    if not cases:
        print("ERROR: no corpus cases selected", file=sys.stderr)
        return 2
    if args.list:
        for c in cases:
            print(f"{c['name']}\t{c['source']}\t{c['content']}\t{c['size']}")
        return 0

    json_out = Path(args.json_out) if args.json_out else work_dir / "bench_report.json"
    md_out = Path(args.md_out) if args.md_out else work_dir / "bench_report.md"

    meta = collect_meta(loly, oracle, args.oracle_enabled, args.timeout)
    report = {
        "meta": meta,
        "config": {
            "corpus": args.corpus,
            "filter": args.filter,
            "levels": levels,
            "detect_off_level": detect_level,
            "ldmf_off_level": ldmf_off_level,
            "baseline_threads": base_threads,
            "mt_level": mt_level,
            "mt_threads": mt_threads,
            "loly_variants": loly_variants,
            "oracle_variants": ORACLE_VARIANTS,
            "oracle_enabled": args.oracle_enabled,
            "oracle_verify": args.oracle_enabled and args.oracle_verify,
            "oracle_subset": ORACLE_SUBSET_NAMES,
            "oracle_verify_cases": ORACLE_VERIFY_CASE_NAMES,
            "runs": args.runs,
            "runs_large": args.runs_large,
            "large_bytes": args.large_bytes,
            "timeout_s": args.timeout,
            "work_dir": str(work_dir),
        },
        "cases": [],
        "summary": {},
    }

    oracle_case_set = set(ORACLE_SUBSET_NAMES)
    verify_case_set = set(ORACLE_VERIFY_CASE_NAMES)
    failures = 0

    for idx, case in enumerate(cases, 1):
        cname = case["name"]
        inp = materialize_input(case, work_dir)
        inp_size = inp.stat().st_size
        inp_sha = sha256_file(inp)
        runs = args.runs if inp_size <= args.large_bytes else args.runs_large
        case_rec = {
            "name": cname,
            "source": case["source"],
            "content": case["content"],
            "in_bytes": inp_size,
            "in_sha256": inp_sha,
            "encoders": {},
            "loly": {},
            "oracle": {},
            "comparisons": {},
        }
        tmp_dir = Path(tempfile.mkdtemp(prefix=f"case-{cname}-", dir=str(work_dir / "tmp")))
        tmp_out = tmp_dir / "decoded.bin"
        print(f"[{idx}/{len(cases)}] {cname} ({inp_size} B, {case['content']})",
              flush=True)
        try:
            # --- loly variants ---
            for v in loly_variants:
                stream_path = work_dir / "streams" / cname / f"{v['name']}.lolz"
                lr = encode_loly(loly, v, inp, stream_path, runs, args.timeout)
                if lr["ok"]:
                    dec = decode_loly(
                        loly, stream_path, inp, inp_size, inp_sha,
                        tmp_out, runs, args.timeout,
                    )
                    lr["decode"] = dec
                    if not dec["decode_ok"]:
                        failures += 1
                else:
                    failures += 1
                if lr["ok"]:
                    lr["ratio"] = ratio_or_none(lr["stream_bytes"], inp_size)
                    lr["ratio_pct"] = (
                        100.0 * lr["ratio"] if lr["ratio"] is not None else None
                    )
                if (
                    lr["ok"]
                    and args.oracle_enabled
                    and args.oracle_verify
                    and cname in verify_case_set
                ):
                    lr["oracle_accept"] = oracle_unpack(
                        oracle, stream_path, inp, inp_size, inp_sha,
                        work_dir, args.timeout,
                    )
                print(
                    f"    {v['name']}: "
                    + (
                        f"{lr['stream_bytes']} B ({100.0*lr['ratio']:.2f}%), "
                        f"enc {lr['encode_ms']:.1f} ms, "
                        f"dec {lr.get('decode',{}).get('decode_ms')} ms"
                        if lr["ok"] and lr.get("ratio") is not None
                        else (
                            f"{lr['stream_bytes']} B, enc {lr['encode_ms']:.1f} ms"
                            if lr["ok"] else "ENCODE FAILED"
                        )
                    )
                    + (
                        f", oracle={'ok' if lr['oracle_accept'].get('ok') else 'FAIL'}"
                        if lr.get("oracle_accept") is not None else ""
                    ),
                    flush=True,
                )
                case_rec["loly"][v["name"]] = lr

            # --- original packer/decoder variants ---
            if args.oracle_enabled:
                for v in ORACLE_VARIANTS:
                    if v["cases"] == "ORACLE":
                        include = cname in oracle_case_set
                    else:
                        include = cname in set(v["cases"])
                    if not include:
                        continue
                    stream_path = (
                        work_dir / "streams" / cname / f"{v['name']}.lolz"
                    )
                    orr = oracle_pack(
                        oracle, v["opts"], inp, stream_path,
                        work_dir, args.timeout,
                    )
                    if orr["ok"]:
                        orr["ratio"] = ratio_or_none(orr["stream_bytes"], inp_size)
                        orr["ratio_pct"] = (
                            100.0 * orr["ratio"] if orr["ratio"] is not None else None
                        )
                        orr["stream_info"] = loly_info(
                            loly, stream_path, args.timeout
                        )
                        orr["decode_loly"] = decode_loly(
                            loly, stream_path, inp, inp_size, inp_sha,
                            tmp_out, runs, args.timeout,
                        )
                        if not orr["decode_loly"]["decode_ok"]:
                            failures += 1
                        orr["oracle_unpack"] = oracle_unpack(
                            oracle, stream_path, inp, inp_size, inp_sha,
                            work_dir, args.timeout,
                        )
                    else:
                        failures += 1
                    print(
                        f"    {v['name']}: "
                        + (
                            f"{orr['stream_bytes']} B "
                            f"({100.0*orr['ratio']:.2f}%), "
                            f"pack {orr['pack_ms']:.1f} ms"
                            if orr["ok"] else "PACK FAILED"
                        ),
                        flush=True,
                    )
                    case_rec["oracle"][v["name"]] = orr

            # --- paired comparisons on this case ---
            for ov in [v["name"] for v in ORACLE_VARIANTS]:
                orr = case_rec["oracle"].get(ov)
                if not orr or not orr.get("ok") or not orr.get("stream_bytes"):
                    continue
                for lv in [v["name"] for v in loly_variants]:
                    lr = case_rec["loly"].get(lv)
                    if not lr or not lr.get("ok") or lr.get("stream_bytes") is None:
                        continue
                    ratio = lr["stream_bytes"] / orr["stream_bytes"]
                    case_rec["comparisons"][f"{lv} / {ov}"] = {
                        "loly_bytes": lr["stream_bytes"],
                        "orig_bytes": orr["stream_bytes"],
                        "loly_over_orig": ratio,
                        "delta_pct": 100.0 * (ratio - 1.0),
                    }
        finally:
            shutil.rmtree(tmp_dir, ignore_errors=True)

        # Input immutability check.
        if sha256_file(inp) != inp_sha:
            case_rec["input_modified"] = True
            failures += 1
        report["cases"].append(case_rec)

    report["meta"]["loadavg_end"] = loadavg()
    report["summary"] = summarize(report)
    report["summary"]["failures"] = failures

    json_out.parent.mkdir(parents=True, exist_ok=True)
    with open(json_out, "w", encoding="utf-8") as f:
        json.dump(report, f, indent=2, sort_keys=False)
        f.write("\n")
    md_text = render_markdown(report)
    md_out.parent.mkdir(parents=True, exist_ok=True)
    with open(md_out, "w", encoding="utf-8") as f:
        f.write(md_text)

    if args.clean_streams:
        shutil.rmtree(work_dir / "streams", ignore_errors=True)
        shutil.rmtree(work_dir / "inputs", ignore_errors=True)
    shutil.rmtree(work_dir / "tmp", ignore_errors=True)

    print(f"\nJSON: {json_out}")
    print(f"Markdown: {md_out}")
    print(f"local/oracle pack+decode failures: {failures}")
    for v in loly_variants:
        s = report["summary"]["by_encoder"][v["name"]]
        print(
            f"  {v['name']}: {s['cases']} cases, "
            + (
                f"ratio {s['ratio_pct']:.2f}%"
                if s["ratio_pct"] is not None else "ratio -"
            )
            + f", enc total {fmt_ms(s['encode_total_ms'])}, "
            + f"dec total {fmt_ms(s['decode_total_ms'])}"
        )
    if args.oracle_enabled:
        for v in ORACLE_VARIANTS:
            s = report["summary"]["by_encoder"].get(v["name"])
            if s:
                print(
                    f"  {v['name']}: {s['cases']} cases, "
                    + (
                        f"ratio {s['ratio_pct']:.2f}%"
                        if s["ratio_pct"] is not None else "ratio -"
                    )
                    + f", pack total {fmt_ms(s['pack_total_ms'])}, "
                    + f"oracle unpack total {fmt_ms(s['oracle_unpack_total_ms'])}"
                )
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
