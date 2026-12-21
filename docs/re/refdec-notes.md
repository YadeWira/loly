# loly v22c4b — reference decoder implementation notes (WP9)

This file records the implementation decisions, discrepancies found between the
Wave 2 specifications and the reference binaries, and exact details recovered
from the offline pseudocode/assembly while building `tools/ref/lolz_refdec.py`.
Evidence paths: `/mnt/IA_LAB/agentes/loly/work/pseudo_x64/functions/0x<VA>.c`
and `/mnt/IA_LAB/agentes/loly/work/wp1/dis.txt` (VA to file offset in
`cls-lolz_x64.exe`: `0x400 + (va - 0x140001000)`).

## 1. Spec corrections / clarifications

### 1.1 Token outcome primitives are 14-bit (detect-models.md §2.3 is wrong)

`detect-models.md` §2.3 pseudocode says `bit0 = rans_bin15(slot+0)` for the
main token 3-way outcome. The decoder main loop `0x140029700` actually uses a
**14-bit** binary model (mask `0x3fff`, 32-bit state, update shift 5):
pseudocode lines 199-252 (`local_134 & 0x3fff`, `local_134 >> 0xe`, update
`(0x4000 - p) >> 5`) and disassembly `0x140029...` confirm it. The chunk-header
decoder (`0x14003afc0` / `0x14003b430`) genuinely uses 15-bit (`0x7fff`) binary
and 15-bit 16-symbol models. `lz-core.md` is correct here.

Also in detect-models.md §2.3 the state transition for the **match** branch is
listed as `table_a2b0` (all 0x0d). `table_a2b0` is the **ldmf** branch
transition; normal match classes use `a290` (class 0), `a270` (class 1/2/3, and
class 11), `a280` (classes 4..10, 12..15), exactly as in `lz-core.md` §4.6.

### 1.2 Chunk-header reuse-flag context (WP7 prototype omission)

`0x14003afc0` decodes the "same type as previous chunk" binary flag using the
2-state probability pair at `b90 + (state[0x4a58]*2)`. The context byte at
`state+0x4a58` is updated: new type -> 0, reused type -> 1. The WP7
`parse_stream.py`/`HdrDec` prototype never updates this context, so it drifts
on long chunk-header streams (e.g. ldmf streams with many type-0x3f raw chunks).
`ChunkHeaderDecoder` in the reference decoder updates `flagctx` accordingly.

### 1.3 b50 reset template: 8-symbol models at b50+0x1c560

`FUN_14003e430` calls `FUN_14003c9d0` with `rcx = b50 + 0x1c560` (not b50).
Relative to that pointer, the reset fills 0x24 iterations of `PAIR8_BYTES`
(two 8-symbol CDFs per 0x24 bytes, 16-byte template at `0x140001160` = TPL8
`0x1000*i`, sentinel 0x8000), covering `b50+0x1c560 .. b50+0x1ca70` (0x510
bytes), followed by one more 8-symbol model at 0x510 (`b50+0x1ca70`) and then
the pair models etc. Omitting the first 0x24 PAIR8 fill (leaving zeros in the
class-1 s1 models) makes raw8/raw24 streams with match class 1 drift and fail;
after filling this region `raw8.lolz`/`raw24.lolz` and every WP3 sample decode
byte-exact. Clear the header/weights areas exactly per reset; `b70`/`b78` fill
patterns in the decoder mirror `0x14003db50`/`0x14003cee0`.

### 1.4 ldmf: LD1 sentinel when no match entries

