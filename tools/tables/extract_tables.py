#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Deterministically extract lolz v22c4b decoder static tables from the
reference decoder PE (cls-lolz_x64.exe) and emit C source/header + manifest.

Usage:
    python3 -I tools/tables/extract_tables.py [BINARY] [--bin BINARY]
                                             [--out-dir DIR]
                                             [--manifest PATH] [--quiet]

Binary resolution order: positional argument, --bin, $LOLZ_REF_BIN (or
$LOLZ_BIN / $LOLZ_DECODER_BIN), $LOLY_REF/unpack/cls-lolz_x64.exe, then the
default reference path /mnt/IA_LAB/agentes/loly/ref/unpack/cls-lolz_x64.exe.
The binary is never copied into the repository and is never modified.

Outputs (deterministic, byte-for-byte stable for the same binary):
    <out-dir>/lolz_tables.h   (default: src/c/lolz_tables.h)
    <out-dir>/lolz_tables.c   (default: src/c/lolz_tables.c)
    manifest.json             (default: tools/tables/manifest.json)

All multi-byte tables are emitted as numeric arrays whose values equal the
little-endian interpretation of the original PE bytes.  The original image is
x86-64 (little-endian); comments record source VA, extraction length, SHA-256
of the exact source bytes, units and role.
"""

import hashlib
import json
import os
import struct
import sys

# Reference decoder binary identity (seeded by docs/PROJECT.md).
EXPECTED_SHA256 = "d92f7c60256509f74e36d9b5aab041fe44999b1a3910d70aa83c9d01f062ea29"
EXPECTED_SIZE = 343040
DEFAULT_BIN = "/mnt/IA_LAB/agentes/loly/ref/unpack/cls-lolz_x64.exe"
IMAGE_BASE = 0x140000000


def resolve_default_bin():
    for var in ("LOLZ_REF_BIN", "LOLZ_BIN", "LOLZ_DECODER_BIN"):
        v = os.environ.get(var)
        if v:
            return v
    ref = os.environ.get("LOLY_REF")
    if ref:
        cand = os.path.join(ref, "unpack", "cls-lolz_x64.exe")
        if os.path.isfile(cand):
            return cand
    return DEFAULT_BIN


def die(msg):
    sys.stderr.write("extract_tables: error: %s\n" % msg)
    raise SystemExit(1)


class PEImage(object):
    """Minimal PE32+ parser with programmatic VA -> file-offset mapping."""

    def __init__(self, data):
        self.data = data
        if len(data) < 0x40 or data[:2] != b"MZ":
            die("not a PE image (missing MZ header)")
        pe = struct.unpack_from("<I", data, 0x3C)[0]
        if data[pe:pe + 4] != b"PE\0\0":
            die("not a PE image (missing PE signature)")
        machine, nsec = struct.unpack_from("<HH", data, pe + 4)
        opt_size = struct.unpack_from("<H", data, pe + 20)[0]
        opt = pe + 24
        magic = struct.unpack_from("<H", data, opt)[0]
        if magic != 0x20B:
            die("expected PE32+ image, optional-header magic is 0x%04x" % magic)
        self.machine = machine
        self.image_base = struct.unpack_from("<Q", data, opt + 24)[0]
        if self.image_base != IMAGE_BASE:
            die("unexpected image base 0x%x (expected 0x%x)"
                % (self.image_base, IMAGE_BASE))
        self.sections = []
        sh = opt + opt_size
        for i in range(nsec):
            o = sh + i * 40
            name = data[o:o + 8].rstrip(b"\0").decode("latin-1")
            vsize, vaddr, rsize, rptr = struct.unpack_from("<IIII", data, o + 8)
            self.sections.append({
                "name": name,
                "vaddr": vaddr,
                "vsize": vsize,
                "raw_ptr": rptr,
                "raw_size": rsize,
            })

    def section_for_va(self, va, length):
        rva = va - self.image_base
        end = rva + length
        for s in self.sections:
            lo = s["vaddr"]
            hi = lo + max(s["vsize"], s["raw_size"])
            if rva >= lo and end <= hi:
                off = rva - lo
                if off + length > s["raw_size"]:
                    die("VA 0x%x (+%d) is in section %s but outside raw data"
                        % (va, length, s["name"]))
                return s, s["raw_ptr"] + off
        die("VA 0x%x (+%d) is not contained in any PE section" % (va, length))

    def read_va(self, va, length):
        _, off = self.section_for_va(va, length)
        return self.data[off:off + length]


# ---------------------------------------------------------------------------
# Table catalogue.
#
# Each entry:
#   symbol     : C identifier (lower case, role + source VA suffix)
#   va         : source virtual address in cls-lolz_x64.exe
#   ctype      : (element C type, shape tuple); byte length is computed
#   role       : short description (what the decoder does with it)
#   doc_ref    : documentation reference
#   kind       : category for grouping
#   unit       : semantic unit / endianness note
#   notes      : optional extra notes
#   aliases    : optional list of (va, length, symbol, element_offset, note)
#   check      : optional structural verification tag
# ---------------------------------------------------------------------------

def T(symbol, va, ctype, shape, role, doc_ref, kind, unit, notes=None,
      aliases=None, check=None):
    return {
        "symbol": symbol,
        "va": va,
        "ctype": ctype,
        "shape": shape,
        "role": role,
        "doc_ref": doc_ref,
        "kind": kind,
        "unit": unit,
        "notes": notes or "",
        "aliases": aliases or [],
        "check": check,
    }


TYPE_SIZES = {"uint8_t": 1, "uint16_t": 2, "uint32_t": 4, "uint64_t": 8}


def table_len(t):
    n = 1
    for d in t["shape"]:
        n *= d
    return n * TYPE_SIZES[t["ctype"]]


DOC_LZ = "docs/re/lz-core.md"
DOC_ENT = "docs/re/entropy.md"
DOC_DET = "docs/re/detect-models.md"
DOC_LDMF = "docs/re/ldmf-blocks.md"


TABLES = [
    # ---- header / context / state maps -------------------------------
    T("lolz_rep_class_a690", 0x14000A690, "uint8_t", (7,),
      "Rep-class index table for match classes k=4..10 (a690[10]=0 override; "
      "see 0xa697 for classes 11..15).",
      DOC_LZ + " §5.2, §6.1", "context", "bytes (one per match class k=4..10)",
      check="rep_class"),
    T("lolz_rep_select_a697", 0x14000A697, "uint8_t", (16,),
      "Rep/symbol selector table for match class ids 0..15.",
      DOC_LZ + " §5.2, §6.1", "context", "bytes (0..15)"),
    T("lolz_type_map_low_a6a7", 0x14000A6A7, "uint8_t", (16,),
      "Chunk-header primary alphabet symbol s1 (0..14) -> chunk type; "
      "index 15 is the escape marker (0x00) and selects the escape map.",
      DOC_LZ + " §6.2; " + DOC_DET + " §1.3", "header_map",
      "bytes (chunk type ids; 0x3e raw pseudo-type, 0x3f end/raw)",
      check="type_map_low"),
    T("lolz_type_map_esc_a6b7", 0x14000A6B7, "uint8_t", (16,),
      "Chunk-header escape alphabet symbol s2 (when s1==15) -> chunk type "
      "(0x10..0x13, 0x20..0x24).",
      DOC_LZ + " §6.2; " + DOC_DET + " §1.3", "header_map",
      "bytes (chunk type ids)", check="type_map_esc"),
    T("lolz_type_has_c_a6c7", 0x14000A6C7, "uint8_t", (16,),
      "Per-type flag (types 0..15): non-zero means the third header value C "
      "is present/decoded (types 1..11).",
      DOC_LZ + " §6.2; " + DOC_DET + " §1.3", "header_map",
      "bool bytes per chunk type 0..15", check="type_has_c",
      notes="The 64-byte sequence printed under 0xa6c7 in lz-core §6.2 "
            "concatenates this 16-byte table with the 0xa6d7/0xa6e7 bytes; "
            "the decoder indexes only 0..15 (type<0x10 guard)."),
    T("lolz_chunk_mult_a510", 0x14000A510, "uint32_t", (4,),
      "Chunk size multipliers used with the width hint (state+0xc50) for "
      "chunk types 5..7: {2,4,4,4}.",
      DOC_LZ + " §6.2; " + DOC_DET + " §1.5", "header_map",
      "uint32 little-endian multipliers", check="chunk_mult"),
    T("lolz_chunk_mask_5a98", 0x140005A98, "uint8_t", (37,),
      "Chunk type 0..0x24 -> position-context bit mask (state+0xc39); "
      "types >= 0x25 leave the previous mask unchanged.",
      DOC_DET + " §2.1; " + DOC_LZ + " §6.1", "context",
      "bytes (bit masks 0..15)", check="chunk_mask"),
    T("lolz_ctx_state_5ac0", 0x140005AC0, "uint8_t", (100,),
      "Context class byte 0..99 -> special-model state 0..13; 0x63 (99) is "
      "the 'no special model' sentinel.",
      DOC_DET + " §2.2; " + DOC_LZ + " §6.1", "context",
      "bytes (state id or 0x63 sentinel)", check="ctx_state",
      notes="Entries 0x49..0x63 are 0 in the raw dump; decoder rows only use "
            "0..0x48."),
    T("lolz_ctx_rows_5b40", 0x140005B40, "uint8_t", (37, 16),
      "Chunk type (clamped to 0x24) -> 16-byte context-class row; indexed by "
      "output phase (pos-chunk_start)&mask.",
      DOC_DET + " §2.2; " + DOC_LZ + " §6.1", "context",
      "bytes [37 chunk types][16 phases] (context class ids)", check="ctx_rows"),

    # ---- token state transition tables (0xa260..0xa2bf) ---------------
    T("lolz_state_literal_a260", 0x14000A260, "uint8_t", (16,),
      "Model-state transition after LITERAL token (state+0x60 slot update).",
      DOC_LZ + " §4.6, §6.1; " + DOC_DET + " §2.3", "state",
      "bytes (next slot 0..15)", notes="Table is 16 bytes, not 64: the 64-byte "
      "dump in some notes includes the following state tables."),
    T("lolz_state_match_123_11_a270", 0x14000A270, "uint8_t", (16,),
      "Model-state transition after match classes 1/2/3/11 (0x0a x10, "
      "0x0d x5, 0x0a).",
      DOC_LZ + " §4.6, §6.1", "state", "bytes (next slot 0..15)"),
    T("lolz_state_match_other_a280", 0x14000A280, "uint8_t", (16,),
      "Model-state transition after match classes 4..10 and 12..15 "
      "(0x0b x10, 0x0e x5, 0x0b).",
      DOC_LZ + " §4.6, §6.1", "state", "bytes (next slot 0..15)"),
    T("lolz_state_rep0_a290", 0x14000A290, "uint8_t", (16,),
      "Model-state transition after short rep0 (0x0c x10, 0x0e x5, 0x0c).",
      DOC_LZ + " §4.6, §6.1", "state", "bytes (next slot 0..15)"),
    T("lolz_state_data_a2a0", 0x14000A2A0, "uint8_t", (16,),
      "Model-state transition after data-symbol token (all 0x0f).",
      DOC_LZ + " §4.6, §6.1; " + DOC_DET + " §2.3", "state",
      "bytes (next slot 0..15)"),
    T("lolz_state_ldmf_a2b0", 0x14000A2B0, "uint8_t", (16,),
      "Model-state transition after match/LDMF branch (all 0x0d).",
      DOC_LZ + " §4.6, §6.1", "state", "bytes (next slot 0..15)"),

    T("lolz_rolz_slots_a2c0", 0x14000A2C0, "uint8_t", (256,),
      "rolz (class 11) distance-index code, one byte per header rd value: "
      "bits 0..4 = codes with the first width, bits 5..7 = widest code - 8. "
      "Read as byte (ring size >> 11) at 0x14000a2bf.",
      DOC_LZ + " §5.7", "code_table",
      "bytes, indexed by header rd (ring = (rd+1)*0x800 entries)"),

    # ---- code-length / distance / ldmf map byte tables ----------------
    T("lolz_code_len_a6d7", 0x14000A6D7, "uint8_t", (16,),
      "Bit lengths for the 16-slot chunk A/value length code table "
      "(state+0xbc0 builder); cumulative base sum 0x1058 (builder stops at "
      ">=0x1000).",
      DOC_LZ + " §6.2; " + DOC_ENT + " §2.2", "code_table",
      "bytes: bitlen per slot (2^bitlen = slot range); no terminator",
      check="code_len",
      notes="Raw length is 16 bytes; 0xa6f7/0xa707/0xa717 listed as separate "
            "tables in WP5 are offsets inside the following tables."),
    T("lolz_code_dist_a6e7", 0x14000A6E7, "uint8_t", (31,),
      "Bit lengths for the 31-slot distance code table (state+0xbe0 builder); "
      "cumulative base sum 0x80000100 (builder threshold 0x7fffffe0).",
      DOC_LZ + " §6.2; " + DOC_ENT + " §2.2", "code_table",
      "bytes: bitlen per slot; 31 slots, no terminator", check="code_dist"),
    T("lolz_code_residual_a706", 0x14000A706, "uint8_t", (16,),
      "Bit lengths for the 16-slot residual value/bitlen code table "
      "(state+0xc00 builder); cumulative base sum 0x101 (threshold 0x100).",
      DOC_LZ + " §6.2; " + DOC_ENT + " §2.2; " + DOC_DET + " §3.7",
      "code_table", "bytes: bitlen per slot; 16 slots, no terminator",
      check="code_residual"),
    T("lolz_ldmf_map_a_a716", 0x14000A716, "uint8_t", (15,),
      "LDMF MAP_A code table for FUN_14002eab0: bit length per slot, 15 "
      "slots, cumulative range 0x14c (builder limit 0x118).",
      DOC_LDMF + " §2.3, §2.7", "ldmf", "bytes: bitlen per slot (15 slots)",
      check="ldmf_map_a",
      notes="Overlaps the first 7 bytes of lolz_ldmf_map_b_a71e (a71e = a716+8)."),
    T("lolz_ldmf_map_b_a71e", 0x14000A71E, "uint8_t", (16,),
      "LDMF MAP_B code table for FUN_14002e630: bit length per slot, 16 "
      "slots, cumulative range 0x10040.",
      DOC_LDMF + " §2.3, §2.7", "ldmf", "bytes: bitlen per slot (16 slots)",
      check="ldmf_map_b",
      notes="Overlaps the last 7 bytes of lolz_ldmf_map_a_a716."),
    T("lolz_ldmf_state_a72e", 0x14000A72E, "uint8_t", (24,),
      "LDMF descriptor model-state transition table (3x8): offsets 0/8/16 "
      "for regular/run/copy-B entry kinds; stored at state+0x8f8.",
      DOC_LDMF + " §2.4", "ldmf", "bytes (next state index 0..7 per 8-byte row)",
      check="ldmf_state"),

    # ---- price lookup table -------------------------------------------
    T("lolz_price_table_5e60", 0x140005E60, "uint16_t", (8192,),
      "Price/cost lookup table indexed by (frequency delta >> 2) "
      "(u16 at 0x140005e60 + 2*index); used by DXT/raw predictor cost "
      "comparison routines.",
      DOC_ENT + " §3.5; " + DOC_DET + " §1.4", "cost",
      "uint16 little-endian values; index 0..8191 (freq>>2)", check="price"),

    # ---- decoded switch jump tables (16-bit relative offsets) ---------
    T("lolz_jump_cm1_dispatch_a880", 0x14000A880, "uint16_t", (9,),
      "Switch jump table (9 u16 offsets) for special-model dispatch in the "
      "cm=1 main decoder 0x140029700 at 0x14002a077; target = "
      "0x14002a08a + offset.",
      DOC_DET + " §2.3 (special-model switch)", "jump_table",
      "uint16 little-endian offsets relative to 0x14002a08a", check="jump9"),
    T("lolz_jump_cm1_match_a894", 0x14000A894, "uint16_t", (12,),
      "Switch jump table (12 u16 offsets) for match-class dispatch in "
      "0x140035820 at 0x140035ab7; target = 0x140035aca + offset.",
      DOC_LZ + " §5.2 (match class table)", "jump_table",
      "uint16 little-endian offsets relative to 0x140035aca", check="jump12"),
    T("lolz_jump_cm0_dispatch_a8ac", 0x14000A8AC, "uint16_t", (9,),
      "Switch jump table (9 u16 offsets) for special-model dispatch in the "
      "cm=0 main decoder 0x140037790 at 0x1400380be; target = "
      "0x1400380d1 + offset.",
      DOC_DET + " §2.3 (special-model switch)", "jump_table",
      "uint16 little-endian offsets relative to 0x1400380d1", check="jump9"),
    T("lolz_jump_cm0_match_a8c0", 0x14000A8C0, "uint16_t", (12,),
      "Switch jump table (12 u16 offsets) for match-class dispatch in the "
      "cm=0 helper 0x140039ae0 at 0x140039c0a; target = 0x140039c1d + offset.",
      DOC_LZ + " §5.2, §8 (cm=0 duplicate)", "jump_table",
      "uint16 little-endian offsets relative to 0x140039c1d", check="jump12"),

    # ---- model init templates (uniform CDF ramps) ----------------------
    T("lolz_tpl_uniform7_10a0", 0x1400010A0, "uint16_t", (8,),
      "Uniform 7-symbol CDF thresholds 0..6 (floor(k*32768/7)) plus sentinel "
      "word7=0x8000; 7-symbol model init.",
      DOC_ENT + " §3.5; " + DOC_LZ + " §6.3; " + DOC_DET + " §3.1",
      "template", "uint16 little-endian thresholds (sum 0x8000 with sentinel)",
      check="tpl7"),
    T("lolz_tpl_uniform8_1160", 0x140001160, "uint16_t", (8,),
      "Uniform 8-symbol thresholds 0,0x1000..0x7000 (sentinel word8=0x8000 "
      "written separately by reset code).",
      DOC_ENT + " §3.5; " + DOC_LZ + " §6.3", "template",
      "uint16 little-endian thresholds", check="tpl8"),
    T("lolz_tpl_uniform32_1220", 0x140001220, "uint16_t", (32,),
      "Uniform 32-symbol thresholds 0,0x400..0x7c00 (sentinel word32=0x8000 "
      "separate).",
      DOC_ENT + " §3.5; " + DOC_LZ + " §6.3", "template",
      "uint16 little-endian thresholds", check="tpl32"),
    T("lolz_tpl_uniform9_1a60", 0x140001A60, "uint16_t", (16,),
      "Uniform 9-symbol model slot: thresholds floor(k*32768/9) k=0..8, "
      "sentinel word9=0x8000, words10..15 zero padding.",
      DOC_ENT + " §3.5; " + DOC_DET + " §3.1", "template",
      "uint16 little-endian 16-word slot", check="tpl9",
      notes="0x140001a68/1a70/1a78 are vector/half aliases of this slot."),
    T("lolz_tpl_uniform16_1bc0", 0x140001BC0, "uint16_t", (16,),
      "Uniform 16-symbol thresholds 0,0x800..0x7800 (sentinel word16=0x8000 "
      "separate); used by b78/b70 resets.",
      DOC_ENT + " §3.5; " + DOC_LZ + " §6.3; " + DOC_DET + " §3.1",
      "template", "uint16 little-endian thresholds", check="tpl16",
      aliases=[(0x140001BD0, 16, "lolz_tpl_uniform16_1bc0", 8,
                "upper 8-word vector alias (0x140001bd0/1bd8)")]),
    T("lolz_tpl_uniform8_1e00", 0x140001E00, "uint16_t", (8,),
      "Uniform 8-symbol thresholds 0,0x1000..0x7000 (copy of 0x1160 values); "
      "b78 8-symbol sections.",
      DOC_ENT + " §3.5; " + DOC_DET + " §3.1", "template",
      "uint16 little-endian thresholds", check="tpl8"),
    T("lolz_tpl_uniform16_1ec0", 0x140001EC0, "uint16_t", (16,),
      "Uniform 16-symbol thresholds 0,0x800..0x7800; used by b70/b78/b68/b58/"
      "b60 init.",
      DOC_ENT + " §3.5; " + DOC_LZ + " §6.3; " + DOC_DET + " §3.1",
      "template", "uint16 little-endian thresholds", check="tpl16",
      aliases=[(0x140001ED0, 16, "lolz_tpl_uniform16_1ec0", 8,
                "upper 8-word vector alias (0x140001ed0/1ed8)")]),
    T("lolz_tpl_uniform32_2100", 0x140002100, "uint16_t", (32,),
      "Uniform 32-symbol thresholds 0,0x400..0x7c00; LDMF 32-symbol models.",
      DOC_ENT + " §3.5; " + DOC_LDMF + " §2.3", "template",
      "uint16 little-endian thresholds", check="tpl32",
      notes="0x140002110/2120/2130 referenced as vector/half aliases."),
    T("lolz_tpl_uniform4_2d00", 0x140002D00, "uint16_t", (8,),
      "Uniform 4-symbol CDF template: thresholds 0,0x2000,0x4000,0x6000, "
      "sentinel 0x8000, then 3 zero words; copied by 0x14003db50 into DXT "
      "color-index selector models.",
      DOC_DET + " §3.5 (4-symbol selector 0x140033060)", "template",
      "uint16 little-endian 8-word slot", check="tpl4"),
    T("lolz_tpl_uniform16_2940", 0x140002940, "uint16_t", (16,),
      "Uniform 16-symbol CDF thresholds 0,0x800..0x7800 (sentinel 0x8000 "
      "written separately); chunk-header and value models.",
      DOC_ENT + " §3.5; " + DOC_LZ + " §6.2/§6.3; " + DOC_LDMF + " §2.3",
      "template", "uint16 little-endian thresholds", check="tpl16",
      aliases=[(0x140002950, 16, "lolz_tpl_uniform16_2940", 8,
                "upper 8-word vector alias (0x140002950/2950)")]),
    T("lolz_tpl_uniform8_2ee0", 0x140002EE0, "uint16_t", (8,),
      "Uniform 8-symbol thresholds 0,0x1000..0x7000; b50 8-symbol regions.",
      DOC_ENT + " §3.5; " + DOC_LZ + " §6.3", "template",
      "uint16 little-endian thresholds", check="tpl8"),
    T("lolz_tpl_bin14_2000_a4a0", 0x14000A4A0, "uint16_t", (8,),
      "Eight u16 copies of 0x2000: initial probability template for 14-bit "
      "binary models (M=0x4000).",
      DOC_ENT + " §3.5; " + DOC_LZ + " §6.3; " + DOC_LDMF + " §2.3",
      "template", "uint16 little-endian probabilities", check="bin2000",
      aliases=[(0x14000A4A8, 8, "lolz_tpl_bin14_2000_a4a0", 4,
                "u16[4] upper half alias used by resets")]),
    T("lolz_tpl_bin16_8000_a4b0", 0x14000A4B0, "uint16_t", (8,),
      "Eight u16 copies of 0x8000: initial probability template for 16-bit "
      "binary models (M=0x10000).",
      DOC_ENT + " §3.5; " + DOC_LZ + " §6.3; " + DOC_LDMF + " §2.3",
      "template", "uint16 little-endian probabilities", check="bin8000",
      aliases=[(0x14000A4B8, 8, "lolz_tpl_bin16_8000_a4b0", 4,
                "u16[4] upper half alias used by resets")]),
    T("lolz_tpl_bin15_4000_a4c0", 0x14000A4C0, "uint16_t", (8,),
      "Eight u16 copies of 0x4000: initial probability template for 15-bit "
      "binary models (M=0x8000).",
      DOC_ENT + " §3.5; " + DOC_LZ + " §6.3; " + DOC_LDMF + " §2.3",
      "template", "uint16 little-endian probabilities", check="bin4000",
      aliases=[(0x14000A4C8, 8, "lolz_tpl_bin15_4000_a4c0", 4,
                "u16[4] upper half alias used by header/LDMF resets")]),

    # ---- adaptive CDF target / prior tables ---------------------------
    T("lolz_target7_step9_10e0", 0x1400010E0, "uint16_t", (8, 8),
      "Target rows for 7-symbol 15-bit models (predictor table-A rec0): "
      "row r<7 has 9*k if k<=r else 0x8000+9*k-1; col7 preserves sentinel "
      "0x8000; row7 zero filler.",
      DOC_ENT + " §3.5; " + DOC_DET + " §3.1", "target",
      "uint16 little-endian targets, [8 rows][8 words]", check="tgt7_10e0"),
    T("lolz_target8_step8_11a0", 0x1400011A0, "uint16_t", (8, 8),
      "Target rows for 8-symbol 15-bit models (DXT/Predictor table-A & DXT5 "
      "alpha indices): row r has 8*k if k<=r else 0x8000+8*k-1.",
      DOC_ENT + " §3.5; " + DOC_DET + " §3.1, §3.4", "target",
      "uint16 little-endian targets, [8 rows][8 words]", check="tgt8_8"),
    T("lolz_target32_step4_1260", 0x140001260, "uint16_t", (32, 32),
      "Target rows for 32-symbol 15-bit predictor models (table-A rec1/2): "
      "4*k if k<=r else 0x8000+4*k-1; stride 0x40.",
      DOC_ENT + " §3.5; " + DOC_DET + " §3.1, §3.2", "target",
      "uint16 little-endian targets, [32 rows][32 words]", check="tgt32_4"),
    T("lolz_target9_step7_1aa0", 0x140001AA0, "uint16_t", (9, 16),
      "Target rows for 9-symbol 15-bit models (table-B rec0): cols0..8 are "
      "7*k if k<=r else 0x8000+7*k-1; col9 sentinel 0x8000; cols10..15 zero; "
      "stride 0x20.",
      DOC_ENT + " §3.5; " + DOC_DET + " §3.1, §3.3", "target",
      "uint16 little-endian targets, [9 rows][16-word slot]", check="tgt9"),
    T("lolz_target16_step8_1c00", 0x140001C00, "uint16_t", (16, 16),
      "Target rows for 16-symbol 15-bit models updated with shift 7 "
      "(raw-graphic models and table-B rec1..3): 8*k if k<=r else "
      "0x8000+8*k-1.",
      DOC_ENT + " §3.5; " + DOC_DET + " §3.1, §3.7", "target",
      "uint16 little-endian targets, [16 rows][16 words]", check="tgt16_8"),
    T("lolz_target8_step32_1e40", 0x140001E40, "uint16_t", (8, 8),
      "Target rows for 8-symbol 15-bit models with step 0x20: 0x20*k if k<=r "
      "else 0x8000+0x20*k-1; used by raw/DXT predictor routines.",
      DOC_DET + " §3.1 (target rows stride 0x10)", "target",
      "uint16 little-endian targets, [8 rows][8 words]", check="tgt8_20",
      notes="Table is referenced by raw decoder functions via a computed "
            "pointer; not listed as a separate symbol in early WP5/WP7 notes."),
    T("lolz_target16_step4_1f00", 0x140001F00, "uint16_t", (16, 16),
      "Target rows for 16-symbol 15-bit models updated with shift 6 "
      "(DXT3 explicit alpha, value decoder 0x14002eab0/0x14002e630, match "
      "helpers): 4*k if k<=r else 0x8000+4*k-1.",
      DOC_ENT + " §3.5; " + DOC_DET + " §3.1, §3.6; " + DOC_LDMF + " §2.3",
      "target", "uint16 little-endian targets, [16 rows][16 words]",
      check="tgt16_4"),
    T("lolz_target32_step2_2140", 0x140002140, "uint16_t", (32, 32),
      "Target rows for 32-symbol 15-bit LDMF models (0x14002dc90/0x14002e160), "
      "shift 6: 2*k if k<=r else 0x8000+2*k-1.",
      DOC_ENT + " §3.5; " + DOC_LDMF + " §2.3", "target",
      "uint16 little-endian targets, [32 rows][32 words]", check="tgt32_2"),
    T("lolz_target16_step2_2980", 0x140002980, "uint16_t", (16, 16),
      "Shared target rows for 16-symbol 15-bit models (chunk header, value "
      "trees, LDMF first-level): 2*k if k<=r else 0x8000+2*k-1.",
      DOC_ENT + " §3.5; " + DOC_LZ + " §6.2/§6.3; " + DOC_LDMF + " §2.3",
      "target", "uint16 little-endian targets, [16 rows][16 words]",
      check="tgt16_2"),
    T("lolz_target4_step32_2d40", 0x140002D40, "uint16_t", (4, 8),
      "Target rows for 4-symbol 15-bit DXT color-index selector "
      "(0x140033060/0x1400319f0), shift 7: cols0..3 are 0x20*k if k<=r else "
      "0x8000+0x20*k-1; col4 sentinel 0x8000; rest zero; row stride 0x10.",
      DOC_DET + " §3.1, §3.5 (8-symbol selector update)", "target",
      "uint16 little-endian 8-word row slots, [4 rows][8 words]",
      check="tgt4_2d40",
      notes="Docs describe the CDF as 8-short thresholds; only the first "
            "4 target entries + sentinel are populated in these 4 rows."),
    T("lolz_target8_step16_2f20", 0x140002F20, "uint16_t", (8, 8),
      "Target rows for 8-symbol 15-bit match-class/rep models (0x140035820 "
      "and cm=0 0x140039ae0): 0x10*k if k<=r else 0x8000+0x10*k-1.",
      DOC_LZ + " §5.2, §6.3", "target",
      "uint16 little-endian targets, [8 rows][8 words]", check="tgt8_16"),

    # ---- predictor function-pointer tables ----------------------------
    T("lolz_ptr_raw_predictors_2b80", 0x140002B80, "uint64_t", (8, 6),
      "Raw-graphic predictor records (8 records x 0x30 bytes = 6 qwords): "
      "each record is {cost_va,0,0,0,decA_va,decB_va}; records 0..7 cover "
      "raw 8/16/24/32-bit model records 0/1.",
      DOC_ENT + " §3.5; " + DOC_DET + " §3.7; " + DOC_LZ + " §6.3", "pointer",
      "uint64 little-endian original-image function VAs (map to loly code)",
      check="ptr_2b80"),
    T("lolz_ptr_dxt_color_2d80", 0x140002D80, "uint64_t", (3, 6),
      "DXT color-endpoint predictor records (3 records x 0x30 bytes): "
      "{cost_va,0,0,0,decA_va,decB_va} for table A (dmX 0..2).",
      DOC_ENT + " §3.5; " + DOC_DET + " §3.2; " + DOC_LZ + " §6.3", "pointer",
      "uint64 little-endian original-image function VAs",
      check="ptr_2d80"),
    T("lolz_ptr_dxt_alpha_2e20", 0x140002E20, "uint64_t", (4, 6),
      "DXT alpha-endpoint predictor records (4 records x 0x30 bytes): "
      "{cost_a_va,0,0,0,decA_va,decB_va} for table B (dmY 0..3).",
      DOC_ENT + " §3.5; " + DOC_DET + " §3.3; " + DOC_LZ + " §6.3", "pointer",
      "uint64 little-endian original-image function VAs",
      check="ptr_2e20"),

    # ---- 64-byte predictor bit-pattern tables (8 identical copies) ----
    T("lolz_bitpat_1f0b0_a060", 0x14000A060, "uint8_t", (64,),
      "Predictor context bit-pattern table used by raw-model decA 0x14001f0b0.",
      DOC_DET + " §3.7 (raw model predictors)", "predictor",
      "bytes (0/1 entries; 64-byte table)", check="bitpat",
      notes="Eight identical copies exist at 0xa060..0xa25f; this is copy 0."),
    T("lolz_bitpat_1f5a0_a0a0", 0x14000A0A0, "uint8_t", (64,),
      "Predictor context bit-pattern table used by raw-model decB 0x14001f5a0.",
      DOC_DET + " §3.7 (raw model predictors)", "predictor",
      "bytes (0/1 entries; 64-byte table)", check="bitpat", notes="copy 1"),
    T("lolz_bitpat_21b40_a0e0", 0x14000A0E0, "uint8_t", (64,),
      "Predictor context bit-pattern table used by raw-model decA 0x140021b40.",
      DOC_DET + " §3.7 (raw model predictors)", "predictor",
      "bytes (0/1 entries; 64-byte table)", check="bitpat", notes="copy 2"),
    T("lolz_bitpat_220b0_a120", 0x14000A120, "uint8_t", (64,),
      "Predictor context bit-pattern table used by raw-model decB 0x1400220b0.",
      DOC_DET + " §3.7 (raw model predictors)", "predictor",
      "bytes (0/1 entries; 64-byte table)", check="bitpat", notes="copy 3"),
    T("lolz_bitpat_24520_a160", 0x14000A160, "uint8_t", (64,),
      "Predictor context bit-pattern table used by raw-model decA 0x140024520.",
      DOC_DET + " §3.7 (raw model predictors)", "predictor",
      "bytes (0/1 entries; 64-byte table)", check="bitpat", notes="copy 4"),
    T("lolz_bitpat_24a60_a1a0", 0x14000A1A0, "uint8_t", (64,),
      "Predictor context bit-pattern table used by raw-model decB 0x140024a60.",
      DOC_DET + " §3.7 (raw model predictors)", "predictor",
      "bytes (0/1 entries; 64-byte table)", check="bitpat", notes="copy 5"),
    T("lolz_bitpat_27870_a1e0", 0x14000A1E0, "uint8_t", (64,),
      "Predictor context bit-pattern table used by raw-model decA 0x140027870.",
      DOC_DET + " §3.7 (raw model predictors)", "predictor",
      "bytes (0/1 entries; 64-byte table)", check="bitpat", notes="copy 6"),
    T("lolz_bitpat_27e60_a220", 0x14000A220, "uint8_t", (64,),
      "Predictor context bit-pattern table used by raw-model decB 0x140027e60.",
      DOC_DET + " §3.7 (raw model predictors)", "predictor",
      "bytes (0/1 entries; 64-byte table)", check="bitpat", notes="copy 7"),

    # ---- SIMD predictor / DXT blend constants -------------------------
    T("lolz_pred_mask_a3c0", 0x14000A3C0, "uint8_t", (16,),
      "SIMD byte mask (16 x 0x01) used by table-A cost/dec routines.",
      DOC_ENT + " §3.5; " + DOC_DET + " §3.2", "constant",
      "bytes (16-byte vector mask)", check="ones8"),
    T("lolz_pred_mask_a3d0", 0x14000A3D0, "uint32_t", (4,),
      "SIMD lane mask 0x001f3f1f repeated 4 times (used when packing "
      "predictor context bytes in table-A routines).",
      DOC_ENT + " §3.5; " + DOC_DET + " §3.2", "constant",
      "uint32 little-endian lanes", check="mask_a3d0"),
    T("lolz_pred_ones_a3e0", 0x14000A3E0, "uint32_t", (4,),
      "SIMD lanes all 1 (4 x uint32 1) used by table-B predictor routines.",
      DOC_ENT + " §3.5; " + DOC_DET + " §3.3", "constant",
      "uint32 little-endian lanes", check="u32_ones"),
    T("lolz_pred_mask_a3f0", 0x14000A3F0, "uint16_t", (8,),
      "SIMD mask for raw predictor updates: u16 lanes {0xffff x4, 0, 0xffff "
      "x3}.",
      DOC_DET + " §3.7; " + DOC_LZ + " §7", "constant",
      "uint16 little-endian lanes", check="mask_a3f0"),
    T("lolz_pred_mask_a400", 0x14000A400, "uint16_t", (8,),
      "SIMD mask of u16 lanes all 1 used by raw predictor weight updates.",
      DOC_DET + " §3.1, §3.7", "constant",
      "uint16 little-endian lanes", check="ones_u16"),
    T("lolz_pred_mask_a410", 0x14000A410, "uint16_t", (8,),
      "SIMD mask of u16 lanes all 0x00ff (low-byte mask) for predictor "
      "delta clipping.",
      DOC_DET + " §3.1, §3.7", "constant",
      "uint16 little-endian lanes", check="mask_a410"),
    T("lolz_pred_mask_a420", 0x14000A420, "uint16_t", (8,),
      "SIMD mask: 6 u16 lanes 0xffff then 2 zero lanes, used by raw "
      "24-bit predictors.",
      DOC_DET + " §3.1, §3.7", "constant",
      "uint16 little-endian lanes", check="mask_a420"),
    T("lolz_color_mul_a430", 0x14000A430, "uint16_t", (8,),
      "DXT color interpolation multiplier: 8 u16 lanes of 0x56 (86/256).",
      DOC_DET + " §3.2; " + DOC_DET + " §3.1", "constant",
      "uint16 little-endian lanes", check="u16_56"),
    T("lolz_alpha_coeff_a440", 0x14000A440, "uint16_t", (8,),
      "DXT5 alpha endpoint blend coefficients A (branch c0<c1): "
      "{7,0,6,5,4,3,2,1}.",
      DOC_DET + " §3.3, §3.4", "constant",
      "uint16 little-endian coefficients", check="alpha_a440"),
    T("lolz_alpha_coeff_a450", 0x14000A450, "uint16_t", (8,),
      "DXT5 alpha endpoint blend coefficients B: {0,7,1,2,3,4,5,6}.",
      DOC_DET + " §3.3, §3.4", "constant",
      "uint16 little-endian coefficients", check="alpha_a450"),
    T("lolz_alpha_coeff_a460", 0x14000A460, "uint16_t", (8,),
      "DXT5 alpha endpoint blend multiplier: 8 u16 lanes of 0x24 (36/256).",
      DOC_DET + " §3.3, §3.4", "constant",
      "uint16 little-endian lanes", check="u16_24"),
    T("lolz_alpha_coeff_a470", 0x14000A470, "uint16_t", (8,),
      "DXT5 alpha endpoint blend coefficients C (other branch): "
      "{5,0,4,3,2,1,0,0}.",
      DOC_DET + " §3.3, §3.4", "constant",
      "uint16 little-endian coefficients", check="alpha_a470"),
    T("lolz_alpha_coeff_a480", 0x14000A480, "uint16_t", (8,),
      "DXT5 alpha endpoint blend coefficients D: {0,5,1,2,3,4,0,0}.",
      DOC_DET + " §3.3, §3.4", "constant",
      "uint16 little-endian coefficients", check="alpha_a480"),
    T("lolz_alpha_coeff_a490", 0x14000A490, "uint16_t", (8,),
      "DXT5 alpha endpoint blend multiplier: 8 u16 lanes of 0x33 (51/256).",
      DOC_DET + " §3.3, §3.4", "constant",
      "uint16 little-endian lanes", check="u16_33"),
    T("lolz_pred_pack_a4d0", 0x14000A4D0, "uint32_t", (16,),
      "Two copies of the 8-entry predictor context packing table used by "
      "DXT table-A routines (index*4 read as int).",
      DOC_DET + " §3.2; " + DOC_LZ + " §7", "constant",
      "uint32 little-endian values (8-entry pattern repeated twice)",
      check="pack_a4d0",
      aliases=[(0x14000A4F0, 32, "lolz_pred_pack_a4d0", 8,
                "0x14000a4f0 window = second copy (8 u32) used by 0x1400179b0")]),
]


# ---------------------------------------------------------------------------
# Structural verification of extracted table contents.
# ---------------------------------------------------------------------------

def u16s(data):
    return list(struct.unpack("<%dH" % (len(data) // 2), data))


def u32s(data):
    return list(struct.unpack("<%dI" % (len(data) // 4), data))


def u64s(data):
    return list(struct.unpack("<%dQ" % (len(data) // 8), data))


def check_table(t, data):
    kind = t["check"]
    if kind is None:
        return
    if kind == "tgt7_10e0":
        rows = [u16s(data[r * 16:(r + 1) * 16]) for r in range(8)]
        for r in range(7):
            for k in range(8):
                exp = 0x8000 if k == 7 else ((9 * k) if k <= r else
                                              ((0x8000 + 9 * k - 1) & 0xFFFF))
                assert rows[r][k] == exp, (t["symbol"], r, k, rows[r][k], exp)
        assert rows[7] == [0] * 8
    elif kind == "tgt8_8":
        for r in range(8):
            for k in range(8):
                exp = (8 * k) if k <= r else ((0x8000 + 8 * k - 1) & 0xFFFF)
                assert u16s(data)[r * 8 + k] == exp
    elif kind == "tgt32_4":
        v = u16s(data)
        for r in range(32):
            for k in range(32):
                exp = (4 * k) if k <= r else ((0x8000 + 4 * k - 1) & 0xFFFF)
                assert v[r * 32 + k] == exp
    elif kind == "tgt9":
        v = u16s(data)
        for r in range(9):
            for k in range(16):
                if k < 9:
                    exp = (7 * k) if k <= r else ((0x8000 + 7 * k - 1) & 0xFFFF)
                elif k == 9:
                    exp = 0x8000
                else:
                    exp = 0
                assert v[r * 16 + k] == exp, (r, k, v[r * 16 + k], exp)
    elif kind == "tgt16_8":
        v = u16s(data)
        for r in range(16):
            for k in range(16):
                exp = (8 * k) if k <= r else ((0x8000 + 8 * k - 1) & 0xFFFF)
                assert v[r * 16 + k] == exp
    elif kind == "tgt8_20":
        v = u16s(data)
        for r in range(8):
            for k in range(8):
                exp = (0x20 * k) if k <= r else ((0x8000 + 0x20 * k - 1) & 0xFFFF)
                assert v[r * 8 + k] == exp
    elif kind == "tgt16_4":
        v = u16s(data)
        for r in range(16):
            for k in range(16):
                exp = (4 * k) if k <= r else ((0x8000 + 4 * k - 1) & 0xFFFF)
                assert v[r * 16 + k] == exp
    elif kind == "tgt32_2":
        v = u16s(data)
        for r in range(32):
            for k in range(32):
                exp = (2 * k) if k <= r else ((0x8000 + 2 * k - 1) & 0xFFFF)
                assert v[r * 32 + k] == exp
    elif kind == "tgt16_2":
        v = u16s(data)
        for r in range(16):
            for k in range(16):
                exp = (2 * k) if k <= r else ((0x8000 + 2 * k - 1) & 0xFFFF)
                assert v[r * 16 + k] == exp
    elif kind == "tgt4_2d40":
        v = u16s(data)
        for r in range(4):
            for k in range(8):
                if k < 4:
                    exp = (0x20 * k) if k <= r else ((0x8000 + 0x20 * k - 1) & 0xFFFF)
                elif k == 4:
                    exp = 0x8000
                else:
                    exp = 0
                assert v[r * 8 + k] == exp, (r, k, v[r * 8 + k], exp)
    elif kind == "tgt8_16":
        v = u16s(data)
        for r in range(8):
            for k in range(8):
                exp = (0x10 * k) if k <= r else ((0x8000 + 0x10 * k - 1) & 0xFFFF)
                assert v[r * 8 + k] == exp
    elif kind == "tpl7":
        v = u16s(data)
        assert v[:7] == [(k * 32768) // 7 for k in range(7)]
        assert v[7] == 0x8000
    elif kind == "tpl8":
        assert u16s(data) == [k * 0x1000 for k in range(8)]
    elif kind == "tpl32":
        assert u16s(data) == [k * 0x400 for k in range(32)]
    elif kind == "tpl9":
        v = u16s(data)
        assert v[:9] == [(k * 32768) // 9 for k in range(9)]
        assert v[9] == 0x8000 and v[10:] == [0] * 6
    elif kind == "tpl16":
        assert u16s(data) == [k * 0x800 for k in range(16)]
    elif kind == "tpl4":
        assert u16s(data) == [0, 0x2000, 0x4000, 0x6000, 0x8000, 0, 0, 0]
    elif kind == "bin2000":
        assert u16s(data) == [0x2000] * 8
    elif kind == "bin8000":
        assert u16s(data) == [0x8000] * 8
    elif kind == "bin4000":
        assert u16s(data) == [0x4000] * 8
    elif kind == "chunk_mult":
        assert u32s(data) == [2, 4, 4, 4]
    elif kind == "chunk_mask":
        exp = bytes([0, 0, 1, 0, 3, 7, 15, 15, 15, 0, 0, 0, 1, 3, 7, 15,
                     0, 1, 1, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                     3, 3, 7, 3, 15])
        assert data == exp, (data.hex(), exp.hex())
    elif kind == "ctx_state":
        exp = bytearray([0x63] * 100)
        for i, val in [(0x1f, 2), (0x23, 3), (0x27, 4), (0x2f, 0), (0x31, 1),
                       (0x37, 5), (0x38, 6), (0x3a, 7), (0x3d, 8), (0x41, 9),
                       (0x45, 10), (0x46, 11), (0x47, 12), (0x48, 13)]:
            exp[i] = val
        for i in range(0x49, 0x64):
            exp[i] = 0
        assert data == bytes(exp)
    elif kind == "ctx_rows":
        rows = [data[r * 16:(r + 1) * 16] for r in range(37)]
        nz = {}
        for r, row in enumerate(rows):
            entries = [x for x in row if x]
            if entries:
                nz[r] = entries
        assert len(data) == 37 * 16
        # Spot checks from detect-models.md §2.2.
        assert rows[0] == bytes(16)
        assert rows[1][0] == 0x37 and sum(1 for x in rows[1][:1] if x) == 1
        assert rows[2][:2] == bytes([0x38, 0x39])
        assert rows[4][:4] == bytes([0x3d, 0x3e, 0x3f, 0x40])
        assert rows[7][:16] == bytes([0x2f, 0x30, 0x31, 0x32, 0x33, 0x34,
                                      0x35, 0x36, 0x1f, 0x20, 0x21, 0x22,
                                      0x23, 0x24, 0x25, 0x26])
        assert rows[12][:2] == bytes([0x01, 0x02])
        assert rows[15][:16] == bytes(range(0x0f, 0x1f))
        assert rows[32][:4] == bytes([0x41, 0x42, 0x43, 0x44])
        assert rows[36][:4] == bytes([0x48, 0x42, 0x43, 0x44])
        assert rows[36][4:] == bytes(12)
    elif kind == "type_map_low":
        assert data == bytes([0, 1, 2, 3, 4, 5, 6, 7, 8, 12, 13, 14, 15,
                              0x3f, 0x3e, 0])
    elif kind == "type_map_esc":
        assert data == bytes([0x10, 0x11, 0x12, 0x13, 0x20, 0x21, 0x22,
                              0x23, 0x24, 0, 0, 0, 0, 0, 0, 0])
    elif kind == "type_has_c":
        assert data == bytes([0] + [1] * 11 + [0] * 4)
    elif kind == "rep_class":
        assert data == bytes([0x00, 0x01, 0x02, 0x03, 0x11, 0x12, 0x00])
    elif kind == "code_len":
        total = sum(1 << b for b in data)
        assert total == 0x1058 and data[-1] == 11
    elif kind == "code_dist":
        total = sum(1 << b for b in data)
        assert total == 0x80000100 and len(data) == 31 and data[-1] == 30
    elif kind == "code_residual":
        total = sum(1 << b for b in data)
        assert total == 0x101 and len(data) == 16
    elif kind == "ldmf_map_a":
        total = sum(1 << b for b in data)
        assert total == 0x14C and len(data) == 15
    elif kind == "ldmf_map_b":
        total = sum(1 << b for b in data)
        assert total == 0x10040 and len(data) == 16
    elif kind == "ldmf_state":
        assert data == bytes([0, 0, 0, 1, 2, 3, 4, 5,
                              4, 4, 4, 4, 6, 6, 6, 6,
                              5, 5, 5, 5, 7, 7, 7, 7])
    elif kind == "price":
        v = u16s(data)
        assert len(v) == 8192 and v[0] == 0xFFFF and v[8191] == 1
        assert all(x >= 1 for x in v)
    elif kind in ("jump9", "jump12"):
        v = u16s(data)
        n = 9 if kind == "jump9" else 12
        assert len(v) == n
        assert all(x < 0x2000 for x in v)
        assert v[-1] == 0
    elif kind == "ptr_2b80":
        v = u64s(data)
        assert len(v) == 48
        for r in range(8):
            rec = v[r * 6:(r + 1) * 6]
            assert rec[1] == rec[2] == rec[3] == 0
            for j in (0, 4, 5):
                assert IMAGE_BASE + 0x1000 <= rec[j] < IMAGE_BASE + 0x56000, rec
    elif kind == "ptr_2d80":
        v = u64s(data)
        assert len(v) == 18
        for r in range(3):
            rec = v[r * 6:(r + 1) * 6]
            assert rec[1] == rec[2] == rec[3] == 0
            for j in (0, 4, 5):
                assert IMAGE_BASE + 0x1000 <= rec[j] < IMAGE_BASE + 0x56000, rec
    elif kind == "ptr_2e20":
        v = u64s(data)
        assert len(v) == 24
        for r in range(4):
            rec = v[r * 6:(r + 1) * 6]
            assert rec[1] == rec[2] == rec[3] == 0
            for j in (0, 4, 5):
                assert IMAGE_BASE + 0x1000 <= rec[j] < IMAGE_BASE + 0x56000, rec
    elif kind == "bitpat":
        assert len(data) == 64 and set(data) == {0, 1}
    elif kind == "ones8":
        assert data == b"\x01" * 16
    elif kind == "mask_a3d0":
        assert u32s(data) == [0x001F3F1F] * 4
    elif kind == "u32_ones":
        assert u32s(data) == [1] * 4
    elif kind == "mask_a3f0":
        assert u16s(data) == [0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0,
                              0xFFFF, 0xFFFF, 0xFFFF]
    elif kind == "ones_u16":
        assert u16s(data) == [1] * 8
    elif kind == "mask_a410":
        assert u16s(data) == [0x00FF] * 8
    elif kind == "mask_a420":
        assert u16s(data) == [0xFFFF] * 6 + [0, 0]
    elif kind == "u16_56":
        assert u16s(data) == [0x56] * 8
    elif kind == "u16_24":
        assert u16s(data) == [0x24] * 8
    elif kind == "u16_33":
        assert u16s(data) == [0x33] * 8
    elif kind == "alpha_a440":
        assert u16s(data) == [7, 0, 6, 5, 4, 3, 2, 1]
    elif kind == "alpha_a450":
        assert u16s(data) == [0, 7, 1, 2, 3, 4, 5, 6]
    elif kind == "alpha_a470":
        assert u16s(data) == [5, 0, 4, 3, 2, 1, 0, 0]
    elif kind == "alpha_a480":
        assert u16s(data) == [0, 5, 1, 2, 3, 4, 0, 0]
    elif kind == "pack_a4d0":
        v = u32s(data)
        exp = [0, 0x10000, 0x100, 0x10100, 1, 0x10001, 0x101, 0x10101]
        assert len(v) == 16 and v == exp + exp
    else:
        die("unknown check tag %r for %s" % (kind, t["symbol"]))


# ---------------------------------------------------------------------------
# C / manifest rendering.
# ---------------------------------------------------------------------------

C_INT_FORMATS = {
    "uint8_t": (0x02, "0x%02x"),
    "uint16_t": (0x04, "0x%04x"),
    "uint32_t": (0x08, "0x%08x"),
    "uint64_t": (0x10, "0x%016x"),
}


def c_type_decl(t, extern=True):
    dims = "".join("[%d]" % d for d in t["shape"])
    return "%sconst %s %s%s" % ("extern " if extern else "", t["ctype"],
                                t["symbol"], dims)


def c_type_name(t):
    return "const %s%s" % (t["ctype"], "".join("[%d]" % d for d in t["shape"]))


def decode_values(t, data):
    ctype = t["ctype"]
    n = 1
    for d in t["shape"]:
        n *= d
    if ctype == "uint8_t":
        return list(data)
    if ctype == "uint16_t":
        return list(struct.unpack("<%dH" % n, data))
    if ctype == "uint32_t":
        return list(struct.unpack("<%dI" % n, data))
    if ctype == "uint64_t":
        return list(struct.unpack("<%dQ" % n, data))
    die("unsupported C type %s" % ctype)


def format_scalar(ctype, v):
    if ctype == "uint8_t":
        return "0x%02x" % v
    if ctype == "uint16_t":
        return "0x%04x" % v
    if ctype == "uint32_t":
        return "0x%08x" % v
    if ctype == "uint64_t":
        return "0x%016x" % v
    die("unsupported C type %s" % ctype)


def render_initializer(t, vals):
    shape = t["shape"]
    ctype = t["ctype"]
    if len(shape) == 1:
        per_line = 8 if ctype == "uint64_t" else 16
        lines = []
        for i in range(0, len(vals), per_line):
            chunk = vals[i:i + per_line]
            lines.append("    " + ", ".join(format_scalar(ctype, v) for v in chunk))
        return "{\n" + ",\n".join(lines) + "\n}"
    if len(shape) == 2:
        rows, cols = shape
        lines = []
        if ctype == "uint64_t":
            per_line = cols
        else:
            per_line = cols
        for r in range(rows):
            row = vals[r * cols:(r + 1) * cols]
            segs = []
            for i in range(0, cols, per_line):
                segs.append(", ".join(format_scalar(ctype, v)
                                      for v in row[i:i + per_line]))
            lines.append("    { " + ", ".join(segs) + " }")
        return "{\n" + ",\n".join(lines) + "\n}"
    die("unsupported shape %r" % (shape,))


def emit_c(tables_data, binary_sha):
    h = []
    c = []
    h.append("/* lolz_tables.h -- GENERATED by tools/tables/extract_tables.py; do not edit. */")
    h.append("/*")
    h.append(" * Static data tables of the lolz v22c4b reference decoder")
    h.append(" * (cls-lolz_x64.exe, sha256 %s)." % binary_sha)
    h.append(" *")
    h.append(" * All multi-byte values are the little-endian interpretation of the")
    h.append(" * original PE bytes; unit/role/VA are documented per declaration in")
    h.append(" * lolz_tables.c and in tools/tables/manifest.json.")
    h.append(" */")
    h.append("#ifndef LOLY_TABLES_H")
    h.append("#define LOLY_TABLES_H")
    h.append("")
    h.append("#include <stdint.h>")
    h.append("")
    h.append("#ifdef __cplusplus")
    h.append('extern "C" {')
    h.append("#endif")
    h.append("")

    c.append("/* lolz_tables.c -- GENERATED by tools/tables/extract_tables.py; do not edit. */")
    c.append("/*")
    c.append(" * Static data tables of the lolz v22c4b reference decoder")
    c.append(" * (cls-lolz_x64.exe, sha256 %s)." % binary_sha)
    c.append(" *")
    c.append(" * Source bytes are stored little-endian in the original PE (x86-64);")
    c.append(" * each array below is the same numeric value stream.  Each block")
    c.append(" * records: source VA, extraction length, SHA-256 of the raw bytes,")
    c.append(" * units/endianness, role and documentation reference.")
    c.append(" */")
    c.append('#include "lolz_tables.h"')
    c.append("")

    for t, data in tables_data:
        sha = hashlib.sha256(data).hexdigest()
        nbytes = len(data)
        dims_desc = "x".join(str(d) for d in t["shape"])
        h.append("/* %s: VA 0x%x, %d bytes, %s (%s) -- %s */"
                 % (t["symbol"], t["va"], nbytes, c_type_name(t),
                    t["unit"], t["role"]))
        h.append("%s;" % c_type_decl(t, extern=True))
        if t["aliases"]:
            for (ava, alen, asym, aoff, anote) in t["aliases"]:
                h.append("/* alias 0x%x (%d bytes): %s + element %d -- %s */"
                         % (ava, alen, asym, aoff, anote))
        h.append("")

        c.append("/*")
        c.append(" * %s" % t["symbol"])
        c.append(" *   source VA : 0x%x" % t["va"])
        c.append(" *   length    : %d bytes" % nbytes)
        c.append(" *   sha256    : %s" % sha)
        c.append(" *   type      : %s" % c_type_name(t))
        c.append(" *   units     : %s" % t["unit"])
        c.append(" *   role      : %s" % t["role"])
        c.append(" *   doc       : %s" % t["doc_ref"])
        if t["notes"]:
            c.append(" *   notes     : %s" % t["notes"])
        for (ava, alen, asym, aoff, anote) in t["aliases"]:
            c.append(" *   alias     : VA 0x%x len %d bytes, %s + element %d (%s)"
                     % (ava, alen, asym, aoff, anote))
        c.append(" */")
        vals = decode_values(t, data)
        c.append("%s = %s;" % (c_type_decl(t, extern=False),
                               render_initializer(t, vals)))
        c.append("")

    h.append("#ifdef __cplusplus")
    h.append("}")
    h.append("#endif")
    h.append("")
    h.append("#endif /* LOLY_TABLES_H */")
    h.append("")
    return "\n".join(h), "\n".join(c)


def build_manifest(tables_data, pe, binary_sha, binary_size):
    entries = []
    for t, data in tables_data:
        sha = hashlib.sha256(data).hexdigest()
        ent = {
            "id": t["symbol"],
            "c_symbol": t["symbol"],
            "c_type": c_type_name(t),
            "kind": t["kind"],
            "source_va": "0x%x" % t["va"],
            "length_bytes": len(data),
            "sha256": sha,
            "shape": list(t["shape"]),
            "element_type": t["ctype"],
            "endianness": "little",
            "unit": t["unit"],
            "role": t["role"],
            "doc_ref": t["doc_ref"],
        }
        if t["notes"]:
            ent["notes"] = t["notes"]
        if t["aliases"]:
            al = []
            for (ava, alen, asym, aoff, anote) in t["aliases"]:
                abytes = pe.read_va(ava, alen)
                al.append({
                    "source_va": "0x%x" % ava,
                    "length_bytes": alen,
                    "sha256": hashlib.sha256(abytes).hexdigest(),
                    "c_symbol": asym,
                    "c_type": c_type_name(t),
                    "element_type": t["ctype"],
                    "element_offset": aoff,
                    "doc_ref": t["doc_ref"],
                    "note": anote,
                })
            ent["aliases"] = al
        entries.append(ent)

    cross_checks = {
        "wp5_tables": {
            "path": "/mnt/IA_LAB/agentes/loly/work/wp5/tables/",
            "status": "checked",
            "matches": [
                "raw_targets_all_10e0.bin (2048 B @0x1400010e0)",
                "raw_templates_10a0.bin (256 B @0x1400010a0)",
                "raw_freq_price_5e60.bin (16384 B @0x140005e60)",
                "raw_ctx_class_5b40.bin (592 B @0x140005b40)",
                "raw_header_tables_a690.bin (512 B @0x14000a690)",
            ],
            "mismatches_flagged": [
                "wp5 extract_tables.py maps every VA with the .text formula "
                "(VA-0x140000c00); this is valid for cls-lolz_x64.exe because "
                ".rdata is merged into the single .text section (VA "
                "0x140001000, raw 0x400, rsize 0x52a00).",
                "tables.json TREE_LEN_A6D7 (16 bytes) is exact in length, but "
                "the description calls it 'first 16 bytes' as if truncated; "
                "TREE_LEN_A6E7 stores 16 bytes while the actual 0xa6e7 "
                "distance table is 31 bytes.",
                "tables.json TREE_LEN_A6F7/TREE_LEN_A707/TREE_LEN_A717 are "
                "spurious 16-byte slices that fall inside the 0xa6e7/A706/A716/"
                "A71E tables; they are not separate decoder tables.",
                "tables.json CHUNK_C_FLAG_A6C7 is correctly 16 bytes; the 64-byte "
                "array printed in lz-core §6.2 is a concatenation across a6c7/"
                "a6d7/a6e7.",
                "tables.json PRED_CONSTS_A3C0 length 0xd0 stops at 0x14000a48f, "
                "omitting the final 16-byte 0xa490 coefficient row; it also "
                "does not split the SIMD constants into typed arrays.",
            ],
        },
        "wp6_tables": {
            "path": "/mnt/IA_LAB/agentes/loly/work/wp6/",
            "status": "checked",
            "matches": [
                "codetables_human.txt slots (a6d7 16, a6e7 31, a706 16, "
                "a716 15, a71e 16) agree with the extraction.",
                "tables_full.txt values for transitions, 1f00/1c00/11a0/2f20/"
                "2980 and templates agree with the extraction.",
            ],
            "mismatches_flagged": [
                "extract_all.py dumps fixed 48/64-byte windows for a6d7/a6e7/"
                "a706/a716/a71e, over-reading adjacent tables; only the slot "
                "counts derived by codetables.py are authoritative.",
            ],
        },
        "wp7_tables": {
            "path": "/mnt/IA_LAB/agentes/loly/work/wp7/tables/",
            "status": "checked",
            "matches": [
                "dec_price_5e60.bin (16384 B @0x140005e60)",
                "dec_chunk_targets_2980.bin (512 B @0x140002980)",
                "dec_ctxrows_5b40.bin / dec_modelstate_5ac0.bin / "
                "dec_mask_5a98.bin exact prefixes",
                "dec_target_1f00.bin / 1c00.bin / 1260.bin / 2140.bin exact",
                "dec_ptr_2b80.bin (384 B @0x140002b80) and dec_ptr_2d80.bin "
                "(144 B @0x140002d80) exact",
                "dec_bin4000_a4c0.bin (16 B @0x14000a4c0) exact",
            ],
            "mismatches_flagged": [
                "manifest.json entry 0x14000a200 ('float constants 0.5,1.0,"
                "1.03?') is wrong: 0x14000a200 lies inside the 8th copy "
                "(0xa1e0..0xa21f) of the 64-byte raw bit-pattern table; the "
                "0xa200..a25f region is 0/1 pattern data, not floats.",
                "dec_floatconst_a200.bin (128 B @0x14000a200) is the same "
                "misidentification and spans the end of the bit-pattern table "
                "plus the state transition tables at 0xa260.",
                "dec_target_1aa0.bin is 512 B (actual 9x16 u16 table is 288 B "
                "@0x140001aa0; the tail over-reads the 0x1bc0 template).",
                "dec_target_10e0.bin/t_10e0.bin (1024 B @0x1400010e0) is a "
                "composite dump (target7 128 B, template 16 B, target8 128 B, "
                "template 64 B, start of target32 688 B), not one table.",
                "dec_chunk_tables_a6a7.bin (128 B) covers a6a7..a727 and "
                "overlaps the a6c7/a6d7/a6e7/a706/a716 tables.",
                "dec_chunk_header_tables_a260_anext.bin (1376 B @0x14000a260) "
                "does not match a single contiguous binary range (DIFF in "
                "cross-check); it is a hand-assembled/annotated file.",
                "dec_ptr_2e10.bin starts at 0x140002e10 (16 bytes of zero pad "
                "before the real table at 0x140002e20); the table is 4x0x30 B "
                "= 192 B at 0x140002e20.",
                "dec_ctx_a270.bin (64 B @0x14000a270) spans three 16-byte "
                "transition tables (a270/a280/a290), not only a270.",
                "dec_simdconst_a3c0.bin (352 B @0x14000a3c0) extends to "
                "0xa51f (past chunk multiplier 0xa510 into a string); the "
                "constant region is 0xa3c0..0xa50f plus a510 separately.",
                "missing separate dumps: 0x140001e40 (target8 step32), "
                "0x140002d00 (4-symbol template), 0x140002d40 (target4), "
                "0x140002f20 (target8 step16), 0x14000a880..0xa8d7 (4 switch "
                "jump tables), and the 0x14000a060..0xa25f bit-pattern copies.",
            ],
        },
    }

    sections = [{"name": s["name"], "rva": hex(s["vaddr"]),
                 "raw_ptr": hex(s["raw_ptr"]), "raw_size": hex(s["raw_size"]),
                 "vsize": hex(s["vsize"])} for s in pe.sections]

    manifest = {
        "schema": "loly-tables-manifest/1",
        "generated_by": "tools/tables/extract_tables.py",
        "source_binary": {
            "name": "cls-lolz_x64.exe",
            "sha256": binary_sha,
            "size_bytes": binary_size,
            "image_base": hex(pe.image_base),
            "pe_machine": hex(pe.machine),
            "sections": sections,
        },
        "notes": [
            "All multi-byte values are little-endian interpretations of "
            "source bytes.",
            "Target C symbols are declared in src/c/lolz_tables.h and defined "
            "in src/c/lolz_tables.c.",
            "Encoder-only tables (lolz_x64.exe .rdata/.data, e.g. 0x14008e000 "
            "area) are out of scope for this decoder manifest.",
        ],
        "table_count": len(entries),
        "tables": entries,
        "cross_checks": cross_checks,
        "unresolved": [
            "0x140005a80..0x140005a97 (24 zero bytes): compiler-generated "
            "zero-store constant used by 0x140028a40 to clear the tail of "
            "the ldmf history ring; not a data table.",
            "0x140001000..0x14000109f (CRT _initterm pointer lists), "
            "0x140002fa0..0x140005a97 CRT/runtime strings and pointers, and "
            "0x14000a8e0.. CPUID feature-name data are not codec tables.",
            "Encoder-side tables in lolz_x64.exe (.rdata around 0x14008e000 "
            "and .data around 0x1400a2000) are out of scope for this decoder "
            "manifest.",
        ],
    }
    return manifest


def main(argv):
    bin_path = None
    out_dir = os.path.join(os.path.dirname(os.path.dirname(
        os.path.dirname(os.path.abspath(__file__)))), "src", "c")
    manifest_path = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                 "manifest.json")
    quiet = False
    args = list(argv)
    i = 0
    while i < len(args):
        a = args[i]
        if a in ("-h", "--help"):
            sys.stdout.write(__doc__)
            return 0
        if a == "--bin":
            i += 1
            if i >= len(args):
                die("--bin requires a path")
            bin_path = args[i]
        elif a == "--out-dir":
            i += 1
            if i >= len(args):
                die("--out-dir requires a directory")
            out_dir = args[i]
        elif a == "--manifest":
            i += 1
            if i >= len(args):
                die("--manifest requires a path")
            manifest_path = args[i]
        elif a == "--quiet":
            quiet = True
        elif a.startswith("-"):
            die("unknown option %s" % a)
        elif bin_path is None:
            bin_path = a
        else:
            die("unexpected extra argument %s" % a)
        i += 1

    if bin_path is None:
        bin_path = resolve_default_bin()
    if not os.path.isfile(bin_path):
        die("reference decoder binary not found: %s" % bin_path)
    with open(bin_path, "rb") as f:
        data = f.read()
    sha = hashlib.sha256(data).hexdigest()
    if sha != EXPECTED_SHA256 or len(data) != EXPECTED_SIZE:
        die("unexpected decoder binary: sha256=%s size=%d (expected %s size %d)"
            % (sha, len(data), EXPECTED_SHA256, EXPECTED_SIZE))

    pe = PEImage(data)
    tables_data = []
    # Extract and verify every table.
    for t in TABLES:
        n = table_len(t)
        raw = pe.read_va(t["va"], n)
        if len(raw) != n:
            die("short read for %s: %d != %d" % (t["symbol"], len(raw), n))
        # Round-trip numeric decode to guarantee LE byte identity.
        vals = decode_values(t, raw)
        if t["ctype"] == "uint8_t":
            assert bytes(vals) == raw
        else:
            fmt = {"uint16_t": "H", "uint32_t": "I", "uint64_t": "Q"}[t["ctype"]]
            assert struct.pack("<%d%s" % (len(vals), fmt), *vals) == raw
        check_table(t, raw)
        # Validate aliases stay in bounds and hash deterministically.
        for (ava, alen, asym, aoff, anote) in t["aliases"]:
            assert asym == t["symbol"]
            ab = pe.read_va(ava, alen)
            assert len(ab) == alen
            esz = TYPE_SIZES[t["ctype"]]
            assert aoff * esz + alen <= n, (t["symbol"], ava, aoff, alen, n)
            assert ab == raw[aoff * esz:aoff * esz + alen], \
                ("alias content mismatch", t["symbol"], hex(ava))
        tables_data.append((t, raw))

    # Verify the eight bit-pattern copies are identical (documented property).
    bitpats = [raw for (t, raw) in tables_data if t["check"] == "bitpat"]
    assert len(bitpats) == 8
    for b in bitpats[1:]:
        assert b == bitpats[0], "bit-pattern copy differs"

    # Verify coverage overlaps are only the documented ones.
    primary = sorted((t["va"], t["va"] + table_len(t), t["symbol"])
                     for t in TABLES)
    overlaps = []
    for j in range(1, len(primary)):
        a0, a1, an = primary[j - 1]
        b0, b1, bn = primary[j]
        if b0 < a1:
            overlaps.append((an, bn, b0, a1))
    allowed_overlap = {("lolz_ldmf_map_a_a716", "lolz_ldmf_map_b_a71e")}
    for an, bn, o0, o1 in overlaps:
        assert (an, bn) in allowed_overlap, \
            ("unexpected table overlap: %s [..0x%x) %s [0x%x..)" % (an, o1, bn, o0))

    h_text, c_text = emit_c(tables_data, sha)
    manifest = build_manifest(tables_data, pe, sha, len(data))
    manifest_text = json.dumps(manifest, indent=2, ensure_ascii=False) + "\n"

    # Write deterministically (no timestamps, fixed ordering).
    os.makedirs(out_dir, exist_ok=True)
    h_path = os.path.join(out_dir, "lolz_tables.h")
    c_path = os.path.join(out_dir, "lolz_tables.c")
    with open(h_path, "w", newline="\n", encoding="utf-8") as f:
        f.write(h_text)
    with open(c_path, "w", newline="\n", encoding="utf-8") as f:
        f.write(c_text)
    m_dir = os.path.dirname(os.path.abspath(manifest_path))
    if m_dir:
        os.makedirs(m_dir, exist_ok=True)
    with open(manifest_path, "w", newline="\n", encoding="utf-8") as f:
        f.write(manifest_text)

    if not quiet:
        total_bytes = sum(len(raw) for (_, raw) in tables_data)
        sys.stdout.write(
            "extract_tables: %d tables (%d source bytes), wrote:\n  %s (%d B)\n"
            "  %s (%d B)\n  %s (%d B)\n"
            % (len(tables_data), total_bytes, h_path, len(h_text.encode()),
               c_path, len(c_text.encode()), manifest_path,
               len(manifest_text.encode())))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
