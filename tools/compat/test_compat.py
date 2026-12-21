#!/usr/bin/env python3
"""
test_compat.py -- self-tests for the legacy compatibility prototype.

Checks:
  * legacy pack option parsing -> modern loly switches (mapping matrix)
  * wrapper file mode pack/unpack, relative/absolute paths, spaces, overwrite,
    error handling
  * packed streams decode byte-exact with build/loly x and, when Wine + the
    reference package are available, with tools/oracle/oracle.sh unpack
  * original oracle-packed streams decode byte-exact through compat unpack
  * CLS.ini parsing/CLI overrides, CLS transfer-mode invocation detection,
    arc.ini packcmd/unpackcmd template expansion and a simulated FreeArc run
  * cls_protocol_mock.py --test (protocol simulation)

Usage: python3 tools/compat/test_compat.py [--no-oracle] [--keep]
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import legacy_cli as lc  # noqa: E402

LOLY = os.path.join(ROOT, "build", "loly")
ORACLE = os.path.join(ROOT, "tools", "oracle", "oracle.sh")
REF = "/mnt/IA_LAB/agentes/loly/ref"
WRAP_PACK = os.path.join(HERE, "lolz_x64.exe")
WRAP_UNPACK = os.path.join(HERE, "cls-lolz_x64.exe")
WRAP_UNPACK_X86 = os.path.join(HERE, "cls-lolz_x86.exe")
LEGACY = os.path.join(HERE, "legacy_cli.py")
MOCK = os.path.join(HERE, "cls_protocol_mock.py")
FIXTURES = os.path.join(ROOT, "tests", "fixtures", "inputs")

PASS = 0
FAIL = 0
FAILURES: list[str] = []


def check(cond: bool, label: str) -> None:
    global PASS, FAIL
    if cond:
        PASS += 1
        print(f"PASS  {label}")
    else:
        FAIL += 1
        FAILURES.append(label)
        print(f"FAIL  {label}")


def run(cmd, cwd=None, timeout=120):
    p = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       timeout=timeout)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def json_translate(args, mode=None):
    cmd = [sys.executable, "-I", LEGACY, "--print-json"]
    if mode:
        cmd += ["--mode", mode]
    cmd += args
    rc, out, err = run(cmd)
    if rc != 0:
        raise AssertionError(f"translate failed rc={rc}: {err}")
    return json.loads(out)


def seal(data: bytes, path: str):
    with open(path, "wb") as f:
        f.write(data)


def unseal(path: str) -> bytes:
    with open(path, "rb") as f:
        return f.read()


def oracle_available() -> bool:
    return (os.path.isfile(ORACLE) and shutil.which("wine") is not None and
            os.path.isfile(os.path.join(REF, "unpack", "cls-lolz_x64.exe")) and
            os.path.isfile(os.path.join(REF, "pack", "lolz_x64.exe")))


# --------------------------------------------------------------------------
# Translation matrix (unit, no file I/O)
# --------------------------------------------------------------------------

def test_translation_matrix():
    cfg, pos = lc.parse_legacy_pack_args(["-mt1", "-d16m", "in", "out"])
    a = cfg.modern_args()
    check(pos == ["in", "out"], "pack: two positional files")
    check("--dict=16M" in a and "--threads=1" in a, f"pack: -mt1 -d16m -> {a}")
    check(a.count("--lmode=0") == 0 and "lmode" not in cfg.given, "pack: default lmode not emitted")

    cfg, _ = lc.parse_legacy_pack_args([
        "-mt2", "-d32m", "-mtt1", "-mtb16m", "-tt8", "-oh13", "-os7",
        "-fba128", "-fbb64", "-ldmf1", "-ldl9", "-lde1", "-ldc2", "-dt1",
        "in", "out"])
    a = cfg.modern_args()
    expected = ["--dict=32M", "--block-size=16M", "--lmode=1", "--threads=2",
                "--parser-paths=8", "--ldmf=off", "--ldmf-min-len=9",
                "--ldmf-memory=2", "--ldmf-parser=1", "--detect=on", "--oh=13",
                "--os=7", "--fbb=64"]
    check(all(x in a for x in expected), f"pack: full mapping set {a}")
    check("--fba=128" not in a, "pack: -fbb clears -fba (last wins)")
    check("--ldmf=on" not in a, "pack: -mtt1 forces ldmf off (original validation)")

    cfg, _ = lc.parse_legacy_pack_args(["-fbb64", "-fba128", "in", "out"])
    a = cfg.modern_args()
    check("--fba=128" in a and "--fbb=64" not in a, "pack: -fba after -fbb clears fbb")

    for tok, want in (("-d16m", "--dict=16M"), ("-d64m", "--dict=64M"),
                      ("-d2032m", "--dict=2032M"), ("-d4096m", "--dict=2032M"),
                      ("-d4m", "--dict=16M"), ("-d24m", "--dict=16M"),
                      ("-mtb2m", "--block-size=2M"), ("-mtb32m", "--block-size=32M"),
                      ("-mtb33m", "--block-size=32M"), ("-mtb512m", "--block-size=512M"),
                      ("-mtb1024m", "--block-size=512M")):
        c, _ = lc.parse_legacy_pack_args([tok, "i", "o"])
        aa = c.modern_args()
        check(aa == [want], f"pack: {tok} -> {aa}")

    for tok, threads in (("-mt1", 1), ("-mt3", 3), ("-mt16", 16), ("-mt0", 16),
                         ("-mt17", 16)):
        c, _ = lc.parse_legacy_pack_args([tok, "i", "o"])
        check(c.threads == threads and f"--threads={threads}" in c.modern_args(),
              f"pack: {tok} -> threads {threads}")

    c, _ = lc.parse_legacy_pack_args(["-os13", "i", "o"])
    check(c.modern_args() == ["--os=12"], "pack: -os13 clamp to default oh 12")
    c, _ = lc.parse_legacy_pack_args(["-oh14", "-os13", "i", "o"])
    check(c.modern_args() == ["--oh=14", "--os=13"], "pack: -oh14 -os13 kept")
    c, _ = lc.parse_legacy_pack_args(["-ldl8", "i", "o"])
    check(c.modern_args() == ["--ldmf-min-len=8"], "pack: -ldl8")
    c, _ = lc.parse_legacy_pack_args(["-ldl4", "i", "o"])
    check(c.ldl == 12 and c.modern_args() == ["--ldmf-min-len=12"],
          "pack: -ldl4 wraps to 12 like original u8 math")
    c, _ = lc.parse_legacy_pack_args(["-lde5", "-ldc12", "i", "o"])
    check(c.modern_args() == ["--ldmf-memory=9", "--ldmf-parser=2"],
          f"pack: -lde5 -ldc12 clamp -> {c.modern_args()}")

    for args, want in ((["-dt0"], ["--detect=off"]), (["-dt1"], ["--detect=on"]),
                       (["-dt"], ["--detect=on"]),
                       (["-dto0", "-dta0", "-dtm0", "-dtf0", "-dtd0"], ["--detect=off"]),
                       (["-dtm0"], ["--detect=on"]), (["-dtw0"], ["--detect=on"])):
        c, _ = lc.parse_legacy_pack_args(args + ["i", "o"])
        check(c.modern_args() == want, f"pack: {args} -> {c.modern_args()}")

    # unmapped / legacy tokens tolerated, no modern switches from them
    c, pos = lc.parse_legacy_pack_args([
        "-pc2", "-cm0", "-dm34", "-gm01", "-al1", "-x2", "-ac1", "-mc128",
        "-bc4", "-bm4", "-blo8", "-bll8", "-blr4", "-lm0", "-rt0", "-trace",
        "-zzz", "-q1", "in", "out"])
    check(c.modern_args() == [], f"pack: unmapped legacy tokens emit no switches: {c.modern_args()}")
    check(pos == ["in", "out"], "pack: unmapped tokens still parse two files")
    check("-trace" in c.ignored and "-zzz" in c.ignored, "pack: unknown/-trace tolerated and recorded")

    c, _ = lc.parse_legacy_pack_args(["-mtt0:mt3:d64m", "i", "o"])
    check(c.modern_args() == ["--lmode=0"], "pack: glued colon token truncated at atoi like original")
    check(any(":" in w for w in c.warnings), "pack: colon truncation warning recorded")

    c, _ = lc.parse_legacy_pack_args(["-m=lolz:mtt0:mt3:d64m", "i", "o"])
    check(c.modern_args() == [] and c.warnings, "pack: FreeArc -m= method syntax ignored with note")

    for bad in (["-d"], ["-x"]):
        try:
            lc.parse_legacy_pack_args([bad[0], "i", "o"])
            ok = False
        except lc.UsageError:
            ok = True
        check(ok, f"pack: short option {bad[0]} rejected")

    # print-json through wrapper
    j = json_translate(["-mt1", "-d16m", "in", "out"], mode="pack")
    ar = j["argv"]
    check(ar[0] == LOLY and ar[1] == "a" and "-f" in ar and "--dict=16M" in ar and
          ar[-4:] == ["--output", "out", "--", "in"],
          f"pack: translated argv {ar}")
    check(j["pack_config"]["dict_mb"] == 16 and j["pack_config"]["threads"] == 1,
          "pack: print-json config values")


# --------------------------------------------------------------------------
# File-mode pack/unpack + oracle validation
# --------------------------------------------------------------------------

def test_file_mode(work: str, oracle: bool):
    fx_text = os.path.join(FIXTURES, "text_64k.bin")
    fx_dxt = os.path.join(FIXTURES, "dxt5_16k.bin")
    fx_raw = os.path.join(FIXTURES, "raw16_32k.bin")
    fx_rand = os.path.join(FIXTURES, "random_16k.bin")
    fx_zero = os.path.join(FIXTURES, "zero_16k.bin")
    fx_mixed = os.path.join(FIXTURES, "mixed_64k.bin")
    for p in (fx_text, fx_dxt, fx_raw, fx_rand, fx_zero, fx_mixed):
        check(os.path.isfile(p), f"fixture present: {os.path.basename(p)}")

    cases = [
        ("default", [], fx_text),
        ("mt1-d16m", ["-mt1", "-d16m"], fx_text),
        ("freeArc-colon", ["-mtt0", "-mt3", "-d64m"], fx_dxt),
        ("mtt1-mt2", ["-mt2", "-d16m", "-mtt1"], fx_raw),
        ("ldmf0-dt0", ["-mt1", "-d16m", "-ldmf0", "-dt0"], fx_mixed),
        ("full", ["-mt2", "-d32m", "-mtt0", "-mtb16m", "-tt8", "-oh13", "-os7",
                  "-fba128", "-fbb64", "-ldmf1", "-ldl9", "-lde1", "-ldc2", "-dt1"], fx_rand),
        ("unmapped", ["-mt1", "-d16m", "-pc2", "-cm0", "-dm34", "-gm00", "-al1",
                      "-x0", "-ac1", "-mc128", "-trace", "-zzz", "-rt0"], fx_zero),
    ]
    packed_outputs = {}
    for name, opts, src in cases:
        d = os.path.join(work, f"case_{name}")
        os.makedirs(d, exist_ok=True)
        inp = os.path.join(d, "input.bin")
        if os.path.abspath(src) != os.path.abspath(inp):
            shutil.copy2(src, inp)
        src_bytes = unseal(inp)
        out_lolz = os.path.join(d, "packed.lolz")
        rc, so, se = run([WRAP_PACK] + opts + [inp, out_lolz])
        check(rc == 0 and os.path.isfile(out_lolz),
              f"file pack [{name}] rc={rc} {se.strip()[:120]}")
        if rc != 0:
            continue
        # modern loly x (with explicit unlimited cap like compat uses)
        out_loly = os.path.join(d, "loly.bin")
        rc2, _, se2 = run([LOLY, "x", "-f", "--max-output=0", "--output", out_loly, "--", out_lolz])
        check(rc2 == 0 and unseal(out_loly) == src_bytes,
              f"file pack [{name}]: loly x byte-exact")
        # compat unpack file mode
        out_compat = os.path.join(d, "compat.bin")
        rc3, _, se3 = run([WRAP_UNPACK] + [out_lolz, out_compat])
        check(rc3 == 0 and unseal(out_compat) == src_bytes,
              f"file unpack [{name}]: byte-exact")
        # unpack error for malformed file clean nonzero
        packed_outputs[name] = (out_lolz, src_bytes, d)

    # oracle validation of representative loly compat packs
    oracle_cases = ["mt1-d16m", "freeArc-colon", "mtt1-mt2", "ldmf0-dt0", "full", "unmapped"]
    if oracle:
        for name in oracle_cases:
            if name not in packed_outputs:
                continue
            out_lolz, src_bytes, d = packed_outputs[name]
            restored = os.path.join(d, "oracle.bin")
            rc, so, se = run([ORACLE, "unpack", out_lolz, restored], timeout=120)
            ok = rc == 0 and os.path.isfile(restored) and unseal(restored) == src_bytes
            check(ok, f"oracle unpack of compat pack [{name}] byte-exact (rc={rc}) {se.strip()[:100]}")

    # Original oracle pack -> compat unpack byte-exact (mtt0 default + mtt1)
    if oracle:
        src = os.path.join(work, "orig_src.bin")
        shutil.copy2(fx_mixed, src)
        orig_bytes = unseal(src)
        for name, opts in (("oracle-mtt0-ldmf", ["-mt1", "-d16m"]),
                           ("oracle-mtt1", ["-mt1", "-d16m", "-mtt1"]),
                           ("oracle-mt2-mtt0", ["-mt2", "-d16m", "-mtt0"])):
            d = os.path.join(work, name)
            os.makedirs(d, exist_ok=True)
            loz = os.path.join(d, "orig.lolz")
            rc, so, se = run([ORACLE, "pack", src, loz] + opts, timeout=120)
            check(rc == 0 and os.path.isfile(loz), f"{name}: oracle pack produced stream (rc={rc})")
            if rc != 0:
                continue
            restored = os.path.join(d, "restored.bin")
            rc2, so2, se2 = run([WRAP_UNPACK, loz, restored])
            check(rc2 == 0 and os.path.isfile(restored) and unseal(restored) == orig_bytes,
                  f"{name}: compat unpack of original stream byte-exact (rc={rc2})")

    # Overwrite semantics: legacy output is replaced without extra flags
    d = os.path.join(work, "overwrite")
    os.makedirs(d, exist_ok=True)
    inp = os.path.join(d, "in.bin")
    shutil.copy2(fx_text, inp)
    out = os.path.join(d, "out.lolz")
    rc1, _, _ = run([WRAP_PACK, "-mt1", "-d16m", inp, out])
    rc2, _, _ = run([WRAP_PACK, "-mt1", "-d16m", inp, out])
    out_unp = os.path.join(d, "out.bin")
    seal(b"stale output", out_unp)
    rc3, _, _ = run([WRAP_UNPACK, out, out_unp])
    check(rc1 == 0 and rc2 == 0 and rc3 == 0 and unseal(out_unp) == unseal(inp),
          "legacy overwrite output semantics (pack twice, unpack over existing)")

    # Paths with spaces, relative, absolute
    d = os.path.join(work, "space dir")
    os.makedirs(d, exist_ok=True)
    inp = os.path.join(d, "in file name.bin")
    shutil.copy2(fx_text, inp)
    rc_p, _, se = run([WRAP_PACK, "-mt1", "-d16m", "in file name.bin", "out file.lolz"], cwd=d)
    rc_x, _, se2 = run([WRAP_UNPACK, "out file.lolz", "restored file.bin"], cwd=d)
    check(rc_p == 0 and rc_x == 0 and unseal(os.path.join(d, "restored file.bin")) == unseal(inp),
          "relative paths with spaces work")
    rc_a, _, se3 = run([WRAP_PACK, os.path.abspath(inp), os.path.join(d, "abs.lolz")], cwd="/")
    check(rc_a == 0, "absolute POSIX input/output paths work")

    # Input name starting '-' after -- extension
    d2 = os.path.join(work, "dash")
    os.makedirs(d2, exist_ok=True)
    dash_in = os.path.join(d2, "-weird.bin")
    shutil.copy2(fx_text, dash_in)
    rc_d, _, se_d = run([WRAP_PACK, "-mt1", "-d16m", "--", "-weird.bin", "dash.lolz"], cwd=d2)
    check(rc_d == 0 and os.path.isfile(os.path.join(d2, "dash.lolz")),
          f"file named starting '-' accepted after -- ({se_d.strip()[:80]})")

    # Error handling
    d3 = os.path.join(work, "errors")
    os.makedirs(d3, exist_ok=True)
    rc, _, se = run([WRAP_PACK, "-mt1", "-d16m", os.path.join(d3, "missing.bin"), os.path.join(d3, "x.lolz")])
    check(rc == 1, f"missing input -> exit 1 (got {rc})")
    inp = os.path.join(d3, "in.bin")
    shutil.copy2(fx_text, inp)
    before = unseal(inp)
    rc, _, se = run([WRAP_PACK, "-mt1", "-d16m", inp, inp])
    check(rc == 1 and unseal(inp) == before, "output == input refused, input untouched")
    dir_out = os.path.join(d3, "outdir")
    os.makedirs(dir_out, exist_ok=True)
    rc, _, se = run([WRAP_PACK, "-mt1", "-d16m", inp, dir_out])
    check(rc == 1, f"output directory rejected (got {rc})")
    rc, _, se = run([WRAP_PACK, inp])
    check(rc == 2, f"one positional -> usage exit 2 (got {rc})")
    rc, _, se = run([WRAP_UNPACK, inp, inp, inp])
    check(rc == 2, f"too many positionals -> usage exit 2 (got {rc})")
    rc, _, se = run([WRAP_PACK, "-mt1", "-d16m", inp])
    check(rc == 2, f"pack missing output -> usage exit 2 (got {rc})")
    # malformed packed input
    bad_loz = os.path.join(d3, "bad.lolz")
    seal(b"not a lolz stream", bad_loz)
    rc, _, se = run([WRAP_UNPACK, bad_loz, os.path.join(d3, "bad.out")])
    check(rc == 1 and not os.path.exists(os.path.join(d3, "bad.out")),
          f"malformed stream fails cleanly exit 1, no output (got {rc})")


# --------------------------------------------------------------------------
# CLS.ini, CLS transfer detection, arc.ini simulation
# --------------------------------------------------------------------------

SHIPPED_INI = """\
[Srep]
Bufsize=24m
transfer_ReadBufSize=512k
transfer_WriteBufSize=512k
Memory=80%-512m
TempPath=.\\

