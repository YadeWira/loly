# lolz v22c4b — entropy-coding layer (WP5)

Target: `/mnt/IA_LAB/agentes/loly/ref/unpack/cls-lolz_x64.exe`
(SHA-256 `d92f7c60256509f74e36d9b5aab041fe44999b1a3910d70aa83c9d01f062ea29`).

Scope: **entropy coder only** — rANS mechanics, the primitives, the models they use, and
how those models are initialised/reset. Token/LZ semantics belong to WP6/WP7/WP8; this
document records everything needed to implement the coder exactly in C/FreePascal.

Evidence/tooling: offline Ghidra pseudocode
(`/mnt/IA_LAB/agentes/loly/work/pseudo_x64/functions/0xVA.c`), raw assembly
(`/mnt/IA_LAB/agentes/loly/work/wp1/dis.txt`, `objdump -d -M intel`), binary static-table
extraction, and a Python prototype validated against all WP3 sample streams.
Scratch: `/mnt/IA_LAB/agentes/loly/work/wp5/` (`scripts/proto_rans.py`,
`scripts/verify_all.py`, `scripts/extract_tables.py`, `scripts/model_layouts.py`,
`verify.txt`, `tables/tables.json`, `tables/model_layouts.json`, `tables/raw_*.bin`,
`tables/summary.txt`).

Confidence tags: **[C]** confirmed from code/assembly and/or prototype validation;
**[H]** inferred/strong hypothesis; **[?]** still open.

All addresses are VA (`image base 0x140000000`). Static data VA→file offset:
`off = VA - 0x140000c00` (`.text` RVA `0x1000`, raw `0x400`).

---

## 1. rANS core

### 1.1 Common state and renormalisation **[C]**

All primitives share one rANS machine:

* **State `x`** is a single 32-bit `uint32_t`. Arithmetic is **32-bit wrapping**
  (`imul`/`add`/`sub` 32-bit in asm; C `uint32_t` overflow matches, including
  `(x>>k)*freq` products that can exceed 32 bits). In the chunk-header/worker path
  `x` is at `state+0xb40`; in the value decoders it is passed as `uint *param_1`.
* **Byte pointer `in`** is a pointer to the next unread byte. Chunk-header stream pointer
  is `state+0xb48` (initialised from the H substream: first 4 bytes = initial state,
  bytes +4.. = coded bytes). Main-decoder payload pointer is `state+0xb38` (block data
  record): first 4 bytes little-endian = initial state, +4 = coded bytes.
* **Initial state** `x0 = le32(first 4 bytes)`; no validation, no magic.
  **Finalisation**: the decoder has **no final-state check** and ignores any trailing
  bytes (verified: H substreams often leave 1–2 rANS flush bytes unread; prototype).
* **Renormalisation (all precisions)**: after the `x` update,
  ```
  while (x < 0x800000) {          // 1<<23
      x = (x << 8) | *in++;
  }
  ```
  Assembly unrolls the loop twice but semantics are byte-at-a-time. No input-length
  bound check exists in the original (malformed streams read past the buffer); our
  implementation must add a clean bounds error. After renorm, `0x800000 <= x < 2^32`.
* **Model probabilities** are 16-bit unsigned words (`uint16_t`), stored in model
  arrays; updates are `p += (M - p) >> s` for bit 0 / `p -= p >> s` for bit 1
  (M = 0x4000 / 0x8000 / 0x10000 for 14/15/16-bit binary scales). `p` never reaches
  M or 0: the fixed point is within `2^s - 1` of the endpoint (e.g. 15-bit, s=5:
  0x7fe1 max, 0x1f min). Initial value is `M/2` (0x2000 / 0x4000 / 0x8000).
* **Multi-symbol thresholds** are 16-bit unsigned cumulative boundaries. Comparisons
  and target adaptation use **signed 16-bit** semantics (SSE `pcmpgtw` / `psraw`):
  thresholds in normal use stay in `0..0x7fff`; the sentinel word `0x8000` is a signed
  negative number and therefore compares as **false** when it is part of the compared
  vector (`7/8/9`-symbol models). This is essential for those models.

### 1.2 Binary models **[C]**

Three precisions are used. Exact decode equations (`slot = x & mask`, `M = mask+1`):

```
if (slot < p) {                       // bit 0
    x = slot + ((x >> k) * p);        // k = 14/15/16
    p = p + ((M - p) >> shift);
    bit = 0;
} else {                              // bit 1
    x = x - ((x >> k) * p) - p;       // = (slot - p) + (M-p)*(x>>k)
    p = p - (p >> shift);
    bit = 1;
}
renorm();
```

Both `x` terms are 32-bit wrapping. Verified in assembly for 15-bit (`0x14003afc0`,
`0x14003b430`, etc.), 14-bit (`0x140029700`, `0x140037790`, `0x14002d170`) and 16-bit
(`0x14002e630`: `movzx edx,ax` / `shr eax,0x10` / `add eax,0x10000; shr 7`).
No `sub` rounding issue: shifts on `(M-p)` and `p` are logical right shifts of
non-negative 32-bit values and of p≤M.

**Precision/init variants observed** (init constants at `0x14000a4a0/b0/c0`, each 8
shorts of the same value):

| precision | M | mask | init p | typical shift | evidence |
|---|---:|---:|---:|---:|---|
| 14-bit | 0x4000 | 0x3fff | 0x2000 | 5 (also 4,2,7) | `0x140029700`, `0x140037790`, `0x14002d170`, `0x14001adb0/b200/b385`, `0x14002dc90/e160` |
| 15-bit | 0x8000 | 0x7fff | 0x4000 | 4, 5, 6, 2 | `0x14003afc0`, `0x14003b430`, `0x14002d070`, `0x14002dc90/e160/e630`, `0x14002eab0`, `0x14002bde0`, predictors `0x140017410+` |
| 16-bit | 0x10000 | 0xffff | 0x8000 | 7 (also 3,5) | `0x14002e630` (head flag); several predictor routines |

Observed update-shift variants across the binary (from pseudocode/asm):
14-bit shifts {2,4,5}; 15-bit shifts {2,4,5,6}; 16-bit shifts {3,5,7}. The listed WP5
primitives use: `0x14003afc0` 15-bit/5; `0x14003b430` 15-bit/4; `0x14002d070` 15-bit/6
(thresholds); `0x14002dc90/2e160` 15-bit/5 (flag), /6 (32-symbol), /5 (escape), /4
(tree); `0x14002e630` 16-bit/7 (flag), 15-bit/5/6/7 (levels); `0x14002eab0` 15-bit/6;
`0x14002bde0` 15-bit/6; main decoder inline 14-bit/5.
(Shifts 2/3/4/5/6/7 in predictor routines are in WP7 scope but the mechanics are
identical; see the variant inventory in §6.3.)

### 1.3 Threshold multi-symbol models **[C]**

**Model entry layout.** An n-symbol model stores n cumulative thresholds followed by a
sentinel upper bound `0x8000`. Physical spacing depends on n:

| n | words/slot | byte slot | threshold words | sentinel word | notes |
|---:|---:|---:|---|---|---|
| 7 | 8 | 0x10 | 0..6 | 7 | template includes sentinel |
| 8 | 9 | 0x12 | 0..7 | 8 | sentinel written separately |
| 9 | 16 | 0x20 | 0..8 | 9 (+zero pad 10..15) | template includes sentinel + pad |
| 16 | 17 | 0x22 | 0..15 | 16 | sentinel written separately |
| 32 | 33 | 0x42 | 0..31 | 32 | sentinel written separately |

**Decode algorithm (general form):**

1. `slot = x & 0x7fff` (15-bit; `x >> 15` quotient).
2. Build a mask bit `j = 1` iff `signed16(thr[j]) > signed16(slot)` for the compared
   thresholds (SSE: load 8/16 bytes with `movdqu`, broadcast slot with `punpcklwd` +
   `pshufd 0`, `pcmpgtw thr, slot_broadcast`, `packsswb`, `pmovmskb`).
