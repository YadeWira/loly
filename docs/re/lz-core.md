# lolz v22c4b — core LZ token grammar and model structure (WP6)

Scope: the compressed-data decoder inside a chunk/block for `cls-lolz_x64.exe`
(PE32+ x86-64, SHA-256 `d92f7c60256509f74e36d9b5aab041fe44999b1a3910d70aa83c9d01f062ea29`).
This document covers the **LZ token grammar**, the decision/model state machine, literal/match/
data-symbol dispatch, ring/dictionary semantics, and the exact model tables/offsets used by
`0x140029700` (cm=1) and `0x140037790` (cm=0). Entropy primitives are summarized here but are
also WP5's remit; detection/DXT/raw model internals are WP7's remit; ldmf and block/record
framing are WP8's remit. References to those models below give the dispatch, model base and
exact bytes they consume/produce so WP7/WP8 can plug in.

Evidence: offline Ghidra 12.2 pseudocode in
`/mnt/IA_LAB/agentes/loly/work/pseudo_x64/functions/0x<VA>.c`, raw disassembly
`/mnt/IA_LAB/agentes/loly/work/wp1/dis.txt`, and binary table extraction scripts in
`/mnt/IA_LAB/agentes/loly/work/wp6/` (`extract_all.py`, `extract2.py`, `dump2.py`,
`codetables.py`, outputs `tables_full.txt`, `codetables_human.txt`). No binary was modified
and no shared REA session was used. Tags: **[C]** confirmed from pseudocode + disassembly
consistency, **[H]** inferred semantic label, **[?]** open.

---

## 1. Entropy coding conventions used by the LZ core

The block payload starts with a 4-byte little-endian rANS state `x`; the byte pointer `in`
starts at payload+4. All models are adaptive and feed the same `x`. Three primitive forms
appear in the LZ core; every call renormalizes independently:

```
renorm(15): while (x < 0x800000) x = (x << 8) | *in++;
renorm(14): while (x < 0x800000) x = (x << 8) | *in++;
```

Note the renorm threshold is `0x800000` for both precisions.

### 1.1 Binary decision, 14-bit (M = 0x4000)

`p` is a `uint16` probability of symbol 0 (`0..0x4000`). Used by the main token model
(`0x140029700:200-253`), match-class length bit (`0x140035820:439-485`), role/state bits
(`0x140036730:175-250`), and distance-final bits (`0x1400371d0:480-536`,
`0x140036b00:590-645`):

```
slot = x & 0x3fff;
if (slot < p) {                 // bit 0
    x = slot + (x >> 14) * p;
    p = (uint16)(p + ((0x4000 - p) >> 5));
} else {                        // bit 1
    x = x - (x >> 14) * p - p; // == ((x>>14)*(0x4000-p) + (slot-p))
    p = (uint16)(p - (p >> 5));
}
renorm();
```

### 1.2 16-symbol threshold model, 15-bit (M = 0x8000)

A 16-symbol model is **17 `uint16`** values with stride **0x22** bytes: 16 thresholds
`m[0..15]` followed by a fixed sentinel `m[16] = 0x8000` at +0x20. `m[0]` is normally 0.
The decoder finds the first `i ∈ 0..16` with signed `(int16)m[i] > (int16)slot` where
`slot = x & 0x7fff` is positive 0..0x7fff (when `i=16`, the implicit sentinel 0x8000 is the
high edge); `i=0` has low edge 0. It then uses `lo = (i ? m[i-1] : 0)`, `hi = (i<16 ? m[i] :
0x8000)`:

```
val = i - 1;                    // decoded symbol 0..15
x = (x>>15) * (uint32)(hi - lo) - (uint32)lo + slot;  // wraps mod 2^32
renorm();
```

Threshold update (C exact semantics, verified from `subw/psraw/paddw` at
`0x14002b9df..0x14002ba60`, and `0x1400364c0` etc.):

```
for j in 0..15:
    int16_t d = (int16_t)(uint16_t)(target_row[j] - m[j]);
    m[j] = (uint16_t)(m[j] + (d >> SHIFT));
```

`target_row` is a 16-entry `uint16` row (stride 0x20) selected by decoded symbol `val`.
Because the subtraction wraps at 16 bits and the shift is arithmetic, target values ≥0x8000
behave as "saturate just below 0x7fff" (e.g. target 0x8003 with current 0x7ff0 has
`diff = 0x13`, `0x13>>6 = 0`). The fixed sentinel at +0x20 is not updated (though the width
comparison for weight adaptation reads `m[16]` when `i=16`).

### 1.3 8-symbol threshold model, 15-bit (M = 0x8000)

Same mechanism with **8 thresholds + sentinel**: stride **0x12** bytes, thresholds
`m[0..7]` at +0..0x0e, sentinel `m[8]=0x8000` at +0x10; fallback `i=8` yields value 7.
Target rows are 8 `uint16` (stride 0x10). Used for length/sub-slot codes.

### 1.4 Uniform raw bits from the rANS state

When a distance slot or length code needs extra raw bits, the code extracts low bits of the
old state and shifts it right, then renormalizes:

```
k = nbits;
val = x & ((1 << k) - 1);       // old low bits
x >>= k;
while (x < 0x800000) x = (x << 8) | *in++;
```

This is rANS uniform-symbol decoding (`x = x>>k`, symbol = remainder). Used by
`0x1400364c0` (k = bitlen-3, result adds `val*8`) and `0x1400371d0`/`0x140036b00`
(k = bitlen-9, result adds `val<<5`).

### 1.5 Context mixing of 16-symbol models

cm=1 paths mix two 16-threshold models A and B with a 16-bit weight `w`:

```
mixed_th[j] = (uint16)( ((uint32)w * A[j] >> 16) +
                        ((uint32)(uint16_t)(0 - w) * B[j] >> 16) );   // paddw wrap
```

(disassembly `pmulhuw xmm5, xmm0; pmulhuw xmm3, xmm1; paddw`, where the second weight is
`psubw 0 - w`.) Weight update at `0x14002b971..0x14002b9b3`:

```
w_new = (uint16)(w - (w >> 4));
widthA = (uint16)(A[i] - A[i-1]);   // i = bsf index 1..16, sentinel included
widthB = (uint16)(B[i] - B[i-1]);
if (widthA >= widthB) w_new = (uint16)(w_new + 0xfff);
```

(the differ is on 16-bit values; `w` starts at 0x8000, initialized at model reset).

---

## 2. Decoder state struct and model buffers

`state` is the per-thread object allocated by `FUN_14003b8a0` (`0x14003b8a0`, size 0x1498
zeroed). The worker `FUN_140028a40` clears the first **0x4a8** bytes at every block-group
start (`0x140028a40:92`), then resets model buffers with `FUN_14003e430(&state->b50,
&options)` and `FUN_14003edb0(state->b90)` (`0x140028a40:95-96`). Consequently:

* adaptive models persist across chunks inside one block group,
* the dictionary/ring, distance history, model sub-state (`state+0x60`) and prior-chunk
  offset are reset per block group,
* ppos `state+0x58` (and `state+0x78`) are zeroed at block-group start.

### 2.1 LZ-relevant state fields