`ldmf-blocks.md` §2.4 says `LD1 = entries2[best].val (or 0 if none)`. The
reference worker `0x140028a40` initialises the header before the hash-entry
array (`param_1[0xe]` base) with `next=-1` and `entry[-1].val = 0xffffffffffffffff`
(seen in pseudocode `local_b0[4]` writes: `**entries_ptr = 0xffffffff;
*(u64*)(entries_ptr+4) = ~0`). `FUN_14002d170` unconditionally loads
`LD1 = *(u64*)(entries_base + best*0x1c + 0x20)`; with `best=-1` this reads
entry[-1].val = `UINT64_MAX`. Therefore no-match ldmf streams have `LD1 =
0xffffffffffffffff` (never 0), which keeps the main ldmf branch on the normal
token path. The WP8 prototype set LD1=0, which would misroute every no-match
ldmf stream. The decoder initialises the sentinel value accordingly.

### 1.5 ldmf copy-B A-context uses a 0x3ff node mask

In `FUN_14002d170` copy-B path (`b1==1`), the `A` bit-tree decoder calls
`f_2dc90(0x20, bitlen(prev.A), mask=0x3ff)`, while `C` uses the default
0xfff mask. (Also regular entry A uses 0x3ff; regular/copy-B C use 0xfff.)
Using 0xfff for copy-B A causes a few model offsets to diverge, and rANS state
drift eventually corrupts ldmf blobs with multiple copy-B entries (reproduced
on `ldmf21m_d16m_default.lolz`: wrong model bytes 0x2000 vs 0x2200 after step
2). The emulator `ldmf_emu2.py` already has the correct masks.

### 1.6 ldmf main-loop integration details

- The descriptor `FUN_14002d170` is called once at worker/thread init, then
  lazily at the top of the token loop (before outcome decoding) while
  `LD0 <= absolute_output_position`. Each iteration first copies ring history
  `[LD0 - LD[0x40], LD0)` of length `LD[0x40]` into VM at
  `values[LD[0x41]] & 0xffffffffff`, then calls `FUN_14002d170` once.
- The absolute output position is per-thread and continues across blocks/records
  (`state+0x78 - ppos_low + blockpos`); raw type-0x3f chunks do not run the LZ
  token loop, so descriptor catch-up and history saving happen on the next LZ
  token call.
- After the advance loop, if `abs_pos < LD1` decode a normal token; otherwise
  take `hash_entries[best]`, copy `C = hi & 0xffff` bytes from VM address
  `va = (values[vid] & 0xffffffffff) + (lo & 0xffffffff)`, advance output, and
  update `best` to `entry.next` or (if none) scan bucket heads above the
  current bucket key; set `LD1 = entries[best].val` (or UINT64_MAX).
  `model_state` becomes `a2b0[...] = 13`. VM pages are 8 MiB, virtual address
  paged (`va >> 23`), stored in memory (no temp spill needed for the samples).
- The ldmf blob model buffer (`0x128a14`) and the descriptor state are persistent
  per thread; `-ldmf0` omits the blob and branch entirely.

### 1.7 Raw graphic special models (states 5..8) exact details

The Wave 2 docs gave the model bases/tables but not the per-stage predictor
layout. Recovered from disassembly (all tested byte-exact):

- **raw8 rec0 decB (`0x14001e920`)**: one stage. Features `fc[0]=b[cur-2]-b[cur-3]`,
  `fc[1]=b[cur-1]-b[cur-2]`; row features from `cur+s-2..` and `cur+s-1..`,
  `cur+2s`; weights at model+8/+0x18; gauges `(pred, fc[1], fr[5])`.
- **raw16 rec0 decB (`0x1400205e0`)**: two stages at base offsets `0, 0x22030`.
  Current features `fc[i]=b[cur-4+i]-b[cur-6+i]` (i=0..7; dot/updates use the
  low 4 words); `frA = row(cur+s-4..)-[cur-4..cur-1,2s..2s+3]`,
  `frB = row(cur+s-4..)-row(cur+s-2..)`; weights +8/+0x18/+0x28 each section.
  Stage1 gauges `(pred, fc[2], frA[2])`; stage2 gauges `(pred, fc[3], frA[3])`,
  vector for stage2 has stage1 delta sign-extended into lane 4. Output bytes =
  `[cur-2]+delta1`, `[cur-1]+delta2` (previous 16-bit pixel), deltas are
  `(pred+res)&0xff`.