3. Determine symbol:
   * **16-symbol**: 16 thresholds compared in two XMM halves packed with
     `packsswb(xmm5,xmm4)` → 16-bit mask; add sentinel bit `0x10000`; `bsf` gives
     `ctz ∈ 1..16`; `symbol = ctz - 1`. Upper threshold = `thr[ctz]` (word 16 =
     sentinel `0x8000` for symbol 15).
   * **32-symbol**: 32 thresholds compared in two 16-word groups → 32-bit mask; if
     mask == 0 → `symbol = 31`; else `symbol = ctz - 1` (ctz 1..31); upper =
     `thr[symbol+1]` (word 32 sentinel for symbol 31).
   * **7-symbol**: load 8 words = thresholds0..6 + sentinel word7 (`0x8000`, signed
     negative → comparison false). `packsswb(xmm,xmm)` duplicates the 8 sign bytes into
     16 bits; add `0x80` (bit 7) → effective sentinel; `ctz 1..7`, `symbol = ctz-1`.
   * **8-symbol**: load 8 words = thresholds0..7 (sentinel word8 not compared);
     duplicated mask as above; add `0x100` (bit 8); `ctz 1..8`, `symbol = ctz-1`.
   * **9-symbol**: compare the whole 16-word slot (thresholds0..8, sentinel word9
     signed negative, padding zeros); duplicated mask; add `0x200` (bit 9); `ctz 1..9`,
     `symbol = ctz-1`.
   Note the apparent off-by-one constants are explained by `packsswb(x,x)` duplicating
   the low 8 sign bits into bits 8..15; the added constant is the **first bit index not
   occupied by a threshold** (after the duplicate for 7/8/9).
4. **x update** (32-bit wrapping):
   ```
   lower = thr[symbol];  upper = thr[symbol+1];   // sentinel word when symbol is last
   x = (slot - lower) + (upper - lower) * (x >> 15);
   renorm();
   ```
5. **Adaptation toward target prior** (SSE `psubw`/`psraw`/`paddw`): for all updated
   threshold words k:
   ```
   int16_t d = (int16_t)(target[symbol][k] - thr[k]);   // mod 2^16 signed
   thr[k] = (uint16_t)(thr[k] + (d >> shift));          // arithmetic shift (floor)
   ```
   `d>>shift` is floor (x86 `psraw`); for negative d this rounds toward -infinity.
   Sentinel words are either untouched or updated with target column `0x8000` (which
   preserves `0x8000`, diff=0). 7/9-symbol target rows include the sentinel column.

**Target distributions.** All targets are cumulative staircase distributions with
`target[r][k] = step*k` for `k <= r`, and `0x8000 + step*k - 1` (mod 65536) for `k > r`.
Values >0x7fff are deliberately above 1.0: with signed arithmetic shift the fixed point
is `target - (2^shift - 1)`, which stays just below `0x8000` and preserves strict
monotonicity after the initial staircase. They make the adaptive distribution peak at
the last symbol `r` with a tiny smoothing of `step` mass per other symbol. Exact tables
and formulas are in §3.5 and `tables/tables.json`:

| table VA | shape | step | shift | users |
|---|---:|---:|---:|---|
| `0x140002980` | 16×16 | 2 | 5 | chunk type, `0x14003b430` levels, `0x14002dc90` escape, `0x14002e630` level1 |
| `0x140001f00` | 16×16 | 4 | 6 | `0x14002d070`, `0x14002bde0`, `0x14002eab0`, `0x14002e630` level2 |
| `0x140001c00` | 16×16 | 8 | 7 | `0x14002e630` level3 |
| `0x140002140` | 32×32 | 2 | 6 | `0x14002dc90`, `0x14002e160` |
| `0x1400010e0` | 8×8 (7-sym; col7=0x8000; row7 zero) | 9 | — | predictor `0x140017410` head, 7-sym models |
| `0x1400011a0` | 8×8 (8-sym) | 8 | — | predictors, 8-sym models |
| `0x140001aa0` | 9×16 (9-sym; col9=0x8000) | 7 | — | predictors `0x14001adb0+`, 9-sym models |
| `0x140001260` | 32×32 | 4 | 6/7 | predictor SIMD 32-symbol updates (WP7) |

**Context/state fields in threshold models:**
* Chunk type pair (`0x14003afc0`): model at `B+0x10` and escape at `B+0x32` (each
  0x22); no internal context — the first is level1, second is only used when level1
  yields 15.
* Value decoder (`0x14003b430`): `+0x08` = 2-bit binary context shift register
  (`ctx = ((old<<1)|bit)&3`, selects 16-bit prob at `+0x0c+2*ctx`); `+0x0a` = row
  selector byte (prev exponent+1, 0 after zero flag), indexing 32 rows at `+0x2c`
  and `+0x46c` (stride 0x22) and 32 bit-tree rows at `+0x8ac` (stride 0x80).
* `0x14002dc90/2e160`: `param_4` is both boolean context for flag prob (`+0` vs `+2`)
  and row index for the 32-symbol rows (stride 0x42) and escape 16-symbol rows
  (stride 0x22).
* `0x14002e630`: `param_5` indexes first-level rows (stride 0x22, 32 rows), flag probs
  (`param_4 + param_5*2`, 32×16-bit initialised 0x8000) and first-level row offset;
  `s1` selects second-level rows (`+0x480 + s1*0x22`, 16 rows) and combined
  `(s1,s2)` selects third-level rows (`+0x6a0 + s1*0x22 + s2*0x220`, 256 rows).
* `0x14002bde0`: context is the caller struct `param_5`; model indexed by three
  4-bit nibbles with strides 0x22/0x220/0x2200 in b70 region `0x285c00..0x2a7c00`.

### 1.4 Probability storage summary

* Binary p: one `uint16_t` per context slot; contexts are model-specific (e.g. 0/1 for
  chunk type reuse; 4 slots for value flag but only indices 0..3; 32 slots per row in
  `0x14002e630`; 16-short blocks in `b50` etc.).
* Threshold models: 16-bit words contiguous; sentinel `0x8000`; threshold[0] target is
  0 and remains 0 in practice (so slot<lower never occurs). Padding words in 9-symbol
  models are zero; comparisons of them are false because `0 <= slot`.
* All target distributions/templates are extracted in `tables/tables.json`.

---

## 2. Entropy primitives — exact contracts

### 2.1 Chunk header decoder `0x14003afc0` **[C]**

Signature: `void FUN_14003afc0(longlong state, uint *out4)`.
`state` = per-thread state (`param_1`); reads/writes `x` at `state+0xb40` (u32),
`in` at `state+0xb48` (byte*), model base `B = *(void**)(state+0xb90)` (size 0x4a5c).
Writes `out4[0]=type, out4[1]=A, out4[2]=B, out4[3]=C`.

1. **Type-reuse flag** (15-bit binary, shift 5):
   `ctx = *(uint32*)(B+0x4a58)` (0 or 1); prob `p = *(u16*)(B + 2*ctx)`.
   Decode bit. If bit=0: store context 0 and decode a new type. If bit=1: store
   context 1 and `type = *(u8*)(state+0x65)` (previous type; state field, initial 0).
2. **New type** (only bit=0): 16-symbol model1 at `B+0x10` (thresholds 0x10..0x2e,
   sentinel 0x30=0x8000), target `0x140002980[s1]`, shift5 → `s1`.
   If `s1 != 15`: `type = table_a6a7[s1]`.
   If `s1 == 15`: 16-symbol model2 at `B+0x32` (sentinel `B+0x52`), same target/shift
   → `s2`; `type = table_a6b7[s2]`.
   Byte tables (16 bytes each):
   * `0x14000a6a7`: `00 01 02 03 04 05 06 07 08 0c 0d 0e 0f 3f 3e 00`
   * `0x14000a6b7`: `10 11 12 13 20 21 22 23 24 00 ... 00` (s2>8 → 0x00)
   Both models adapt thresholds toward `0x140002980[symbol]` (shift5).
   Store `type` into `*(u8*)(state+0x65)` and `out4[0]`.
3. **A = `0x14003b430(x, in, B+0x54)`**.
4. If `type == 0x3f`: `B_field = A`, `C = 0` (no further decodes).
   Else: **B_field = `0x14003b430(x, in, B+0x1900)`**;
   if `type < 0x10 && table_a6c7[type] != 0`: **C = `0x14003b430(x, in, B+0x31ac)`**
   else `C = 0`.
   `table_a6c7` (16 bytes): `00 01 01 01 01 01 01 01 01 01 01 01 00 00 00 00`
   (types 1..11 need C; 0 and 12..15 do not).
5. Writes `out4[3]=C`, `out4[1]=A`, `out4[2]=B`; returns void.
   Return values are uint32 in the out array (A/B/C can be up to 2^31-ish; values are
   32-bit ints, see `0x14003b430`).
