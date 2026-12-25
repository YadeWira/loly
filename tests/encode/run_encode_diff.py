#!/usr/bin/env python3
"""Encoder verification harness for loly (Wave 5 / E0, WP17).

For each small corpus input this runner:

  1. runs an encoder command template with ``<in>``/``<out>`` substituted
     (default: ``build/loly a -q -f -o <out> <in>``; with --level/--threads/
     --encoder-opt the default inserts ``<opts>`` before ``-o``) and expects
     exit 0 plus an output stream file;
  2. decodes the produced stream with the modern loly decoder
     (``build/loly x -q -f -o <dec> <stream>``);
  3. optionally decodes with a second, external Python decoder given by
     ``--refdec`` (``python3 -I <decoder> <stream> <dec>``; none is shipped);
  4. optionally decodes with the original v22c4b decoder oracle under Wine
     (``tools/oracle/oracle.sh unpack``, run from a case-local temp cwd with
     relative filenames because the original decoder rejects Unix-absolute
     paths; oracle.sh serializes Wine with flock);
  5. compares every decoded output byte-for-byte with the original input and
     records sizes/ratio/overhead, timings, PASS/FAIL (or WARN for a known
     oracle-unfriendly case) and a machine-readable JSON report.

The corpus reuses the committed ``tests/fixtures/inputs/`` files (copied into
a scratch work directory) and adds deterministic tiny generated inputs
(sizes 0, 1, 15, 64, 4 KiB, 64 KiB and 1 MiB; contents zero, text, random,
repeated, mixed, DXT-like and raw-raster-like).  No generated blob is stored
in the repository.

Failure reporting distinguishes the stage/decoder: ``encoder_*``,
``loly_*``, ``refdec_*`` and ``oracle_*`` (original decoder), so a mismatch
by the original decoder is never confused with a loly or refdec mismatch.

Usage:
  tests/encode/run_encode_diff.sh [options]

Options:
  --encoder-cmd TEMPLATE  encoder command template with <in>, <out> and
                          optionally <opts>; default
                          'build/loly a -q -f -o <out> <in>' (options are
                          inserted before -o when using the default)
  --level N               append --level=N to <opts>
  --threads N             append --threads=N to <opts>
  --encoder-opt OPT       append OPT (repeatable, passed in <opts>)
  --quick                 only the ~20-case quick subset
  --filter REGEX          only case names matching REGEX (re.search)
  --no-oracle             Wine-free: skip the original decoder oracle
  --no-refdec             skip the external decoder even if one is set
  --timeout SEC           per-external-command timeout (default 60 s)
  --work-dir DIR          scratch base directory
                          (default $LOLY_ENCODE_WORK or
                           /tmp/loly-encode-harness)
  --keep                  keep case inputs/streams/decodes/logs
  --json-out PATH         JSON report path (default <work-dir>/encode_report.json)
  --list                  list selected cases and exit
  --verbose               show command/error tails for failing cases
  --fail-fast             stop after first FAIL
  --loly PATH             loly binary (default <repo>/build/loly)
  --refdec PATH           external decoder script (default $LOLY_REFDEC; unset = skip)
  --oracle PATH           oracle wrapper (default <repo>/tools/oracle/oracle.sh)
  --fixtures-dir DIR      committed inputs dir (default <repo>/tests/fixtures/inputs)
  --help
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
DEFAULT_FIXTURES_DIR = REPO_ROOT / "tests" / "fixtures" / "inputs"
DEFAULT_ENCODER_CMD = "build/loly a -q -f -o <out> <in>"
DEFAULT_ENCODER_CMD_WITH_OPTS = "build/loly a -q -f <opts> -o <out> <in>"
DEFAULT_WORK_DIR = Path(
    os.environ.get("LOLY_ENCODE_WORK", "/tmp/loly-encode-harness")
)

# Quick fixture subset (~11 of the 28 committed inputs), plus 9 generated
# cases below = ~20 quick cases total.
QUICK_FIXTURES = {
    "zero_1.bin",
    "zero_64.bin",
    "zero_4k.bin",
    "zero_64k.bin",
    "text_64k.bin",
    "random_64k.bin",
    "mixed_64k.bin",
    "dxt1_32k.bin",
    "dxt5_16k.bin",
    "raw16_32k.bin",
    "raw32_64k.bin",
}

GEN_SIZES = [
    (1, "1"),
    (15, "15"),
    (64, "64"),
    (4096, "4k"),
    (65536, "64k"),
    (1048576, "1m"),
]
GEN_CONTENTS = ["zero", "text", "random", "repeated", "mixed", "dxt", "raw"]

QUICK_GEN = {
    ("zero", "1"),
    ("text", "15"),
    ("random", "64"),
    ("repeated", "4k"),
    ("mixed", "64k"),
    ("dxt", "64k"),
    ("raw", "64k"),
    ("random", "1m"),
}

# Original-decoder defects documented in tests/README.md and
# docs/FORMAT.md: -dt0 (no detection) packs type-0x3e streams but
# cls-lolz_x64.exe crashes on them.  Such cases are reported as WARN when only
# the original decoder fails, and never silently mistaken for a loly/refdec
# failure.
ORACLE_UNFRIENDLY_RE = re.compile(
    r"(?:^|\s)(?:--detect(?:=|\s+)(?:off|0)|-dt0)(?:\s|$)"
)


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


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


# --- deterministic generated corpus (stdlib only, no committed blobs) -------


def _gen_text(n: int) -> bytes:
    base = (
        b"The quick brown fox jumps over the lazy dog. "
        b"lolz v22c4b encoder verification harness: literals, matches, "
        b"repeats and entropy models.\n"
    )
    if n <= len(base):
        return base[:n]
    return (base * ((n + len(base) - 1) // len(base)))[:n]


def _gen_random(n: int) -> bytes:
    return hashlib.shake_256(b"loly/encode-harness/random/v1").digest(n)


def _gen_repeated(n: int) -> bytes:
    # 61-byte periodic pattern, deterministic and not all equal.
    pat = bytes(((i * 37 + 11) ^ ((i * i) >> 3)) & 0xFF for i in range(61))
    return (pat * ((n + len(pat) - 1) // len(pat)))[:n]


def _gen_structured(n: int) -> bytes:
    if n <= 0:
        return b""
    out = bytearray()
    idx = 0
    while len(out) < n:
        rec = bytearray(64)
        rec[0:4] = b"REC\x00"
        rec[4:8] = idx.to_bytes(4, "little")
        for j in range(8, 64):
            rec[j] = (j * 7 + idx * 13 + (j // 4) * 3) & 0xFF
        out += rec
        idx += 1
    return bytes(out[:n])


def _gen_mixed(n: int) -> bytes:
    if n <= 0:
        return b""
    l0 = n // 4
    l1 = n // 4
    l2 = n // 4
    l3 = n - l0 - l1 - l2
    parts = [
        b"\x00" * l0,
        _gen_text(l1),
        _gen_random(l2),
        _gen_structured(l3),
    ]
    data = b"".join(parts)
    return data[:n]


def _gen_dxt(n: int) -> bytes:
    if n <= 0:
        return b""
    blocks = (n + 7) // 8
    out = bytearray(blocks * 8)
    for i in range(blocks):
        off = 8 * i
        # 16-bit RGB565 endpoint pair with a smooth gradient and a small
        # delta, plus index bytes varying by block (DXT1-like 8-byte blocks).
        c0 = (0x8410 + ((i * 5) & 0x01EF)) & 0xFFFF
        c1 = (c0 - 0x0421) & 0xFFFF
        out[off] = c0 & 0xFF
        out[off + 1] = (c0 >> 8) & 0xFF
        out[off + 2] = c1 & 0xFF
        out[off + 3] = (c1 >> 8) & 0xFF
        out[off + 4] = 0x55 ^ (i & 0x0F)
        out[off + 5] = 0xAA ^ ((i >> 4) & 0xF0)
        out[off + 6] = (i * 29 + 7) & 0xFF
        out[off + 7] = (i * 31 + 0x5A) & 0xFF
    return bytes(out[:n])


def _gen_raw(n: int) -> bytes:
    if n <= 0:
        return b""
    width = 128
    rowbytes = width * 4  # 32-bit RGBA-like raster row
    rows = (n + rowbytes - 1) // rowbytes
    out = bytearray(rows * rowbytes)
    for y in range(rows):
        rowoff = y * rowbytes
        for x in range(width):
            p = rowoff + x * 4
            out[p] = (x * 2 + y) & 0xFF
            out[p + 1] = (x * 3 + y * 2) & 0xFF
            out[p + 2] = (x + y * 5) & 0xFF
            out[p + 3] = 0xFF if ((x ^ y) & 4) else ((x + y) & 0xFF)
    return bytes(out[:n])


GEN_FUNCS = {
    "zero": lambda n: b"\x00" * n,
    "text": _gen_text,
    "random": _gen_random,
    "repeated": _gen_repeated,
    "mixed": _gen_mixed,
    "dxt": _gen_dxt,
    "raw": _gen_raw,
}


def generate_input(content: str, size: int) -> bytes:
    if size == 0:
        return b""
    if content == "empty":
        return b""
    fn = GEN_FUNCS.get(content)
    if fn is None:
        raise ValueError(f"unknown generated content: {content}")
    data = fn(size)
    if len(data) != size:
        raise RuntimeError(
            f"generator {content} produced {len(data)} bytes, expected {size}"
        )
    return data


def build_specs(fixtures_dir: Path) -> list[dict]:
    specs: list[dict] = []
    if fixtures_dir.is_dir():
        for path in sorted(fixtures_dir.iterdir()):
            if not path.is_file() or not path.name.endswith(".bin"):
                continue
            stem = path.name[:-4]
            specs.append(
                {
                    "name": f"fix_{stem}",
                    "source": "fixture",
                    "content": classify_fixture(path.name),
                    "size": path.stat().st_size,
                    "path": path,
                    "quick": path.name in QUICK_FIXTURES,
                }
            )
    specs.append(
        {
            "name": "gen_empty_0",
            "source": "generated",
            "content": "empty",
            "size": 0,
            "path": None,
            "quick": True,
        }
    )
    for content in GEN_CONTENTS:
        for size, label in GEN_SIZES:
            specs.append(
                {
                    "name": f"gen_{content}_{label}",
                    "source": "generated",
                    "content": content,
                    "size": size,
                    "path": None,
                    "quick": (content, label) in QUICK_GEN,
                }
            )
    return specs


# --- command execution and comparison --------------------------------------


def tail_text(data: bytes, limit: int = 600) -> str:
    if not data:
        return ""
    text = data.decode("utf-8", errors="replace")
    if len(text) > limit:
        text = "..." + text[-limit:]
    return text.strip()


def one_line(text: str, limit: int = 200) -> str:
    flat = re.sub(r"\s+", " ", text).strip()
    if len(flat) > limit:
        flat = flat[: limit - 3] + "..."
    return flat


def run_external(argv: list[str], cwd: Path, timeout: float) -> dict:
    """Run one external command with a per-command timeout.

    Returns rc (negative = killed by signal, 127 = could not execute),
    timed_out, ms, stdout/stderr tails.
    """
    t0 = time.perf_counter()
    try:
        proc = subprocess.Popen(
            argv,
            cwd=str(cwd),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
    except FileNotFoundError as exc:
        return {
            "rc": 127,
            "timed_out": False,
            "ms": (time.perf_counter() - t0) * 1000.0,
            "stdout_tail": "",
            "stderr_tail": f"cannot execute: {exc}",
        }
    except OSError as exc:
        return {
            "rc": 127,
            "timed_out": False,
            "ms": (time.perf_counter() - t0) * 1000.0,
            "stdout_tail": "",
            "stderr_tail": f"cannot execute: {exc}",
        }
    try:
        out, err = proc.communicate(timeout=timeout)
        timed_out = False
    except subprocess.TimeoutExpired:
        timed_out = True
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError, OSError):
            try:
                proc.kill()
            except OSError:
                pass
        try:
            out, err = proc.communicate(timeout=5)
        except Exception:
            out, err = b"", b""
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    return {
        "rc": proc.returncode if proc.returncode is not None else -9,
        "timed_out": timed_out,
        "ms": elapsed_ms,
        "stdout_tail": tail_text(out),
        "stderr_tail": tail_text(err),
    }


def first_difference(expected: bytes, actual: bytes):
    n = min(len(expected), len(actual))
    for i in range(n):
        if expected[i] != actual[i]:
            return i
    if len(expected) != len(actual):
        return n
    return None


def evaluate_decoder(
    res: dict,
    out_path: Path,
    expected: bytes,
    timeout: float,
) -> dict:
    """Classify one decoder run against the expected input bytes."""
    entry = {
        "enabled": True,
        "status": "error",
        "ok": False,
        "rc": res["rc"],
        "timed_out": res["timed_out"],
        "ms": round(res["ms"], 3),
        "out_bytes": None,
        "out_sha256": None,
        "first_diff": None,
        "detail": "",
        "stderr_tail": res.get("stderr_tail", ""),
        "stdout_tail": res.get("stdout_tail", ""),
    }
    if res["timed_out"]:
        entry["status"] = "timeout"
        entry["detail"] = f"timed out after {timeout:g}s"
        entry["ok"] = False
        return entry
    if res["rc"] != 0:
        entry["status"] = "error"
        if res["rc"] < 0:
            entry["detail"] = f"terminated by signal {-res['rc']} (rc={res['rc']})"
        else:
            entry["detail"] = f"exit {res['rc']}"
        if entry["stderr_tail"]:
            entry["detail"] += f": {one_line(entry['stderr_tail'], 220)}"
        entry["ok"] = False
        return entry
    if not out_path.exists() or not out_path.is_file():
        entry["status"] = "missing_output"
        entry["ok"] = False
        entry["detail"] = "exit 0 but output file is missing"
        return entry
    try:
        data = out_path.read_bytes()
    except OSError as exc:
        entry["status"] = "error"
        entry["ok"] = False
        entry["detail"] = f"could not read output: {exc}"
        return entry
    entry["out_bytes"] = len(data)
    entry["out_sha256"] = sha256_bytes(data)
    if data == expected:
        entry["status"] = "pass"
        entry["ok"] = True
        entry["detail"] = "byte-identical to input"
        return entry
    entry["status"] = "mismatch"
    entry["ok"] = False
    entry["first_diff"] = first_difference(expected, data)
    entry["detail"] = (
        f"decoded bytes differ from input (expected {len(expected)} B, "
        f"got {len(data)} B, first diff at {entry['first_diff']})"
    )
    return entry


def skipped_decoder(enabled: bool, reason: str) -> dict:
    return {
        "enabled": enabled,
        "status": "skipped",
        "ok": None,
        "rc": None,
        "timed_out": False,
        "ms": 0.0,
        "out_bytes": None,
        "out_sha256": None,
        "first_diff": None,
        "detail": reason,
        "stderr_tail": "",
        "stdout_tail": "",
    }


def render_encoder_argv(
    template_tokens: list[str],
    in_path: Path,
    out_path: Path,
    encoder_opts: list[str],
) -> list[str]:
    argv: list[str] = []
    for token in template_tokens:
        if token == "<opts>":
            argv.extend(encoder_opts)
        else:
            argv.append(
                token.replace("<in>", str(in_path)).replace("<out>", str(out_path))
            )
    return argv


def resolve_path_arg(value: str, base: Path) -> Path:
    p = Path(value).expanduser()
    if not p.is_absolute():
        p = base / p
    return p.resolve()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="run_encode_diff.py",
        description="Encoder verification harness for loly (WP17/E0)",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Default encoder template:\n"
            "  build/loly a -q -f -o <out> <in>\n"
            "(with --level/--threads/--encoder-opt, options are inserted before\n"
            " -o: build/loly a -q -f <opts> -o <out> <in>)\n\n"
            "Examples:\n"
            "  tests/encode/run_encode_diff.sh --quick\n"
            "  tests/encode/run_encode_diff.sh --quick --no-oracle\n"
            "  tests/encode/run_encode_diff.sh --level 1 --threads 2 --quick\n"
            "  tests/encode/run_encode_diff.sh --filter 'dxt|raw' --no-oracle\n"
            "  tests/encode/run_encode_diff.sh --encoder-cmd "
            "'tests/encode/oracle_encoder_adapter.sh <in> <out>'\n"
        ),
    )
    parser.add_argument("--encoder-cmd", default=None, metavar="TEMPLATE")
    parser.add_argument("--level", default=None, metavar="N")
    parser.add_argument("--threads", default=None, metavar="N")
    parser.add_argument(
        "--encoder-opt", action="append", default=[], metavar="OPT"
    )
    parser.add_argument("--quick", action="store_true")
    parser.add_argument("--filter", default=None, metavar="REGEX")
    parser.add_argument("--no-oracle", action="store_true")
    parser.add_argument("--no-refdec", action="store_true")
    parser.add_argument("--timeout", type=float, default=60.0, metavar="SEC")
    parser.add_argument("--work-dir", default=str(DEFAULT_WORK_DIR))
    parser.add_argument("--keep", action="store_true")
    parser.add_argument("--json-out", default=None, metavar="PATH")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--verbose", action="store_true")
    parser.add_argument("--fail-fast", action="store_true")
    parser.add_argument("--loly", default=str(REPO_ROOT / "build" / "loly"))
    parser.add_argument(
        "--refdec",
        default=os.environ.get("LOLY_REFDEC") or None,
    )
    parser.add_argument(
        "--oracle", default=str(REPO_ROOT / "tools" / "oracle" / "oracle.sh")
    )
    parser.add_argument(
        "--fixtures-dir", default=str(DEFAULT_FIXTURES_DIR)
    )
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    # Allow '--encoder-opt --foo=bar' (a value starting with '-') as well as
    # the standard '--encoder-opt=--foo=bar' spelling.
    norm_argv: list[str] = []
    i = 0
    while i < len(raw_argv):
        tok = raw_argv[i]
        if tok == "--encoder-opt" and i + 1 < len(raw_argv):
            norm_argv.append("--encoder-opt=" + raw_argv[i + 1])
            i += 2
        else:
            norm_argv.append(tok)
            i += 1
    args = parser.parse_args(norm_argv)

    if args.timeout <= 0:
        parser.error("--timeout must be > 0")

    encoder_opts: list[str] = []
    if args.level is not None:
        encoder_opts.append(f"--level={args.level}")
    if args.threads is not None:
        encoder_opts.append(f"--threads={args.threads}")
    encoder_opts.extend(args.encoder_opt)

    if args.encoder_cmd is None:
        template_str = (
            DEFAULT_ENCODER_CMD_WITH_OPTS if encoder_opts else DEFAULT_ENCODER_CMD
        )
    else:
        template_str = args.encoder_cmd
    try:
        template_tokens = shlex.split(template_str)
    except ValueError as exc:
        parser.error(f"cannot parse --encoder-cmd: {exc}")
    if not template_tokens:
        parser.error("--encoder-cmd template is empty")
    joined_template = " ".join(template_tokens)
    if "<in>" not in joined_template or "<out>" not in joined_template:
        parser.error(
            "encoder command template must contain <in> and <out> placeholders"
        )
    if encoder_opts and "<opts>" not in template_tokens:
        parser.error(
            "--level/--threads/--encoder-opt require an <opts> placeholder "
            "in the encoder command template"
        )

    filter_re = None
    if args.filter:
        try:
            filter_re = re.compile(args.filter, re.IGNORECASE)
        except re.error as exc:
            parser.error(f"invalid --filter regex: {exc}")

    fixtures_dir = resolve_path_arg(args.fixtures_dir, REPO_ROOT)
    loly_path = resolve_path_arg(args.loly, REPO_ROOT)
    refdec_path = (
        resolve_path_arg(args.refdec, REPO_ROOT) if args.refdec else None
    )
    oracle_path = resolve_path_arg(args.oracle, REPO_ROOT)
    work_dir = Path(args.work_dir).expanduser()
    if not work_dir.is_absolute():
        work_dir = (Path.cwd() / work_dir).resolve()
    json_out = (
        resolve_path_arg(args.json_out, Path.cwd())
        if args.json_out
        else (work_dir / "encode_report.json")
    )

    specs = build_specs(fixtures_dir)
    selected = []
    for spec in specs:
        if args.quick and not spec["quick"]:
            continue
        if filter_re and not filter_re.search(spec["name"]):
            continue
        selected.append(spec)

    if not selected:
        print("ERROR: no corpus cases selected", file=sys.stderr)
        return 2

    if args.list:
        for spec in selected:
            print(
                f"{spec['name']:<26} source={spec['source']:<9} "
                f"content={spec['content']:<10} size={spec['size']:<8} "
                f"quick={int(bool(spec['quick']))}"
            )
        print(f"{len(selected)} case(s) selected")
        return 0

    if not loly_path.is_file() or not os.access(loly_path, os.X_OK):
        print(f"ERROR: loly binary not executable: {loly_path}", file=sys.stderr)
        return 2
    run_refdec = refdec_path is not None and not args.no_refdec
    if run_refdec and not refdec_path.is_file():
        print(f"ERROR: reference decoder not found: {refdec_path}", file=sys.stderr)
        return 2
    run_oracle = not args.no_oracle
    if run_oracle and (
        not oracle_path.is_file() or not os.access(oracle_path, os.X_OK)
    ):
        print(f"ERROR: oracle wrapper not executable: {oracle_path}", file=sys.stderr)
        return 2

    work_dir.mkdir(parents=True, exist_ok=True)
    run_dir = work_dir / f"run-{time.strftime('%Y%m%d-%H%M%S')}-{os.getpid()}"
    cases_root = run_dir / "cases"
    cases_root.mkdir(parents=True, exist_ok=False)

    started_wall = time.perf_counter()
    started_at = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())

    print("loly encoder verification harness (WP17/E0)")
    print(f"encoder template: {template_str}")
    if encoder_opts:
        print(f"encoder options:  {' '.join(encoder_opts)}")
    print(
        f"corpus: {len(selected)} case(s)"
        f"{' (quick)' if args.quick else ''}"
        f"{' filter=' + args.filter if args.filter else ''}"
    )
    print(
        f"decoders: loly={loly_path} refdec="
        f"{refdec_path if run_refdec else 'disabled'} oracle="
        f"{oracle_path if run_oracle else 'disabled (--no-oracle)'}"
    )
    print(f"work dir: {run_dir}{' (kept)' if args.keep else ''}")
    print("-" * 72)

    case_reports: list[dict] = []
    passed = failed = warned = 0
    fail_by_stage: dict[str, int] = {
        "encoder": 0,
        "loly": 0,
        "refdec": 0,
        "oracle": 0,
    }
    total_in = 0
    total_stream = 0
    timing = {
        "encoder_ms": 0.0,
        "loly_ms": 0.0,
        "refdec_ms": 0.0,
        "oracle_ms": 0.0,
    }

    for spec in selected:
        name = spec["name"]
        case_dir = cases_root / name
        case_dir.mkdir(parents=True, exist_ok=True)
        input_path = case_dir / "input.bin"
        stream_path = case_dir / "stream.lolz"

        # Materialize the input (committed fixture is copied; generated input
        # is written deterministically into the scratch work directory).
        if spec["source"] == "fixture":
            shutil.copyfile(spec["path"], input_path)
            expected = input_path.read_bytes()
        else:
            expected = generate_input(spec["content"], spec["size"])
            input_path.write_bytes(expected)
        in_size = len(expected)
        in_sha = sha256_bytes(expected)

        case_start = time.perf_counter()
        encoder_argv = render_encoder_argv(
            template_tokens, input_path, stream_path, encoder_opts
        )
        oracle_unfriendly_reason = None
        if ORACLE_UNFRIENDLY_RE.search(" ".join(encoder_argv)):
            oracle_unfriendly_reason = (
                "detection disabled (-dt0/--detect=off): original decoder "
                "defect on type-0x3e streams"
            )

        enc_res = run_external(encoder_argv, REPO_ROOT, args.timeout)
        timing["encoder_ms"] += enc_res["ms"]
        encoder_report = {
            "ok": False,
            "rc": enc_res["rc"],
            "timed_out": enc_res["timed_out"],
            "ms": round(enc_res["ms"], 3),
            "command": encoder_argv,
            "stderr_tail": enc_res.get("stderr_tail", ""),
            "stdout_tail": enc_res.get("stdout_tail", ""),
            "stream_path": str(stream_path),
            "stream_bytes": None,
            "stream_sha256": None,
        }
        fail_reasons: list[str] = []
        warnings: list[str] = []
        encoder_ok = False
        if enc_res["timed_out"]:
            fail_reasons.append(
                f"encoder_timeout: timed out after {args.timeout:g}s"
            )
        elif enc_res["rc"] != 0:
            detail = f"exit {enc_res['rc']}"
            if enc_res.get("stderr_tail"):
                detail += f": {one_line(enc_res['stderr_tail'], 220)}"
            fail_reasons.append(f"encoder_exit: {detail}")
        elif not stream_path.exists() or not stream_path.is_file():
            fail_reasons.append(
                "encoder_no_output: exit 0 but stream file is missing"
            )
        else:
            encoder_ok = True
            encoder_report["ok"] = True
            stream_data = stream_path.read_bytes()
            stream_size = len(stream_data)
            encoder_report["stream_bytes"] = stream_size
            encoder_report["stream_sha256"] = sha256_bytes(stream_data)
            total_stream += stream_size
            total_in += in_size

        decoders: dict[str, dict] = {
            "loly": skipped_decoder(True, "skipped: encoder failed"),
            "refdec": skipped_decoder(
                run_refdec,
                "skipped: encoder failed"
                if run_refdec
                else "disabled",
            ),
            "oracle": skipped_decoder(
                run_oracle,
                "skipped: encoder failed"
                if run_oracle
                else "disabled (--no-oracle)",
            ),
        }
        if not encoder_ok:
            fail_by_stage["encoder"] += 1
        else:
            # Safety: the encoder must not modify its input file.
            try:
                post_input = input_path.read_bytes()
            except OSError as exc:
                post_input = None
                fail_reasons.append(f"input_modified: cannot re-read input: {exc}")
            else:
                if post_input != expected:
                    fail_reasons.append(
                        "input_modified: encoder changed the input file "
                        f"(expected {in_size} B sha={in_sha[:12]}, got "
                        f"{len(post_input)} B sha={sha256_bytes(post_input)[:12]})"
                    )
                    encoder_report["ok"] = False
                    encoder_report["input_modified"] = True

            # 1) modern loly decoder
            loly_out = case_dir / "dec_loly.bin"
            if loly_out.exists():
                loly_out.unlink()
            lres = run_external(
                [
                    str(loly_path),
                    "x",
                    "-q",
                    "-f",
                    "-o",
                    str(loly_out),
                    str(stream_path),
                ],
                REPO_ROOT,
                args.timeout,
            )
            timing["loly_ms"] += lres["ms"]
            decoders["loly"] = evaluate_decoder(
                lres, loly_out, expected, args.timeout
            )

            # 2) Python reference decoder
            if run_refdec:
                ref_out = case_dir / "dec_refdec.bin"
                if ref_out.exists():
                    ref_out.unlink()
                rres = run_external(
                    [
                        "python3",
                        "-I",
                        str(refdec_path),
                        str(stream_path),
                        str(ref_out),
                    ],
                    REPO_ROOT,
                    args.timeout,
                )
                timing["refdec_ms"] += rres["ms"]
                decoders["refdec"] = evaluate_decoder(
                    rres, ref_out, expected, args.timeout
                )
            else:
                decoders["refdec"] = skipped_decoder(
                    False, "disabled"
                )

            # 3) original decoder oracle under Wine (relative paths in cwd)
            if run_oracle:
                oracle_dir = case_dir / "oracle"
                oracle_dir.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(stream_path, oracle_dir / "packed.lolz")
                oracle_out = oracle_dir / "out.bin"
                if oracle_out.exists():
                    oracle_out.unlink()
                ores = run_external(
                    [
                        str(oracle_path),
                        "unpack",
                        "packed.lolz",
                        "out.bin",
                    ],
                    oracle_dir,
                    args.timeout,
                )
                timing["oracle_ms"] += ores["ms"]
                decoders["oracle"] = evaluate_decoder(
                    ores, oracle_out, expected, args.timeout
                )
                decoders["oracle"]["relative_cwd"] = str(oracle_dir)
            else:
                decoders["oracle"] = skipped_decoder(
                    False, "disabled (--no-oracle)"
                )

            # Verdict: distinguish loly/refdec failures from original-decoder
            # failures; known oracle-unfriendly cases warn instead of fail if
            # every other enabled decoder passes.
            for dec_name, label in (
                ("loly", "loly"),
                ("refdec", "refdec"),
                ("oracle", "oracle"),
            ):
                d = decoders[dec_name]
                if d["status"] == "skipped":
                    continue
                if not d["ok"]:
                    if dec_name == "oracle" and oracle_unfriendly_reason:
                        warnings.append(
                            f"oracle_unfriendly: original decoder "
                            f"{d['status']}: {d['detail']} "
                            f"({oracle_unfriendly_reason})"
                        )
                    else:
                        fail_reasons.append(
                            f"{label}_{d['status']}: {d['detail']}"
                        )
                        fail_by_stage[label] += 1

        if fail_reasons:
            status = "FAIL"
            failed += 1
        elif warnings:
            status = "WARN"
            warned += 1
        else:
            status = "PASS"
            passed += 1

        stream_size = encoder_report["stream_bytes"]
        if in_size > 0 and stream_size is not None:
            ratio = stream_size / in_size
            ratio_pct = ratio * 100.0
        else:
            ratio = None
            ratio_pct = None
        overhead = (
            stream_size - in_size if stream_size is not None else None
        )

        case_ms = (time.perf_counter() - case_start) * 1000.0
        case_report = {
            "name": name,
            "source": spec["source"],
            "content": spec["content"],
            "input_size": in_size,
            "input_sha256": in_sha,
            "encoder": encoder_report,
            "metrics": {
                "in_bytes": in_size,
                "stream_bytes": stream_size,
                "ratio": ratio,
                "ratio_pct": ratio_pct,
                "overhead": overhead,
            },
            "decoders": decoders,
            "oracle_unfriendly": oracle_unfriendly_reason is not None,
            "oracle_unfriendly_reason": oracle_unfriendly_reason,
            "status": status,
            "failure_stage": (
                fail_reasons[0].split(":", 1)[0] if fail_reasons else None
            ),
            "failure_reasons": fail_reasons,
            "warnings": warnings,
            "case_ms": round(case_ms, 3),
        }
        case_reports.append(case_report)

        # Human-readable line
        if ratio is not None:
            ratio_s = f"{ratio:.3f}"
        else:
            ratio_s = "n/a"
        if overhead is not None:
            overhead_s = f"{overhead:+d}"
        else:
            overhead_s = "n/a"
        if stream_size is not None:
            stream_s = str(stream_size)
        else:
            stream_s = "n/a"
        parts = [
            f"{status:<4}",
            f"{name:<24}",
            f"in={in_size:<8}",
            f"stream={stream_s:<9}",
            f"ratio={ratio_s:<8}",
            f"overhead={overhead_s:<9}",
            f"enc={enc_res['ms']:.1f}ms",
            f"loly={decoders['loly']['ms']:.1f}ms",
            f"ref={decoders['refdec']['ms']:.1f}ms",
            f"oracle={decoders['oracle']['ms']:.1f}ms",
        ]
        if fail_reasons:
            parts.append("[" + " | ".join(fail_reasons) + "]")
        if warnings:
            parts.append("{" + " | ".join(warnings) + "}")
        print(" ".join(parts))
        if args.verbose and status != "PASS":
            print(f"      command: {shlex.join(encoder_argv)}")
            for dname in ("loly", "refdec", "oracle"):
                d = decoders[dname]
                if d["status"] not in ("pass", "skipped"):
                    tail = d.get("stderr_tail") or d.get("stdout_tail")
                    if tail:
                        print(f"      {dname} tail: {tail[:400]}")
        if args.fail_fast and status == "FAIL":
            break

    wall_ms = (time.perf_counter() - started_wall) * 1000.0
    total_cases = len(case_reports)
    if total_in > 0:
        agg_ratio = total_stream / total_in
        agg_ratio_pct = agg_ratio * 100.0
    else:
        agg_ratio = None
        agg_ratio_pct = None
    agg_overhead = total_stream - total_in

    encoded_cases = sum(
        1 for c in case_reports if c["encoder"]["stream_bytes"] is not None
    )
    summary = {
        "total": total_cases,
        "encoded_cases": encoded_cases,
        "passed": passed,
        "failed": failed,
        "warned": warned,
        "fail_by_stage": fail_by_stage,
        "input_bytes": total_in,
        "stream_bytes": total_stream,
        "ratio": agg_ratio,
        "ratio_pct": agg_ratio_pct,
        "overhead": agg_overhead,
        "timing_ms": {
            "encoder": round(timing["encoder_ms"], 3),
            "loly": round(timing["loly_ms"], 3),
            "refdec": round(timing["refdec_ms"], 3),
            "oracle": round(timing["oracle_ms"], 3),
            "wall": round(wall_ms, 3),
        },
    }

    report = {
        "tool": "tests/encode/run_encode_diff.py",
        "version": 1,
        "started_at": started_at,
        "duration_ms": round(wall_ms, 3),
        "encoder_cmd_template": template_str,
        "encoder_opts": encoder_opts,
        "decoders": {
            "loly": {
                "path": str(loly_path),
                "enabled": True,
                "command": "loly x -q -f -o <dec> <stream>",
            },
            "refdec": {
                "path": str(refdec_path) if refdec_path else None,
                "enabled": run_refdec,
                "command": "python3 -I <refdec> <stream> <dec>",
            },
            "oracle": {
                "path": str(oracle_path),
                "enabled": run_oracle,
                "command": "tools/oracle/oracle.sh unpack <stream> <dec> (relative cwd)",
            },
        },
        "settings": {
            "quick": args.quick,
            "filter": args.filter,
            "timeout_s": args.timeout,
            "work_dir": str(work_dir),
            "run_dir": str(run_dir),
            "keep": args.keep,
            "fixtures_dir": str(fixtures_dir),
        },
        "metrics_definition": {
            "ratio": "stream_bytes / input_bytes (null when input_bytes == 0)",
            "ratio_pct": "100 * ratio",
            "overhead": "stream_bytes - input_bytes",
            "summary_sizes": (
                "summary input_bytes/stream_bytes/ratio/overhead aggregate "
                "only cases whose encoder produced a stream file "
                "(encoded_cases)"
            ),
        },
        "cases": case_reports,
        "summary": summary,
    }

    json_out.parent.mkdir(parents=True, exist_ok=True)
    try:
        json_out.write_text(
            json.dumps(report, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
    except OSError as exc:
        print(f"ERROR: could not write JSON report {json_out}: {exc}", file=sys.stderr)
        return 2

    print("-" * 72)
    ratio_s = f"{agg_ratio:.4f}" if agg_ratio is not None else "n/a"
    print(
        f"SUMMARY: {passed}/{total_cases} PASS, {warned} WARN, {failed} FAIL | "
        f"in_bytes={total_in} stream_bytes={total_stream} ratio={ratio_s} "
        f"overhead={agg_overhead:+d} | "
        f"enc={timing['encoder_ms']:.1f}ms loly={timing['loly_ms']:.1f}ms "
        f"refdec={timing['refdec_ms']:.1f}ms oracle={timing['oracle_ms']:.1f}ms "
        f"wall={wall_ms:.1f}ms"
    )
    if failed:
        print(
            "FAILURES: "
            + ", ".join(
                f"{k}={v}" for k, v in fail_by_stage.items() if v
            )
        )
    print(f"JSON report: {json_out}")
    if args.keep:
        print(f"kept work files: {run_dir}")

    if not args.keep:
        shutil.rmtree(run_dir, ignore_errors=True)

    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
