#!/usr/bin/env python3
"""Structured malformed/mutation fuzzer for lolz v22c4b decoders.

Takes valid small streams/fixtures, deterministically applies structured
mutations (byte/bit flips, truncations at many offsets, header settings bit
edits, length-field edits, repeated concatenations, random noise, inserts,
deletes, garbage, ...), and runs a candidate decoder command on every case.

Checks:
  * exit code is either a clean success (0, bounded output) or a clean nonzero
    rejection (1..123 or 255), with no timeout and no signal;
  * a rejected case does not leave partial output (>0 bytes) behind;
  * output never exceeds --max-output-bytes (enforced with RLIMIT_FSIZE);
  * the reference decoder prints "decode error: ..." instead of an uncaught
    Python traceback (tracebacks are always flagged as bugs).

Usage:
  python3 -I tests/extra/run_mutation_fuzz.py
  python3 -I tests/extra/run_mutation_fuzz.py --jobs 8 --max-cases 1500
  python3 -I tests/extra/run_mutation_fuzz.py --decoder-cmd "build/loly x <in> <out>"

Default decoder command: python3 -I tools/ref/lolz_refdec.py <in> <out>
The template is split with shlex and every token containing <in>/<out> has
the tokens replaced with the actual paths (no shell is invoked).
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import os
import random
import shlex
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
DEFAULT_FIXTURES = REPO_ROOT / "tests" / "fixtures"
DEFAULT_REFDEC = REPO_ROOT / "tools" / "ref" / "lolz_refdec.py"
DEFAULT_WORK_DIR = Path(
    "/mnt/IA_LAB/agentes/loly/work/wp14"
    if Path("/mnt/IA_LAB/agentes/loly/work").is_dir()
    else "/tmp/loly-wp14"
)
DEFAULT_SEED = 140014
HELPER = SCRIPT_DIR / "_exec_limited.py"

DEFAULT_BASES = [
    "core_sz_1_zero",
    "core_sz_64_zero",
    "core_sz_16k_zero",
    "core_sz_0_zero_ldmf0",
    "core_sz_0_zero_mtt1",
    "core_sz_0_zero_mt2_ldmf0",
    "core_content_onebyte_16k",
    "core_content_dxt1_32k",
    "core_content_raw16_32k",
    "core_content_structured_16k",
    "core_content_mixed_64k",
]


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def u16(data, off):
    return struct.unpack_from("<H", data, off)[0]


def u32(data, off):
    return struct.unpack_from("<I", data, off)[0]


def locate_length_fields(data: bytes):
    """Return [(offset, width, label)] for container length fields of a valid stream."""
    fields = []
    if len(data) < 9:
        return fields
    w0, w1 = struct.unpack_from("<II", data, 0)
    mtt = (w0 >> 31) & 1
    ldmf = data[8] & 1
    S = ((w1 >> 20) & 0xF) + 1
    pos = 9
    if mtt == 0:
        for t in range(S):
            if ldmf:
                if pos + 4 > len(data):
                    return fields
                N = u32(data, pos)
                fields.append((pos, 4, "N%d" % t))
                pos += 4
                if N > len(data) - pos:
                    return fields
                pos += N
            if pos + 6 > len(data):
                return fields
            fields.append((pos, 2, "A%d" % t))
            fields.append((pos + 2, 4, "V%d" % t))
            V = u32(data, pos + 2)
            pos += 6
            if V > len(data) - pos:
                return fields
            pos += V
        idx = 0
        while pos + 4 <= len(data):
            fields.append((pos, 4, "L%d" % idx))
            L = u32(data, pos)
            pos += 4
            if L == 0:
                break
            if L > len(data) - pos:
                break
            pos += L
            idx += 1
            if idx > 64:
                break
    else:
        if pos + 2 <= len(data):
            fields.append((pos, 2, "Ag"))
            pos += 2
        idx = 0
        while pos + 4 <= len(data):
            fields.append((pos, 4, "V%d" % idx))
            V = u32(data, pos)
            pos += 4
            if V == 0:
                break
            if V > len(data) - pos:
                break
            pos += V
            if pos + 4 > len(data):
                break
            fields.append((pos, 4, "L%d" % idx))
            L = u32(data, pos)
            pos += 4
            if L > len(data) - pos:
                break
            pos += L
            idx += 1
            if idx > 64:
                break
    return fields


def generate_mutations(base_id: str, data: bytes, base_index: int, seed: int):
    """Deterministic structured mutations for one valid stream."""
    rng = random.Random((seed * 100003 + base_index * 7919) & 0xFFFFFFFF)
    out = []

    def add(cat, desc, buf):
        b = bytes(buf)
        if b == data:
            return
        out.append({"base": base_id, "category": cat, "desc": desc, "data": b})

    n = len(data)
    # 1. truncations
    if n <= 64:
        offsets = list(range(n))
    else:
        offs = set(range(min(16, n)))
        offs.update({0, 1, 4, 8, 9, 10, 11, 12, 13, 15, 19, 20, 23, 24, 31, 32, 33, 36, 40})
        if n > 1:
            for k in range(1, 25):
                offs.add((n * k) // 25)
            for k in range(1, min(9, n)):
                offs.add(n - k)
            for _ in range(10):
                offs.add(rng.randrange(n))
        offsets = sorted(o for o in offs if 0 <= o < n)
    for o in offsets:
        add("truncate", "truncate_at(%d)" % o, data[:o])

    # 2. byte flips (single-bit/byte XOR)
    if n <= 24:
        positions = list(range(n))
    else:
        positions = list(range(min(12, n))) + list(range(max(0, n - 4), n))
        for _ in range(12):
            positions.append(rng.randrange(n))
        positions = sorted(set(positions))[:26]
    masks = [0x01, 0x80, 0xFF, 0x55, 0x10, 0x02, 0x40, 0xAA]
    for pos in positions:
        mask = rng.choice(masks)
        b = bytearray(data)
        b[pos] ^= mask
        add("byte_flip", "xor8(off=%d,mask=0x%02x)" % (pos, mask), b)

    # 3. header settings bit flips (bits 0..71)
    if n >= 9:
        if base_index < 2:
            bits = list(range(72))
        else:
            bits = list(range(24, 72)) + list(range(0, 24, 3))
        for bit in bits:
            off = bit // 8
            b = bytearray(data)
            b[off] ^= 1 << (bit & 7)
            add("header_bit", "flip_bit(%d)" % bit, b)
        # specific header field extremes (beyond one-bit reach)
        hdr_edits = []
        # byte values 0x00 / 0xff (skip no-op)
        for off in range(9):
            for val in (0x00, 0xFF):
                if data[off] == val:
                    continue
                b = bytearray(data)
                b[off] = val
                hdr_edits.append(("set_byte%d_%02x" % (off, val), b))
        # settings field extremes
        w0, w1 = struct.unpack_from("<II", data, 0)
        for label, shift, width_bits, val in [
            ("mt_nibble0", 20, 4, 0),
            ("mt_nibble15", 20, 4, 15),
            ("blockcode0", 24, 8, 0),
            ("blockcode7", 24, 8, 7),
            ("blockcode32", 24, 8, 32),
            ("blockcode255", 24, 8, 255),
            ("dict0", 13, 7, 0),
            ("dict127", 13, 7, 127),
        ]:
            m = ((1 << width_bits) - 1) << shift
            new_w1 = (w1 & ~m) | ((val << shift) & m)
            if new_w1 == w1:
                continue
            b = bytearray(data)
            struct.pack_into("<II", b, 0, w0, new_w1)
            hdr_edits.append((label, b))
        # toggles / byte 8 fields
        for label in ("mtt_toggle", "cm_toggle"):
            b = bytearray(data)
            new_w0 = w0 ^ ((1 << 31) if label == "mtt_toggle" else (1 << 30))
            struct.pack_into("<I", b, 0, new_w0)
            hdr_edits.append((label, b))
        b = bytearray(data)
        b[8] ^= 1  # ldmf flag toggle
        hdr_edits.append(("ldmf_toggle", b))
        b = bytearray(data)
        b[8] = (b[8] & ~0x0E) | (7 << 1)  # force gm = 7
        hdr_edits.append(("gm7", b))
        for label, b in hdr_edits[:32]:
            add("header_extreme", label, b)

    # 4. length-field edits
    fields = locate_length_fields(data)
    if len(fields) > 10:
        # Keep header fields plus sampled record lengths.
        fields = fields[:6] + fields[-4:]
    for off, width, label in fields:
        cur = u16(data, off) if width == 2 else u32(data, off)
        maskw = 0xFFFF if width == 2 else 0xFFFFFFFF
        vals = [0, 1, (cur - 1) & maskw, (cur + 1) & maskw,
                (cur * 2 + 1) & maskw, maskw, 0x8000 & maskw,
                0x100 & maskw, cur ^ (1 << (width * 8 - 1))]
        seen = set()
        for val in vals[:7]:
            if val == cur or val in seen:
                continue
            seen.add(val)
            b = bytearray(data)
            if width == 2:
                struct.pack_into("<H", b, off, val)
            else:
                struct.pack_into("<I", b, off, val)
            add("length_field", "%s@%d=%s" % (label, off, hex(val)), b)

    # 5. repeated concatenations
    add("concat", "double", data + data)
    add("concat", "triple", data + data + data)
    add("concat", "zero_prefix_data", b"\x00" + data)
    add("concat", "data_plus_prefix1", data + data[:1])
    add("concat", "data_plus_half", data + data[:max(1, n // 2)])
    add("concat", "half_plus_data", data[:max(1, n // 2)] + data)
    add("concat", "data_plus_zeros16", data + b"\x00" * 16)
    add("concat", "data_plus_data_minus1", data + data[:-1])

    # 6. append after terminator / remove tail
    for k in (1, 2, 3, 4, 16):
        add("append_tail", "append_zeros%d" % k, data + b"\x00" * k)
    for k in (1, 4, 17):
        add("append_tail", "append_ff%d" % k, data + b"\xff" * k)
    add("append_tail", "append_abcd", data + b"ABCD")
    add("append_tail", "append_random32", data + bytes(rng.randrange(256) for _ in range(32)))
    for k in (1, 2, 3, 4):
        if k < n:
            add("append_tail", "remove_tail%d" % k, data[:-k])

    # 7. random noise replacement / whole-stream noise
    for m in (1, 2, 4, 8, 16, 32):
        if n <= 1:
            break
        for _ in range(2):
            pos = rng.randrange(0, max(1, n - 1)) if n > 1 else 0
            ln = min(m, n - pos)
            if ln <= 0:
                continue
            b = bytearray(data)
            b[pos:pos + ln] = bytes(rng.randrange(256) for _ in range(ln))
            add("random_noise", "noise(off=%d,len=%d)" % (pos, ln), b)
    add("random_noise", "all_noise_same_len", bytes(rng.randrange(256) for _ in range(n)))

    # 8. insert / delete segments (keeps length changes)
    for k in (1, 4, 9):
        if n > 2:
            pos = rng.randrange(n + 1)
            b = bytearray(data)
            b[pos:pos] = bytes(rng.randrange(256) for _ in range(k))
            add("insert", "insert(off=%d,len=%d)" % (pos, k), b)
    for ln in (1, 4, 16):
        if n > ln + 1:
            pos = rng.randrange(n - ln)
            add("delete", "delete(off=%d,len=%d)" % (pos, ln),
                data[:pos] + data[pos + ln:])

    # 9. swap / reverse segments
    if n >= 16:
        a = rng.randrange(0, n - 8)
        bpos = rng.randrange(0, n - 8)
        b = bytearray(data)
        b[a:a + 8], b[bpos:bpos + 8] = b[bpos:bpos + 8], b[a:a + 8]
        add("swap", "swap8(%d,%d)" % (a, bpos), b)
    add("swap", "reverse", data[::-1])
    if n >= 8:
        add("swap", "swap_halves", data[n // 2:] + data[:n // 2])

    # 10. garbage / tiny inputs
    for ln in (0, 1, 4, 8, 9, 15, 16, 64):
        add("garbage", "garbage_%d" % ln,
            bytes(rng.randrange(256) for _ in range(ln)))
    # deterministic header prefix + noise
    if n >= 9:
        add("garbage", "header9_plus_noise32",
            data[:9] + bytes(rng.randrange(256) for _ in range(32)))
    return out


def limit_mutations(muts, max_cases):
    if len(muts) <= max_cases:
        return muts
    # Stratified trim: keep at least one of every (base, category) then round-robin.
    groups = {}
    for idx, m in enumerate(muts):
        groups.setdefault((m["base"], m["category"]), []).append(idx)
    selected = set()
    for key in sorted(groups):
        selected.add(groups[key][0])
    ptr = {key: 1 for key in groups}
    keys = sorted(groups)
    while len(selected) < max_cases:
        progressed = False
        for key in keys:
            if len(selected) >= max_cases:
                break
            i = ptr[key]
            if i < len(groups[key]):
                selected.add(groups[key][i])
                ptr[key] = i + 1
                progressed = True
        if not progressed:
            break
    return [muts[i] for i in sorted(selected)]


def build_command(template_tokens, in_path: Path, out_path: Path):
    cmd = []
    for tok in template_tokens:
        cmd.append(tok.replace("<in>", str(in_path)).replace("<out>", str(out_path)))
    return cmd


def run_one(idx, case_id, mut, args, template_tokens, root_tmp, fails_dir):
    base_id = mut["base"]
    category = mut["category"]
    desc = mut["desc"]
    data = mut["data"]
    in_bytes = data
    run_dir = Path(root_tmp) / ("r%05d" % idx)
    run_dir.mkdir(parents=True, exist_ok=True)
    in_path = run_dir / "input.lolz"
    out_path = run_dir / "output.bin"
    in_path.write_bytes(in_bytes)
    cmd = build_command(template_tokens, in_path, out_path)
    if args.max_output_bytes > 0 or args.mem_limit_mb > 0:
        cmd = [sys.executable, "-I", str(HELPER),
               str(args.max_output_bytes), str(args.mem_limit_mb), "--"] + cmd
    res = {
        "id": case_id,
        "base": base_id,
        "category": category,
        "desc": desc,
        "input_size": len(in_bytes),
        "input_sha256": sha256(in_bytes),
    }
    timed_out = False
    t0 = time.time()
    proc = None
    try:
        # Input/output paths are absolute; inherit the caller's cwd so relative
        # decoder command paths (e.g. build/loly) keep resolving as invoked.
        proc = subprocess.Popen(
            cmd, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, start_new_session=True,
        )
        try:
            stdout_b, stderr_b = proc.communicate(timeout=args.timeout)
            rc = proc.returncode
        except subprocess.TimeoutExpired:
            timed_out = True
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            try:
                stdout_b, stderr_b = proc.communicate(timeout=5)
            except Exception:
                stdout_b, stderr_b = b"", b""
            rc = proc.returncode
    except OSError as e:
        stdout_b, stderr_b = b"", ("exec error: %s" % e).encode()
        rc = 127
    elapsed = time.time() - t0
    stdout = stdout_b.decode("utf-8", "replace")
    stderr = stderr_b.decode("utf-8", "replace")
    out_exists = out_path.exists()
    out_size = out_path.stat().st_size if out_exists else None
    flags = []

    if timed_out:
        flags.append("timeout")
        rc = None
    else:
        if rc < 0:
            try:
                signame = signal.Signals(-rc).name
            except ValueError:
                signame = "SIG%d" % (-rc)
            res["signal"] = signame
            if -rc == signal.SIGXFSZ:
                flags.append("output_limit")
            flags.append("signal")
        elif rc != 0 and not (1 <= rc <= 123 or rc == 255):
            flags.append("unexpected_exit")

    if "Traceback (most recent call last)" in stderr:
        flags.append("traceback")

    if args.refdec_mode:
        if rc == 0 and not timed_out:
            if stderr.strip() or stdout.strip():
                flags.append("refdec_output_on_success")
        elif not timed_out and rc is not None and rc != 0:
            if "Traceback (most recent call last)" not in stderr and "decode error:" not in stderr:
                flags.append("refdec_error_format")
            if stdout.strip():
                flags.append("refdec_stdout_on_error")

    if rc == 0 and not timed_out:
        if not out_exists:
            flags.append("success_no_output")
        elif args.max_output_bytes > 0 and out_size > args.max_output_bytes:
            flags.append("output_limit")
    else:
        if out_exists:
            if out_size and out_size > 0 and not args.allow_partial_on_error:
                flags.append("partial_output")
            if args.max_output_bytes > 0 and out_size and out_size > args.max_output_bytes:
                flags.append("output_limit")

    res.update({
        "rc": rc,
        "timed_out": timed_out,
        "elapsed_seconds": round(elapsed, 3),
        "stdout": stdout[:1000],
        "stderr": stderr[:2000],
        "output_exists": out_exists,
        "output_size": out_size,
        "flags": flags,
    })
    if flags:
        # Save the failing mutated stream and metadata for reproduction.
        fdir = Path(fails_dir) / case_id
        if fdir.exists():
            shutil.rmtree(fdir)
        fdir.mkdir(parents=True, exist_ok=True)
        (fdir / "input.lolz").write_bytes(in_bytes)
        (fdir / "stderr.txt").write_text(stderr)
        if stdout:
            (fdir / "stdout.txt").write_text(stdout)
        if out_exists and out_size is not None and out_size <= 65536:
            try:
                shutil.copyfile(out_path, fdir / "output.bin")
            except OSError:
                pass
        res["fail_dir"] = str(fdir)
        tmpl = args.decoder_cmd_template
        if args.refdec_mode and args.decoder_cmd is None:
            repro_cmd = [sys.executable, "-I", str(DEFAULT_REFDEC),
                         str(fdir / "input.lolz"), "/tmp/wp14-mut-out.bin"]
            repro_shell = "python3 -I %s %s /tmp/wp14-mut-out.bin" % (
                DEFAULT_REFDEC, fdir / "input.lolz")
        else:
            repro_cmd = build_command(template_tokens, fdir / "input.lolz",
                                      Path("/tmp/wp14-mut-out.bin"))
            repro_shell = " ".join(shlex.quote(t) for t in repro_cmd)
        res["repro_cmd"] = repro_cmd
        res["repro"] = repro_shell
        (fdir / "meta.json").write_text(json.dumps(res, indent=2) + "\n")
    # Clean up per-run directory (unless kept? failure artifacts already copied).
    shutil.rmtree(run_dir, ignore_errors=True)
    return res


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--fixtures-dir", default=str(DEFAULT_FIXTURES))
    ap.add_argument("--bases", default=",".join(DEFAULT_BASES),
                    help="comma-separated fixture ids (manifest)")
    ap.add_argument("--streams", action="append", default=[],
                    help="additional raw stream path(s) to mutate")
    ap.add_argument("--decoder-cmd", default=None,
                    help="decoder template; tokens <in> and <out> are replaced")
    ap.add_argument("--refdec-check", choices=["auto", "on", "off"], default="auto")
    ap.add_argument("--seed", type=int, default=DEFAULT_SEED)
    ap.add_argument("--max-cases", type=int, default=2600)
    ap.add_argument("--timeout", type=float, default=6.0)
    ap.add_argument("--jobs", type=int, default=min(8, os.cpu_count() or 4))
    ap.add_argument("--max-output-bytes", type=int, default=4 * 1024 * 1024)
    ap.add_argument("--mem-limit-mb", type=int, default=1024)
    ap.add_argument("--allow-partial-on-error", action="store_true",
                    help="do not flag >0-byte output left on nonzero exit")
    ap.add_argument("--work-dir", default=str(DEFAULT_WORK_DIR))
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args(argv)

    fixtures_dir = Path(args.fixtures_dir)
    manifest_path = fixtures_dir / "manifest.json"
    manifest = json.loads(manifest_path.read_text()) if manifest_path.is_file() else {"fixtures": []}
    by_id = {f["id"]: f for f in manifest.get("fixtures", [])}

    base_specs = []
    for bid in [b for b in args.bases.split(",") if b]:
        ent = by_id.get(bid)
        if ent is None:
            ap.error("unknown fixture id in manifest: %s" % bid)
        if not ent.get("packed_path"):
            ap.error("fixture %s has no packed_path" % bid)
        p = fixtures_dir / ent["packed_path"]
        if not p.is_file():
            ap.error("stream for %s not found: %s" % (bid, p))
        base_specs.append((bid, p.read_bytes()))
    for sp in args.streams:
        p = Path(sp)
        if not p.is_file():
            ap.error("stream not found: %s" % p)
        base_specs.append((p.stem, p.read_bytes()))
    if not base_specs:
        ap.error("no base streams selected")

    # Decoder command template.
    if args.decoder_cmd is None:
        decoder_template = "%s -I %s <in> <out>" % (
            shlex.quote(sys.executable), shlex.quote(str(DEFAULT_REFDEC)))
    else:
        decoder_template = args.decoder_cmd
    if "<in>" not in decoder_template or "<out>" not in decoder_template:
        ap.error("--decoder-cmd template must contain both <in> and <out>")
    template_tokens = shlex.split(decoder_template)
    args.decoder_cmd_template = decoder_template
    if args.refdec_check == "on":
        args.refdec_mode = True
    elif args.refdec_check == "off":
        args.refdec_mode = False
    else:
        args.refdec_mode = (
            args.decoder_cmd is None or "lolz_refdec.py" in decoder_template
        )
    if args.allow_partial_on_error:
        pass

    # Generate all mutations.
    all_muts = []
    for bi, (bid, data) in enumerate(base_specs):
        muts = generate_mutations(bid, data, bi, args.seed)
        all_muts.extend(muts)
        if not args.quiet:
            cats = {}
            for m in muts:
                cats[m["category"]] = cats.get(m["category"], 0) + 1
            print("base %-32s %5dB -> %d mutations %s" % (
                bid, len(data), len(muts), cats))
    total_generated = len(all_muts)
    # Stable deterministic selection if over budget.
    all_muts = limit_mutations(all_muts, args.max_cases)
    for i, m in enumerate(all_muts):
        m["case_id"] = "mut_%05d" % i

    work_dir = Path(args.work_dir)
    fails_dir = work_dir / "fails"
    work_dir.mkdir(parents=True, exist_ok=True)
    fails_dir.mkdir(parents=True, exist_ok=True)
    root_tmp = tempfile.mkdtemp(prefix="loly-wp14-mut-")
    t0 = time.time()
    results = []
    try:
        if args.jobs <= 1:
            for i, m in enumerate(all_muts):
                results.append(run_one(i, m["case_id"], m, args,
                                       template_tokens, root_tmp, fails_dir))
        else:
            with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as ex:
                futs = [ex.submit(run_one, i, m["case_id"], m, args,
                                  template_tokens, root_tmp, fails_dir)
                        for i, m in enumerate(all_muts)]
                for fut in futs:
                    results.append(fut.result())
    finally:
        shutil.rmtree(root_tmp, ignore_errors=True)
    elapsed = time.time() - t0

    cat_stats = {}
    flag_counts = {}
    accepted = 0
    rejected = 0
    clean_cases = 0
    violation_cases = 0
    max_accepted_output = 0
    rc_hist = {}
    traceback_cases = []
    for r in results:
        cat = r["category"]
        cs = cat_stats.setdefault(cat, {"total": 0, "accepted": 0,
                                        "clean_rejected": 0, "violations": 0})
        cs["total"] += 1
        rc_key = "timeout" if r["timed_out"] else ("signal:" + r.get("signal", "?")
                                                    if r["rc"] is not None and r["rc"] < 0
                                                    else str(r["rc"]))
        rc_hist[rc_key] = rc_hist.get(rc_key, 0) + 1
        flags = r["flags"]
        for f in flags:
            flag_counts[f] = flag_counts.get(f, 0) + 1
        if "traceback" in flags:
            traceback_cases.append({
                "id": r["id"], "base": r["base"], "category": r["category"],
                "desc": r["desc"], "repro": r["repro"],
                "stderr_tail": r["stderr"][-1200:], "fail_dir": r.get("fail_dir"),
            })
        if flags:
            cs["violations"] += 1
            violation_cases += 1
        elif r["rc"] == 0:
            cs["accepted"] += 1
            accepted += 1
            clean_cases += 1
            if r["output_size"] and r["output_size"] > max_accepted_output:
                max_accepted_output = r["output_size"]
        else:
            cs["clean_rejected"] += 1
            rejected += 1
            clean_cases += 1

    violation_examples = []
    for r in results:
        if r["flags"]:
            violation_examples.append({
                "id": r["id"], "base": r["base"], "category": r["category"],
                "desc": r["desc"], "flags": r["flags"], "rc": r["rc"],
                "signal": r.get("signal"), "output_size": r["output_size"],
                "stderr_tail": r["stderr"][-600:], "repro": r["repro"],
                "fail_dir": r.get("fail_dir"),
            })

    report = {
        "tool": "tests/extra/run_mutation_fuzz.py",
        "seed": args.seed,
        "base_streams": [{"id": bid, "size": len(data), "sha256": sha256(data)}
                         for bid, data in base_specs],
        "decoder_template": decoder_template,
        "refdec_mode": args.refdec_mode,
        "total_generated": total_generated,
        "total_run": len(results),
        "elapsed_seconds": round(elapsed, 2),
        "jobs": args.jobs,
        "timeout_seconds": args.timeout,
        "max_output_bytes": args.max_output_bytes,
        "accepted_output_bounded": accepted,
        "clean_rejected": rejected,
        "violation_cases": violation_cases,
        "flag_counts": flag_counts,
        "rc_histogram": rc_hist,
        "category_stats": cat_stats,
        "max_accepted_output_bytes": max_accepted_output,
        "traceback_cases": traceback_cases,
        "violation_examples": violation_examples,
        "results": results,
    }
    report_path = work_dir / "mutation_fuzz_report.json"
    report_path.write_text(json.dumps(report, indent=2) + "\n")
    print("SUMMARY seed=%d generated=%d run=%d accepted=%d clean_rejected=%d "
          "violations=%d elapsed=%.1fs jobs=%d report=%s" % (
              args.seed, total_generated, len(results), accepted, rejected,
              violation_cases, elapsed, args.jobs, report_path))
    if flag_counts:
        print("FLAGS: %s" % flag_counts)
    if traceback_cases:
        print("TRACEBACKS: %d (see report traceback_cases; first repro: %s)" % (
            len(traceback_cases), traceback_cases[0]["repro"]))
    for ex in violation_examples[:15]:
        print("VIOLATION %s [%s] base=%s %s rc=%s out=%s flags=%s :: %s" % (
            ex["id"], ex["category"], ex["base"], ex["desc"], ex["rc"],
            ex["output_size"], ex["flags"], ex["repro"]))
    if len(violation_examples) > 15:
        print("... %d more violations in report" % (len(violation_examples) - 15))
    return 0 if violation_cases == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