6. Worker use (`0x140028a40`): `type` drives chunk handling: types 1..4 output length
   `B_field*type`; types 5..7 output `B_field * {2,4,4,4}[type-5]`; type 0x3f copies
   `B_field` raw bytes; otherwise main decoder with length `A` and compressed input
   `B_field` bytes. Thus empirically **A = uncompressed chunk length**, **B_field =
   compressed record bytes** for normal chunks; for raw 0x3f, A=B=raw length
   (confirmed by prototype: `sum(A or raw B) == input size`, `sum(B) == record bytes`
   for all 20 WP3 samples).

Model layout `B` (0x4a5c, reset by `0x14003edb0`):
`B+0x00..0x0f` 8 binary probs 0x4000 (first two used at +0/+2); `B+0x10` 16-symbol
model1; `B+0x32` 16-symbol model2; `B+0x54`, `B+0x1900`, `B+0x31ac` three 0x18ac value
models for A, B, C; `B+0x4a58` u32 flag context (0).

### 2.2 Value / length decoder `0x14003b430` **[C]**

Signature: `int FUN_14003b430(uint *x, undefined8 *inptr, longlong model)`.
Returns value in **EAX** (pseudocode `return iVar27`; asm accumulates in `eax`).
Model block size 0x18ac; pointers:
`param_3+0x8` = ctx byte (2-bit), `+0xa` = row byte, `+0xc` = 16 binary probs (15-bit,
initialized 0x4000; only `+0xc+2*ctx` used with ctx 0..3).

1. **Zero flag**: 15-bit binary at `+0xc+2*ctx`, shift **4**. Context update always:
   `*(u8*)(m+8) = ((old<<1)|bit)&3`. If bit=0: `*(u8*)(m+0xa)=0`, return 0.
2. **Exponent level 1**: row = `*(u8*)(m+0xa)` (0..31); decode 16-symbol model at
   `m+0x2c + row*0x22` (16 thresholds + sentinel at +0x20 within row), target
   `0x140002980[sym]`, shift5. If symbol==15 (`0xf`):
3. **Exponent level 2 (escape)**: decode 16-symbol at `m+0x46c + row*0x22`, same
   target `0x140002980[sym2]`, shift5. `exponent = 15 + sym2` (0..30 total).
   Otherwise `exponent = sym1`.
4. **Refinement bit-tree**: `acc=1; node=1;` repeat `exponent` times:
   prob = 15-bit binary at `m + 0x8ac + exponent*0x80 + node*2`, shift **4**;
   `node = (bit + node*2) & 0x3f`; `acc = bit + 2*acc`.
   Bit-tree is 32 rows (exponent 0..30; 32 rows allocated) × 64 probs (0x80 bytes,
   all init 0x4000). Because of the `&0x3f` mask, for exponent>6 node indices wrap
   modulo 64 (verified in asm `and r13d,0x3f`) — deterministic even if unusual.
5. Store row for next call: `*(u8*)(m+0xa) = exponent + 1` (0..31); return `acc`
   (`= 2^exponent + bits`). For exponent 0, bit-tree reads 0 bits and returns 1.
   Return value fits signed 32-bit (max exponent 30 → up to 2^31-1; read as int EAX).

Full model block layout (0x18ac):
`+0x00..0x0b`: header (ctx at +8, row at +0xa); `+0x0c..0x2b`: 16 shorts initialized
0x4000 (first 4 used); `+0x2c`: 32 rows×0x22 level1; `+0x46c`: 32 rows×0x22 level2;
`+0x8ac`: 32 rows×0x80 (64 probs each) bit-tree.

### 2.3 `0x14002d070` — 16-symbol 15-bit decoder **[C]**

Signature: `void FUN_14002d070(uint *x, undefined8 *in, short *model)`.
Ghidra shows `void` but asm **returns symbol in EAX**:
`lea eax,[r10-1]` at `0x14002d0bf` is not modified before `ret`.

* `model` points to one 17-word entry (16 thresholds + sentinel word16 `0x8000`,
  stride between models is 0x22; callers pass `base + n0*0x22 + n1*0x220 + n2*0x2200`).
* Decode 16-symbol 15-bit threshold model: mask over 16 thresholds, add `0x10000`,
  `bsf`, lower/upper thresholds, x update, renorm. `symbol = bsf-1`.
* Target adaptation: `0x140001f00[symbol]`, shift **6** (SSE `psraw 6`), all 16
  thresholds updated; sentinel unchanged.
* Returns symbol 0..15 in EAX; `x`/`in` updated.
* Calls are made 3× at end of `0x14002bde0` and from predictors; the same semantics
  appear inline in `0x14002bde0` and other SIMD decoders.

### 2.4 `0x14002dc90` and `0x14002e160` — 32-symbol composite value decoder **[C]**

Signatures: `longlong FUN_14002dc90(uint *x, undefined8 *in, longlong model, longlong param4)`.
`0x14002e160` is **identical** except one constant: bit-tree node mask `0x3ff`
(1024 nodes) instead of `0xfff` (4096 nodes) (confirmed by text diff and asm).

Model base = `param3` (in ldmf buffer: `state+0xab8` + 0x20, +0xc25c0; see §3.4).
Layout:
* `+0x00,+0x02`: two 15-bit binary flag probs (init 0x4000), selected by
  `(param4 != 0)`; shift **5**.
* 32-symbol rows: `rowbase = param3 + param4*0x42`; thresholds at `rowbase+0x10..+0x4f`
  (32 shorts = 0x40 bytes), sentinel `0x8000` at `rowbase+0x50` (word32); stride 0x42,
  48 rows in the ldmf buffer. Target `0x140002140[symbol]` (row stride 0x40, 32 words),
  shift **6**.
* Escape 16-symbol rows: base `param3 + param4*0x22 + 0xc70`, thresholds 16 shorts +
  sentinel (0x22); 48 rows; target `0x140002980[sym2]`, shift **5**.
* Bit-tree: rows at `param3 + exponent*0x2000 + 0x12d0`; 0x2000 bytes per row =
  4096 15-bit probs; 48 rows allocated (exponent 0..46); shift **4**;
  node mask `0xfff` (2dc90) or `0x3ff` (2e160).

Algorithm:
1. `slot = x & 0x7fff`; if `slot < flag_prob` then bit0 → update flag, `return 0`
   (x updated, renorm).
   Else bit1 → decode proceeds.
2. Decode 32-symbol model → symbol `s` 0..31 (mask==0 → 31; else ctz-1; lower/upper
   from stored 32 thresholds with sentinel at word32).
3. If `s == 31`: decode escape 16-symbol model at same `param4` row → `s2` 0..15;
   `exponent = 31 + s2` (31..46). Else `exponent = s`.
4. Decode `exponent` bits from bit-tree row `exponent` (start node 1, result longlong
   accumulator `acc=1; acc = bit + 2*acc`, node = (bit + 2*node) & mask).
5. Return `acc` as `longlong` (`= 2^exponent + bits`, up to ~2^47).
The caller (`0x14002d170`) assigns it to 32-bit fields in some cases; keep 64-bit in C.

### 2.5 `0x14002e630` — 16-bit-flag composite interval decoder **[C]**

Signature: `int FUN_14002e630(uint *x, undefined8 *in, longlong *tableptr, longlong model, longlong param5)`.
Return value in EAX (`int`).

1. **Flag**: **16-bit binary** (`mask 0xffff`, `M=0x10000`, shift **7**) at
   `model + param5*2`. There are 32 initialised 16-bit probs 0x8000 at `model+0`.
   Bit0 → update and `return 0`; bit1 → continue. (`x` arithmetic 32-bit; renorm same
   `0x800000` loop.)
2. **Level 1** (15-bit, shift5): 16-symbol model at
   `model + param5*0x22 + 0x40`, target `0x140002980[s1]`, 32 rows (param5 0..31).
   Decoded `s1` indexes table entry `E = (*tableptr)[s1]` (8-byte entries:
   `int32 base = E[+0]`, `uint8 e = E[+7]`), `int32 acc = base`.
3. If `e > 4` (16-symbol 15-bit, shift6): model at
   `model + s1*0x22 + 0x480` (16 rows, target `0x140001f00[s2]`) → `s2` 0..15.
   `shift = max(8,e) - 4`; `acc += (int32)(s2 << shift)`.
   If `e >= 9`: `d = e - 8`; `oldx = x_after_level2`; `x = oldx >> d`; renorm;
   `acc += (int32)((oldx & ((1u<<d)-1)) * 16)`. (If 5≤e≤8 no extra bits beyond s2.)
   If `e ≤ 4`: `s2 = 0`, no level2/extra.