- **raw24 rec0 decB (`0x140023670`)**: three stages at base offsets
  `0, 0x22030, 0x44060`. Features masked to 6 lanes for row (`a420 =
  0xffff x6, 0,0`) and 3 lanes for current (`48-bit` mask): `fc[i]=b[cur-3+i]-
  b[cur-6+i]` i=0..2; `frA=row(cur+s-3..)-[cur-3..cur-1,2s..2s+2]` lanes0..5;
  `frB=row(cur+s-3..)-row(cur+s..)` lanes0..5. Stage gauges
  `(pred, fc[k], frA[k])` for k=0,1,2; deltas inserted at lanes 4 and 5 for
  later stages; output = previous pixel bytes `[cur-3..cur-1]` plus three
  deltas.
- **raw32 rec0 decB (`0x140026620`)**: four stages at base offsets
  `0, 0x22030, 0x44060, 0x66090`. `fc[i]=b[cur-4+i]-b[cur-8+i]` (low 4 words
  used); `frA=row(cur+s-4..)-[cur-4..cur-1,2s..2s+3]` 8 lanes;
  `frB=row(cur+s-4..)-row(cur+s..)` 8 lanes. Stage gauges `(pred, fc[k],
  frA[k])` k=0..3; stage vectors add previous signed deltas at lanes 4,5,6;
  output = `[cur-4..cur-1]+deltas`.
- In all raw stages CDF cell header offset is `base + 0x38 + gpred*0x2200 +
  gcur*0x220 + grow*0x22`; 16-symbol target `0x1c00` (TGT16_1C00), shift 7;
  code table from `A706` (`RAW_CODE_TABLE`, base + low_bits(bits)), zig-zag
  residual, signed-16 weight update `+1` when sign(feature)==sign(residual)
  else `-1` for nonzero features (mask `a400`=1 words).
- **gm header and catch-up/adaptive wrapper.** Header byte8 encodes
  `gm=(hdr9[8]>>1)&7`, then `X=gm>>1`, `Y=gm&1`. Raw wrapper model bases are
  sid5 `0`, sid6 `0x23a38`, sid7 `0x71ea0`, sid8 `0xee738`; the catch-up last
  absolute position is stored in each model base qword header (initial zero/
  block-reset) and negative deltas add the dictionary size. Catch-up `Y=1` runs
  only when `delta >= 2*width`; `width=2` rounds delta down to even (`&~1`),
  `width=4` rounds down to multiple of 4 (`&~3`); cap is
  `0x100/0x200/0x300/0x400`; processing starts at `pos-min(delta,cap)+width`,
  steps by width while `< pos`. For `X<2` it calls `cost[X]`; for `X==2` it
  calls `cost[sel]` then `cost[1-sel]` per skipped pixel.
- **Adaptive raw selector.** Shared u16 is `b50+0xe5fe4` (template initial 0),
  `sel=cell>>13`, `weight=cell&0x1fff`. `X=2` calls `decA[sel]` (decodes/
  updates the selected model and returns price), writes the decoded pixel to
  history, then calls `cost[1-sel]`. With `slot0/slot1` prices and
  `cheaper = 1 if slot1 < slot0 else 0`: if `cheaper == sel`, weight `>>=2`
  and sel unchanged; otherwise `weight += (price_sel - min(slot0,slot1)) >> 1`
  clamped to `0x1fff`, and if clamped `>= 0x1f40` (8000) sel becomes `cheaper`
  with weight `>>=3`; final cell `(sel<<13)|weight`.