| offset | width | meaning | evidence |
|---:|---:|---|---|
| `0x00..0x54` | 22 × uint32 | distance cache/history, values are **distance-1**: slots 0..3 = rep0..3; slots 4..16 extended; slots 17..20 normal-match ring; slot 21 normally sentinel/dummy. Overlaps rep array 0x44..0x50 at slots 17..20. | `0x140035820:628-673,755-787`, `0x140029700:256,663` |
| `0x58` | uint32 | output position: low 24 bits offset in current 16 MiB block, high 8 bits block index | worker `0x140028a40:306`; main loop indexing |
| `0x60` | uint32 (byte used) | literal/model sub-state 0..15, carried across chunk calls in block | `0x140029700:162,659,1819` |
| `0x64` | byte | current chunk type (clamped to 0x24 by decoder; worker stores raw type first) | `0x140028a40:316`; `0x140029700:153-157` |
| `0x65` | byte | previous chunk type for chunk-header reuse flag | `0x14003afc0` |
| `0x68` | qword ptr | row pointer `&0x140005b40[min(type,0x24)*0x10]` | `0x140029700:160` |
| `0x70` | qword ptr | state lookup `&0x140005ac0` | worker `0x140028a40:94`; main `0x140029700:199` |
| `0x78` | int64 | output offset accumulator used by ldmf branch and advanced by bytes produced | `0x140029700:182,1758` |
| `0x80` | byte/uint | last output byte saved at decoder return | `0x140029700:1818` |
| `0x84` | uint | bytes produced in current chunk (worker loop condition and accounting) | `0x140029700:1755` |
| `0x88..0x487` | 256 uint | rolz per-byte occurrence counters (used only when `rt != 0`) | `0x140029700:645-655` |
| `0x4a8..0x4af` | qword | `state->prev_block_base` (aliases `base[block_count-1]`; with array at 0x4b0, index `c8` gives previous block's base) | `0x14003b8a0:106`; `0x140029700:170,187` |
| `0x4b0..` | qword[n] | 16 MiB dictionary block base pointers; n = block count | `0x14003b8a0:96,103-106`; worker/main |
| `0x8b8` | int | dictionary block count (dict bytes / 0x1000000) | `0x14003b8a0:102`; main `:167` |
| `0x8c8` | int64 | ldmf next-limit (used only in ldmf branch) | `0x140029700:1521` |
| `0xb38` | ptr | pointer to current chunk compressed payload (first 4 bytes rANS state, then byte stream) | worker `0x140028a40:410`; main `:151-158` |
| `0xb40/0xb48` | uint32/ptr | chunk-header rANS state and byte stream pointer | worker/main header decode |
| `0xb50` | ptr | base model buffer (size 0xe5fe8) | b8a0; 3e430 |
| `0xb58` | ptr | literal model buffer (size 0x1b96c0; allocated iff `lm < 3`) | b8a0; 3e430 |
| `0xb60` | ptr | buffer allocated for lm=1/3 (0x992200) or lm=2/4 (0x3420000); **not referenced by any LZ/detection function found in this binary** | b8a0; `grep` |
| `0xb68` | ptr | rolz model buffer, allocated iff `rt != 0`, size `(rd+0x2000)*2 + 0x9c4c2` | b8a0; 3e430:517 |
| `0xb70` | ptr | context/predictor model buffer (size 0x2a7c00) | b8a0; 3db50 |
| `0xb78` | ptr | raw-graphic token model buffer (size 0x207800) | b8a0; 3cee0 |
| `0xb90` | ptr | chunk-header model buffer (size 0x4a5c) | b8a0; 3edb0 |
| `0xb98` | uint | `max(position_mask, 7)` written by worker (`c39` is mask) | worker `0x140028a40:329-335` |
| `0xba0` | ptr | rolz distance slot table (heap 0x8a0), built when `rt != 0` | b8a0: after `c90` arrays |
| `0xbc0` | ptr | length-code table from `0x14000a6d7` (`{base,bitlen}` 8-byte entries) | b8a0 |
| `0xbe0` | ptr | distance-slot table from `0x14000a6e7` (32 entries, range to 0x7fffffe0) | b8a0 |
| `0xc00` | ptr | byte/symbol table from `0x14000a706` (range 0x100), used by raw model helpers | b8a0 |
| `0xc20` | uint32 | dictionary size bytes = header dict code << 24 | b8a0 |
| `0xc24` | byte | `cm` header bit30: 1 → `0x140029700`, 0 → `0x140037790` | b8a0; worker `0x140028a40:419-425` |
| `0xc25` | byte | header bit29 (internal flag; initialized from header; not used in LZ loop) | b8a0 |
| `0xc28` | uint | `rd = rdcode*0x800 + 0x800` (rolz window / occurrence table size; default 0x10000) | b8a0 |
| `0xc2c` | byte | ldmf flag (header byte8 bit0) | b8a0 |
| `0xc34` | byte | `rt` (header w1[12:11]): rolz mode flag; gates per-byte position tables and b68 allocation | b8a0; main `:645,769` |
| `0xc35` | byte | `lm` (literal model option; controls b58/b60 allocation) | b8a0 |
| `0xc36` | byte | `dmX` (DXT color model option; passed to case 2 predictor) | b8a0; main `:1055` |
| `0xc37` | byte | `dmY` (DXT alpha model option; passed to case 0 predictor) | b8a0; main `:958` |
| `0xc38` | byte | `gm` (raw graphic model option, low bits used by 1/2/3/4-byte decoders) | b8a0 |
| `0xc39` | byte | position-context mask `(1<<pc)-1`; overwritten per chunk by `0x140005a98[type]` if type<0x25 | b8a0; worker `:327` |
| `0xc3a` | byte | `8 - bm` (match-flag rep0-lit context shift) | b8a0 |
| `0xc3c` | byte | `8 - blo` (literal-high o1 context shift) | b8a0 |
| `0xc3d` | byte | `8 - blr` (literal-high rep0lit context shift) | b8a0 |
| `0xc3e` | byte | `8 - bll` (literal-low o1 context shift) | b8a0 |
| `0xc3f` | byte | `8 - bc` (context mixer o1 shift) | b8a0 |
| `0xc41` | byte | `mtt` header bit31 | b8a0 |
| `0xc42` | byte | thread count (`mt-1 +1`) | b8a0 |
| `0xc44` | uint | `(mtbcode*2 + 2) MiB` block size bytes | b8a0 |
| `0xc50` | int64 | negative of current chunk's logical byte size `C * unit` (0 for types 12..15/raw); used by predictors to read same-offset bytes of previous chunk (`pos + c50`) | worker `0x140028a40:317-325`; predictors |
| `0xc90..` | ptr[2*128] | rolz per-byte occurrence-position arrays (allocated only if `rt != 0`), size `2*rd*4` each | b8a0 |
| `0xe5fe0` | 3 × uint16 | persistent per-block small state values `[0x2000, 0x6000, 0]` stored at end of b50; read into `local_128` at main entry and stored back at return; used by predictors/case 7? (see §7) | 3e430: `b50+0xe5fe0`; main `:152,1820` |

Header bit-to-field mapping is in `encoder-options.md` §3.1; note in particular the decoder
names these fields `c3a=8-bm`, `c3c=8-blo`, `c3d=8-blr`, `c3e=8-bll`, `c3f=8-bc`, and options
default `bm=4, bc=4, bll=8, blr=4, blo=8, pc=2, cm=1, rt=0, lm=0`.

### 2.2 b50 base model layout (0xe5fe8)

Initialized by `FUN_14003e430` + `FUN_14003c9d0`; all 16-symbol models are `0x22` stride
(17 `uint16`) and initialized uniform with `[0, 4*0x200, ..., 15*0x200, sentinel 0x8000]`
except noted.

| range (relative b50) | model kind / count | indexing used by LZ core | init / target / shift |
|---|---|---|---|
| `0x00000..0x01240` | 73 contexts ×16 states ×2 binary probs (`0x40` per ctx) | token 3-way model: `b50 + ctx*0x40 + state*4`, probs at +0 and +2 | init 0x2000; 14-bit update shift 5; no target table |
| `0x01240..0x0ad60` | 0x490 16-sym models (0x22) | match-class model A (`0x140035820`): `b50+0x1240 + ctx*0x220 + state*0x22`; cm=0 initial class uses same offset directly | uniform16; target `0x140001f00/1f10`, shift 6 |
| `0x0ad60..0x1bd60` | 0x800 16-sym models (0x22) | match-class model B (cm=1): `b50+0xad60 + ((rep0lit>>c3a)&0x3f)*0x440 + bitlen(state[0])*0x22` | uniform16; target `1f00/1f10`, shift 6 |
| `0x1bd60..0x1c560` | 0x40 ×0x20 weights (16 states u16 each) | match-class mixer weights: `b50+0x1bd60 + ((last>>c3f)&0x3f)*0x20 + state*2` | init 0x8000; adaptive weight rule |
| `0x1c560..0x1c560+0x510` | 72 ×8-sym models (0x12) | match class1 first code: `b50+0x1c560 + ctx*0x12` (plus ctx=0x48 single model at +0x510, see next) | uniform8 (0x140001160), target `0x1400011a0`, shift 6 |
| `0x1ca70..0x1ca82` | 1 ×8-sym model (0x12) | slot for ctx=0x48 at `b50+0x1ca70` (address `b50+0x1c560+0x48*0x12`) | uniform8; same target as above |
| `0x1ca82..0x21ca2` | 0x490 8-sym models | class1 second code: `b50+0x1ca82 + ctx*0x120 + (state>9)*0x90 + code1*0x12` | uniform8; target `0x140002f20`, shift 7 |
| `0x21ca2..0x225c2` | 73 ×0x20 bytes = 16 binary probs | case2 length flag: `b50+0x21ca2 + ctx*0x20 + (state==0)*2 + ((bitlen(dist)+1)&~3)` | init 0x2000; 14-bit shift 5 |
| `0x225c2..0x22a46` | 34 16-sym slots (`0x11` pairs of 0x44) | cm=1 case2 distance model base (371d0): slot0 = A; slots 2..33 = B per bitlen; weights at +0x484 | uniform16; target `0x140002980/2990`, shift 5 at top |
| `0x22a46..0x22a66` | 16 weights u16 | 371d0/36b00 weight: `param4+0x484 + state*2` | init 0x8000 |
| `0x22a66..0x22ea6` | 0x10 pairs 16-sym = 32 slots | 371d0/36b00 second-level distance model: `param4+0x4a4 + slot*0x22` (371d0 uses 0..15; 36b00 uses 0..30) | uniform16; target `1f00/1f10`, shift 6 |
| `0x22ea6..0x272a6` | 0x100 pairs 16-sym = 512 slots | third-level distance model: `param4+0x8e4 + extra*0x440 + slot*0x22` | uniform16; target `0x140001c00/1c10`, shift 7 |
| `0x272a6..0x276a6` | 0x20 ×0x20 binary-prob blocks | final distance bit: `param4+0x4ce4 + extra*0x40 + slot*2` | init 0x2000; 14-bit shift 5 |
| `0x276a6..0x311c6` | 0x248 pairs 16-sym | case3 length model A: `b50+0x276a6 + ctx*0x220 + (state==0)*0x22 + (bitlen(dist)/4)*0x44` | uniform16; target `1f00/1f10`, shift 6 |
| `0x311c6..0x313e6` | 8 pairs 16-sym fixed | case3 length escape model (364c0 param5): `b50+0x311c6 + (bitlen(dist)/4)*0x22` | uniform16; target same |
| `0x313e6..0x3186a` | 34 slots (0x11 pairs) | cm=1 case3 distance model base (36b00) | uniform16; target `2980/2990`, shift 5 at top |
| `0x3186a..0x3188a` | 16 weights u16 | 36b00 weight: `param4+0x484+state*2` | init 0x8000 |
| `0x3188a..0x31cca` | 0x10 pairs (32 slots) | 36b00 second-level model | uniform16; target `1f00/1f10` shift 6 |
| `0x31cca..0x360ca` | 0x100 pairs (512 slots) | 36b00 third-level model | uniform16; target `1c00/1c10` shift 7 |
| `0x360ca..0x364ca` | 0x20 ×0x20 binary probs | 36b00 final distance bit | init 0x2000; 14-bit shift 5 |
| `0x364ca..0x3ffea` | 0x248 pairs 16-sym | case10 selector model (and case4-10?): `b50+0x364ca + ctx*0x220 + state*0x22`; only used by case10 special decode | uniform16; target `1f00/1f10`, shift 6 |
| `0x3ffea..0x4a42a` | 0x490 pairs 8-sym (0x24 stride) | case4-10 length 8-sym: `b50+0x3ffea + ctx*0x240 + state*0x24 + flag*0x12` | uniform8; target `0x140002f20`, shift 7 |
| `0x4a42a..0xe562a` | 0x2480 pairs 16-sym | case4-10 extra length model (364c0 param4): `b50+0x4a42a + ctx*0x2200 + state*0x22 + flag*0x220` | uniform16; target `1f00/1f10`, shift 6 |
| `0xe562a..0xe5fba` | 0x24 pairs 16-sym | case4-10 extra length escape (364c0 param5): `b50+0xe562a + flag*0x22` | uniform16; target same |
| `0xe5fba..0xe5fe0` | fixed 16-sym model at 0xe5fba (16 thresholds+0x8000 sentinel) | not directly referenced in LZ core; initialized uniform16 | uniform16 (0x140001ec0) |
| `0xe5fe0..0xe5fe8` | 3 state `uint16`: 0x2000, 0x6000, 0 | persistent predictor state; read at main entry, written at return, not modified by LZ loop | 3e430 |

### 2.3 b58 literal model layout (0x1b96c0, only when lm<3)

| range | model kind / count | indexing in literal path | init / target / shift |
|---|---|---|---|
| `0x00000..0x26c80` | 73 ctx ×64 models 16-sym | high-nibble A: `b58 + ctx*0x880 + (rep0src >> (8-blr))*0x22` | uniform16; target `1f00/1f10`, shift 6 |
| `0x26c80..0xc1e80` | 73 ctx ×256 models 16-sym | high-nibble B: `b58+0x26c80 + ctx*0x2200 + (last >> (8-blo))*0x22` | uniform16; target `1f00/1f10`, shift 6 |
| `0xc1e80..0xe6680` | 64 ×73 ×16 weights u16 | high weights: `b58+0xc1e80 + (last>>(8-bc))*0x920 + ctx*0x20 + state*2` | init 0x8000 |
| `0xe6680..0xf9cc0` | 73 ctx ×32 models 16-sym | low-nibble A: `b58+0xe6680 + ctx*0x440 + lowctx*0x22` | uniform16; target `1c00/1c10`, shift 7 |
| `0xf9cc0..0x194ec0` | 73 ctx ×256 models 16-sym | low-nibble B: `b58+0xf9cc0 + ctx*0x2200 + (last>>(8-bll))*0x22` | uniform16; target `1c00/1c10`, shift 7 |
| `0x194ec0..0x1b96c0` | 64 ×73 ×16 weights u16 | low weights: `b58+0x194ec0 + (last>>(8-bc))*0x920 + ctx*0x20 + state*2` | init 0x8000 |

In the cm=0 decoder (`0x140037790`) only the A regions are accessed; the B regions and
weights are initialized but remain unused.

### 2.4 b68 rolz model layout (only allocated/used if rt != 0)

Size = `2*(rd+0x2000) + 0x9c4c2`; initialized in `FUN_14003e430:517-652`. Regions:

| range | layout |
|---|---|
| `0x00000..0x9b200` | 73 ctx ×256 slots 16-sym (0x22); case11 length model A: `b68 + ctx*0x2200 + state*0x22` (uniform16) |
| `0x9b200..0x9bb90` | 0x24 pairs 16-sym (0x44); case11 length escape model (`b68+0x9b200`) |
| `0x9bb90..0x9bbb2` | fixed 16-sym model (uniform16, sentinel at 0x9bbb0) |
| `0x9bbb2..0x9bcc2` | 8 ×16-sym models (row stride 0x22) for `0x140036730` distance-slot rows (context = min(bitlen(len),7)) |
| `0x9bcc2..0x9c4c2` | 8 ×0x100 byte rows of 14-bit binary probabilities (slot==15 tree) |
| `0x9c4c2..end` | `2*(rd+0x2000)` bytes of 14-bit binary probabilities indexed by `base*2 + node*2` (distance bit tree, table 0xba0) |

### 2.5 b70/b78/b90 (summary; WP7/WP5 own internals)

* `b70` (0x2a7c00) is initialized by `FUN_14003db50`; it holds many 8/16-symbol and
  binary-probability regions consumed by context/predictor helpers. Observed fixed bases
  from LZ loop helpers: `0x285c00` in `0x14002bde0` (case4, size through ~0x2a7c00),
  `0x1f0f80 + k*0x12990` in `0x140033990`, `0xa6800 + k*0x2480` and `0x1240` in
  `0x1400319f0`, `0x12000`/`0x1400011a0` in `0x140033990`; `0x1400353a0`, `0x140033130`,
  `0x1400363xx` receive the b70 pointer in a small context struct and dispatch predictor
  routines through pointer tables at `0x140002d80..0x140002e50`. Exact internal model
  semantics belong to WP7.
* `b78` (0x207800) is initialized by `0x14003cee0` into four sub-buffers used by the
  1/2/3/4-byte raw-graphic token decoders at bases `0x0`, `0x23a38`, `0x71ea0`,
  `0xee738`; each contains 16-symbol model arrays (init uniform16 at many offsets),
  weights, and binary probability blocks; dispatch uses function-pointer tables
  `0x140002b80..0x140002cd0` based on the persistent 16-bit selector at b50+0xe5fe4.
* `b90` (0x4a5c) is the chunk-header model reset by `0x14003edb0`: first-flag binary
  state at model+uVar24*2, 16-symbol type model at +0x10, size A 16-symbol at +0x54,
  size B at +0x1900, size C at +0x31ac (see decoder-map §3.1, WP5).

Finally, `local_128` in `0x140029700` is loaded from `b50+0xe5fe0` (8 bytes = three
`uint16` state values) and stored back at return; `&local_128+2` is passed to case0
(0x1400351c0) and `&local_128+4` to cases5..8.

---

## 3. Chunk framing as seen by the LZ core (worker context)

`FUN_14003afc0(state, out[4])` decodes one chunk header from the chunk-header rANS stream
(`state+0xb40`, `state+0xb48`), returning:

* `out[0]` = chunk type (0..63), obtained via 2-state reuse flag then 16-symbol code:
  first symbol u → `0x14000a6a7[u]` (u 0..14; table values 0..8,12..15,63,62), u==15 →
  second 16-symbol symbol v → `0x14000a6b7[v]` (16..19,32..36). (Confirmed from
  `0x14003afc0` and table dump.)
* `out[1]` = A = number of **decoded bytes** the main LZ decoder must produce.
* `out[2]` = B = number of **compressed payload bytes** the worker advances in the data
  record buffer (for raw type 0x3f, B=A and bytes are copied verbatim).
* `out[3]` = C = optional element count decoded when `type<0x10` and
  `0x14000a6c7[type]!=0` (for types1..7/16.. etc). Worker computes `unit` as:
  `type` for 1..4; `{2,4,4,4}[type-5]` for 5..7; else 1, and sets
  `state+0xc50 = -(C*unit)`. For types 12..15 and type 63 C is 0. Exact relation between
  A and C*unit (in valid streams A should equal C*unit for these coded types) is a WP3/WP8
  verification item.

Worker loop (`FUN_140028a40:305-431`): for each chunk, sets
`state+0xb38 = block_buffer + consumed_offset`, calls `0x14003afc0`, updates context mask:
`if (type < 0x25) state+0xc39 = 0x140005a98[type]`, then calls
`0x140029700(state, A)` if `state+0xc24 != 0`, else `0x140037790(state, A)` (type 0x3f
raw is copied directly without calling the LZ decoder). It advances the input cursor by B
and loops until `state+0x84` reaches block target. Models are **not** reset between chunks
inside a block group.

Chunk type effects inside the LZ decoder:

1. Type byte at `state+0x64` is clamped to `min(type,0x24)` and selects row pointer
   `state+0x68 = &0x140005b40[clamped*0x10]`.
2. Position context mask `state+0xc39` was set by worker from `0x140005a98[type]` for
   type<0x25 (values 0,1,3,7,15; default header pc mask if type≥0x25). Note chunk types
   ≥0x25 keep the previously active mask (including across chunks) because worker only
   updates on type<0x25.
3. `state+0xc50` gives the previous-chunk offset used by predictors for cross-chunk
   contexts (zero for types12..15).

---

## 4. Main LZ decode loop (`0x140029700` cm=1, `0x140037790` cm=0)

Signature: `int decode_main(state*, long long nbytes)`; returns 0. Both functions are
identical structurally except where noted in §4.5; the pseudocode below uses cm=1 names.

### 4.1 Setup and ring segmenting

```
x = *(uint32*)(*(void**)&state->b38);       // rANS state
in = *(uint8**)(state->b38) + 4;            // byte stream after 4-byte seed
state->type = min(state->type, 0x24);
row = &table_5b40[state->type * 16];
remaining = nbytes;
do {
    ppos = state->ppos;                     // 0x58 uint32
    block_idx = ppos >> 24;
    if (block_idx >= state->block_count) block_idx = 0;
    block_base = state->block_base[block_idx];       // 0x4b0 array
    prev_block_end = state->prev_block_base[block_idx] + 0x1000000; // 0x4a8/0x4b0 alias
    pos = ppos & 0xffffff;
    last_byte = (pos == 0) ? *(uint8*)(state->block_base[block_idx] + 0xffffff)
                           : block_base[pos-1];
    segment_end = min(remaining + pos, 0x1000000);
    start_neg = -pos;
    if (pos < segment_end) {
        ... token loop while (pos < segment_end) ...
    }
    produced = start_neg + pos;             // bytes produced in this 16 MiB block
    state->ppos += produced;
    state->produced_total += produced;      // 0x84
    state->output_offset += produced;       // 0x78
    remaining -= produced;
    if (overrun_crossed_block(pos > 0x1000000)) { copy tail into wrapped block? }
} while (remaining != 0);
state->last_byte_0x80 = last_byte;
state->lit_state = model_state;             // 0x60
*(uint64*)(b50+0xe5fe0) = saved_128;
return 0;
```

`remaining` must be exactly the chunk's A field; the loop emits exactly `nbytes` bytes
and stops. `pos` may cross 0x1000000 inside one final match token; lines
`0x140029700:1759-1815` copy the overflow (`pos & 0xffffff` bytes) from
`block_base + 0x1000000` to `state->block_base[ppos_new_hi]` if the physical next block is
not adjacent (dictionary wraps). The block count is used to wrap source addresses when
`pos - distance` is negative (`+block_count` index correction). There is **no validation**
of distances/lengths against block bounds or remaining output; malformed streams can read/
write out of bounds or hang (see §4.6).

### 4.1a Corrections found for loly 0.5.0 (override the text and pseudocode where they differ)

* **Previous byte at a 16 MiB block start** (`pos == 0`): it is the last byte of
  the *previous* block, or of the dictionary for the first block:
  `ring[(block_idx * 0x1000000 + dict_bytes - 1) % dict_bytes]`. It is not
  `block_base[block_idx] + 0xffffff`.
* **Special-token tail writes:** the 3-byte token (state 7) is stored with a
  4-byte write and the 6-byte token (state 1) with an 8-byte write. The 1 or 2
  bytes after the token are zeroed in the ring (not output). The write is linear
  and does not wrap at the end of the dictionary.
* **Match copies across a block end:** a source that starts in an earlier 16 MiB
  block and runs past its end is copied in 16-byte steps, leaving up to 15 junk
  bytes after the match.
* **States 9..13** (chunk types 32..36, `-dtf1`) code the second outcome bit like
  states 0..8; they select no special model. Only state 99 skips it.
* **ldmf pieces:** the field allows 65535 bytes, but the decoder reads pieces
  swapped to its temp file through a 32 KiB buffer and crashes on longer ones;
  the original packer stays at or below 32767.
* A token running past the chunk end makes the original loop forever.

### 4.2 Token start: context selection and 3-way outcome

At each token, the literal/dictionary model context is computed. `pos_context_mask =
state->c39` (0,1,3,7,15):

```
pos_idx = (pos - chunk_start_pos) & mask;      // in code: (pos + (-ppos_at_entry)) & mask
ctx = row[min((pos + neg_ppos_start) & mask)] ; // byte 0..0x48
model_state = state->0x60 (0..15)
state_id = table_5ac0[ctx] ;                   // 0..13, or 99 sentinel
token_entry = &b50[ ctx*0x40 + model_state*4 ];
decode binary14(p1 = entry[0]) -> b1        // slot < p1 => bit0, else bit1
if (b1 == 1) outcome = 1 (match)
else if (state_id == 99) outcome = 0 (literal)
else decode binary14(p2 = entry[1]) -> b2; outcome = (b2 ? 2 : 0)
```

So: bit1 → match (class decoded by match decoder); bit0 + second-bit0 → literal;
bit0 + second-bit1 → data-symbol model chosen by `state_id` (0..8). `state_id==99`
(contexts 0x01..0x1e and many sparse contexts) disables the data-symbol branch.
`state_id 9..13` (contexts 0x41,0x45,0x46,0x47,0x48 from chunk types 32..36) has no
case in the switch; valid streams presumably never select outcome 2 there (open item).

`ctx` table rows (`0x140005b40`, 16 bytes each; index is position mask index) and
`state_id` mapping (`0x140005ac0`): see §6. Row values are 0..0x48; table5ac0 non-default
entries: `0x1f→2, 0x23→3, 0x27→4, 0x2f→0, 0x31→1, 0x37→5, 0x38→6, 0x3a→7, 0x3d→8,
0x41→9, 0x45→10, 0x46→11, 0x47→12, 0x48→13`; 0x01..0x1e and all absent entries → 99;
0x49..0x63 are 0 (not produced by any row).

### 4.3 Literal byte path (outcome 0)

Two 4-bit nibbles; each is a context-mixed 16-symbol decode (cm=1) or single-model decode
(cm=0). Let:

```
last   = last output byte (uVar41)
rep0s  = byte at (pos - history[0] - 1) with block wrap   // "rep0lit" source byte
          // main code reads it into bVar6 before literal path
ctx    = context id from 4.2 (0..0x48)
```

**High nibble** (cm=1, `0x140029700:273-451`):

```
A = b58 + ctx*0x880  + (rep0s >> (8-blr))*0x22
B = b58 + 0x26c80 + ctx*0x2200 + (last >> (8-blo))*0x22
W = b58 + 0xc1e80 + (last >> (8-bc))*0x920 + ctx*0x20 + model_state*2
mixed = mix16(A,B,W)
hi = decode16(mixed) -> 0..15; update models A/B and weight W (target 1f00/1f10, shift6)
```

**Low nibble** (`0x140029700:458-644`):

```
if (hi != (rep0s >> 4)) lowctx = hi;          // 0..15
else                    lowctx = 0x10 + (rep0s & 0xf); // 16..31
A = b58 + 0xe6680 + ctx*0x440 + lowctx*0x22
B = b58 + 0xf9cc0 + ctx*0x2200 + (last >> (8-bll))*0x22
W = b58 + 0x194ec0 + (last >> (8-bc))*0x920 + ctx*0x20 + model_state*2
mixed = mix16(A,B,W)
lo = decode16(mixed) -> 0..15; update A/B/W (target 1c00/1c10, shift7)
byte = (hi << 4) | lo
```

Write `byte` to `block_base[pos]`; `pos++`; `last = byte`; `model_state =
table_a260[model_state]` (literal transition, 0x14000a260 table). `uVar41` holds `last`.

cm=0 (`0x140037790:227-430`): identical context formulas using only model A for each
nibble, no B/weights, same target/shift (`1f00/1f10` shift6 for high, `1c00/1c10` shift7
for low). Model A for high is `b58+ctx*0x880+(rep0s>>(8-blr))*0x22`; low is
`b58+0xe6680+ctx*0x440+lowctx*0x22`.

If `rt != 0`, main also updates per-byte occurrence tables at `state+0x88/0xc90` for the
emitted literal (lines 645-656); not part of pure LZ.

### 4.4 Match path (outcome 1)

Before calling the match decoder, main computes `rep0s = *(byte*)(pos - history[0] - 1)`
(wrapped) and calls:

```
length = FUN_140035820(state, &x, &in, ctx, (byte)last,
                       model_state, rep0s, history[0], state, &new_state, &dist_minus1)
// cm=0: FUN_140039ae0(state, &x, &in, ctx, (byte)last, model_state, rep0s,
//                     history[0], state, &new_state, &dist_minus1)
dist = dist_minus1 + 1
```

`ctx` is the same 0..0x48 context id from 4.2 (passed as param4); main obtains
`new_state` (param10) and `dist_minus1` (param11). It sets `model_state = new_state` and
copies `length` bytes forward from `source = pos - dist` (with 16 MiB ring wrap and
overlap-safe byte semantics; optimized SIMD paths for non-overlap/block-crossing). It
updates `last` to the last copied byte; `pos += length`; if `rt != 0` it also updates
rolz distance history/occurrence tables. No bounds check on `length` vs remaining/pos.

The full match grammar is in §5.

### 4.5 Data-symbol path (outcome 2): 9 direct cases

Dispatch on `state_id = table_5ac0[ctx]` (0..8); each case writes a fixed number of bytes
to `block_base[pos]` and advances `pos`. All set `model_state = table_a2a0[state_id]` = 15
(`0x0f`) after the call (the table is all 0x0f).

| state_id | helper | output bytes / store | model / context arguments | return used for `last` |
|---:|---|---:|---|---|
| 0 | `0x1400351c0` (cm1) | 2 (stores `uint16`) | state, b70 via `0x1400353a0`, `dmY` = byte `state+0xc37`, shared u16 `b50+0xe5fe2` (`&local_128+2`) | low/high byte: `(ret>>8)` as last |
| 1 | `0x140033770` → `0x140033990` | 6 (stores 8-byte qword, advances 6) | state, b70 model via 33990; no dm arg | bits 40..47 (`ret>>40`) |
| 2 | `0x140033130` | 4 (stores uint32) | state, b70, `dmX` = byte `state+0xc36`, shared u16 `b50+0xe5fe0` | bits 24..31 |
| 3 | `0x140031740` → `0x1400319f0` | 4 (stores uint32) | state, b70 | bits 24..31 |
| 4 | `0x14002bde0` (cm0: wrapper `0x1400399a0`) | 8 (stores qword from `local_1b4`) | state, b70; context struct: 4 bytes at pos-16, 4 bytes at pos-12, 4 bytes at `(pos + state->0xc50 + 4)`, and nonzero flag `state->0xc50` | bits 56..63 |
| 5 | `0x140030f10` | 1 (helper writes byte) | model base `b78+0`, shared u16 `b50+0xe5fe4` | `ret & 0xff` |
| 6 | `0x140030410` | 2 (helper writes 2 bytes) | model base `b78+0x23a38`, shared u16 `b50+0xe5fe4` | `(ret & 0xffff)>>8` |
| 7 | `0x14002f940` | 3 (helper writes 3 bytes) | model base `b78+0x71ea0`, shared u16 `b50+0xe5fe4` | `(ret>>16)&0xff` |
| 8 | `0x14002ed20` | 4 (helper writes 4 bytes) | model base `b78+0xee738`, shared u16 `b50+0xe5fe4` | `(ret>>24)&0xff` |

For cases5..8 the helper itself stores its N-byte little-endian output via
`base+pos` (main's `local_60`/`uVar35`) and returns the packed value (used only for the
`last` context byte). `0x14002bde0` returns its 8-byte result via the context struct buffer;
`local_1b4` is the 8-byte output stored at `block_base+pos` and advanced by 8. For cases0..4
main stores the returned short/uint/qword directly.

Detailed semantics of those 9 models (raw 8/16/24/32, DXT/color predictors, context mixing,
function-pointer tables `0x140002b80..0x140002e50`) are WP7 scope. The LZ-core contract is
exactly the table above: output byte count, model base/offset, arguments, `last` update,
and `model_state=15` transition.

### 4.6 Token loop control, state transitions, error behavior

`state+0x60` (model_state, 0..15) transitions:
* literal: `table a260` (16 bytes):
  `[0,0,0,0,1,2,3,4,5,6,7,8,9,7,8,0]`
* match class 0 (short rep): `table a290` (values 0x0c for states0..9, 0x0e for 10..14,
  0x0c for15)
* match class 1/2/3/11: `table a270` (0x0a, 0x0d, 0x0a)
* match class 4..10 and 12..15: `table a280` (0x0b, 0x0e, 0x0b)
* data-symbol outcome (all cases0..8): `table a2a0` = 0x0f
* ldmf branch: `table a2b0` = 0x0d

The match tables encode "recent-match history compression": states 0..9 represent
literal-run decay, match transitions jump to 10..15, literal transition reduces toward 0
(see §6 table dump).

Loop termination: after each token execution `pos` advances by 1..length; the inner loop
condition is `while (pos < segment_end)` where `segment_end = min(pos_start + remaining,
0x1000000)`. When `remaining` reaches 0 after the block segment update, decoder returns.
Because tokens are decoded atomically, the last token can overshoot `segment_end` (and
`remaining`); the original has no clamp/check. There is no `in` end check either.

Malformed-input hazards in original (all confirmed by absence of checks; loly should guard):
* no check that `dist ≥ 1` or `dist ≤ dictionary size`; source wrap uses block_count only
  when negative and can underflow/overrun memory; copy loops trust `length`;
* no check `pos + length ≤ chunk A` or block boundary; destination can overrun;
* `state_id 9..13` with outcome 2 hits switch default (no output, no position advance →
  possible infinite loop / desync; valid streams should avoid);
* rANS reads ignore the B compressed-length bound;
* thresholds/length decode can produce huge values if stream corrupted; targets don't clamp.
* The dictionary block-end `4a8` alias assumes block array preceded by wrap block pointer;
  for multi-block dictionaries behavior matches the overlap arithmetic above but should be
  re-verified against oracle with `-d32m/-d64m` multi-block streams.

---

## 5. Match token decoder (`FUN_140035820`, cm=1; `FUN_140039ae0`, cm=0)

Inputs: state, rANS/in, `ctx` (0..0x48), `last` byte, `model_state` 0..15,
`rep0s` byte at pos-history[0]-1, `rep0_dist = history[0]`, state ptr. Outputs:
`length` (return value), `*new_state` (param10), `*dist_minus1` (param11).

### 5.1 Match-class symbol

cm=1 (35820): decode a 16-symbol class from context-mixed models:
* A: `b50+0x1240 + ctx*0x220 + model_state*0x22`
* B: `b50+0xad60 + ((rep0s >> (8-bm)) & 0x3f)*0x440 + bitlen(rep0_dist)*0x22`
* W: `b50+0x1bd60 + ((last >> (8-bc)) & 0x3f)*0x20 + model_state*2`
* target `0x140001f00/1f10` shift 6; mix/update weight as §1.5.
cm=0 (39ae0): decode 16-symbol directly from model A only
(`b50+0x1240+ctx*0x220+model_state*0x22`), target 1f00/1f10 shift 6, no B/weight.

Class symbol `k` = 0..15; switch on k:

### 5.2 Match class table

| k | meaning | length | distance-1 source | history update | new state |
|---:|---|---|---|---|---|
| 0 | short rep0 | 1 | `history[0]` | none | a290 |
| 1 | short new match | 2 | 2×8-sym codes → 0..63 (actual distance 1..64) | push new into slots17..20 | a270 |
| 2 | new match len3/4 | binary flag: 3 if 0, 4 if 1 | `371d0` (cm1) / `3ab00` (cm0), 16-slot distance model (max slot15) | push new | a270 |
| 3 | new match len≥5 | `364c0(...) + 5` | `36b00` (cm1) / `3a540` (cm0), 31-slot general distance model | push new | a270 |
| 4 | rep slot0 | 3..10, if 10 then `10 + 364c0(extra)` | `history[0]` | index0 → no shift; flag=0 | a280 |
| 5 | rep slot1 | same as 4 | `history[1]` | MTF shift slots0..1, put old[1] at0 | a280 |
| 6 | rep slot2 | same | `history[2]` | MTF shift slots0..2 | a280 |
| 7 | rep slot3 | same | `history[3]` | MTF shift slots0..3 | a280 |
| 8 | rep slot17 | same | `history[17]` | special full MTF (see §5.6) | a280 |
| 9 | rep slot18 | same | `history[18]` | special full MTF | a280 |
| 10 | arbitrary rep | same | decode 16-sym selector from model `b50+0x364ca+ctx*0x220+state*0x22` (target1f00/1f10 shift6) → `idx = table_a697[s]` ∈ {4..16,19,20,21}; use `history[idx]` | MTF for idx | a280 |
| 11 | rolz match (rt mode) | `364c0(b68+ctx*0x2200+state*0x22, b68+0x9b200) + 2` | `36730(state,&x,&in, (uint)len, b68+0x9bbb2)` then lookup in per-byte occurrence table `state+0xc90/history counters` (`state+0x88[byte]`, `state+0xc28`) | none | a270 |
| 12..15 | len-2 rep slots | 2 | `history[k-12]` (0..3) with MTF | MTF shift slots0..k-12 | a280 |

Notes:
* Class 0's new `history[0]` came from `state[0]` (uint32 at offset 0).
* Classes 1,2,3 use LAB_140036274 path: `state[17..21]` shift: `[18..21] = [17..20]`?
  Code copies 8 bytes at +0x48/+0x4c from +0x44/+0x48 and at +0x50/+0x54 from
  +0x4c/+0x50, i.e. words 17..20 shifted to 18..21, then word 17 = new distance-1.
  (Verified `0x140035820:508-512` and disassembly.)
* Class 11 is only meaningful when `rt != 0` (b68 allocated); with `rt==0` encoder must
  not emit class 11 (decoder would dereference unallocated b68).

### 5.3 Class 1: two 8-symbol codes (`0x140035820:294-438`)

```
s1 = decode8(model = b50+0x1c560 + ctx*0x12, target=0x1400011a0, shift=6)  // 0..7
s2 = decode8(model = b50+0x1ca82 + ctx*0x120 + (model_state>9)*0x90 + s1*0x12,
             target=0x140002f20, shift=7)                                   // 0..7
dist_minus1 = s2 + s1*8            // 0..63
length = 2
```
`ctx` range 0..0x48 (0x48 selects the single model at +0x510).

### 5.4 Classes 2 and 3: distance decoders

cm=1 calls `FUN_1400371d0(state, &x, &in, b50+0x225c2, model_state, rep0_dist)`
(class2) and `FUN_140036b00(..., b50+0x313e6, ...)` (class3). cm=0 calls
`FUN_14003ab00(state,&x,&in,b50+0x225c2)` and `FUN_14003a540(...,b50+0x313e6)` which are
the same routines with the initial context-mixed 16-symbol decode replaced by a single
model decode (same table/offset layout otherwise). Both return `dist_minus1` in RAX as
64-bit.

`371d0`/`36b00` algorithm (cm=1):

1. **Slot symbol**:
   * model A: `base+0` (16 thresholds)
   * model B: `base+0x44 + bitlen(state[0])*0x22`
   * weights: `base+0x484 + model_state*2`
   * decode 16-symbol mixed; target `0x140002980/2990`, shift 5; update A/B/weight.
   * `371d0`: slot = symbol0 (0..15).
   * `36b00`: if symbol != 15 slot = symbol; if symbol == 15, decode a second
     16-symbol from model `base+0x22` (target 2980/2990 shift5) and `slot = 15 + s2`
     (15..30). (Thus 371d0 supports table slots 0..15, 36b00 slots 0..30.)
2. **Slot base/extra**:
   ```
   entry = table_0xbe0[slot];  // {uint32 base, uint8 bitlen}, built from a6e7
   val = entry.base;
   if (entry.bitlen >= 6) {
       extra = decode16(model = base+0x4a4 + slot*0x22,
                        target=0x140001f00/1f10, shift=6); // 0..15
       sh = (entry.bitlen < 9) ? 5 : entry.bitlen - 4;
       val += (uint32)extra << sh;
       if (entry.bitlen >= 10) {
           k = entry.bitlen - 9;
           raw = take_low_bits(k);        // §1.4
           val += raw << 5;
       }
   }
   ```
3. **Complement 16-symbol + final bit**:
   ```
   s3 = decode16(model = base+0x8e4 + extra*0x440 + slot*0x22,
                 target=0x140001c00/1c10, shift=7);   // 0..15
   bit = decode14(p = (base+0x4ce4)[extra*0x40 + slot*2]); // 0/1
   dist_minus1 = val + 2*s3 + bit;
   ```
   (`base+0x4ce4` is addressed in pseudo as
   `*(undefined2*)((base + (extra*4 + 0x4ce)*16) + slot*2 + 4)`.)

Class 2 caller then computes `g = ((bitlen((uint32)dist_minus1) if nonzero else 0) + 1)
& ~3`, and decodes one 14-bit binary with probability at
`b50 + 0x21ca2 + ctx*0x20 + (model_state==0)*2 + g`:
bit0 → length 3, bit1 → length 4. (Note g is grouped by 4 bits of the distance magnitude
and encoded in bytes `(state==0)*2 + g` inside a 0x20-byte slot.)

Class 3 caller computes `g = bitlen((uint32)dist_minus1) + 1` and calls
`FUN_1400364c0` with:
* model4 = `b50+0x276a6 + ctx*0x220 + (model_state==0)*0x22 + (g>>2)*0x44`
* model5 = `b50+0x311c6 + (g>>2)*0x22`
length = return + 5.

### 5.5 Length decoder `FUN_1400364c0` (also used by class 11 and class4-10 extras)

Inputs: state, rans/in, two 16-symbol models (param4 first, param5 escape). Always 15-bit,
target `0x140001f00/1f10`, update shift 6.

```
s1 = decode16(param4)             // 0..15
if (s1 < 8) return s1
s2 = decode16(param5)             // 0..15
entry = table_bc0[s2]             // {base uint32, bitlen uint8}; built from a6d7
res = s1 + entry.base             // base values 0,8,0x10,...0x858 (a6d7 cumulative sums)
if (entry.bitlen > 3) {
    k = entry.bitlen - 3;
    low = x & ((1<<k)-1);         // low bits of old rANS state
    x >>= k; renorm();
    res += low * 8;
}
return res
```

### 5.6 Class 4..10 length/flag and rep history

For k=4..10:
* `idx = table_a690[k-4]` for k=4..9 = `[0,1,2,3,0x11,0x12]`; for k=10, first decode
  `sel = decode16(b50+0x364ca+ctx*0x220+state*0x22, target1f00/1f10 shift6)` and
  `idx = table_a697[sel]` where table_a697 = `[4,5,...,16,19,20,21]`.
* `flag = (idx != 0)`.
* `dist_minus1 = history[idx]`, then history move-to-front:
  * idx == 0: no change.
  * 1 <= idx <= 16: shift words `[idx-1..0]` right by one (`memmove(history+1,
    history, idx*4)`), then `history[0] = old history[idx]`.
  * idx >= 17: shift words `[0..20]` right by one (`memmove(history+1, history,
    0x54)`) plus special tail handling; `history[0] = old history[idx]`; code then
    writes `history[21] = state->0xb98 (= max(c39,7))` (see open question).
  * Note words 17..20 are rep4 ring written by normal matches; word 21 sentinel.
* length: decode 8-symbol at
  `b50+0x3ffea + ctx*0x240 + state*0x24 + flag*0x12`, target `0x140002f20`, shift7:
  `s = 0..7; len = s + 3` (3..10). If `s == 7` (len==10), decode
  `extra = FUN_1400364c0(state,&x,&in, b50+0x4a42a + ctx*0x2200 + state*0x22 +
  flag*0x220, b50+0xe562a + flag*0x22)` and `len = 10 + extra`.
* new state = table a280[model_state].

### 5.7 Class 11 (rolz) and `FUN_140036730`

Implemented by loly (`lolz_lz.c`, "Rolz" section) and checked against the x64
and x86 unpackers for `rt=1`.  It replaces the earlier reading of this section.

Class 11 is a match whose source comes from a table of recent positions that
followed the same previous byte:

* length = `FUN_1400364c0(b68 + ctx*0x2200 + state*0x22, b68+0x9b200) + 2`.
* slot = 16-symbol model `b68+0x9bbb2 + min(bitlen(length),7)*0x22` (target
  `0x140002980/2990`, shift 5).  Slot 15 has `state+0x1490` extra escape bits;
  that field is never written, so there are none.
* `(base, nbits) = table[slot]`, built from **one byte** of the table at
  `0x14000a2c0` selected by the header `rd` value (`0x14000a2bf + (c28>>11)`):
  bits 0..4 count the codes of width `bits5..7 + 7`, the rest are one bit wider
  (the first 16 codes get widths 0..).  Extra bits come from a binary tree
  (14-bit, shift 5) at `b68+0x9c4c2 + base*2 + node*2`.  The index `u` reaches
  114 for `rd` 28/29 and 30 for `rd=31`.
* `source = ring[last][(count[last] - 1 - u) mod c28]`; `ring` holds dictionary
  positions.  `u` must be below the number of entries written.  The distance is
  `cur - source` (plus the dictionary size if it wraps) and it enters the
  rep history like a new distance, at slot 17 of 17..21.  New state = a270.

**Rings.**  256 rings (one per previous byte) of `c28 = (rd+1)*0x800` 32-bit
positions, allocated and cleared once per decoder state and only when `rt != 0`.
Each produced position is appended to the ring of the byte before it:

| source of the bytes | appended |
|---|---|
| literal | yes |
| any match, class 11 included | every byte |
| raw chunk | every byte; the first is keyed by the last byte of the previous chunk |
| special tokens 0..4 (raw pixel/DXT tokens) | every byte of the token (2, 6, 4, 4, 8) |
| predictor tokens 5..8 (data chunk types 1..4) | no |
| ldmf spans | no (they do not change the last byte either) |

**Copies.**  With `rt != 0` matches are copied byte by byte, so the 16-byte-step
copy that leaves junk ahead of the cursor when a source straddles a 16 MiB block
end does not happen.

`rt=2` takes the same decoder branches as `rt=1`; the packer crashes with `-rt2`,
so loly rejects class 11 for it.

---

## 6. Static tables extracted (exact values in scratch)

All addresses extract via `file_offset = VA - 0x140001000 + 0x400`; full dumps are in
`/mnt/IA_LAB/agentes/loly/work/wp6/tables_full.txt` and `codetables_human.txt`.

### 6.1 Context selection tables

`0x140005a98` (37 bytes; type 0..0x24 → position mask):
```
00 00 01 00 03 07 0f 0f 0f 00 00 00 01 03 07 0f 00 01 01 03 00 00 00 00 00 00 00 00
00 00 00 00 03 03 07 03 0f
```

`0x140005b40` (37 rows ×16 bytes; nonzero rows; zero bytes omitted):
```
row 0: all 0
row 1: 37
row 2: 38 39
row 3: 3a 3b 3c
row 4: 3d 3e 3f 40
row 5: 1f 20 21 22 23 24 25 26
row 6: 27 28 29 2a 2b 2c 2d 2e 1f 20 21 22 23 24 25 26
row 7: 2f 30 31 32 33 34 35 36 1f 20 21 22 23 24 25 26
rows 8..11: all 0
row 12: 01 02
row 13: 03 04 05 06
row 14: 07 08 09 0a 0b 0c 0d 0e
row 15: 0f 10 11 12 13 14 15 16 17 18 19 1a 1b 1c 1d 1e
rows 16..31: all 0
row 32: 41 42 43 44
row 33: 45 42 43 44
row 34: 46 42 43 44
row 35: 47 42 43 44
row 36: 48 42 43 44
```
`0x140005ac0` (100 bytes; state lookup): values 0x63 except:
`[0x1f]=2, [0x23]=3, [0x27]=4, [0x2f]=0, [0x31]=1, [0x37]=5, [0x38]=6, [0x3a]=7,
[0x3d]=8, [0x41]=9, [0x45]=10, [0x46]=11, [0x47]=12, [0x48]=13, [0x49..0x63]=0`.

State transition tables (16 bytes each):
```
a260 (literal): 00 00 00 00 01 02 03 04 05 06 07 08 09 07 08 00
a270 (match1/2/3/11): 0a x10, 0d x5, 0a           (index 0..9=0a, 10..14=0d, 15=0a)
a280 (match4-10/12-15): 0b x10, 0e x5, 0b
a290 (short rep0): 0c x10, 0e x5, 0c
a2a0 (data-symbol): 0f x16
a2b0 (ldmf): 0d x16
```
`0x14000a690` (rep class table): `[00,01,02,03,11,12,00]` for k=4..10 (k=10 overridden);
`0x14000a697` (16 bytes): `[04,05,06,07,08,09,0a,0b,0c,0d,0e,0f,10,13,14,15]`.

### 6.2 Chunk type and code-length tables

* `0x14000a510` dwords: `{2,4,4,4}` (chunk units for type5..7).
* `0x14000a6a7` (16): `[0,1,2,3,4,5,6,7,8,12,13,14,15,63,62,0]`; escape at index15.
* `0x14000a6b7` (16 observed): `[16,17,18,19,32,33,34,35,36,0,...]`.
* `0x14000a6c7` (64): nonzero means third chunk size field C is present:
  `[0,1,1,1,1,1,1,1,1,1,1,1,0,0,0,0, 3,3,3,3,3,4,4,4, 5,5,6,7,8,9,10,11,
   5,5,5,6,7,8,9,10, 11,12,13,14,15,16,17,18, 5,6,7,19,20,21,22,23,
   24,25,26,27,28,29,30,0]`.
* `0x14000a6d7` length code slots (base, bitlen):
  `(0,3),(8,3),(0x10,3),(0x18,3),(0x20,3),(0x28,4),(0x38,4),(0x48,4),(0x58,5),
  (0x78,5),(0x98,6),(0xd8,7),(0x158,8),(0x258,9),(0x458,10),(0x858,11)` (terminal
  cumulative 0x1058).
* `0x14000a6e7` distance slots (32 entries; base, bitlen):
  `(0,5),(0x20,5),(0x40,5),(0x60,6),(0xa0,7),(0x120,8),(0x220,9),(0x420,10),
  (0x820,11),(0x1020,12),(0x2020,13),(0x4020,14),(0x8020,15),(0x10020,16),
  (0x20020,17),(0x40020,18),(0x80020,5),(0x80040,6),(0x80080,7),(0x80100,19),
  (0x100100,20),(0x200100,21),(0x400100,22),(0x800100,23),(0x1000100,24),
  (0x2000100,25),(0x4000100,26),(0x8000100,27),(0x10000100,28),(0x20000100,29),
  (0x40000100,30),(0x80000100,0)`.
* `0x14000a706` (range 0x100): slots base/bitlen:
  `(0,0),(1,0),(2,0),(3,1),(5,1),(7,1),(9,2),(0xd,2),(0x11,3),(0x19,3),(0x21,4),
  (0x31,4),(0x41,5),(0x61,5),(0x81,6),(0xc1,6)` terminal 0x101.
* `0x14000a716` (ldmf, range 0x118) 16 slots; `0x14000a71e` (ldmf, range 0x10000)
  17 slots — see `codetables_human.txt` (WP8).

### 6.3 Target distributions and model init templates

Model init templates:
* `0x14000a4a0/a4a8` both 0x2000 qwords (binary probs, weights? 0x2000).
* `0x14000a4b0/b8` 0x8000 qwords (binary probs/weights init 0x8000; a4b0 is weight init
  0x8000; a4a0 is binary init 0x2000 — confirmed by 3e430 usage).
* `0x140001160` / `0x140002ee0`: 8 thresholds `0,0x1000,...,0x7000` (uniform8).
* `0x140001ec0`/`0x140001bc0` (with 0x1ed0/0x1bd0): 16 thresholds `0,0x800,...,0x7800`
  (uniform16).
* `0x14000a4c0`: 0x4000 qword.

Target rows:
* `0x140001f00` (first 8) + `0x140001f10` (next 8): 16 rows, 16 uint16 each, row k has
  `t[j]=4j` for j≤k and `0x8000 | (4j-1)` for j>k (j=0..15; e.g. row0 = 0,0x8003,0x8007,
  ...,0x803b). Converges to favor symbol k.
* `0x140001c00/0x1c10`: same pattern with step 8: row k `t[j]=8j` for j≤k, `0x8000 |
  (8j-1)` for j>k.
* `0x140002980/0x2990`: same pattern with step 2: `2j` for j≤k, `0x8000 | (2j-1)`.
* `0x1400011a0` (8 rows ×8 u16, stride0x10): same target construction with step 8:
  row k has `t[j]=8j` for j≤k and `0x8000 | (8j-1)` for j>k (row0:
  `0,0x8007,0x800f,0x8017,0x801f,0x8027,0x802f,0x8037`; row7:
  `0,8,0x10,0x18,0x20,0x28,0x30,0x38`).
* `0x140002f20` (8 rows ×8 u16, stride0x10): same construction with step 0x10 (row0:
  `0,0x800f,0x801f,0x802f,0x803f,0x804f,0x805f,0x806f`; row7:
  `0,0x10,0x20,0x30,0x40,0x50,0x60,0x70`). Exact rows in `tables_full.txt`.
* `0x140001c00/1c10` and 16-sym target row sizes; 8-sym row stride0x10; 16-sym row stride0x20.
* `0x1400010e0..`, `0x140001aa0..`, `0x140002d40...` are predictor target tables (WP7).

---

## 7. Predictors/helpers invoked by the LZ loop (interface level)

All are documented in WP7 for internal model semantics; LZ-core contract:

* `0x1400351c0` (case state0, 2-byte output): builds two 16-bit context words from
  bytes at `pos-16..pos-1` (block/prev-chunk aware), calls `0x1400353a0(output_local,
  b70, 0, &rans, &in, dmY, &local_128+2)`. `0x1400353a0` packs context fields (several
  f32/f16 mixed products using constants `0x14000a430..0x14000a49c`), then dispatches
  predictor table `0x140002e20..0x140002e50` based on the 16-bit selector
  `*param7` (high bits 0xd..0x1fff select strategy), updates selector, and writes 2
  `uint16` to output (little-endian 2-byte token). Return value = both shorts packed.
* `0x140033770` (case state1, 6-byte output): builds context words at `pos-18..pos-1`
  and calls `0x140033990(b70,0,&rans,&in,&ctx)`. `33990` uses b70 fixed regions
  (`0x1f0f80 + k*0x12990`, `0x12000` within local context) and predictor tables
  `0x140002d80..0x140002e00`; returns 6 bytes packed in 64-bit (stores 8 bytes, advances6).
* `0x140033130` (case state2, 4-byte output): builds context words from
  `(pos - c39 -1)` bytes (position-context aware) and previous chunk, calls
  `0x140033990`? No, directly JITs `0x140033130` content and invokes table
  `0x140002d80..` with b70 struct; returns 4 bytes (two 16-bit halves combined:
  low half + high half<<16); uses `dmX` (`state+0xc36`) as arg and shared selector
  `b50+0xe5fe0` (`param8`).
* `0x140031740` (case state3, 4-byte output): gathers 4/8-byte context words around
  `pos-8..` and prev chunk (`c50`), calls `0x1400319f0(b70,0,&rans,&in,&ctx)`. `319f0`
  uses b70 regions `0xa6800 + k*0x2480` plus conditional `+0x1240` and target table
  `0x140002d40`; returns 4-byte packed value.
* `0x14002bde0` (case state4, 8-byte output; called directly cm1 and via `0x1400399a0`
  cm0): context struct from main contains 4-byte words at `pos-16`, `pos-12`,
  `prev_chunk_pos+4` (when c50 !=0), plus nonzero flag; `2bde0` uses b70 region
  `0x285c00 + ctx1*0x2222 + ctx2*0x220 + ...` (16-symbol models), target
  `1f00/1f10` shift6, and calls `0x14002d070` three times to produce packed 8 bytes.
  `0x1400399a0` is the cm0 wrapper computing the same two preceding words and contacting
  b70; its boundary-wrap code is equivalent to inline main code (verified side-by-side).
* `0x140030f10/140030410/14002f940/14002ed20` (cases state5..8, 1/2/3/4 bytes):
  model base `b78 + {0,0x23a38,0x71ea0,0xee738}`; options `gm` at `state+0xc38`:
  bit0 (`gm&1`) enables explicit previous-byte context preprocessing (loops over
  positions inside block/prev-chunk with wrap using dict size `state+0xc20` and `c50`);
  `gm>>1` indexes predictor function table families
  `0x2b80/2be0/2c40/2ca0` (and associated ...a0...e0 tables). They consume rANS
  through those helpers, write N bytes little-endian at `block_base+pos`, update the
  16-bit selector `*param9` (`b50+0xe5fe4` for these; range 0..0x1fff plus 0x2000*
  strategy index), and return the packed value (main extracts the highest byte as
  `last`). `0x14002d070` is the inline 16-symbol 15-bit decoder used by 2bde0 with
  target `1f00/1f10` shift6.
* `0x1400364c0` length decoder and `0x140036730` rolz distance decoder:
  fully documented in §5; both are shared between cm1/cm0 (39ae0 calls the same
  364c0/36730 for classes 3/11; only class2/3 top distance model differs via
  `3ab00/3a540`).

`0x1400399a0`/`0x140039ae0` wrappers are cm0-only; details:
* `0x140039ae0` is a full duplicate of `0x140035820` with the initial class decode
  unmixed (single model `b50+ctx*0x220+state*0x22+0x1240`), and classes2/3 calling
  `0x14003ab00`/`0x14003a540` (same algorithm, single top model); all later model
  offsets/targets identical.
* `0x1400399a0` wraps `0x14002bde0` and computes `local_38/local_34/local_28` from
  pos-16/pos-12/prev-chunk+4 identically to the cm1 inline block; no semantic change.

`0x14002d070` (WP5?) is a void 16-symbol threshold decoder (15-bit, target
`0x140001f00/1f10`, shift6) updating `param3` thresholds and rANS state in place; callers
obtain the bin index from the return register (Ghidra shows void but callers assign the
return value).

---

## 8. Differences between `0x140029700` (cm=1) and `0x140037790` (cm=0)

Selected by `state+0xc24` = header bit 30 (`cm` option; default 1 → `0x140029700`;
`-cm0` clears header bit30 → `0x140037790`). Confirmed in worker
`0x140028a40:419-425`.

1. **Literal nibbles**: cm=1 mixes A (rep0lit context) + B (o1 context) with weight table
   and updates B/weights; cm=0 uses A only (single model, no mixing), same context
   formulas, same targets/shifts (`1f00/1f10` shift6 high; `1c00/1c10` shift7 low).
2. **Match-class first symbol**: cm=1 uses mixed A/B+weights (`0x140035820`); cm=0 uses
   single model A (`0x140039ae0`) at the same offset.
3. **Match class2/3 distance top level**: cm=1 calls `0x1400371d0`/`0x140036b00` with
   context-mixed first 16-symbol decode using bitlen(rep0_dist) and weights; cm=0 calls
   `0x14003ab00`/`0x14003a540` (identical tables/layout but single-model unmixed first
   decode, no weights).
4. **Case state4 data-symbol**: cm=1 inline inline code builds context and calls
   `0x14002bde0`; cm=0 calls wrapper `0x1400399a0`, which calls the same `0x14002bde0`
   with identical context values (no semantic difference, just call factoring).
5. **Everything else is identical**: token 3-way model offsets/context, state tables,
   literal contexts (rep0lit/blr, o1/blo & bll, mixer bc), history/MTF, length/distance
   sub-decoders, data cases0..8 helper dispatch, rolz branch, ring/copy logic, entry state
   variables. (Verified by side-by-side pseudocode and call-site comparison.)

`cm=0` is not a different bitstream format for LZ literals; it simply omits the
context-mixing predictor paths (model B/weights remain initialized but unused), while the
bitstream must be encoded with the corresponding single-model probabilities.

---

## 9. C-ready pseudocode

The following is a compact porting skeleton; exact table/offset constants are in §6 and
scratch `tables_full.txt`.

```c
/* ---------------------------------------------------------------- */
typedef uint16_t u16; typedef int16_t i16; typedef uint32_t u32; typedef int64_t i64;

typedef struct {
    u16 th[16];        /* +0..+0x1e, signed-compared thresholds */
    u16 sentinel;      /* +0x20 = 0x8000 */
} Model16;             /* sizeof/stride 0x22 (34 bytes) */

typedef struct {
    u16 th[8];         /* +0..+0x0e */
    u16 sentinel;      /* +0x10 = 0x8000 */
} Model8;              /* stride 0x12 (18 bytes) */

typedef struct {
    u16 p[2];          /* first and conditional second binary prob (14-bit) */
} BinState;            /* 4 bytes; context group of 16 states = 0x40 */

typedef struct {
    u32 hist[22];      /* distance-1 history slots 0..21 at state+0x00 */
    u32 ppos;          /* state+0x58: (block<<24)|offset */
    u32 lit_state;     /* state+0x60 (0..15) */
    u8  chunk_type;    /* state+0x64 */
    u8  prev_type;     /* state+0x65 */
    const u8 *ctxrow;  /* state+0x68 -> 5b40 row */
    const u8 *statemap;/* state+0x70 -> 5ac0 */
    i64 out_origin;    /* state+0x78 */
    u8  last_byte;     /* state+0x80 */
    u32 produced;      /* state+0x84 */
    u32 byte_count[256];     /* state+0x88 */
    u64 prev_block_base;     /* 0x4a8 (aliases base[-1]) */
    u64 block_base[N];       /* 0x4b0 */
    int block_count;         /* 0x8b8 */
    u8 *payload_ptr;         /* 0xb38 -> payload start */
    u32 hdr_rans;            /* 0xb40 */
    u8 *hdr_in;              /* 0xb48 */
    void *b50;               /* 0xb50 0xe5fe8 */
    void *b58;               /* 0xb58 0x1b96c0 if lm<3 */
    void *b60;               /* unused by LZ in this binary */
    void *b68;               /* rolz buffer if rt != 0 */
    void *b70;               /* 0x2a7c00 predictor models */
    void *b78;               /* 0x207800 raw-graphic models */
    void *b90;               /* 0x4a5c header models */
    u32 max_ctx7;            /* 0xb98 = max(c39,7) */
    /* ... rolz/ldmf tables 0xba0..0xc90 ... */
    u32 dict_bytes;          /* 0xc20 */
    u8  cm, internal29;      /* 0xc24,0xc25 */
    u32 rd;                  /* 0xc28 */
    u8  ldmf, rt, lm, dmX, dmY, gm, pos_mask, bm_sh, blo_sh, blr_sh, bll_sh, bc_sh;
    /// see offsets 0xc2c..0xc3f
    i64 prev_chunk_neg;      /* 0xc50 = -(C*unit) */
    u16 pred_state[3];       /* 0xe5fe0 within b50: 0x2000,0x6000,0 */
} DecState;

/* rANS */
static inline void renorm(u32 *x, const u8 **in) {
    while (*x < 0x800000u) { *x = (*x << 8) | *(*in)++; }
}
static inline int dec_bin14(u32 *x, const u8 **in, u16 *p) {
    u32 slot = *x & 0x3fff, pv = *p; int bit;
    if (slot < pv) {
        *x = slot + (*x >> 14) * pv;
        *p = (u16)(pv + ((0x4000 - pv) >> 5));
        bit = 0;
    } else {
        *x = *x - (*x >> 14) * pv - pv;
        *p = (u16)(pv - (pv >> 5));
        bit = 1;
    }
    renorm(x, in); return bit;
}

static inline u16 u16sub(a,b){ return (u16)(a - b); }
static inline void update16(Model16 *m, const u16 *target, u16 sym, int sh) {
    for (int j=0;j<16;j++) {
        i16 d = (i16)u16sub(target[j], m->th[j]);
        m->th[j] = (u16)(m->th[j] + (d >> sh));
    }
}
static inline int decode16(u32 *x, const u8 **in, Model16 *m,
                           const u16 *target, int sh) {
    u32 slot = *x & 0x7fff;
    u16 hi, lo; int i;
    for (i=0;i<16;i++) if ((i16)m->th[i] > (i16)slot) break;
    if (i==16) { hi = 0x8000; lo = m->th[15]; }
    else if (i==0) { hi = m->th[0]; lo = 0; }
    else { hi = m->th[i]; lo = m->th[i-1]; }
    *x = (u16sub(hi,lo) * (*x >> 15)) - lo + slot;
    renorm(x,in);
    update16(m, target, (u16)(i-1), sh);
    return i-1; /* 0..15 */
}
/* 8-symbol analogous with 8 thresholds/sentinel and target8[row] */

static inline u16 mix_weight_update(u16 w, Model16 *A, Model16 *B, int i) {
    /* i is bsf index 1..16; widths are 16-bit differences including sentinel */
    u16 widthA = (u16)(A->th[i>15?15:i] /* use sentinel when i==16 */ - A->th[i-1]);
    u16 widthB = (u16)(B->th[i>15?15:i] - B->th[i-1]);
    ...
}
```

For portability, represent model thresholds and target rows as `uint16_t` arrays and
perform the subtraction in 16-bit modular arithmetic before the arithmetic shift.
Keep a flags/list of all fixed offsets in §2.2–2.4.

### 9.1 Token loop skeleton

```c
int lz_decode_chunk(DecState *S, u32 nbytes, u32 cm_variant) {
    const u8 *in = S->payload_ptr + 4;
    u32 x = *(u32*)S->payload_ptr;
    u32 remaining = nbytes;
    u32 pos = S->ppos & 0xffffff;
    int block_idx = S->ppos >> 24;
    if (block_idx >= S->block_count) block_idx = 0;
    u8 *base = (u8*)S->block_base[block_idx];
    u8 *prev_end = (u8*)S->prev_block_base + 0x1000000;
    u16 saved128[3]; memcpy(saved128, (u8*)S->b50 + 0xe5fe0, 6);
    int lit_state = S->lit_state;

    while (remaining) {
        u32 block_idx = S->ppos >> 24;
        if (block_idx >= S->block_count) block_idx = 0;
        base = (u8*)S->block_base[block_idx];
        prev_end = (u8*)S->prev_block_base + 0x1000000; /* 0x4a8 alias */
        pos = S->ppos & 0xffffff;
        u32 segment_end = remaining + pos; if (segment_end > 0x1000000) segment_end = 0x1000000;
        u8 last = (pos==0) ? base[0xffffff] : base[pos-1];
        u32 start_neg = -pos;

        u32 chunk_start_ppos = S->ppos; /* ppos at entry of this decode call */
        u32 chunk_bytes = 0;            /* bytes emitted so far in this chunk */
        while (pos < segment_end) {
            /* code computes: (pos + (-chunk_start_ppos)) & pos_mask; because
               pos_mask <= 0x0f, high block-index bits drop out and this equals
               (chunk_bytes & pos_mask) */
            u32 ctx = S->ctxrow[ chunk_bytes & S->pos_mask ];
            int sid = S->statemap[ctx];
            BinState *be = (BinState*)((u8*)S->b50 + ctx*0x40 + lit_state*4);
            int outcome;
            if (dec_bin14(&x,&in,&be->p[0])) outcome = 1;
            else if (sid == 99) outcome = 0;
            else outcome = dec_bin14(&x,&in,&be->p[1]) ? 2 : 0;

            if (outcome == 0) {
                last = lz_decode_literal(S, &x, &in, ctx, pos, base, prev_end, last,
                                         lit_state, cm_variant);
                base[pos++] = last; chunk_bytes++;
                lit_state = table_a260[lit_state];
            } else if (outcome == 1) {
                u32 distm1; int newst; u32 len;
                u8 rep0s = read_ring_byte(pos - S->hist[0] - 1, block_idx, base);
                len = match_decode(S, &x, &in, ctx, last, lit_state, rep0s,
                                   S->hist[0], &newst, &distm1, cm_variant);
                copy_match(base, prev_end, pos, distm1+1, len, S, block_idx);
                pos += len; chunk_bytes += len;
                lit_state = newst;
                if (pos) last = base[pos-1]; /* or wrapped source last copied byte */
            } else { /* outcome == 2 */
                switch (sid) {
                  case 0: case1: ... case8: lz_data_symbol(S,&x,&in,pos,&last,...); break;
                  default: /* 9..13: original no-op; invalid/likely infinite loop */ break;
                }
                lit_state = 0x0f; /* table a2a0 */
                pos += out_len_for_case[sid]; chunk_bytes += out_len_for_case[sid];
            }
        }
        u32 produced = start_neg + pos; /* if pos > 0x1000000 includes overflow; see §4.1 */
        S->ppos += produced;
        S->produced += produced;
        S->out_origin += produced;
        remaining -= produced;
        if (pos > 0x1000000) copy_overflow_to_wrapped_block(S, block_idx, pos & 0xffffff);
    }
    S->last_byte = last;
    S->lit_state = lit_state;
    memcpy((u8*)S->b50 + 0xe5fe0, saved128, 8);
    return 0;
}
```

The chunk-start offset term for context (`(pos + local_98) & mask`) must be computed from
the original `ppos` at entry plus block-wrap low bits; because mask ≤15, low 4 bits are
exactly `(bytes_emitted_since_chunk_start) & pos_mask`. For a clean implementation maintain
a `chunk_bytes` counter and use `(chunk_bytes & S->pos_mask)`.

### 9.2 Literal decode skeleton

```c
static u8 lz_decode_literal(DecState *S, u32 *x, const u8 **in, u32 ctx, u32 pos,
                            u8 *base, u8 *prev_end, u8 last, int st, int cm) {
    u8 rep0s = read_ring_byte(pos - S->hist[0] - 1, ...);
    /* high nibble: A always; B/W only if cm==1 */
    Model16 *A1 = (Model16*)((u8*)S->b58 + ctx*0x880 +
                    ((rep0s >> (S->blr_sh & 0x3f)) & 0xff)*0x22);
    int hi;
    if (cm) {
        Model16 *B1 = (Model16*)((u8*)S->b58 + 0x26c80 + ctx*0x2200 +
                        ((last >> (S->blo_sh & 0x3f)) & 0xff)*0x22);
        u16 *W = (u16*)((u8*)S->b58 + 0xc1e80 + (last >> (S->bc_sh & 0x3f))*0x920
                        + ctx*0x20 + st*2);
        hi = decode16_mixed(x,in,A1,B1,W, target16_1f00, 6);
    } else hi = decode16(x,in,A1, target16_1f00, 6);

    u32 lowctx = (hi != (rep0s >> 4)) ? hi : (0x10 + (rep0s & 0xf));
    Model16 *A2 = (Model16*)((u8*)S->b58 + 0xe6680 + ctx*0x440 + lowctx*0x22);
    int lo;
    if (cm) {
        Model16 *B2 = (Model16*)((u8*)S->b58 + 0xf9cc0 + ctx*0x2200 +
                        ((last >> (S->bll_sh & 0x3f)) & 0xff)*0x22);
        u16 *W2 = (u16*)((u8*)S->b58 + 0x194ec0 + (last >> (S->bc_sh & 0x3f))*0x920
                         + ctx*0x20 + st*2);
        lo = decode16_mixed(x,in,A2,B2,W2, target16_1c00, 7);
    } else lo = decode16(x,in,A2, target16_1c00, 7);
    return (u8)((hi << 4) | lo);
}
```

### 9.3 Match class skeleton

```c
static u32 match_decode(DecState *S, u32 *x, const u8 **in, u32 ctx, u8 last,
                        int st, u8 rep0s, u32 rep0_dist,
                        int *new_state, u32 *distm_out, int cm) {
    int k;
    if (cm) k = decode16_mixed(x,in,
            (Model16*)((u8*)S->b50 + 0x1240 + ctx*0x220 + st*0x22),
            (Model16*)((u8*)S->b50 + 0xad60 +
                ((rep0s >> (S->bm_sh & 0x3f)) & 0x3f)*0x440 +
                bitlen(rep0_dist)*0x22),
            (u16*)((u8*)S->b50 + 0x1bd60 +
                ((last >> (S->bc_sh & 0x3f)) & 0x3f)*0x20 + st*2),
            target16_1f00, 6);
    else k = decode16(x,in,
            (Model16*)((u8*)S->b50 + 0x1240 + ctx*0x220 + st*0x22),
            target16_1f00, 6);

    u32 len, dm1;
    switch (k) {
      case 0: len=1; dm1=S->hist[0]; *new_state=table_a290[st]; break;
      case 1: {
          int s1=decode8(x,in,b50+0x1c560+ctx*0x12, target8_11a0,6);
          int s2=decode8(x,in,b50+0x1ca82+ctx*0x120+(st>9)*0x90+s1*0x12,
                         target8_2f20,7);
          dm1 = s2 + s1*8; len=2; *new_state=table_a270[st];
          push17(S, dm1); break;
      }
      case 2: dm1 = cm ? FUN_1400371d0(S,x,in,b50+0x225c2,st,rep0_dist)
                       : FUN_14003ab00(S,x,in,b50+0x225c2);
              { u32 g = (bitlen((u32)dm1)+1) & ~3u;
                u16 *p = (u16*)((u8*)S->b50 + 0x21ca2 + ctx*0x20 + (st==0)*2 + g);
                len = 3 + dec_bin14(x,in,p); }
              *new_state=table_a270[st]; push17(S,dm1); break;
      case 3: dm1 = cm ? FUN_140036b00(S,x,in,b50+0x313e6,st,rep0_dist)
                       : FUN_14003a540(S,x,in,b50+0x313e6);
              { u32 g = bitlen((u32)dm1)+1;
                len = FUN_1400364c0(S,x,in,
                    b50+0x276a6+ctx*0x220+(st==0)*0x22+(g>>2)*0x44,
                    b50+0x311c6+(g>>2)*0x22) + 5; }
              *new_state=table_a270[st]; push17(S,dm1); break;
      case 4: case 5: case 6: case 7: case 8: case 9: case 10: {
          u32 idx;
          if (k==10) {
              int sel=decode16(x,in,b50+0x364ca+ctx*0x220+st*0x22,
                               target16_1f00,6);
              idx = table_a697[sel];
          } else idx = table_a690[k-4];
          int flag = (idx != 0);
          dm1 = S->hist[idx];
          if (idx) mtf_history(S, idx);
          int s = decode8(x,in,b50+0x3ffea+ctx*0x240+st*0x24+flag*0x12,
                          target8_2f20,7);
          len = 3 + s;
          if (s==7) len = 10 + FUN_1400364c0(S,x,in,
                 b50+0x4a42a+ctx*0x2200+st*0x22+flag*0x220,
                 b50+0xe562a+flag*0x22);
          *new_state=table_a280[st]; break;
      }
      case 11: len = FUN_1400364c0(S,x,in,
                  b68+ctx*0x2200+st*0x22, b68+0x9b200) + 2;
               u32 u = FUN_140036730(S,x,in,(u32)len,b68+0x9bbb2);
               /* rolz lookup per §5.7 */
               dm1 = rolz_distance_from_occurrence(S, last, u);
               *new_state=table_a270[st]; break;
      default: { /* 12..15 */
          u32 idx = k-12; dm1=S->hist[idx]; if (idx) mtf_small(S,idx);
          len=2; *new_state=table_a280[st]; break;
      }
    }
    *distm_out = dm1;
    return len;
}
```

`push17` shifts `hist[17..20] <- hist[16..19]`? As verified: words 17..21 shifted
right (18←17, 19←18, 20←19, 21←20), then hist[17]=dm1. `mtf_small(idx<=3)` shifts
`hist[0..idx]` right, hist[0]=old[idx]; `mtf_history(idx>=17)` shifts all
`hist[0..20]` right, hist[0]=old[idx], hist[21]=state+0xb98; `mtf` for 4<=idx<=16
shifts only 0..idx. (See §5.6 for the exact code semantics.)

`FUN_1400364c0`, `FUN_140036730`, `FUN_1400371d0`, `FUN_140036b00` are described above;
port them exactly including 8-byte/16-byte threshold handling, target rows, and
`table_bc0/table_be0/table_ba0` entries.

---

## 10. Confidence, open questions and handoff notes

### Confirmed (high confidence)
* Two main decoders and header bit30/cm selection; cm=1 vs cm=0 differences (§8).
* Helper call graph of every main-loop path and match-class behavior (§4, §5).
* Literal hi/lo nibble coding, context formulas (rep0lit/o1/conditional low nibble),
  model offsets, target tables, update shifts (§4.3, §2.3).
* Match class table 0..15, rep history actions, length/distance sub-decoders and model
  offsets (§5).
* Model buffer layout/initialization of b50/b58/b68 and base regions of b70/b78/b90 (§2).
* Static tables 5a98/5ac0/5b40/a260..a2b0/a690..a6c7 and code-length tables
  a6d7/a6e7/a706 (§6).
* Roll/ring semantics (16 MiB blocks, 24-bit offset + block index, prev-block alias at
  0x4a8, block wrap corrections, 0x1000000 crossing copy) (§4.1).

### Hypothesised / medium confidence
* Semantic names (rep0lit, o1, bm/blo/blr/bll/bc) are mapped from
  `encoder-options.md` header fields and consistent context use; exact original author
  names unknown.
* `A == C*unit` chunk sizes and exact role of chunk fields A/B/C (worker framing) are from
  code paths; WP3/WP8 should verify empirically.
* Class 11 (`rt`/rolz) details: exact occurrence-table indexing (`state+0x88` counters,
  `state+0xc90` arrays, `state+0xc28` count) and `0xba0` table builder from `0x14000a2bf`
  are not fully reconstructed (case only reachable with `-rt1`/`rt>0`; default rt=0).
* `b70`/`b78` internal model layout beyond the observed bases/helper contract is WP7.
  `2bde0`/`30f10` output packing/context struct details should be verified by WP7.

### Open questions
1. **Chunk A/B/C relation**: worker passes A (`param2[1]`) as output bytes to main,
   advances input by B (`param2[2]`), decodes C (`param2[3]`) optionally and computes
   `c50=-(C*unit)`; confirm for every type whether A==C*unit and what happens for
   raw type63 (`param2[2]=A` special case).
2. **`lm` option / b58 allocation**: b58 only allocated when `lm < 3`, yet both main
   decoders dereference state+0xb58 unconditionally; lm=1/3/2/4 allocate b60/b60big but
   no function references b60. Determine whether `-lm1..4` is encoder-only/unsupported by
   this decoder build or whether our binary offset mapping missed an indirect use
   (grep of disassembly/pseudocode found only b8a0/3c170). Verify with oracle streams.
3. **History slot 21 update**: high-index MTF writes `history[21] = state+0xb98`
   (=max(c39,7), not a distance) after shifting; normal matches shift slot20 into slot21.
   Clarify intended sentinel/role and whether valid bitstreams ever select slot21 via
   class10 table value 0x15.
4. **States 9..13**: contexts 0x41/0x45/0x46/0x47/0x48 map to state ids 9..13, but main
   switch handles only 0..8. Confirm valid encoder never emits outcome2 for these (likely
   invariant because those chunk types have no data-model cases) or whether corrupted
   streams can reach default (no output -> loop hang).
5. **Rolz `36730`/`0xba0`/`0xc90` indexing**: exact `state+0x1490` bit count is always 0
   in this build (field never written), and rolz occurrence list indexing needs full
   reconstruction (WP8 / oracle with `-rt1`).
6. **`b70`/`b78` exact model tables & function-pointer dispatch** (WP7).
7. **Block-end array for multi-block dictionary**: `0x4a8` alias/previous-block wrapping
   works from the overlap arithmetic for c8=0..; confirm 16MiB+ multi-block streams
   (`-d32m/-d64m`) against oracle, and whether overflow copy for tokens crossing a block
   can overrun the last dictionary block on malformed input.
8. **Target update signedness/saturation**: verify bit-exact adaptation (`psubw` wrap +
   `psraw` on 16-bit differences) by implementing a small decoder and comparing against
   oracle output on a stream containing literals/matches across target rows; important
   because the target tables contain values ≥0x8000 intentionally relying on this
   arithmetic.
9. **`state+0xe5fe0` three persistent predictor values** (`0x2000,0x6000,0`): exact role
   in predictor helpers (WP7).
10. **`param2`/`param4` C-shift masking**: code masks shift counts with `&0x3f`; header
    fields are 4-bit nibbles, so shifts `8-v` may be negative if option >8 (encoder clamps
    some but not all). Confirm validation/clamping for packet robustness.
11. **ldmf branch interaction** (WP8): main's `state+0xc2c` branch interleaves ldmf
    records before falling into the same token loop; ensure port exposes token loop as
    subroutine with the same state fields (esp. ppos/0x78/0x84/0x60/0x80 and b50 state).

Scratch artifacts:
`/mnt/IA_LAB/agentes/loly/work/wp6/extract_all.py`,
`extract2.py`, `dump2.py`, `codetables.py`, `tables_full.txt`, `codetables_human.txt`.