4. **Level 3** (15-bit, shift7): 16-symbol model at
   `model + 0x6a0 + s1*0x22 + s2*0x220` (256 rows, target `0x140001c00[s3]`) →
   decode ctz `u20`; symbol `s3 = u20-1`; `u20` is 1..16.
   **Return `u20 + acc`** (note: returns ctz, i.e. symbol3+1, added to the int32 acc;
   all int32 wraps).

Model instance layout (0x28a0 bytes): `+0x00..0x3f` 32 16-bit flag probs (0x8000);
`+0x40` 32 rows×0x22 level1; `+0x480` 16 rows×0x22 level2; `+0x6a0` 256 rows×0x22
level3. Two instances in ldmf buffer at `0x1238d4` and `0x126174` (see §3.4).
Table pointer `tableptr` dereferences to entries of 8 bytes: int32 value + byte at +7
(bit-length/extra-bits count); structure also used by `0x14002eab0`.

### 2.6 `0x14002eab0` — interval-value decoder **[C]**

Signature: `ulonglong FUN_14002eab0(uint *x, undefined8 *in, longlong *tableptr, short *thr)`.
Returns `uint64_t` (caller commonly truncates to 32 bits).

* `thr` points to 34 shorts = two 16-symbol 15-bit models:
  first `thr[0..15]` + sentinel `thr[16]`; second `thr[17..32]` + sentinel `thr[33]`.
  Both models adapt toward `0x140001f00[symbol]` with shift **6**.
* Steps:
  1. Decode first 16-symbol model → `s1` (0..15). If `s1 < 12`, return `s1`.
  2. If `s1 >= 12`: decode second model → `s2` (0..15).
     `base = (s1) + table[*tableptr][s2].int32` (entry at `*tableptr + s2*8`, int32).
     `e = table[*tableptr][s2].byte7`.
  3. If `e > 2`: `d = (e - 2) & 31`; `oldx = x`; `extra = (oldx & ((1<<d)-1)) * 4`;
     `x = oldx >> d`; renorm; return `base + extra`. Else return `base`.
  Note `d` is `(e+0x1e)&0x1f` in the binary; for e=3..31 this is e-2. The mask uses
  pre-shift x; the state consumes low d bits and renorms. Multiplication by 4 is
  scale factor of the interval; matches ldmf size fields (WP8 semantics).

### 2.7 Adaptive literal/token decoders `0x14002ed20`, `0x14002f940`, `0x140030410`, `0x140030f10` **[C/H]**

All four share the exact same signature and calling contract:
```
FUN_x(state, model_ptr, x_ptr, in_ptr, block_index, out_off, out_base, lookback_base,
      uint16 *adaptive_cell)
```
They are **literal-run decoders/predictors** called from the main LZ decoder (caller
switch cases 5..8 in `0x140029700`; equivalent sites in `0x140037790`). They do not
contain rANS arithmetic directly; they repeatedly call predictor routines through the
function-pointer table at `0x140002b80` (24 functions 0x14001e340..0x140027e60, grouped
as 8 records of 0x30 bytes: `{+0: A, +0x20: B, +0x28: C}`), passing `(state_struct,
0, x_ptr, in_ptr)`; each predictor callback does its own rANS decoding/updating and
returns a prediction. The function writes the decoded literal bytes at
`out_base+out_off` and returns the packed 32-bit value.

Common structure:
* `mode = *(u8*)(state+0xc38) >> 1` (0..3) selects a predictor sub-family for the
  pre-pass through lookback history; if `(state+0xc38 & 1)` is set, the function first
  re-evaluates context models over up to `lookback_cap` previous output bytes.
* Main decode loop: `idx = (*adaptive_cell) >> 13` (3-bit method index 0..7),
  `prob = (*adaptive_cell) & 0x1fff` (13-bit). It calls `tableA[idx]` into slot
  `slot[idx]` and also the two fixed comparison methods 0 and 1 into `slot[0]`,
  `slot[1]` (special-cased to avoid duplicate calls when `idx` is 0 or 1), then:
  ```
  b = (slot[1] < slot[0]);
  if (b == idx) out_prob = prob >> 2;               // keep method, shrink bits
  else {
     A2 = (slot[1] < slot[0]) ? slot[1] : slot[0];
     prob2 = prob + ((int32)(slot[idx] - A2) >> 1);
     p = min(prob2, 0x1fff);
     if (p > 7999) { idx = b; p >>= 3; }             // 0x1f40 = 8000 threshold
     out_prob = p;
  }
  *adaptive_cell = out_prob + idx * 0x2000;          // bits15..13 method, bits12..0 prob
  ```
  All arithmetic is 32-bit; the constant `7999` (0x1f40) and `>>1`, `>>2`, `>>3` are
  exact.
* Returned packing (caller extracts):
  * `0x140030f10`: writes 1 byte at `out[out_off]`; caller uses `ret & 0xff`,
    `out_off += 1`; lookback cap 0x100 step 1; model pointer `b78 + 0x0`; tables
    0x140002b80/0x2ba0/0x2ba8/0x2bb0 (windows record 0; A at rec idx, B/C at +0x20/+0x28).
  * `0x140030410`: writes 2 bytes (`short`); caller uses `(ret>>8)&0xff`,
    `out_off += 2`; cap 0x200 step 2; model ptr `b78 + 0x23a38`; tables
    0x140002be0/0x2c00/0x2c08/0x2c10 (record window base rec2).
  * `0x14002f940`: writes 4 bytes; caller uses `(ret>>16)&0xff`, `out_off += 3`;
    cap 0x300 step 3; model ptr `b78 + 0x71ea0`; tables
    0x140002c40/0x2c60/0x2c68/0x2c70 (window rec4).
  * `0x14002ed20`: writes 4 bytes; caller uses `(ret>>24)`, `out_off += 4`;
    cap 0x400 step 4; model ptr `b78 + 0xee738`; tables
    0x140002ca0/0x2cc0/0x2cc8/0x2cd0 (window rec6).
* Each function also uses `state+0xc00` (output context state pointer) and
  `state+0xc50` (lookback offset) and reads previous bytes from `lookback_base`
  (`param_7` = start-of-buffer fallback, `param_8` = current buffer); this is literal
  context modelling, WP6/WP7.
* `param_7/param_8` handling with negative lookback (wrap to previous dictionary block)
  matches the buffer boundary handling; exact buffer pointer semantics WP6.

### 2.8 `0x14002bde0` — context-model block helper **[C/H]**

Signature: `void FUN_14002bde0(longlong b70, undefined8 unused, uint *x, undefined8 *in, longlong ctx)`.
Called by `0x140029700` directly and by `0x140037790` via wrapper `0x1400399a0`;
`b70 = *(void**)(state+0xb70)` (workspace size 0x2a7c00), `unused=0`, `ctx` is a
16-byte stack context struct built by WP6 from nearby output bytes/offsets.

Entropy mechanics:
* Decodes **16 symbols** in sequence: 13 inline 15-bit 16-symbol threshold decodes
  (`+0x10000`, target `0x140001f00`, shift 6 / `psraw 6`) followed by 3 calls to
  `0x14002d070` (same model/target/shift6). Each symbol is a 4-bit nibble 0..15.
* Model address for each decode lies inside `b70 + 0x285c00 .. b70+0x2a7c00`, a grid of
  4096 models of 0x22 bytes indexed by three nibbles with strides `0x22`, `0x220`,
  `0x2200`:
  ```
  addr = b70 + 0x285c00 + a*0x22 + b*0x220 + c*0x2200   (a,b,c = 0..15)
  ```
  The first decode uses `b70 + 0x285c00 + rdx*0x2222 + nibble*0x220` (asm confirms
  `0x2222 = 0x2200+0x22`; `rdx = 0` in both callers, so effectively standard grid).
* After every nibble the function updates the packed nibble history in `ctx`:
  fields at `ctx+0x04`, `ctx+0x08` hold two 32-bit registers each containing eight
  nibbles; the update is `r = rot_right4(r) - 1 + nibble` (asm/pseudocode:
  `((r >> 4) | (r * 0x10000000)) - 1 + nibble`), i.e. a rotating nibble stack; initial
  nibble indices for each model address come from nibbles of `ctx+0x10`, `ctx+0x14`,
  `ctx+0x20` (and optional `ctx+0x28` pointer flag) — exact field semantics WP6/WP7.
