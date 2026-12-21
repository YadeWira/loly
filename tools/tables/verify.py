#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Self-check for the lolz decoder table extraction (WP12).

Checks:
  1. Regenerates src/c/lolz_tables.{h,c} and tools/tables/manifest.json in a
     temporary directory and verifies byte-for-byte identity with the copies
     in the repository (determinism check).
  2. Verifies every manifest table entry against the reference decoder PE:
     source VA maps through PE sections, byte length, SHA-256 of the raw
     bytes, shape/type consistency, and alias windows.
  3. Verifies C declarations/definitions exist and the generated C compiles
     standalone with:
         gcc -std=c99 -Wall -Wextra -c src/c/lolz_tables.c -o <tmp>.o
     (also forbids warnings on stderr).
  4. Compiles and runs a small generated C program that checks sizeof every
     array (rows/cols and total bytes) and dumps the arrays; on a
     little-endian host the dump bytes are compared against the original PE
     bytes.
  5. Cross-checks the pre-existing WP5/WP6/WP7 artifacts when present under
     /mnt/IA_LAB/agentes/loly/work and reports flagged mismatches (these are
     informational: historical WP artifacts are not modified here).

Usage:
    python3 -I tools/tables/verify.py [--bin BINARY] [--cc GCC] [--quiet]