- **Record 1 architecture** (raw8/16/24/32): distinct from rec0. 9-symbol CDF
  target `TGT9_1AA0` shift 6 (slot stride `0x20`), context from previous-pixel
  OR byte magnitude, zig-zag previous-pixel gradient OR (bit length + plane
  bits); primary slot stride `0x400/0x800/0x1000` for widths 2/3/4. Tree bases
  relative to model base: `0x23238` (w1), `0x46468` (w2), `0x6a898` (w3),
  `0x910c8` (w4; raw32 tree base is relative `0x910c8`, absolute template
  `0x17f800`). w1/w2 use 16-bit binary probs (`0x10000` scale, update shift 5,
  normalized `<0x800000`); w3 uses 8-symbol CDF `TGT8_1E40` shift 8 with
  `A1A0` plane mapping; w4 uses 16-symbol CDF `TGT16_1C00` shift 7 with `A220`
  plane mapping; later tree groups accumulate OR of group symbols for slot
  selection.
- **Price table** is 8192 x u16 at `0x140005e60` (embedded compressed in the
  decoder module to avoid any math-rounding drift). Rec0/classic CDF price is
  `P[(thr[sym+1]-thr[sym])>>2] + bits[sym]*0x1000`; 16-bit binary tree price
  is `P[selected_prob>>3]`. Rec0 cost derives symbols from actual pixel bytes:
  prediction from weight/feature math, residual = signed delta minus
  prediction, zig-zag code maps to symbol via `RAW_CODE_TABLE`, updating CDF
  thresholds/weights like decB. Additional matrix details: raw8 rec0 decA price
  uses `P[(thr[sym+1]-thr[sym])>>2] + bits[sym]*0x1000`; raw8 rec1 primary CDF
  price uses `P[(thr[sym+1]-thr[sym])>>2]` and tree bits use
  `P[selected_prob>>3]`; raw24 rec0 cost uses per-stage
  `signed8((actual_delta-prediction)&0xff)` with
  `actual_delta=(actual_byte-previous_pixel_byte)&0xff` and inserts stage
  deltas as signed bytes into lanes 4/5. All six `-gmXY` combinations
  (X=0..2,Y=0..1) across raw8/16/24/32 (24 oracle streams in
  `/tmp/wp9_gm_matrix`) decode byte-exact, as do the 5 committed gm fixtures
  and default gm0 raw samples (raw8/16/24/32 and WP7 `r8_w64`).

### 1.8 DXT3 explicit alpha (state 4, `0x14002bde0`)

The wrapper context struct from main has `X` = u32 at `pos-16`, `Y` = u32 at
`pos-12`, `Z` = u32 at `pos+c50+4` (only if stride != 0), stride at ctx+0x28.
With `X,Y,Z` nibbles `x12=(X>>12)&f`, `x28=X>>28`, `y12=(Y>>12)&f`,
`y28=Y>>28`, `z16=(Z>>16)&f`, `z20=(Z>>20)&f`, `z24=(Z>>24)&f`,
`z28=Z>>28` (z=0 if stride==0), the 16 nibbles use feature triples `(A,B,C)`
for model cell `0x285c00 + A*0x2200 + B*0x220 + C*0x22`:

```
n0  (x12,z16,x12)   n1  (n0,z20,z16)    n2  (n1,z24,z20)   n3  (n2,z28,z24)
n4  (x28,n0,x12)    n5  (n4,n1,n0)      n6  (n5,n2,n1)     n7  (n6,n3,n2)
n8  (y12,n4,x28)    n9  (n8,n5,n4)      n10 (n9,n6,n5)    n11 (n10,n7,n6)
n12 (y28,n8,y12)    n13 (n12,n9,n8)     n14 (n13,n10,n9)  n15 (n14,n11,n10)
```
Each nibble decodes with 16-symbol CDF target TGT16_1F00 shift 6 (last 3
nibbles go through `FUN_14002d070` which is the same decode/update and returns
the symbol in eax). Output 8 bytes pack nibbles low-nibble-first:
`byte[i] = n[2i] | n[2i+1]<<4` (i=0..7). The feature triples must be evaluated
dynamically in decode order (each `n[i]` tuple entry refers to previously
decoded nibbles, not initial zeros). Initially implemented by precomputing all
16 triples before decoding, which left `n[0]` etc. as zero in later triples and
failed on the first block; dynamic evaluation fixed it. No committed corpus
fixture has type 6, but oracle-packed nonzero-alpha DXT3 streams (dm00/10/20/34)
now decode byte-exact (see §1.9 validation).