* At the end writes nibble histories to `ctx+4`, `ctx+8`; no return value. Output is
  via `ctx` and model table updates.

### 2.9 Inline 14-bit binary coder in main decoders `0x140029700` / `0x140037790` **[C]**

Both main LZ decoders contain identical inline binary code (same equations; confirmed
both sources and asm):

* At entry of each block decode:
  `x = *(uint32*)(*payload_ptr)` (`payload_ptr = *(void**)(state+0xb38)`), `in =
  payload_ptr + 4`; kept in stack locals `local_134` and `local_b0` (2900) / `local_68[0]`
  and `local_68+8` (37790).
* **Two-bit decision** near the top of the token loop (14-bit, M=0x4000, mask 0x3fff,
  shift **5**):
  ```
  pA = *(uint16*)(base + uVar19*0x40 + stateidx*4);        // lVar36 = *(longlong*)(state+0xb50)
  slot = x & 0x3fff;
  if (slot < pA) {
      x = (x>>14)*pA + slot;  pA += (0x4000 - pA)>>5;  bitA = 0;
      if (statebyte < 99) {                                // statebyte = *(u8*)(table5ac0 + ctxbyte)
          pB = *(uint16*)(base + uVar19*0x40 + stateidx*4 + 2);
          if (slot < pB) { x = (x>>14)*pB + slot; pB += (0x4000-pB)>>5; bitB=0; }
          else           { x = x-(x>>14)*pB - pB; pB -= pB>>5;        bitB=1; }
          state_code = bitB * 2;       // 0 or 2
      } else state_code = 0;
  } else {
      x = x - (x>>14)*pA - pA; pA -= pA>>5; state_code = 1;
  }
  renorm();   // same while x<0x800000
  ```
  So the three-way state code is 0=(bitA=0,bitB=0), 1=(bitA=1), 2=(bitA=0,bitB=1).
  `stateidx` is `local_78 = state+0x60` dword; `uVar19` is the context byte from
  `state+0x68` table (`0x140005b40 + min(type,0x24)*0x10`) masked by `state+0xc39`;
  `statebyte` from `state+0x70` table `0x140005ac0`. These are LZ/context details WP6.
* No difference between the two decoders in the coder mechanics (both 14-bit, shift5,
  same renorm threshold); they differ in context-mixing wrappers (`0x14002bde0` vs
  `0x1400399a0`, `0x140035820` vs `0x140039ae0`) and predictors (WP6/WP7).
* Later in the literal path both decoders also perform inline **16-symbol/model table
  updates** (SIMD `psraw 6`/`psraw 7` on 8-word vectors with tables at e.g.
  `0xe6680`, `0xf9cc0`, `0x26c80`, `0x194ec0`; no rANS bits in those updates beyond
  the block model context). Those are context-model mechanics (WP6/WP7); the binary
  decision itself is the only inline 14-bit coder primitive.

---

## 3. Model initialisation / reset

All reset/init functions are called per block group from the worker (`0x140028a40`):
`FUN_14003e430(&state->b50, &state->options)` then `FUN_14003edb0(state->b90)`. The
per-thread state is allocated/initialised by `FUN_14003b8a0` (see §3.6). Empirically
(prototype) the chunk-header models and H-stream rANS state carry continuously across
blocks of a stream in all WP3 samples; model resets are per outer work-unit/stream
initialisation and per documented call sites.

### 3.1 `0x14003edb0` — header model reset (`state+0xb90`, size 0x4a5c) **[C]**

`param_1` = B. Templates: `0x140002940..0x2958` = uniform 16-symbol
`[0,0x800,...,0x7800]`; `0x14000a4c0/a4c8` = 16 shorts 0x4000; sentinel `0x8000`.

Writes:
* `B+0x00..0x0f` = 8 shorts 0x4000 (flag probs; first 2 used); `B+0x4a58` dword = 0.
* `B+0x10..0x2f` = uniform thresholds; `B+0x30` = 0x8000; `B+0x32..0x51` = uniform
  thresholds; `B+0x52` = 0x8000 (type models).