"""

import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile

EXPECTED_SHA256 = "d92f7c60256509f74e36d9b5aab041fe44999b1a3910d70aa83c9d01f062ea29"
DEFAULT_BIN = "/mnt/IA_LAB/agentes/loly/ref/unpack/cls-lolz_x64.exe"
WORK_ROOT = "/mnt/IA_LAB/agentes/loly/work"
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TOOL = os.path.join(ROOT, "tools", "tables", "extract_tables.py")
H_PATH = os.path.join(ROOT, "src", "c", "lolz_tables.h")
C_PATH = os.path.join(ROOT, "src", "c", "lolz_tables.c")
MANIFEST_PATH = os.path.join(ROOT, "tools", "tables", "manifest.json")


class Failure(Exception):
    pass


class PE(object):
    def __init__(self, data):
        self.data = data
        if data[:2] != b"MZ":
            raise Failure("binary is not a PE image")
        pe = struct.unpack_from("<I", data, 0x3C)[0]
        if data[pe:pe + 4] != b"PE\0\0":
            raise Failure("missing PE signature")
        nsec = struct.unpack_from("<H", data, pe + 6)[0]
        optsz = struct.unpack_from("<H", data, pe + 20)[0]
        self.base = struct.unpack_from("<Q", data, pe + 24 + 24)[0]
        self.sections = []
        sh = pe + 24 + optsz
        for i in range(nsec):
            o = sh + i * 40
            name = data[o:o + 8].rstrip(b"\0").decode("latin-1")
            vs, va, rs, ro = struct.unpack_from("<IIII", data, o + 8)
            self.sections.append((name, va, vs, rs, ro))

    def read(self, va, length):
        rva = va - self.base
        for name, sva, vs, rs, ro in self.sections:
            if sva <= rva and rva + length <= sva + max(vs, rs):
                off = rva - sva
                if off + length > rs:
                    raise Failure("VA 0x%x+%d outside raw data of %s"
                                  % (va, length, name))
                return self.data[ro + off:ro + off + length]
        raise Failure("VA 0x%x+%d not in any section" % (va, length))


def run(cmd, cwd=None):
    p = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE)
    out, err = p.communicate()
    return p.returncode, out.decode("utf-8", "replace"), err.decode("utf-8", "replace")


def parse_args(argv):
    bin_path = None
    cc = "gcc"
    quiet = False
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("-h", "--help"):
            sys.stdout.write(__doc__)
            raise SystemExit(0)
        if a == "--bin":
            i += 1
            if i >= len(argv):
                raise Failure("--bin needs a path")
            bin_path = argv[i]
        elif a == "--cc":
            i += 1
            if i >= len(argv):
                raise Failure("--cc needs a compiler")
            cc = argv[i]
        elif a == "--quiet":
            quiet = True
        elif not a.startswith("-") and bin_path is None:
            bin_path = a
        else:
            raise Failure("unknown argument %s" % a)
        i += 1
    if bin_path is None:
        for var in ("LOLZ_REF_BIN", "LOLZ_BIN", "LOLZ_DECODER_BIN"):
            v = os.environ.get(var)
            if v:
                bin_path = v
                break
        if bin_path is None:
            ref = os.environ.get("LOLY_REF")
            if ref:
                cand = os.path.join(ref, "unpack", "cls-lolz_x64.exe")
                if os.path.isfile(cand):
                    bin_path = cand
        if bin_path is None:
            bin_path = DEFAULT_BIN
    return bin_path, cc, quiet


def main(argv):
    bin_path, cc, quiet = parse_args(argv)
    results = []

    def ok(msg):
        results.append(("OK", msg))
        if not quiet:
            sys.stdout.write("verify: OK    %s\n" % msg)

    def info(msg):
        results.append(("INFO", msg))
        if not quiet:
            sys.stdout.write("verify: INFO  %s\n" % msg)

    def flag(msg):
        results.append(("FLAG", msg))
        if not quiet:
            sys.stdout.write("verify: FLAG  %s\n" % msg)

    if not os.path.isfile(bin_path):
        raise Failure("reference decoder binary not found: %s" % bin_path)
    with open(bin_path, "rb") as f:
        data = f.read()
    bsha = hashlib.sha256(data).hexdigest()
    if bsha != EXPECTED_SHA256:
        raise Failure("unexpected decoder binary SHA-256 %s (expected %s)"
                      % (bsha, EXPECTED_SHA256))
    pe = PE(data)
    ok("reference binary cls-lolz_x64.exe sha256=%s size=%d"
       % (bsha, len(data)))

    for p in (TOOL, H_PATH, C_PATH, MANIFEST_PATH):
        if not os.path.isfile(p):
            raise Failure("missing generated/required file: %s" % p)

    tmp = tempfile.mkdtemp(prefix="loly_tables_verify_", dir="/tmp")
    try:
        # 1. Regenerate deterministically.
        gen_dir = os.path.join(tmp, "gen")
        gen_manifest = os.path.join(tmp, "manifest.json")
        rc, out, err = run([sys.executable, "-I", TOOL, "--bin", bin_path,
                            "--out-dir", gen_dir, "--manifest", gen_manifest,
                            "--quiet"])
        if rc != 0:
            raise Failure("extract_tables.py failed: %s" % (err or out))
        pairs = [
            (os.path.join(gen_dir, "lolz_tables.h"), H_PATH),
            (os.path.join(gen_dir, "lolz_tables.c"), C_PATH),
            (gen_manifest, MANIFEST_PATH),
        ]
        for a, b in pairs:
            with open(a, "rb") as fa:
                ab = fa.read()
            with open(b, "rb") as fb:
                bb = fb.read()
            if ab != bb:
                raise Failure("regeneration differs: %s vs %s"
                              % (os.path.basename(b), b))
            ok("deterministic regeneration: %s (%d bytes, sha256 %s)"
               % (os.path.relpath(b, ROOT), len(bb),
                  hashlib.sha256(bb).hexdigest()[:16]))

        # 2. Manifest verification against PE bytes.
        with open(MANIFEST_PATH, "r", encoding="utf-8") as f:
            manifest = json.load(f)
        if manifest.get("schema") != "loly-tables-manifest/1":
            raise Failure("unexpected manifest schema")
        if manifest.get("source_binary", {}).get("sha256") != bsha:
            raise Failure("manifest binary sha256 mismatch")
        tables = manifest.get("tables", [])
        if manifest.get("table_count") != len(tables):
            raise Failure("manifest table_count mismatch")
        if not tables:
            raise Failure("manifest has no tables")

        raw_by_symbol = {}
        total_bytes = 0
        for ent in tables:
            for key in ("id", "c_symbol", "c_type", "source_va",
                        "length_bytes", "sha256", "shape", "element_type",
                        "doc_ref", "role"):
                if key not in ent:
                    raise Failure("manifest entry missing %s: %r" % (key, ent))
            va = int(ent["source_va"], 16)
            n = ent["length_bytes"]
            raw = pe.read(va, n)
            if hashlib.sha256(raw).hexdigest() != ent["sha256"]:
                raise Failure("sha256 mismatch for %s at %s"
                              % (ent["c_symbol"], ent["source_va"]))
            esize = {"uint8_t": 1, "uint16_t": 2, "uint32_t": 4,
                     "uint64_t": 8}[ent["element_type"]]
            count = 1
            for d in ent["shape"]:
                count *= d
            if count * esize != n:
                raise Failure("shape/length mismatch for %s"
                              % ent["c_symbol"])
            expected_ctype = ("const %s%s"
                              % (ent["element_type"],
                                 "".join("[%d]" % d for d in ent["shape"])))
            if ent["c_type"] != expected_ctype:
                raise Failure("c_type mismatch for %s: %s != %s"
                              % (ent["c_symbol"], ent["c_type"], expected_ctype))
            raw_by_symbol[ent["c_symbol"]] = raw
            total_bytes += n
            for al in ent.get("aliases", []):
                ava = int(al["source_va"], 16)
                an = al["length_bytes"]
                araw = pe.read(ava, an)
                if hashlib.sha256(araw).hexdigest() != al["sha256"]:
                    raise Failure("alias sha256 mismatch for %s @%s"
                                  % (ent["c_symbol"], al["source_va"]))
                off = al.get("element_offset", 0) * esize
                if off + an > n or raw[off:off + an] != araw:
                    raise Failure("alias window mismatch for %s @%s"
                                  % (ent["c_symbol"], al["source_va"]))
        ok("manifest: %d tables, %d source bytes, all SHA-256/lengths/aliases match"
           % (len(tables), total_bytes))

        # 3. Header/C declaration and definition checks.
        with open(H_PATH, "r", encoding="utf-8") as f:
            h_text = f.read()
        with open(C_PATH, "r", encoding="utf-8") as f:
            c_text = f.read()
        for ent in tables:
            sym = ent["c_symbol"]
            dims = "".join("[%d]" % d for d in ent["shape"])
            decl = "extern const %s %s%s;" % (ent["element_type"], sym, dims)
            if decl not in h_text:
                raise Failure("header declaration missing: %s" % decl)
            defpat = "const %s %s%s =" % (ent["element_type"], sym, dims)
            if defpat not in c_text:
                raise Failure("C definition missing: %s" % defpat)
        ok("C header/source contain declarations+definitions for all %d symbols"
           % len(tables))

        # 4. Standalone compile (exact requested flags).
        obj = os.path.join(tmp, "lolz_tables.o")
        cmd = [cc, "-std=c99", "-Wall", "-Wextra", "-c", C_PATH, "-o", obj]
        rc, out, err = run(cmd)
        if rc != 0:
            raise Failure("gcc standalone compile failed (rc=%d): %s"
                          % (rc, err))
        if err.strip():
            raise Failure("gcc emitted warnings on standalone compile: %s"
                          % err)
        ok("standalone compile: %s -std=c99 -Wall -Wextra -c src/c/lolz_tables.c "
           "-o /tmp/... => rc=0, 0 warnings (%d byte object)"
           % (cc, os.path.getsize(obj)))

        # 5. Compile/run generated C check: sizes + byte-for-byte data dump.
        check_c = os.path.join(tmp, "check_tables.c")
        dump_path = os.path.join(tmp, "dump.bin")
        lines = [
            '#include <stdio.h>',
            '#include "lolz_tables.h"',
            'int main(int argc, char **argv) {',
            '    FILE *out;',
            '    int bad = 0;',
            '    if (argc != 2) return 2;',
            '    out = fopen(argv[1], "wb");',
            '    if (!out) return 3;',
        ]
        for ent in tables:
            sym = ent["c_symbol"]
            shape = ent["shape"]
            esize = {"uint8_t": 1, "uint16_t": 2, "uint32_t": 4,
                     "uint64_t": 8}[ent["element_type"]]
            lines.append('    if (sizeof(%s) != %d) { fprintf(stderr, "sizeof %s: %%zu != %d\\n", sizeof(%s)); bad = 1; }'
                         % (sym, ent["length_bytes"], sym,
                            ent["length_bytes"], sym))
            if len(shape) == 2:
                rowbytes = shape[1] * esize
                lines.append('    if (sizeof(%s[0]) != %d) { fprintf(stderr, "row sizeof %s: %%zu != %d\\n", sizeof(%s[0])); bad = 1; }'
                             % (sym, rowbytes, sym, rowbytes, sym))
            lines.append('    if (fwrite(%s, 1, sizeof(%s), out) != sizeof(%s)) bad = 1;'
                         % (sym, sym, sym))
        lines += [
            '    if (fclose(out) != 0) bad = 1;',
            '    return bad ? 1 : 0;',
            '}',
            '',
        ]
        with open(check_c, "w") as f:
            f.write("\n".join(lines))
        check_bin = os.path.join(tmp, "check_tables")
        rc, out, err = run([cc, "-std=c99", "-Wall", "-Wextra", "-I",
                            os.path.join(ROOT, "src", "c"), check_c, obj,
                            "-o", check_bin])
        if rc != 0:
            raise Failure("check test compile failed: %s" % err)
        if err.strip():
            raise Failure("check test compile warnings: %s" % err)
        rc, out, err = run([check_bin, dump_path])
        if rc != 0:
            raise Failure("C sizeof check failed: %s" % err)
        ok("C array sizeof checks passed for all %d tables (generated test program)"
           % len(tables))
        if sys.byteorder != "little":
            info("host is big-endian; skipping raw byte comparison of C dump")
        else:
            with open(dump_path, "rb") as f:
                dumped = f.read()
            expected = b"".join(raw_by_symbol[e["c_symbol"]] for e in tables)
            if dumped != expected:
                raise Failure("C array bytes differ from source PE bytes")
            off = 0
            for ent in tables:
                n = ent["length_bytes"]
                if hashlib.sha256(dumped[off:off + n]).hexdigest() != ent["sha256"]:
                    raise Failure("C dump checksum mismatch for %s"
                                  % ent["c_symbol"])
                off += n
            ok("C array memory dump matches original PE bytes byte-for-byte "
               "(%d bytes)" % len(dumped))

        # 6. Informational cross-check against pre-existing Wave-2 artifacts.
        flags = cross_check_artifacts(pe, tables, raw_by_symbol, flag, info, ok)
        if flags:
            info("historical artifact cross-check reported %d flagged item(s) "
                 "(see tools/tables/README.md / manifest cross_checks)" % flags)
        else:
            ok("historical artifact cross-check clean or artifacts absent")

        if not quiet:
            sys.stdout.write("verify: RESULT PASS (%d checks)\n" % len(results))
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def cross_check_artifacts(pe, tables, raw_by_symbol, flag, info, ok):
    """Compare pre-existing WP5/WP6/WP7 dumps with the binary; informational."""
    if not os.path.isdir(WORK_ROOT):
        info("work artifacts directory absent: %s" % WORK_ROOT)
        return 0
    flags = 0
    wp5 = os.path.join(WORK_ROOT, "wp5")
    wp5_t = os.path.join(wp5, "tables")
    if os.path.isdir(wp5_t):
        raw_checks = [
            ("raw_targets_all_10e0.bin", 0x1400010E0),
            ("raw_templates_10a0.bin", 0x1400010A0),
            ("raw_freq_price_5e60.bin", 0x140005E60),
            ("raw_ctx_class_5b40.bin", 0x140005B40),
            ("raw_header_tables_a690.bin", 0x14000A690),
        ]
        matched = 0
        for fn, va in raw_checks:
            p = os.path.join(wp5_t, fn)
            if not os.path.isfile(p):
                continue
            with open(p, "rb") as f:
                b = f.read()
            try:
                ref = pe.read(va, len(b))
            except Failure:
                ref = None
            if ref is not None and b == ref:
                matched += 1
            else:
                flag("wp5/tables/%s does not match binary @0x%x" % (fn, va))
                flags += 1
        if matched:
            ok("wp5 raw dumps match binary (%d checked)" % matched)
        tj = os.path.join(wp5_t, "tables.json")
        if os.path.isfile(tj):
            try:
                with open(tj, "r", encoding="utf-8") as f:
                    tjson = json.load(f)
                for key in ("TREE_LEN_A6F7", "TREE_LEN_A707", "TREE_LEN_A717"):
                    if key in tjson:
                        flag("wp5 tables.json %s is a spurious 16-byte slice "
                             "inside the 0xa6d7..0xa72d tables (not a separate "
                             "decoder table)" % key)
                        flags += 1
                if "TREE_LEN_A6E7" in tjson:
                    vals = tjson["TREE_LEN_A6E7"].get("data",
                                                       tjson["TREE_LEN_A6E7"].get("values"))
                    if isinstance(vals, list) and len(vals) != 31:
                        flag("wp5 tables.json TREE_LEN_A6E7 stores %d bytes; "
                             "actual 0xa6e7 table is 31 bytes"
                             % len(vals))
                        flags += 1
            except Exception as e:
                flag("wp5 tables.json unreadable: %s" % e)
                flags += 1
    wp6 = os.path.join(WORK_ROOT, "wp6")
    ct_human = os.path.join(wp6, "codetables_human.txt")
    if os.path.isfile(ct_human):
        with open(ct_human, "r", encoding="utf-8", errors="replace") as f:
            txt = f.read()
        slot_counts = {}
        for name in ("a6d7", "a6e7", "a706", "a716", "a71e"):
            m = re.search(r"^%s\b.*?slots\s+(\d+)" % name, txt, re.M)
            if m:
                slot_counts[name] = int(m.group(1))
        expected = {"a6d7": 16, "a6e7": 31, "a706": 16, "a716": 15,
                    "a71e": 16}
        if slot_counts:
            bad = [(k, v, expected[k]) for k, v in slot_counts.items()
                   if v != expected[k]]
            if bad:
                flag("wp6 codetables_human.txt slot counts differ: %r" % (bad,))
                flags += 1
            else:
                ok("wp6 codetables_human.txt slot counts match extraction "
                   "(a6d7=16 a6e7=31 a706=16 a716=15 a71e=16)")
    wp7_t = os.path.join(WORK_ROOT, "wp7", "tables")
    if os.path.isdir(wp7_t):
        known = {
            "dec_price_5e60.bin": 0x140005E60,
            "dec_chunk_targets_2980.bin": 0x140002980,
            "dec_ctxrows_5b40.bin": 0x140005B40,
            "dec_modelstate_5ac0.bin": 0x140005AC0,
            "dec_mask_5a98.bin": 0x140005A98,
            "dec_size_mult_a510.bin": 0x14000A510,
            "dec_chunk_init_2940.bin": 0x140002940,
            "dec_chunk_tables_a6a7.bin": 0x14000A6A7,
            "dec_target_1f00.bin": 0x140001F00,
            "dec_target_1c00.bin": 0x140001C00,
            "dec_target_1aa0.bin": 0x140001AA0,
            "dec_target_1260.bin": 0x140001260,
            "dec_target_2140.bin": 0x140002140,
            "dec_target_10e0.bin": 0x1400010E0,
            "dec_ptr_2b80.bin": 0x140002B80,
            "dec_ptr_2d80.bin": 0x140002D80,
            "dec_ptr_2e10.bin": 0x140002E10,
            "dec_ctx_a270.bin": 0x14000A270,
            "dec_bin4000_a4c0.bin": 0x14000A4C0,
            "dec_floatconst_a200.bin": 0x14000A200,
            "dec_simdconst_a3c0.bin": 0x14000A3C0,
            "dec_model_tables_10e0_3000.bin": 0x1400010E0,
        }
        matched = 0
        for fn, va in known.items():
            p = os.path.join(wp7_t, fn)
            if not os.path.isfile(p):
                continue
            with open(p, "rb") as f:
                b = f.read()
            try:
                ref = pe.read(va, len(b))
            except Failure:
                ref = None
            if ref is not None and b == ref:
                matched += 1
            else:
                flag("wp7/tables/%s bytes differ from binary @0x%x"
                     % (fn, va))
                flags += 1
        if matched:
            ok("wp7 table dumps byte-identical to binary prefixes (%d checked)"
               % matched)

        # Semantic label/size flags established during the WP12 cross-check.
        label_flags = [
            ("dec_floatconst_a200.bin",
             "misnamed: 0x14000a200 is inside the 8th 64-byte 0/1 predictor "
             "bit-pattern table (0xa1e0..0xa25f), not float constants"),
            ("dec_target_1aa0.bin",
             "over-length 512 B: actual 9x16 u16 target table is 288 B at "
             "0x140001aa0 (tail overlaps template 0x1bc0)"),
        ]
        for fn, why in label_flags:
            if os.path.isfile(os.path.join(wp7_t, fn)):
                flag("wp7/tables/%s: %s" % (fn, why))
                flags += 1
        for fn, why in [
            ("dec_target_10e0.bin", "composite 1024 B dump spanning multiple tables"),
            ("dec_simdconst_a3c0.bin", "352 B extends to 0xa51f past the constant area 0xa3c0..0xa510"),
            ("dec_ptr_2e10.bin", "starts at 0x140002e10 (16-byte pad); real table is at 0x140002e20"),
            ("dec_ptr_2d80_2e20.bin", "576 B composite of pointer tables and templates"),
            ("dec_ctx_a270.bin", "64 B spans three 16-byte transition tables a270/a280/a290"),
            ("dec_chunk_tables_a6a7.bin", "128 B spans a6a7..a727 across several tables"),
            ("dec_chunk_header_tables_a260_anext.bin",
             "1376 B @0x14000a260 does not match one contiguous binary range (hand-assembled)"),
        ]:
            if os.path.isfile(os.path.join(wp7_t, fn)):
                flag("wp7/tables/%s: %s" % (fn, why))
                flags += 1
        mf = os.path.join(wp7_t, "manifest.json")
        if os.path.isfile(mf):
            try:
                with open(mf, "r", encoding="utf-8") as f:
                    m = json.load(f)
                if "float constants" in str(m.get("decoder", {}).get("0x14000a200", "")):
                    flag("wp7 manifest.json labels 0x14000a200 as float constants; "
                         "it is 0/1 bit-pattern table data")
                    flags += 1
                if "0x140001940" in m.get("decoder", {}):
                    flag("wp7 manifest.json lists 0x140001940 as a table; it is "
                         "not a table start (0x1aa0/0x1c00/0x1f00 are)")
                    flags += 1
            except Exception:
                pass
    return flags


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Failure as e:
        sys.stderr.write("verify: FAIL  %s\n" % e)
        sys.exit(1)