### 1.9 DXT colour/alpha states 0..3 exact details

**State 2 (DXT colour endpoint/index, `0x140033130`).** Selector state is the
first u16 of `predictor_state` (`b50+0xe5fe0`), reset to `0x2000` (record 1,
weight 0). The wrapper builds the block context from the previous block / row
above and decodes one of three table-A records (`0x140002e20` table B-like
but for colour: `_rec0_*`, `_rec1_*`, `_rec2_*`): direct `dmX` 0..2 selects the
record; `dmX==3` runs record `sel` with price (`decA`), the other two with
cost functions, and updates the selector word using the same adaptive rule as
`0x1400353a0` (tie keeps current, weight `>>2` when best==sel, otherwise
`weight += (cost[sel]-best)>>1` clamped to `0x1fff`, switch and `>>3` at
threshold `0xdac`). Table-A rec1 uses primary channel blue and final
tri-symbol channel red (`B | G<<8 | R<<16`); rec2 swaps red/blue. The 32-symbol
CDF target at `0x140001260` is 32 symbols with row stride `0x40` (33 stored
shorts including sentinel), not a 16-symbol `0x20`-stride table. Helper CDFs:
`_dec7_10e0` (target 0x10e0, shift 6), `_dec8_11a0` (target 0x11a0, shift6),
`_dec32_1260` (target 0x1260, shift7), `_dec4_2d40` (target 0x2d40, shift7,
4 symbols in 8 stored shorts). `PRICE_TABLE` is the exact 8192-entry u16 table
at `0x140005e60` (`-log2(i/8192)*4096`, rounded/clamped).

**State 3 (`0x140031740`/`0x1400319f0`).** Decodes 16 four-symbol indices with
CDF target `0x140002d40` (8 stored shorts, update shift 7) and packs them into
the 16 two-bit DXT index values (`sym << (2*i)`); the ROR/subtract chain in
the disassembly is an obfuscated equivalent of that packing. Candidate
selection for the previous block uses bits 6..7 of each of the four previous
index bytes (shifts 6, 14, 22, 30); row-above selection uses bits 24, 26, 28,
30 of the row-above index dword. Colour candidates come from `_colors_fe0`
(`0x140032fe0`) / `_colors_f90` (`0x140032f90`) and final selection
`0x140033060` (`_nearest4`).

**State 0 (DXT5 alpha endpoints, `0x1400351c0`/`0x1400353a0`).** The wrapper
builds `(A,B,C,D,E,F,stride)` from current/row-above bytes and dispatches on
`dmY`: 0..3 use table-B record decB directly; `dmY>=4` uses the adaptive
selector stored in `self.predictor_state[1]` (`b50+0xe5fe2`, initial
`0x6000` = selector 3, weight 0). Table-B pointer table base is
`0x140002e20`, stride `0x30`: slot0 cost, slot4 decA (decode+price), slot5
decB. Adaptive: run decA for selected record (value + output bytes), cost
functions for the other three, compute minimum (ties keep earlier index),
update selector with weight `>>2` or `weight + ((cost[sel]-best)>>1)` clamped
`0x1fff`, switch and `>>3` at `0xfa0`; selector = `(nsel<<13)|weight`.
Record 0 uses 9-symbol CDF rows (stored 9 thresholds + sentinel at word9,
14-bit binary tree at `0xb9620+h2*0x800+(ctz-2)*0x100`, shift 4, output
`E+zigzag(accA), F+zigzag(accB)`). Records 1..3 use 16-symbol CDFs
(17-short records with stored sentinel, target 0x1c00/shift7 or 0x8000-scale
binary as detailed in the decoder helpers) and different endpoint combination
formulas (rec1 `out0=AB+ceil(v/2), out1=out0-v` with sign bit; rec2 swaps base
and v roles; rec3 outputs two combined bytes). Direct dmY0..3 and adaptive
dmY=4 (including core `dxt5_16k` dm04/dm34) are validated byte-exact on oracle
streams covering varied endpoint pairs and row-above contexts.