* For `base` in {`0x54`, `0x1900`, `0x31ac`} (each value model 0x18ac):
  `base+0x00..0x0b` zeroed; `base+0x0c..0x2b` = 16 shorts 0x4000;
  two arrays each 16 blocks×0x44 at `base+0x2c` and `base+0x46c` = 32 rows×0x22 uniform
  16-symbol staircase with sentinel `0x8000` (written at each 0x22 row's word16);
  bit-tree `base+0x8ac..0x18ab` = 0x80 blocks×0x20 bytes = 32 rows×64 shorts 0x4000.
* Exact offsets from pseudocode: `0x1900` header zeros at 0x1900/04/08, probs at
  0x190c..0x192b, levels 0x192c..0x1d6c, 0x1d6c..0x21ac, tree 0x21ac..0x31ac;
  `0x31ac` likewise ends 0x4a58. Matches model spill sizes exactly.

### 3.2 `0x14003e430` — base/option model reset (`b50` etc) **[C]**

Signature: `void FUN_14003e430(longlong *ptrs, longlong options)`.
`ptrs[0]=b50`, `[1]=b58`, `[2]=b60`, `[3]=b68`, `[4]=b70`, `[5]=b78`.
`options = state+0xc20`; relevant option fields: `options+0x08 = c28` (rd code derived
`(rd+1)*0x800`, default 0x10000), `options+0x14 = c34` (header `rt`, 0..2),
`options+0x15 = c35` (header `lm`, 0..4). Templates:
`a4a0=0x2000` (14-bit half), `a4b0=0x8000` (16-bit half), `a4c0=0x4000` (15-bit half);
`1ec0/1bc0/2940` = uniform 16-symbol; `2ee0/1160` = uniform 8-symbol;
`2100` = uniform 32-symbol; `1a60` = uniform 9-symbol.

**b50 (size 0xe5fe8) layout** (from `0x14003e430` + `0x14003c9d0` at `0x1c560`):
* `0x0000..0x1240`: 0x92 blocks × 16 binary probs 0x2000.
* `0x1240..0xad60`: 0x248 blocks × 2×16-symbol models (template 1ec0, sentinel 0x8000).
* `0xad60..0x1bd60`: 0x400 blocks × 2×16-symbol models (1ec0).
* `0x1bd60..0x1c560`: 0x40 blocks × 16 binary probs 0x8000.
* `0x1c560..0x364ca`: initialised by `0x14003c9d0(b50+0x1c560)` — exact region table in
  `tables/model_layouts.json` (`b50_c9d0_regions`): 8-symbol pairs, 16-symbol pairs,
  binary prob blocks, single 16-symbol models, etc. Ends exactly at `0x364ca`.
* `0x364ca..0x3ffea`: 0x248 × 16-symbol pairs (1ec0).
* `0x3ffea..0x4a42a`: 0x490 × 8-symbol pairs (2ee0).
* `0x4a42a..0xe562a`: 0x2480 × 16-symbol pairs (1ec0).
* `0xe562a..0xe5fba`: 0x24 × 16-symbol pairs (1ec0).
* `0xe5fba..0xe5fdc`: one 16-symbol model (1ec0 + sentinel `0xe5fda`).
* `0xe5fe0`: three u16 constants `0x2000, 0x6000, 0` (read as packed dword
  `0x60002000` by main decoder init).

**b58 (allocated iff c35<3; size 0x1b96c0)**: regions as in `model_layouts.json`:
0x0 0x920×16-pairs (1ec0), 0x26c80 0x2480×16-pairs (1ec0), 0xc1e80 0x1240 blocks
binary 0x8000, 0xe6680 0x490×16-pairs (1bc0), 0xf9cc0 0x2480×16-pairs (1ec0),
0x194ec0 0x1240 binary 0x8000.

**b60 (c35 selection)**:
* c35 ∈ {1,3}: size 0x992200; regions: 0x0 0x80×0x44; 0x2200 0x2800×0x44;
  0xac200 0x8000×0x44; 0x2cc200 0xa00×0x20 binary 0x8000; 0x2e0200 0x800×0x44;
  0x302200 0x4000×0x44; 0x412200 0x10000×0x44; 0x852200 0xa000×0x20 binary 0x8000.
* c35 ∈ {2,4}: size 0x3420000; 0x0 0x1000×0x20 binary 0x8000; 0x20000 0x50000×0x20;
  0xa20000 0x100000×0x20; 0x2a20000..0x3420000 zeroed (memset 0xa00000).
* c35 == 0: b58 only.

**b68 (allocated iff c34 != 0; size `(c28+0x2000)*2 + 0x9c4c2`)**: regions:
0x0 0x2480×0x44 (1ec0); 0x9b200 0x24×0x44 (1ec0); 0x9bb90 9 single 16-symbol models
at 0x22 stride (2940); 0x9bcc2 0x40×0x20 binary 0x2000; 0x9c4c2
`((c28+0x2000)>>4)` blocks ×0x20 binary 0x2000 (covers to end). Also a conditional
extra template write for remainder when `(c28+0x2000)` not a multiple of 16; exact
pseudocode condition at `0x14003e430` (minor edge case; see open questions).

**b70 / b78**: `FUN_14003db50(b70)` (0x2a7c00) and `FUN_14003cee0(b78)` (0x207800).
Full region lists are in `tables/model_layouts.json` (b70/b78 sections). They hold
predictor workspaces: 7/8/9/16/32-symbol models plus binary-prob arrays; e.g. b70's
`0x285c00..0x2a7c00` is the 4096×(0x22) grid used by `0x14002bde0`; b78's sections
match the four literal-decoder model offsets (`+0`, `+0x23a38`, `+0x71ea0`, `+0xee738`).

### 3.3 `0x14003c9d0` **[C]**

Initialises `b50+0x1c560` (size 0x19f6a; ends at `b50+0x364ca`). Exact region list in
`tables/model_layouts.json`; uses the same templates/targets (8-symbol 1160/2ee0,
16-symbol 2940/1ec0/1bc0, binary 0x2000/0x8000). Its end offset matches the next
`0x14003e430` loop start exactly — useful sanity check.

### 3.4 `0x14003d330` — ldmf model buffer (`state+0xab8`, size 0x128a14) **[C/H]**

Layout (offsets relative to buffer base):
* `0x00..0x1f`: 16 binary probs 0x2000.
* `0x20`: composite 32-symbol model instance A, size 0x612d0:
  flag probs at +0; 32-symbol rows +0x10 (48 rows stride 0x42, template 2100 = uniform
  32-symbol, sentinel 0x8000); escape 16-symbol rows +0xc70 (48 rows stride 0x22,
  template 2940); bit-tree +0x12d0 (48 rows × stride 0x2000, 0x4000 probs, 0x3000
  blocks of 0x20 bytes).
* `0x612f0`: identical instance B (spare/alternate; no direct call found in `0x14002d170`
  — open).
* `0xc25c0`: identical instance C (`0x14002d170` uses +0x20 and +0xc25c0; worker
  ldmf init uses +0xc25c0).
* `0x123890`: 34-short thresholds for `0x14002eab0` (two 16-symbol uniform models).
* `0x1238d4`: `0x14002e630` model instance #1 (size 0x28a0): 32 flag probs 0x8000 at
  +0; level1 32 rows at +0x40 (0x22); level2 16 rows at +0x480; level3 256 rows at
  +0x6a0 (all target-model uniform templates 2940/1ec0 variant per source).
* `0x126174`: `0x14002e630` model instance #2 (size 0x28a0); ends at 0x128a14.

### 3.5 Extracted static tables (`/mnt/IA_LAB/agentes/loly/work/wp5/tables/`) **[C]**

Machine-readable outputs:
`tables.json` (values, VA, kind, shapes, formulas, descriptions), `model_layouts.json`
(state/model buffer layouts and option mapping), `summary.txt`, raw dumps
`raw_targets_all_10e0.bin` (0x1400010e0..0x1400018e0), `raw_templates_10a0.bin`,
`raw_freq_price_5e60.bin` (0x140005e60, 8192 u16 = 16 KiB), `raw_ctx_class_5b40.bin`,
`raw_header_tables_a690.bin`.

Key shapes (all verified against binary bytes and formulas by script assertions):
* `0x140002980` 16×16 stride 0x20: `T[r][k]=2k if k<=r else 0x8000+2k-1`.
* `0x140001f00` 16×16 stride 0x20: step 4 (same formula); `0x140001c00` 16×16 step 8.
* `0x140002140` 32×32 stride 0x40: step 2.
* `0x140001260` 32×32 stride 0x40: step 4 (predictor SIMD 32-symbol target).
* `0x1400010e0` 8×8 stride 0x10: rows0..6 step9 (`k=7` col=0x8000 preserve; row7 zero).
* `0x1400011a0` 8×8 stride 0x10: step8.
* `0x140001aa0` 9 rows×0x20: cols0..8 step7, col9=0x8000 preserve, cols10..15 zero.
* Templates: `0x140002940`/`0x140001ec0`/`0x140001bc0` 16-short uniform
  `0x800*k`; `0x140001160`/`0x140001e00`/`0x140002ee0` 8-short uniform `0x1000*k`;
  `0x140002100`/`0x140001220` 32-short uniform `0x400*k`; `0x140001a60` 16-word
  9-symbol slot (`floor(k*32768/9)`, sentinel word9); `0x1400010a0` 8-word 7-symbol
  slot (`floor(k*32768/7)`, sentinel word7); `0x14000a4a0/b0/c0` eight shorts of
  0x2000/0x8000/0x4000.
* Bit flags/context tables: `0x14000a6a7`, `0x14000a6b7`, `0x14000a6c7`,
  `0x140005a98` (37 bytes, chunk masks), `0x140005ac0` (100 bytes state lookup,
  0x63 sentinel), `0x140005b40` (37×16 context classes), `0x14000a510` `{2,4,4,4}`,
  tree-length byte tables `0x14000a6d7/6e7/6f7/707/717`, raw auxiliary bytes
  `0x14000a690..`.
* Predictor dispatch table `0x140002b80` (8 records ×0x30 bytes; each record has A at
  +0, B at +0x20, C at +0x28) and family `0x140002d80` (function pointers
  `0x140017090`..`0x14001de70`). Full raw values in `tables.json`.

### 3.6 Header options → state fields (`FUN_14003b8a0`) **[C]**

Header 9-byte bitfields are copied into `state+0xc20..0xc48`:
* `c20 = dict_bytes = w1[19:13]<<24`
* `c24 = w0[30]` (`cm`; 1→`0x140029700`, 0→`0x140037790`)
* `c2c = b8[0]` (`ldmf`; allocates ldmf model buffer 0x128a14 via `0x14003d330`)
* `c28 = w1[7:0]*0x800 + 0x800` (rd-derived; default 0x10000)
* `c34 = w1[12:11]` (`rt`; nonzero allocates+initialises b68 with size
  `(c28+0x2000)*2 + 0x9c4c2`)
* `c35 = w1[10:8]` (`lm`; selects b58/b60 init variant per §3.2)
* `c36 = w0[28:26]`, `c37 = w0[25:23]`, `c38 = b8[3:1]` (`gm`), `c39 = (1<<pc)-1`
  (`w0[22:20]`), `c3a/c3c/c3d/c3e/c3f = 8 - bm/blo/blr/bll/bc`, `c41 = w0[31]` (mtt),
  `c42 = w1[23:20]+1` (threads), `c44 = w1[31:24]*0x200000 + 0x200000`, `c48 = flag`.
* Allocations in `FUN_14003b8a0`: state 0x1498 bytes; dictionary blocks; `b50`
  0xe5fe8; `b58` 0x1b96c0 if c35<3; `b60` 0x992200 (c35 1/3) or 0x3420000 (c35 2/4);
  `b68` `(c28+0x2000)*2+0x9c4c2` if c34; `b70` 0x2a7c00; `b78` 0x207800; `b90` 0x4a5c;
  ldmf model buffer 0x128a14 if `c2c`.

---

## 4. C-ready pseudocode

Self-contained core (matches the validated Python prototype and x86 semantics):

```c
#include <stdint.h>
#include <stddef.h>

typedef struct {
    uint32_t x;
    const uint8_t *in, *in_end;
    int err;                 // set on out-of-bounds read (original has no check)
} Rans;

static inline void rans_renorm(Rans *r) {
    while (r->x < 0x800000u) {
        if (r->in >= r->in_end) { r->err = 1; return; }
        r->x = (r->x << 8) | *r->in++;
    }
}

/* 14/15/16-bit binary model; k = 14,15,16; p points to uint16_t prob */
static inline int rans_bin(Rans *r, uint16_t *p, int k, unsigned shift) {
    uint32_t m = 1u << k, mask = m - 1, slot = r->x & mask, pr = *p, bit;
    if (slot < pr) {
        r->x = slot + (r->x >> k) * pr;             // 32-bit wrap
        *p   = (uint16_t)(pr + ((m - pr) >> shift));
        bit = 0;
    } else {
        r->x = r->x - (r->x >> k) * pr - pr;
        *p   = (uint16_t)(pr - (pr >> shift));
        bit = 1;
    }
    rans_renorm(r);
    return (int)bit;
}

static inline int16_t s16(uint16_t v){ return (int16_t)v; }
static inline int32_t sfloor(int32_t v, unsigned s) {
    return v >= 0 ? v >> s : ~((~v) >> s);          // arithmetic shift (floor)
}
static inline void adapt16(uint16_t *thr, const uint16_t *tgt, unsigned n, unsigned shift) {
    for (unsigned k = 0; k < n; k++) {
        int16_t d = (int16_t)(tgt[k] - thr[k]);     // mod 2^16 signed
        thr[k] = (uint16_t)(thr[k] + sfloor(d, shift));
    }
}

/* 16-symbol 15-bit threshold decode; model[17] (16 thr + sentinel 0x8000).
   tgt_table[k] is the target row for the decoded symbol k (16 u16 per row, stride 16).
   Returns symbol 0..15. */
static int decode_thr16(Rans *r, uint16_t *model,
                        const uint16_t *tgt_table, unsigned tgt_stride, unsigned shift) {
    uint32_t slot = r->x & 0x7fffu, mask = 0;
    for (int k = 0; k < 16; k++)
        if (s16(model[k]) > (int16_t)slot) mask |= 1u << k;
    mask |= 0x10000u;
    int ctz = __builtin_ctz(mask);                  // 1..16
    int sym = ctz - 1;                              // 0..15
    uint32_t lo = model[sym], hi = model[ctz];      // model[16]=0x8000 sentinel
    r->x = (slot - lo) + (hi - lo) * (r->x >> 15);  // 32-bit wrap
    rans_renorm(r);
    adapt16(model, tgt_table + sym * tgt_stride, 16, shift);
    return sym;
}

/* 32-symbol 15-bit threshold decode; model[33] (32 thr + sentinel at [32]).
   Returns symbol 0..31. */
static int decode_thr32(Rans *r, uint16_t *model,
                        const uint16_t *tgt_table, unsigned tgt_stride, unsigned shift) {
    uint32_t slot = r->x & 0x7fffu, mask = 0;
    for (int k = 0; k < 32; k++)
        if (s16(model[k]) > (int16_t)slot) mask |= 1u << k;
    int sym = (mask == 0) ? 31 : (__builtin_ctz(mask) - 1);
    uint32_t lo = model[sym], hi = model[sym + 1];  // sym=31 -> model[32]
    r->x = (slot - lo) + (hi - lo) * (r->x >> 15);
    rans_renorm(r);
    adapt16(model, tgt_table + sym * tgt_stride, 32, shift);
    return sym;
}
```

Chunk-header primitive:

```c
typedef struct {
    uint16_t probs[4];      // value flag (m+0xc)
    uint8_t  ctx, row;
    uint16_t lvl1[32][17], lvl2[32][17];
    uint16_t tree[32][64];
} ValueModel;                // 0x18ac bytes

static uint32_t value_decode(Rans *r, ValueModel *m) {
    int bit = rans_bin(r, &m->probs[m->ctx], 15, 4);
    m->ctx = (uint8_t)(((m->ctx << 1) | bit) & 3);
    if (bit == 0) { m->row = 0; return 0; }
    int sym = decode_thr16(r, m->lvl1[m->row], &TGT_2980[0][0], 16, 5);
    unsigned exp;
    if (sym == 15) {
        int s2 = decode_thr16(r, m->lvl2[m->row], &TGT_2980[0][0], 16, 5);
        exp = 15u + (unsigned)s2;
    } else exp = (unsigned)sym;
    uint32_t acc = 1, node = 1;
    for (unsigned i = 0; i < exp; i++) {
        int b = rans_bin(r, &m->tree[exp][node], 15, 4);
        node = (b + 2u * node) & 0x3fu;
        acc  = (uint32_t)b + 2u * acc;
    }
    m->row = (uint8_t)(exp + 1u);
    return acc;
}
```

Complete chunk-header value flow:
```
flag bit (15-bit shift4) -> if 0 return 0,row=0
decode lvl1[row] -> s1; adapt15(TGT_2980[s1], shift5)
if s1==15: decode lvl2[row] -> s2; adapt15(TGT_2980[s2], shift5); exp=15+s2
else exp=s1
acc=1; node=1;
for i=0..exp-1:
   bit = rans_bin(tree[exp]+node, 15, 4)
   node=(bit+2*node)&63; acc=bit+2*acc
row=exp+1
return acc
```
Chunk-header: flag binary at `hdrflagctx` (15-bit shift5, probs `H+0/H+2` or array
indexed ctx) → if 0 decode type1 16-symbol (`TGT_2980`, shift5); if symbol15 decode
type2 16-symbol and map `a6b7[s2]`, else `a6a7[s1]`; if 1 reuse previous type.
A=value(model0), B= type==0x3f ? A : value(model1), C=(type<0x10 &&
a6c7[type]) ? value(model2) : 0.

Other primitives follow the exact specifications in §2.4–2.9; `0x14002e630` flag uses
`rans_bin(&p,16,7)`, levels use `decode_thr16` with TGT_2980/1F00/1C00 and shifts 5/6/7;
`0x14002eab0` uses TGT_1F00 shift6 twice then extra-bit extraction (`x >>= d; renorm`).

**Constants table (with sources):**

| constant | value | source / meaning |
|---|---:|---|
| renorm threshold | `0x800000` | all rANS loops |
| 14/15/16 masks | `0x3fff / 0x7fff / 0xffff` | binary scales; M = mask+1 |
| binary init | `0x2000 / 0x4000 / 0x8000` | `0x14000a4a0/b0/c0` |
| shifts in WP5 primitives | 4,5,6,7 | `0x14003afc0` 5; `0x14003b430` 4/5/4; `0x14002d070` 6; `0x14002dc90` 5/6/5/4; `0x14002e630` 7/5/6/7; `0x14002eab0` 6; `0x14002bde0` 6 |
| target tables | 0x140002980 / 1f00 / 1c00 / 2140 | formulas in §1.3/§3.5 |
| templates | 0x140002940(=1ec0=1bc0) / 1160(=1e00=2ee0) / 1220(=2100) / 1a60 / 10a0 | see §3.5 |
| chunk type maps | 0x14000a6a7, 0x14000a6b7, 0x14000a6c7 | 16-byte tables |
| chunk masks | 0x140005a98 (37), 0x140005ac0 (100), 0x140005b40 (37×16) | context tables |
| chunk size multipliers | 0x14000a510 `{2,4,4,4}` | types 5..7 |
| bit-tree mask | `0x3f` (`0x14003b430`), `0xfff` (2dc90), `0x3ff` (2e160) | node wrap |
| 2bde0 grid | base+0x285c00, strides `0x22/0x220/0x2200` | 4096 models |
| 2e630 thresholds | extra shift `max(8,e)-4`, extra bits `e-8` ×16 | §2.5 |
| 2eab0 extra | shift `(e-2)&31`, bits×4 | §2.6 |
| literal-coder cell | `idx=*p9>>13`, `prob=*p9&0x1fff`, threshold 7999 (0x1f40) | §2.7 |

---

## 5. Python prototype and cross-check **[C]**

Scripts: `/mnt/IA_LAB/agentes/loly/work/wp5/scripts/proto_rans.py` (rANS class, binary
15-bit, 16-symbol 15-bit with adaptation, value decoder `0x14003b430` incl. escape and
64-node bit-tree, chunk-header decoder `0x14003afc0`) and `verify_all.py`.

`verify_all.py` decodes chunk headers sequentially from each WP3 sample's H substream
(using the extracted target tables; no reset between chunks, stopping when output size
reaches the input size) and checks three invariants:
1. `sum(output_size) == input_size` (`A` for compressed chunks, `B` for type 0x3f raw);
2. `sum(B_field) == sum(record lengths)` (compressed bytes consumed);
3. H byte pointer consumes `V-4` bytes or leaves ≤4 rANS flush tail bytes.

Result (`wp5/verify.txt`, all PASS):
* z1/z5/z64/z16384/z262144/z8M zero streams: single/multi chunks exact (z8M two chunks
  `4,194,304 + 3,805,696 = 8,000,000`, sumB 2049, H fully consumed).
* `mixed64k` (3 chunks, types 0/raw/type3 with C field): out 35851, sumB 16674, exact.
* `rand256k` (26 raw type-0x3f chunks): out 262144, sumB 262144, exact.
* `text90k` (4 chunks, includes type3 with C values): out 90000, sumB 121, exact.
* `dup64_adj` (11 chunks, multiple types including 0xf/0x7/0xe): out 131072, sumB 65633.
* `mb6m` 6 MiB (3 records, 7 chunks across block boundaries): out 6291456, sumB 1822.
* `mb6m_mtt0_mt2` stream0: out 3145728, sumB 859.
* ldmf21m default/lde2/ldl12/ldmf0 (218 chunks, 22,020,096 bytes): out and sumB exact
  for all variants; 1–2 tail bytes left unconsumed (normal rANS flush).
* `z21m_mtt1` first block: out 16,777,216, sumB 4199, H fully consumed.

The prototype validates the 15-bit binary, 16-symbol masks/adaptation, value decoder
A/B/C paths (including byte table `a6c7` requiring C for type3), escape mapping for
types in the sample set, and target-table arithmetic. Coverage limitation: all sample
streams use chunk types < 0x10; the escape type map `a6b7` (types 0x10..0x24) is
verified only against the binary table and code, not by a sample [H].

---

## 6. Variants, edge cases and open questions

### 6.1 Confirmed design details / non-obvious quirks
* **Signed 16-bit threshold semantics**: `pcmpgtw`/`psraw`; sentinel `0x8000` is
  negative and compares false when loaded in a vector. 7/8/9-symbol decoders rely on
  this; 16/32-symbol decoders don't compare sentinel.
* **`packsswb(x,x)` duplication** in the 7/8/9-symbol SIMD mask requires sentinel add
  constants 0x80/0x100/0x200 instead of 0x10000; verified by emulation and asm.
* **32-bit wrapping**: all intermediate rANS sums/products are uint32; a C implementation
  must not widen to uint64. State may reach `0xffffffff`.
* **Bit-tree node wrap**: `0x14003b430` masks node with `0x3f` (64 nodes) for exponents
  up to 30; `0x14002dc90` masks `0xfff`; `0x14002e160` `0x3ff`. Thus for large
  exponents nodes collide modulo 64/1024/4096 deterministically. Prototype confirms
  streams with exponent values >6 decode correctly with this wrap.
* **`0x14002d070` EAX return** despite Ghidra `void`; `0x14003b430` EAX return; `0x14002e630`
  returns ctz+acc (includes +1 relative to symbol).
* **Type 0x3f special case in header decoder**: B=A is copied without a second value
  decode; C=0.
* **Context updates**: value decoder ctx is a 2-bit shift register; chunk-type
  flag context is previous flag bit (dword 0/1 at B+0x4a58); row byte persists
  exponent+1 across calls.

### 6.2 Open questions / uncertainties
1. **[?]** No final-state verification / checksum anywhere in the entropy layer;
   trailing bytes are ignored. For safety, loly must add bounds checking (the original
   reads past the buffer on malformed/truncated streams — WP3 crash observations).
2. **[?]** `0x14003b430` bit-tree for exponent >6 wraps node index modulo 64; it is
   deterministic and validated on real streams, but whether deeper exponents (>30)
   or node collisions were intended by the author is unclear (max exponent is 30).
3. **[?]** The exact semantics of the *contexts* passed to the entropy primitives
   (which LZ/context fields feed `0x14003b430` model rows, `0x14002dc90` `param_4`
   bit-lengths, `0x14002e630` table `{int32,byte}`, `0x14002eab0` tables,
   `0x14002bde0` `ctx` struct nibbles and `0x14002ed20/...` predictor callbacks) belong
   to WP6/WP7/WP8; their bit-level interface is documented here but semantic mapping
   remains with those WPs.
4. **[?]** `0x14002d170` uses ldmf composite models at base+0x20 and base+0xc25c0;
   the middle instance at base+0x612f0 (same layout) has no direct caller found in
   `0x14002d170`/worker; it may be used by fragments or alternate paths. Confirm WP8.
5. **[?]** Exact `0x14003e430` c34 branch's extra trailing write condition for
   `(c28+0x2000)` non-multiple-of-16 (the pseudocode has a convoluted `lVar16` update);
   default c28=0x10000 makes it moot, but implement for all header values after checking
   asm if non-default rd is needed.
6. **[?]** `0x14002e630` table pointer `param3` entry layout: int32 at +0, byte at +7;
   bytes +4..+6 unused/unknown; same for `0x14002eab0`. WP8 should confirm field
   meanings (ldmf match distances/sizes).
7. **[?]** Escape type map `a6b7` (chunk types 0x10..0x24) was not exercised by the
   available WP3 samples (all chunks types <0x10). Code/table extraction is
   unambiguous [C from binary], but an encoder test with DXT/detected chunk types is
   desirable (WP3/WP7 have samples with A=0x11/0x02/0x04 but chunk type values seen
   still <0x10 in our decoding).
8. **[?]** `0x14002ed20/2f940/30410/30f10` do not implement rANS arithmetic directly;
   they call predictor callbacks that do. The predictor table indexing (base windows
   rec0/2/4/6 with 3-bit method idx) can index beyond the 8-record table for large idx
   if the adaptive cell ever selects idx>valid range; in practice validated streams
   stay within; WP7 should map full predictor semantics and confirm 3-bit index range.
9. **[?]** 16-bit binary scale in `0x14002e630` uses shift7 and 32 probs initialized
   0x8000; other predictor routines also use 16-bit scales with shifts 3/5. Their exact
   contexts are WP7.
10. **[?]** `0x14003b430` return type: values up to 2^31-1 are returned in EAX/signed
    `int`; for exponent 30 + all-one mantissa = 0x7fffffff. If exponent 31 were reached
    (requires first symbol15+second15 → 30 max) no. Confirm no overflow edge from
    corrupted streams (original would wrap signed int; loly should handle safely).

### 6.3 Variant inventory (addresses with shifts)
For implementation/verification completeness, the static scan of all 606 Ghidra
functions shows the same binary coder equations with these precision/shift pairs
(function sets; WP7 functions included for reference):
* 16-bit (0x10000) shifts: 3 (`0x14001f0b0`,`0x140021b40`), 5 (6 funcs incl.
  `0x14001f0b0`, `0x14001f5a0`, `0x140020da0`...), 7 (`0x14002e630`).
* 15-bit (0x8000) shifts: 2 (`0x14001b940`,`0x14001c980`), 4 (`0x14003b430`,
  `0x14003b70d` bit-tree fragment), 5 (`0x14003afc0`,`0x14002dc90`,`0x14002e160`),
  6 (`0x14001b940`,`0x14001c010`,`0x14001c980`,`0x14001d040`, threshold models
  `0x14002d070` etc.).
* 14-bit (0x4000) shifts: 2 (`0x14002d170` one nested decision), 4
  (`0x14001adb0`,`0x14001b200`,`0x14001b385`,`0x14002dc90`,`0x14002e160`),
  5 (`0x140029700`,`0x140037790`,`0x14002d170`, and predictor wrappers
  `0x140035820/36730/3685c/36968/36b00/371d0/39ae0/3a540/3ab00`).

---

## 7. Practical notes for implementation

* Use `uint32_t` for x with explicit wrap; use `uint16_t` for probabilities/thresholds.
* Implement `s16` signed compare and floor arithmetic shift; C right shift of negative
  signed is implementation-defined — use `sfloor` (or FreePascal `SarLongint`/`SarInteger`
  equivalent; on x86 compilers arithmetic shift matches `psraw`).
* Input pointer bounds: check before every byte read; return error cleanly rather
  than reading past buffer.
* Initialise models exactly as in §3 (templates/target tables from `tables/tables.json`
  or hardcode the formulas; both are byte-identical for the extracted tables).
* The extracted tables are covered by sha256-able raw dumps and formulas in
  `tables/tables.json`; regenerate with `python3 scripts/extract_tables.py`.
```