[lolz]
Bufsize=512k
transfer_ReadBufSize=512k
transfer_WriteBufSize=512k
MaxThreadsUsage=75%
MaxMemoryUsage=75%
ldmfTempPath=.\\
ldmfMaxMemoryUsage=32m
ldmfDeleteTmp=0
"""


def test_cls_and_arc(work: str, oracle: bool):
    d = os.path.join(work, "cls_ini")
    os.makedirs(d, exist_ok=True)
    exedir = os.path.join(d, "app")
    os.makedirs(exedir, exist_ok=True)
    with open(os.path.join(exedir, "CLS.ini"), "w", encoding="utf-8") as f:
        f.write(SHIPPED_INI)
    exe_path = os.path.join(exedir, "cls-lolz_x64.exe")
    inp = os.path.join(d, "in.bin")
    shutil.copy2(os.path.join(FIXTURES, "text_64k.bin"), inp)
    loz = os.path.join(d, "in.lolz")
    rc, _, _ = run([WRAP_PACK, "-mt1", "-d16m", inp, loz])
    check(rc == 0, "prep pack for CLS.ini test")
    restored = os.path.join(d, "restored.bin")
    # use legacy_cli with --exe-path pointing to temp exe dir to prove ini discovery
    rc, so, se = run([sys.executable, "-I", LEGACY, "--mode", "unpack", "--print-json",
                      "--exe-path", exe_path, loz, restored])
    ok = rc == 0
    j = json.loads(so) if ok else {}
    v = j.get("cls_ini", {}).get("values", {}) if ok else {}
    check(ok and v.get("Bufsize") == 0x80000 and v.get("transfer_ReadBufsize") == 0x80000 and
          v.get("ldmfDeleteTmp") is False,
          f"CLS.ini next to --exe-path parsed (rc={rc}, values={v})")
    rc, so, se = run([sys.executable, "-I", LEGACY, "--mode", "unpack", "--exe-path", exe_path,
                      "-Bufsize=1m", "-transfer_WriteBufSize=256k",
                      "-MaxThreadsUsage=50%", "-ldmfTempPath=/tmp/x", "-ldmfDeleteTmp=1",
                      loz, restored])
    ok = rc == 0 and os.path.isfile(restored) and unseal(restored) == unseal(inp)
    js = json_translate(["--exe-path", exe_path, "-Bufsize=1m", "-transfer_WriteBufSize=256k",
                         "-MaxThreadsUsage=50%", "-ldmfTempPath=/tmp/x", "-ldmfDeleteTmp=1",
                         loz, restored], mode="unpack")
    vv = js["cls_ini"]["values"]
    check(vv["Bufsize"] == 1024 * 1024 and vv["transfer_WriteBufsize"] == 256 * 1024 and
          vv["ldmfDeleteTmp"] is True and vv["ldmfTempPath"].endswith(("\\", "/")),
          f"CLS CLI overrides applied (capital-S accepted): {vv}")
    check(ok, "unpack with CLS.ini overrides succeeds byte-exact")

    # unknown unpack options tolerated and absolute paths work
    restored2 = os.path.join(d, "restored2.bin")
    rc, _, se = run([WRAP_UNPACK, "-unknownopt", "-x", loz, restored2], cwd="/")
    # -x is length 2 short token only rejected by packer; unpack parser ignores unknown tokens
    # (see below; this invocation uses absolute loz path)
    rc_abs, _, se_abs = run([WRAP_UNPACK, os.path.abspath(loz), os.path.abspath(restored2)], cwd="/")
    check(rc_abs == 0 and unseal(restored2) == unseal(inp),
          "unpack absolute POSIX paths from cwd=/ works")

    # CLS mapping-mode invocation detection
    rc, so, se = run([sys.executable, "-I", LEGACY, "--mode", "unpack", "--print-json",
                      "d", "-", "-", "-idx=12"])
    ok = rc == 0
    j = json.loads(so) if ok else {}
    check(ok and j.get("mode") == "cls-transfer" and j.get("suffix") == "12" and
          j.get("direction") == "d" and j.get("base") == "cls-lolz",
          f"CLS transfer argv d - - -idx=12 recognised ({j})")
    rc, so, se = run([WRAP_UNPACK_X86, "e", "-", "-", "-idx=07"])
    check(rc != 0 and "CLS transfer" in se, f"CLS transfer file-mode invocation refused with clear error (rc={rc})")
    rc, so, se = run([WRAP_UNPACK_X86, "--print-command", "e", "-", "-", "-idx=07"])
    check(rc == 0 and "cls-lolz" in so and "idx=07" in so, f"CLS transfer --print-command ({so.strip()})")

    # arc.ini parsing and FreeArc-style simulated packcmd run
    arc_ini = os.path.join(d, "arc.ini")
    seal((
        "[External compressor:lolz]\n"
        "header = 0\n"
        "packcmd = lolz_x64.exe {options} $$arcdatafile$$.tmp $$arcpackedfile$$.tmp\n"
        "unpackcmd = cls-lolz_x64.exe $$arcpackedfile$$.tmp $$arcdatafile$$.tmp\n"
    ).encode(), arc_ini)
    parsed = lc.parse_arc_ini(arc_ini)
    entry = parsed.get("external compressor:lolz", {})
    check(entry.get("header") == "0" and "{options}" in entry.get("packcmd", ""),
          "arc.ini External compressor:lolz parsed")
    spec = "lolz:mtt0:mt3:d64m"
    opts = lc.expand_freearc_method_options(spec)
    check(opts == ["-mtt0", "-mt3", "-d64m"], f"-m={spec} expands to separate tokens {opts}")
    sim_in = os.path.join(d, "arcdata.tmp")
    sim_out = os.path.join(d, "arcpacked.tmp")
    shutil.copy2(os.path.join(FIXTURES, "mixed_64k.bin"), sim_in)
    tmpl = lc.arc_packcmd_context(entry, opts, sim_in, sim_out)
    check(tmpl[:3] == ["lolz_x64.exe", "-mtt0", "-mt3"] and tmpl[-2:] == [sim_in, sim_out],
          f"arc.ini packcmd expanded: {tmpl}")
    # substitute wrapper as the packer executable and run exactly as FreeArc would
    sim_cmd = [WRAP_PACK] + tmpl[1:]
    rc, so, se = run(sim_cmd)
    check(rc == 0 and os.path.isfile(sim_out), f"simulated FreeArc packcmd run rc={rc} {se.strip()[:120]}")
    if rc == 0:
        dest = os.path.join(d, "arc_restored.bin")
        rc2, _, _ = run([WRAP_UNPACK, sim_out, dest])
        check(rc2 == 0 and unseal(dest) == unseal(sim_in),
              "simulated FreeArc packcmd stream decodes byte-exact")
    up = lc.arc_unpackcmd_context(entry, [], sim_out, os.path.join(d, "unpack_out.bin"))
    check(up[:2] == ["cls-lolz_x64.exe", sim_out], f"arc.ini unpackcmd expanded: {up}")


# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------

def main() -> int:
    args = sys.argv[1:]
    no_oracle = "--no-oracle" in args
    keep = "--keep" in args
    work = tempfile.mkdtemp(prefix="loly-compat-test-")
    oracle = oracle_available() and not no_oracle
    print(f"work dir: {work}")
    print(f"oracle available: {oracle}")
    try:
        test_translation_matrix()
        test_file_mode(work, oracle)
        test_cls_and_arc(work, oracle)
        rc, so, se = run([sys.executable, "-I", MOCK, "--test"], timeout=180)
        check(rc == 0, f"cls_protocol_mock.py --test (rc={rc})")
        if rc != 0:
            print(so[-2000:])
            print(se[-2000:])
    finally:
        if not keep:
            shutil.rmtree(work, ignore_errors=True)
        else:
            print(f"kept work dir: {work}")
    print()
    print(f"{PASS} passed, {FAIL} failed")
    if FAIL:
        for f in FAILURES:
            print("  FAILED:", f)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