**State 1 (DXT5 alpha indices, `0x140033770`/`0x140033990`).** Decodes 16
3-bit symbols (not 4-bit nibbles) packed into 6 bytes. Bucket comes from
`|byte[pos-2]-byte[pos-1]|` with clamp: `bucket=0` if diff==0 else `bl` if
`bl<5` else `bl-1`; base `0x1f0f80 + bucket*0x12990`. Two table families:
Type R `base+0x12000+row*0x90+nearest*0x12` (8-symbol CDFs, 17 rows used at
0, ctz1..3, ctz1+8, ctz5+8, ctz9+8) and Type P `base+plane*0x2400+ctx*0x12`
(8 planes x 512 9-bit contexts of 3 symbols). Context target uses the
piecewise `_refl` mapping; helpers `0x140035030` (candidate bytes + permutation
`[7,0,6,5,4,3,2,1]` when b<a else `[1,6,2,3,4,5,0,7]`) and `0x140034f80`
(returns symbol in EAX). No persistent selector is used by state 1.

**Validation.** All committed DXT1/DXT5/DDS fixtures pass byte-exact, plus 44
extra oracle streams (dxt1 dm00/10/20/34, varied smooth/perturbed/adaptive
inputs, DXT5 dm00..04/dm34, and a nonzero-alpha DXT3 type-6 stream) decode
exactly. The DXT3 stream exposed a bug in the initial state4 implementation:
the feature list was precomputed before `n[0..15]` were filled; evaluating the
feature triples dynamically in decode order (the formulas in §1.8 are already
in terms of previously decoded `n[i]`) fixed it, and the nonzero-alpha DXT3
decode is now byte-exact.

### 1.10 `-dt0` type 0x3e and states 9..13 (packer-compatible literal path)

With detection disabled (`-dt0`) the packer emits chunks of type 0x3e. The
original main decoder clamps the type to 0x24, whose context row maps phase 0
to context 0x48 -> `state_id = 13`; phases 1..3 map to 0x63 sentinel. The
original decoder reads the second outcome bit for every `state_id < 99` and
then has no switch case for states 9..13 (default 0x14002a620, which loops
without making progress — hence the original decoder page-faults/timeouts on
`-dt0` streams; the official corpus marks those 4 streams `oracle_unpack=crash`
but still expects a reference decoder to recover the input bytes).

The packer, however, **encodes** type 0x3e with the fixed 16-context literal
row `ROWS_5B40[0x0f]` (contexts `0x0f..0x1e`), not the clamped 0x24 row, and
treats `state_id > 8` like the literal-only sentinel: it does **not** encode
the second binary outcome bit for those contexts. The reference decoder
therefore uses `row_off = (0x0f if typ == 0x3e else min(typ, 0x24)) * 16` and
reads the second bit only when `sid != 99 and sid <= 8`. With both rules all
`-dt0` fixtures and the `-pc3`/`-pc4` probes decode byte-exact; the row-0x24
clamp alone desyncs rANS when `pc >= 3` (WP14 `fz_0050`, `fz_0095`; see
`docs/re/fuzz-notes.md`). Detect-models.md §2.1/§2.3/§4.3 should note this
packer/decoder asymmetry (type 0x3e uses the 0x0f row) and that states 9..13
are literal-only in practice; normal streams are unaffected.
- Missing-terminator tolerance: after at least one complete data record, 1..3
  missing zero bytes of the 32-bit terminator are tolerated (matching the edge
  fixtures). Any other truncation, or a data record exceeding the common-header
  `A<<16` capacity, raises a decode error (e.g. `mal_z64_A0`,
  `mal_z64_trunc33/36`).
