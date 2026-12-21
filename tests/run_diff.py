#!/usr/bin/env python3
"""Differential test runner for lolz v22c4b decoder implementations.

Usage:
  tests/run_diff.sh [options] <decoder-cmd...>

The decoder command prefix is invoked once per fixture as:

  <decoder-cmd...> <packed.lolz> <output.bin>

and must decode the packed stream into the given output file.  Examples:
  tests/run_diff.sh python3 -I tools/ref/lolz_refdec.py
  tests/run_diff.sh build/loly d
  tests/run_diff.sh --quick --fixtures-dir /path/to/fixtures build/loly d

Expected behavior encoded in manifest.json:
  * expect=exact : exit 0 and output must be byte-identical to the expected input
  * expect=fail  : clean nonzero failure (exit 1..123 or 255); no crash/hang
  * expect=safe  : clean nonzero failure OR exit 0 with byte-identical output
                   (never timeout, signal crash, or silent wrong output)

Options (must appear before the decoder command; use '--' to end options):
  --fixtures-dir DIR   fixtures directory (default: tests/fixtures next to this script)
  --manifest FILE      manifest JSON (default: <fixtures-dir>/manifest.json)
  --work-dir DIR       transient large-fixture directory
                       (default: $LOLY_TEST_WORK or manifest large_root_default)
  --quick              only fixtures marked quick
  --all, --include-large
                       include large transient fixtures (tier=large)
  --timeout SEC        override per-fixture timeout (default 60 core / 600 large)
  --filter REGEX       only fixture ids matching regex (re.search, case-insensitive)
  --fail-fast          stop after first FAIL
  --list               list selected fixtures and exit (no decoder command needed)
  --verbose            show command / stderr preview for failing fixtures
  --help
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
GEN_SCRIPT = SCRIPT_DIR / "gen_corpus.py"
DEFAULT_FIXTURES_DIR = SCRIPT_DIR / "fixtures"
HARDCODED_WORK_DIR = Path("/mnt/IA_LAB/agentes/loly/work/wp10/corpus")


class Options:
    def __init__(self):
        self.fixtures_dir = None
        self.manifest = None
        self.work_dir = None
        self.quick = False
        self.include_large = False
        self.timeout = None
        self.pattern = None
        self.fail_fast = False
        self.list_only = False
        self.verbose = False
        self.decoder_cmd = []


VALUE_OPTS = {
    "--fixtures-dir": "fixtures_dir",
    "--manifest": "manifest",
    "--work-dir": "work_dir",
    "--timeout": "timeout",
    "--filter": "pattern",
}
FLAG_OPTS = {
    "--quick": "quick",
    "--all": "include_large",
    "--include-large": "include_large",
    "--fail-fast": "fail_fast",
    "--list": "list_only",
    "--verbose": "verbose",
}


def parse_argv(argv):
    o = Options()
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--":
            o.decoder_cmd = argv[i + 1 :]
            break
        if a in ("-h", "--help"):
            print(__doc__)
            sys.exit(0)
        if a in FLAG_OPTS and a.startswith("-"):
            setattr(o, FLAG_OPTS[a], True)
            i += 1
            continue
        if "=" in a and a.split("=", 1)[0] in VALUE_OPTS:
            k, v = a.split("=", 1)
            setattr(o, VALUE_OPTS[k], v)
            i += 1
            continue
        if a in VALUE_OPTS:
            if i + 1 >= len(argv):
                print("option %s requires a value" % a, file=sys.stderr)
                sys.exit(2)
            setattr(o, VALUE_OPTS[a], argv[i + 1])
            i += 2
            continue
        if a.startswith("-") and a != "-":
            print("unknown option: %s (use -- before decoder command)" % a, file=sys.stderr)
            sys.exit(2)
        # First non-option token (or '-') starts the decoder command; all
        # remaining tokens belong to it, including its own -flags.
        o.decoder_cmd = argv[i:]
        break
    if o.timeout is not None:
        try:
            o.timeout = float(o.timeout)
            if o.timeout <= 0:
                raise ValueError
        except ValueError:
            print("--timeout must be a positive number", file=sys.stderr)
            sys.exit(2)
    return o


def resolve_work_dir(opts, manifest):
    if opts.work_dir:
        return Path(opts.work_dir)
    env = os.environ.get("LOLY_TEST_WORK")
    if env:
        return Path(env)
    lr = manifest.get("large_root_default")
    if lr:
        return Path(lr)
    return HARDCODED_WORK_DIR


def first_diff_offset(a: bytes, b: bytes):
    n = min(len(a), len(b))
    for i in range(n):
        if a[i] != b[i]:
            return i
    if len(a) != len(b):
        return n
    return None


def clean_failure_rc(rc: int) -> bool:
    """True for a clean nonzero exit status, False for timeout-like/unusual."""
    if rc <= 0:
        return False
    # 124/125/126/127 are conventional timeout/wrapper errors; >=128 (other
    # than 255 = -1 used by the original) may indicate a shell-style signal.
    return (1 <= rc <= 123) or (rc == 255)


def fmt_rc(rc: int) -> str:
    if rc < 0:
        return "signal %d (crash)" % (-rc)
    return "exit %d" % rc


def excerpt(text: str, limit: int = 500) -> str:
    if not text:
        return ""
    text = text.strip()
    # Replace control characters to keep output readable.
    text = "".join(ch if ch >= " " or ch in "\n\t" else "?" for ch in text)
    if len(text) > limit:
        text = text[:limit] + "...[truncated]"
    return text


def main(argv=None) -> int:
    opts = parse_argv(sys.argv[1:] if argv is None else argv)
    fixtures_dir = Path(opts.fixtures_dir) if opts.fixtures_dir else DEFAULT_FIXTURES_DIR
    manifest_path = (
        Path(opts.manifest) if opts.manifest else fixtures_dir / "manifest.json"
    )
    if not manifest_path.exists():
        print("manifest not found: %s" % manifest_path, file=sys.stderr)
        return 2
    manifest = json.loads(manifest_path.read_text())
    work_dir = resolve_work_dir(opts, manifest)

    entries = manifest.get("fixtures", [])
    if not opts.include_large:
        entries = [e for e in entries if e.get("tier") != "large"]
    if opts.quick:
        entries = [e for e in entries if e.get("quick")]
    if opts.pattern:
        rx = re.compile(opts.pattern, re.IGNORECASE)
        entries = [e for e in entries if rx.search(e["id"])]
    entries = sorted(entries, key=lambda e: e["id"])

    if opts.list_only:
        for e in entries:
            print(
                "%-6s %-7s %-5s %-46s %s"
                % (
                    e.get("tier", ""),
                    e.get("kind", ""),
                    e.get("expect", ""),
                    e["id"],
                    " ".join(e.get("options", [])),
                )
            )
        print("selected fixtures: %d" % len(entries))
        return 0

    if not opts.decoder_cmd:
        print("missing decoder command prefix (example: python3 -I tools/ref/lolz_refdec.py)", file=sys.stderr)
        return 2
    if not entries:
        print("no fixtures selected", file=sys.stderr)
        return 2

    inputs_meta = manifest.get("inputs", {})
    expected_cache = {}  # input_id -> bytes (or None marker)
    expected_error = {}
    scratch_tmp = None

    def get_expected_bytes(entry):
        """Return expected input bytes for an entry, generating large inputs if needed."""
        iid = entry["input"]
        if iid in expected_cache:
            return expected_cache[iid]
        if iid in expected_error:
            raise RuntimeError(expected_error[iid])
        meta = inputs_meta.get(iid)
        if not meta:
            expected_error[iid] = "input metadata missing for %s" % iid
            raise RuntimeError(expected_error[iid])
        path = meta.get("path")
        if path:
            p = fixtures_dir / path
            if not p.exists():
                expected_error[iid] = "expected input file missing: %s" % p
                raise RuntimeError(expected_error[iid])
            data = p.read_bytes()
        else:
            nonlocal scratch_tmp
            if scratch_tmp is None:
                scratch_tmp = tempfile.TemporaryDirectory(prefix="loly_diff_inputs_")
            out = Path(scratch_tmp.name) / (iid + ".bin")
            if not out.exists():
                res = subprocess.run(
                    [sys.executable, "-I", str(GEN_SCRIPT), "--emit-input", iid, str(out)],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                )
                if res.returncode != 0 or not out.exists():
                    expected_error[iid] = "failed to generate expected input %s: %s" % (
                        iid,
                        excerpt(res.stderr, 300),
                    )
                    raise RuntimeError(expected_error[iid])
            data = out.read_bytes()
        got = hashlib.sha256(data).hexdigest()
        if len(data) != meta.get("size") or got != meta.get("sha256"):
            expected_error[iid] = (
                "expected input %s hash/size mismatch (got %d/%s, want %s/%s)"
                % (iid, len(data), got[:16], meta.get("size"), str(meta.get("sha256"))[:16])
            )
            raise RuntimeError(expected_error[iid])
        expected_cache[iid] = data
        return data

    counts = {"pass": 0, "fail": 0}
    t_start = time.time()
    tmp_root = tempfile.TemporaryDirectory(prefix="loly_diff_")
    try:
        for entry in entries:
            fid = entry["id"]
            expect = entry.get("expect", "exact")
            tier = entry.get("tier", "core")
            packed_root = fixtures_dir if entry.get("packed_root") == "fixtures" else work_dir
            packed_path = packed_root / entry["packed_path"]
            if not packed_path.exists():
                counts["fail"] += 1
                print("FAIL  %-46s packed fixture missing: %s" % (fid, packed_path))
                if opts.fail_fast:
                    break
                continue
            timeout = opts.timeout if opts.timeout is not None else (60.0 if tier == "core" else 600.0)
            with tempfile.TemporaryDirectory(dir=tmp_root.name, prefix="case_") as td:
                inp = Path(td) / "input.lolz"
                outp = Path(td) / "output.bin"
                try:
                    shutil.copyfile(packed_path, inp)
                except OSError as exc:
                    counts["fail"] += 1
                    print("FAIL  %-46s cannot stage packed fixture: %s" % (fid, exc))
                    if opts.fail_fast:
                        break
                    continue
                cmd = list(opts.decoder_cmd) + [str(inp), str(outp)]
                t0 = time.time()
                timed_out = False
                stdout = stderr = ""
                try:
                    res = subprocess.run(
                        cmd,
                        cwd=os.getcwd(),
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                        timeout=timeout,
                    )
                    rc = res.returncode
                    stdout = (res.stdout or b"").decode("utf-8", "replace")
                    stderr = (res.stderr or b"").decode("utf-8", "replace")
                except subprocess.TimeoutExpired as exc:
                    timed_out = True
                    rc = None
                    if exc.stdout:
                        stdout = exc.stdout.decode("utf-8", "replace") if isinstance(exc.stdout, bytes) else str(exc.stdout)
                    if exc.stderr:
                        stderr = exc.stderr.decode("utf-8", "replace") if isinstance(exc.stderr, bytes) else str(exc.stderr)
                except OSError as exc:
                    counts["fail"] += 1
                    print("FAIL  %-46s cannot execute decoder: %s" % (fid, exc))
                    if opts.fail_fast:
                        break
                    continue
                elapsed = time.time() - t0
                ok = False
                detail = ""
                if timed_out:
                    detail = "TIMEOUT after %.1fs" % elapsed
                elif rc < 0:
                    detail = "CRASH (%s)" % fmt_rc(rc).replace(" (crash)", "")
                elif expect == "exact":
                    if rc != 0:
                        detail = "expected exit 0, got %s" % fmt_rc(rc)
                    elif not outp.exists():
                        detail = "exit 0 but output file missing"
                    else:
                        try:
                            got = outp.read_bytes()
                            exp = get_expected_bytes(entry)
                        except Exception as exc:  # noqa: BLE001
                            detail = "expected output unavailable: %s" % exc
                        else:
                            if got == exp:
                                ok = True
                                detail = "exact %d bytes" % len(got)
                            else:
                                off = first_diff_offset(got, exp)
                                detail = "output mismatch at byte %s (got %d bytes %s, want %d bytes %s)" % (
                                    off,
                                    len(got),
                                    hashlib.sha256(got).hexdigest()[:12],
                                    len(exp),
                                    hashlib.sha256(exp).hexdigest()[:12],
                                )
                elif expect == "fail":
                    if rc == 0:
                        if outp.exists():
                            detail = "expected clean failure, got exit 0 (output %d bytes)" % outp.stat().st_size
                        else:
                            detail = "expected clean failure, got exit 0 (no output)"
                    elif clean_failure_rc(rc):
                        ok = True
                        detail = "clean failure %s" % fmt_rc(rc)
                    else:
                        detail = "unexpected failure status %s (not a clean error exit)" % fmt_rc(rc)
                elif expect == "safe":
                    if rc == 0:
                        if not outp.exists():
                            detail = "exit 0 but output file missing"
                        else:
                            try:
                                got = outp.read_bytes()
                                exp = get_expected_bytes(entry)
                            except Exception as exc:  # noqa: BLE001
                                detail = "expected output unavailable: %s" % exc
                            else:
                                if got == exp:
                                    ok = True
                                    detail = "exact %d bytes" % len(got)
                                else:
                                    detail = "exit 0 with wrong output (%d bytes, want %d)" % (
                                        len(got),
                                        len(exp),
                                    )
                    elif clean_failure_rc(rc):
                        ok = True
                        detail = "clean failure %s" % fmt_rc(rc)
                    else:
                        detail = "unexpected failure status %s" % fmt_rc(rc)
                else:
                    detail = "unknown expect kind %r in manifest" % expect

                if ok:
                    counts["pass"] += 1
                    print("PASS  %-46s %-4s %-5s %s (%.2fs)" % (fid, tier, expect, detail, elapsed))
                else:
                    counts["fail"] += 1
                    print("FAIL  %-46s %-4s %-5s %s (%.2fs)" % (fid, tier, expect, detail, elapsed))
                    if opts.verbose:
                        print("      cmd: %s" % " ".join(cmd))
                        if stdout.strip():
                            print("      stdout: %s" % excerpt(stdout))
                        if stderr.strip():
                            print("      stderr: %s" % excerpt(stderr))
                    if opts.fail_fast:
                        break
    finally:
        tmp_root.cleanup()
        if scratch_tmp is not None:
            scratch_tmp.cleanup()

    total = counts["pass"] + counts["fail"]
    dt = time.time() - t_start
    print(
        "SUMMARY: %d/%d passed, %d failed (%.1fs)"
        % (counts["pass"], total, counts["fail"], dt)
    )
    return 0 if counts["fail"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
