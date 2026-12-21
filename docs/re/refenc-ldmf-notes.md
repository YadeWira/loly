# loly — reference ldmf encoder prototype (WP25 / Wave 8)

Scope: an encoder-side prototype for lolz v22c4b's **ldmf** (long-distance
match finder) stream component.  Deliverables:

- `tools/ref/lolz_refenc_ldmf.py` — Python 3 stdlib-only reference prototype.
  Imports `tools/ref/lolz_refdec.py` (ldmf model template, static tables,
  signed-16 helper) and `tools/ref/lolz_refenc.py` (`EvVec`, backward rANS,
  `EncState` helpers) without modifying either original file.
- This document: format/encoder mapping, verified cases, measured sizes, C
  porting plan, pitfalls and open items.
- Scratch: `/mnt/IA_LAB/agentes/loly/work/wp25/` (test scripts, logs; large
  decoded temporaries removed).

Status in one line: **both** the minimal no-match blob (byte-identical to the
original packer on 14/14 no-match WP3 blobs) **and** active long-distance
matches (descriptor stream, VM-backed copies, driver-level LZ token skip)
work and decode byte-exact with `tools/ref/lolz_refdec.py` and the original
`cls-lolz_x64.exe` under Wine.  On the 21 MiB WP3 repeat input the prototype's
ldmf stream is 1,054,104 bytes, smaller than the original `-ldmf1 -mt1 -d16m`
oracle output (1,054,527) and about half the `-ldmf0`/no-ldmf baseline
(2.10–2.13 MB).  Multi-thread (`mt>1`), `mtt1`, optimal parsing, detection and
copy-B/run blob compression are planned for the C port (see §9).

Confidence tags below: **[C]** verified by codec roundtrip and/or byte-exact
oracle decode; **[P]** prototype design choice (valid but differs from the
original packer's heuristics); **[O]** open/not implemented.

---

## 1. Decoder-side protocol distilled (what the encoder must satisfy)

This section restates the parts of `docs/re/ldmf-blocks.md` that the encoder
inverse depends on; decoder line references are to `tools/ref/lolz_refdec.py`
§5b and `tools/ref/lolz_refdec.py` `DecoderState` ldmf branch.

### 1.1 Blob placement and rANS framing **[C]**

Only with settings byte 8 bit 0 = 1 (`ldmf`), only in `mtt0` (mode bit 31 =
0; `mtt1` has no ldmf init path and the packer forces byte 8 bit 0 = 0).

```
u8[9] settings
for each thread t = 0 .. S-1:
    u32 N_t
    u8[N_t] blob_t          # 4-byte LE rANS state + renorm bytes
    u16 A_t                # per-thread max block record length / 64 KiB
    u32 V_t
    u8[V_t] H_t            # chunk-header rANS stream (shared by the thread)
# data records round-major/thread-minor: [u32 L][L bytes] per block
u32 0                      # global terminator
```

When `ldmf=0`, the `u32 N` + blob are omitted entirely.  The blob is a single
adaptive rANS stream per thread, covering the whole thread chunk across all
its blocks; state is `le32(blob[0:4])`, renorm bytes from offset 4.

### 1.2 Initial header fields **[C]**

`init_ldmf` decodes, in order, from the single blob stream:

```
f1 = f_2dc90(base=0xc25c0, ctx=0, mask=0xfff)
f2 = f_2dc90(base=0xc25c0, ctx=0, mask=0xfff)
f3 = f_2dc90(base=0xc25c0, ctx=0, mask=0xfff)
f4 = f_2eab0(thr_off=0x123890)
```

- `f1/f2/f3`: allocation hints for VM descriptor array / values array /
  hash-entry array (capacity groups of 4096 entries); decoder uses them only
  for initial allocation and grows dynamically.  Original blobs use `0,0,0`
  for no-match and `1,1,1` when matches exist; prototype mirrors this.
- `f4`: bucket shift stored at `LD[0x14]`; hash bucket key is
  `(val >> (f4 & 63)) & 0xffff`.  Original formula verified on every sample:
  `f4 = max(0, bit_length(thread_chunk_size) - 16)`.  Choosing it smaller
  wraps bucket keys and breaks minimum-val ordering; prototype uses the exact
  formula.
- After the fields, the worker calls the descriptor state machine once
  (`ld.step()` in `refdec init_ldmf`) **before** the main token loop.

### 1.3 Descriptor state machine and commands **[C]**

`LD` state fields (decoder `LdmfState`):

| state | meaning |
|---|---|
| `LD0` | highest output position covered so far; threshold for lazy descriptor advance/VM save |
| `LD1` | next match destination position (minimum active hash-entry `val`, or `UINT64_MAX`) |
| `LD2`,`LD3` | saved `local_58`/`u24` high-water at last flush |
| `LD40`,`LD41` | VM segment length and `values` id of last flush |
| `LD6` | binary-command state index 0..7 into table `A72E` |
| history ring | 0x10000 entries `{u64 A, u64 B, u32 C}` |

Per entry (`step()`):

- Command bits (14-bit binary, model offsets `LD6*2` for `b0`, fixed 0x10 for
  `b1`, 0x12 for `b2`; see §2.2 for exact shifts):
  - `b0 == 0`: **regular** entry.  Decode
    `A=f_2e160(0x20, bitlen(prev.A), mask=0x3ff)`,
    `B=f_2dc90(0x20, bitlen(prev.B))`,
    `C=f_2dc90(0xc25c0, bitlen(prev.C))`; store `{A,B,C}`; `LD6=A72E[LD6]`.
  - `b0 == 1`, `b1 == 1`: **copy-B**.  Decode `A`, `C` (same as regular),
    `piv=f_2e630(0x126174, ctx=0)`, copy `B = hist[prev_index + ~piv].B`;
    `LD6=A72E[LD6+16]`.
  - `b0 == 1`, `b1 == 0`, `b2 == 0`: **run/repeat**.  `run=f_2eab0(0x123890)`;
    `piv=f_2e630(0x1238d4, ctx=bitlen(run))`; `LD44 = ~piv`; then this entry and
    the following `run` entries copy `hist[idx + LD44]` without consuming bits;
    `LD6=A72E[LD6+8]`.
  - `b0 == 1`, `b1 == 0`, `b2 == 1`: **flush/finish** command; no history entry
    is consumed/advanced; finish the current batch with `LD0=max_high`,
    `total=max_high-seg_base`, inserts staged entries, no new VM allocation.
- Bottom processing per history entry:
  - `base += A`; `local_58 = base + C`
  - first entry in batch (`cnt_out==0`): `seg_base = base`, `max_high = local_58`
  - `local_50 = dict_size + base + B` (= absolute destination position)
  - `u24 = C + local_50`
  - append staging `out[cnt] = {delta = base - seg_base, C, local_50}`
  - flush when `max_high <= base` **or** `(local_58 - seg_base) > 0x7fff80`
    (~8 MiB - 128, bounds the saved VM segment).  Otherwise update
    `max_high = max(max_high, local_58)` and `max_u24` (with best marker).
- Flush (`_finish`):
  - `LD0 = max_high`, `total = max_high - seg_base`, `LD40 = total`,
    `u18 = cnt_out - 1`.
  - If `total != 0`: allocate VM segment (`vm_alloc(total)`: 16-byte aligned,
    min 0x90; 8 MiB logical pages, spillable), new `vid`; store
    `values[vid] = vbase | (total << 40)`; for `k = 0 .. u18-1` insert
    `out[k]` into hash table:
    `val = out[k].local_50`, `C = out[k].C`, `delta = out[k].delta`,
    `vid`, `best_flag = (k == max_u24_idx)`; bucket key
    `val >> (shift & 63) & 0xffff`, chain sorted by ascending `val`.
  - **Pipeline rewrite after insertion**: `out[0] = {0, out[u18].C,
    out[u18].local_50}`.  Thus entries are inserted one flush late: a flush
    inserts all entries of the batch except the last, and defers the last
    (with its `delta` forced to 0) into the next flush.
  - `LD1 = min(val of all inserted entries)` (or `UINT64_MAX`); next call
    starts with `cnt_out = LD3e = 1`.

### 1.4 VM save and match application timing **[C]**

In the main decoder loop (`decode_chunk_main`), at the top of **every**
iteration (before each literal/match/special token or ldmf copy):

```python
_ldmf_advance(abs_pos):
    while ld.LD0 <= abs_pos:
        if ld.LD40:
            # save history bytes for the last flush's VM segment:
            ring_bytes = ring.read_range(ld.LD0 - ld.LD40, ld.LD40)
            vm_write(values[ld.LD41].low40, ring_bytes)
        ld.step()
if abs_pos >= ld.LD1:
    e = best hash entry (minimum val)
    copy e.C bytes from VM address (values[e.vid] & 0xffffffffff) + e.delta
    to ring/output; abs_pos += C; cur += C; rel += C;
    last = last copied byte; lit_state = A2B0[lit_state] (all 13)
    # NO token events consumed, no history/rep update
    continue
# otherwise decode an ordinary LZ token at abs_pos
```

Consequences for the encoder:

1. VM save for a flush segment `[LD0 - LD40, LD0)` happens lazily when the
   decoder's output position reaches `LD0`.  Source bytes are read from the
   dictionary ring at that moment; they must still be present in the ring
   (dictionary ring is at least 16 MiB and flush segments are bounded by
   ~8 MiB, so source spans ≤ 65535 are safe when saved promptly).
2. A ldmf match is taken as soon as `abs_pos >= LD1` (the minimum active hash
   destination).  The compressed token stream must **not** contain a token at
   that position; the decoder fills bytes from the VM copy instead.
3. `lit_state` is set to `A2B0[st] = 13` once per ldmf copy (every entry in
   `A2B0` is 13), regardless of how many consecutive pieces cover a span.
   `last` becomes the last copied byte.  `hist`/rep state and literal/match
   models are untouched.
4. `decode_chunk_main` is called with the output size `A` of one chunk header
   and loops `while rel < total`; a single ldmf entry's `C` cannot extend
   across a chunk boundary (or `rel` overshoots `total`), so descriptor pieces
   must be split at chunk boundaries.
5. Raw `0x3f` chunks bypass the token loop and hence `_ldmf_advance` / match
   application entirely (only ring write + `abs_pos += B`); see §5.

### 1.5 No-match blob shape **[C]**

When the thread chunk has no long-distance matches, the original packer emits
(and the decoder consumes only the first part of):

```
fields f1=f2=f3=0, f4=max(0, bitlen(total)-16)
regular entry {A=total, B=0, C=0}      # flushes immediately; LD0=total,
                                      # LD1=UINT64_MAX, total=0, no VM value
flush command b0=1,b1=0,b2=1           # present in original blob even though
                                      # decoder main loop stops at abs_pos==total
```

The trailing flush command is **required for byte-identical no-match blobs**
(original WP3 blobs are 1 byte longer than fields+entry alone).  A decoder
never steps past `abs_pos < total`, so it is not consumed at runtime; keeping
it matches the original and is harmless.  Prototype reproduces 14/14 WP3
no-match blobs byte-for-byte.

---

## 2. Encoder-side inverse codecs (`LdmfBlobEncoder`)

All events are appended forward in decoder order to `lolz_refenc.EvVec` and
flushed backwards from `x=0x800000`; `EvVec.flush()` is the exact inverse of
`dec.Rans`/`LdmfBlobDecoder` renorm.  Model buffer is a fresh copy of
`dec._ldmf_build_model()` (0x128a14 bytes), matching decoder init
(`0x14003d330`).

### 2.1 Primitives and model layout **[C]**

| element | model offset | scale / shift | update |
|---|---|---|---|
| `bin14(off,shift)` | `off` (u16) | slot 14 bits (0x4000), event bits=14 | bit0: `p += (0x4000-p)>>shift`; bit1: `p -= p>>shift` |
| `bin15(off,shift)` | `off` | 15 bits (0x8000), bits=15 | as above with 0x8000 |
| `bin16(off,shift)` | `off` | 16 bits (0x10000), bits=16 | shift 7 |
| `sym16(thr_off,tgt,shift,sym)` | 16 u16 thresholds at `thr_off`, sentinel at `+0x20` | slot 15 bits, event bits=15 | `lo=th[sym]`, `hi=th[sym+1]` (last: sentinel `0x8000`), event `(lo,(hi-lo)&0xffff,15)`; update all 16 `th[k] += s16(tgt[sym][k]-th[k]) >> shift` |
| `sym32(thr_off,tgt,shift,sym)` | 32 u16 thresholds, sentinel `+0x40` | bits=15 | same for 32 entries |

Model template banks: `0x20`, `0x612f0`, `0xc25c0` each contain 8 u16 binary
probs at `B+0` (initial 0x4000), 48 32-symbol rows at
`B+0x10+ctx*0x42`, 48 16-symbol rows at `B+0xc70+ctx*0x22`, and 48 bit-tree
blocks (`0x2000` bytes each) at `B+0x12d0+n*0x2000`.  Offsets `0..0x1f` hold
16 u16 state binary probs initialised to 0x2000 (LD6 b0 at `LD6*2`, b1 at
`0x10`, b2 at `0x12`).  Fixed codec banks: f_2eab0 at `0x123890` (+ second
level `+0x22`); f_2e630 at `0x1238d4` (run piv) and `0x126174` (copy-B piv).
Targets: `TGT32_2140`, `TGT16_2980`, `TGT16_1F00`, `TGT16_1C00`; maps
`MAP_A` (15 entries, values 0..343) and `MAP_B` (16 entries, values 1..65568).

Small binary-only/fixed/tree decisions share `M` with symbol thresholds; both
encoder and decoder mutate identical offsets, so order of model updates is
exact.

### 2.2 Value codecs **[C]**

**`f_2dc90(base, ctx, value, node_mask=0xfff)` / `f_2e160` (mask `0x3ff`):**

- `value == 0`: `bin15(base + (2 if ctx else 0), shift=5, bit=0)`; stop.
- `value >= 1`: same binary bit=1; `n = value.bit_length() - 1` (0..46):
  - if `n <= 30`: `sym32(base+0x10+ctx*0x42, TGT32_2140, shift=6, n)`
  - if `n >= 31`: `sym32(..., 31)` then
    `sym16(base+0xc70+ctx*0x22, TGT16_2980, shift=5, n-31)`
  - then bit-tree at `base+0x12d0+n*0x2000` for `n` bits of the residual
    `value - (1<<n)` MSB-first; each node: `bin14(off+node*2, shift=4, bit)`,
    `node = (bit + 2*node) & node_mask`.  Decoder returns the accumulated
    value (leading 1 implicit).
- `ctx` is `bitlen(previous field)`, must be 0..47; value < 2^47.

**`f_2eab0(0x123890, value)`** (header f4 and run counts), values 0..343:

- `value <= 11`: single `sym16(thr, TGT16_1F00, shift6, value)`.
- `value >= 12`: choose `s1 in 12..15`, `idx` in MAP_A such that
  `value = s1 + MAP_A[idx].base + 4*raw`, with `raw < 1<<(bits-2)`; emit
  `sym16(thr, 12..15)` then `sym16(thr+0x22, idx)` then (if `bits>2`) raw low
  bits `sh=bits-2` with `ev.add(raw, 1, sh)` (equivalent to decoder
  `low_bits`).  Prototype enumerates candidates deterministically; exhaustive
  0..343 roundtrip verified.

**`f_2e630(base, ctx, value)`** (copy-B/run pivot), values 0..65568:

- `value == 0`: `bin16(base+ctx*2, shift7, bit=0)`.
- `value >= 1`: `bin16(..., bit=1)`; choose MAP_B entry `s1` with
  `baseval < value <= baseval + 2^bits`.  `residual = value-baseval-1`.
  Emit `sym16(base+ctx*0x22+0x40, TGT16_2980, 5, s1)`.
  - if `bits > 4`: `shift=max(8,bits)-4`, `s2=residual>>shift`,
    `low=residual&((1<<shift)-1)`; emit
    `sym16(base+s1*0x22+0x480, TGT16_1F00, 6, s2)`.
    - if `bits >= 9`: `sh=bits-8`, `raw=low>>4`, `s3=low&15`;
      **before** final symbol emit raw low bits `ev.add(raw,1,sh)`.
    - else `s3=low`.
  - else `s3=residual`.
  - Emit final `sym16(base+s1*0x22+s2*0x220+0x6a0, TGT16_1C00, 7, s3)`.
- **Ordering pitfall**: raw low bits are decoded from rANS state after the
  second-level symbol and before the final symbol; prototype matches this.
  Roundtrip tested over boundary values 0..65568 including contexts.

### 2.3 Descriptor command encoding **[C]**

For history entry at ring index `idx`, `prev=(idx-1)&0xffff` initially
`{0,0,0}`:

- regular: `bin14(LD6*2, 5, 0)`;
  `f_2e160(0x20, bitlen(prev.A), A, mask=0x3ff)`;
  `f_2dc90(0x20, bitlen(prev.B), B)`;
  `f_2dc90(0xc25c0, bitlen(prev.C), C)`;
  `LD6=A72E[LD6]`.  Regular-only streams start and stay at `LD6=0` because
  `A72E[0]=0`; b0 binary prob always model offset 0.
- copy-B: `bin14(LD6*2,5,1)`, `bin14(0x10,5,1)`,
  `f_2dc90(0x20, bitlen(prev.A), A, mask=0x3ff)`,
  `f_2dc90(0xc25c0, bitlen(prev.C), C)`,
  `f_2e630(0x126174, 0, piv)`; `LD6=A72E[LD6+16]`.
- run: `bin14(LD6*2,5,1)`, `bin14(0x10,5,0)`, `bin14(0x12,2,0)`,
  `f_2eab0(0x123890, run)`,
  `f_2e630(0x1238d4, bitlen(run), piv)`; `LD6=A72E[LD6+8]`.  The command
  itself supplies the first repeated entry; the decoder then repeats
  `run` further entries without consuming bits.
- flush/finish: `bin14(LD6*2,5,1)`, `bin14(0x10,5,0)`, `bin14(0x12,2,1)`.

The prototype blob builder emits **only regular entries + final flush
command**; `f_2e630` and the codecs for copy-B/run are implemented and tested
so C/next-wave can add command selection.  Original `ldmf21m` blob trace
(110 steps, 108 match entries) uses: 2 regular entries (first and closing),
~39 copy-B commands, ~24 run commands (expanded by repeat counts), 1 flush;
its 211-byte blob is smaller than a regular-only encoding of the same 108
entries would be, but with our larger match pieces (20 pieces) our regular-only
blob is 88 bytes and the total stream still beats the original by ~400 bytes.

---

## 3. Active-match descriptor construction (prototype planner)

Given an ordered list of match **pieces** `(dest_i, src_i, C_i)`:

### 3.1 Constraints **[C/P]**

1. `1 <= C_i <= 65535` (`take_match` masks `C = hi & 0xffff`).
2. `dest` spans non-overlapping and sorted ascending; `src` spans
   non-overlapping, sorted ascending, and `src_i + C_i <= dest_i` (source
   must already be output before the copy; VM save also happens before dest).
3. `dest_i - src_i > dict_bytes` (prototype only targets true long-distance
   matches unreachable by the normal dictionary window) ⇒
   `B_i = dest_i - src_i - dict_bytes >= 0`.  `B_i` fits the value codec
   (practical `< 2^47`; context `bitlen(prev.B) < 48`).
4. `total_chunk_size >= dest_last + C_last`; closing entry
   `A_close = total - src_last >= C_last` holds because source and destination
   do not overlap and fit in `total`.
5. Piece and skip spans must be split at **chunk boundaries** (see §1.4.4) and
   block/chunk boundaries for raw safety; prototype splits at every chunk
   boundary and `C <= 65535`.
6. Source spans must remain live in the dictionary ring when their threshold
   is processed; with `C <= 65535 << dict_bytes` and prompt advancement
   (coded chunks) this is automatic; raw chunks are constrained in §5.

### 3.2 History-entry derivation **[C]**

With `base` tracking source starts (`base_k = src_k`):

```
p0: A_0 = src_0          (base becomes src_0)
p_i (i>=1): A_i = src_i - src_{i-1}    # >= C_{i-1} by constraint 2
            B_i = dest_i - src_i - dict_bytes
            C_i = piece length
closing:    A_close = total - src_last, B=0, C=0
```

Why this works with the decoder flush/pipeline:

- At entry `i>=1`, flush condition `max_high <= new_base` compares
  `max_high = src_{i-1}+C_{i-1}` (pending from entry `i-1`) against
  `src_i`; `src_i >= src_{i-1}+C_{i-1}` makes **every entry flush**.
- Flush at entry `i` allocates a VM segment of length `C_{i-1}` for ring
  range `[src_{i-1}, src_{i-1}+C_{i-1})` and inserts deferred entry
  `i-1` with `vid = new vid` and `delta = 0` (pipeline rewrite sets delta 0
  and the segment starts exactly at `src_{i-1}`).  Entry 0 is inserted at
  the first flush (entry 1), with segment starting `src_0`.
- Destination `local_50 = dict + base_i + B_i = dict + src_i +
  (dest_i - src_i - dict) = dest_i`, so hash entry `val = dest_i`; entries
  sort by destination.
- `LD0` after each flush is the source segment end `src_k + C_k`.  The
  decoder saves ring bytes for segment `k` when `abs_pos` reaches that end
  (before destination `dest_k`, since `src_k+C_k <= dest_k`).
- Closing entry flushes/inserts the last piece, sets `LD2 = total` (its
  `local_58 = total + 0`); then the final flush command sees
  `max_high = LD2 = total`, `seg_base = base = total`, inserts nothing and
  sets `LD0 = total`.  Its own deferred pipeline entry `{0,0,dict+total}` is
  never inserted because flush-command's `u18 = 0`.
- After closing entry (and after flush-command once `abs_pos` reaches the
  last source end), no further descriptor steps run because `LD0 == total`;
  `LD1` remains the smallest destination and matches proceed purely from
  hash entries as the decoder reaches them.

### 3.3 No-match blob **[C]**

`pieces=[]` ⇒ `f1=f2=f3=0`, `f4=max(0,total.bit_length()-16)`, regular
entry `(total,0,0)`, then flush command.  Byte-identical to WP3 no-match
blobs (§6).

---

## 4. Long-distance match finder and LZ integration

### 4.1 Prototype span finder **[P]**

`find_ldmf_spans(data, dict_bytes, step=16, min_len=256)`:

- Scans grid positions every `step` bytes, indexes a 16-byte key to its latest
  grid position, and at a grid destination `i` proposes source `prev` when
  `i - prev > dict_bytes` and `prev >= last_source_end` (monotonic
  non-overlapping sources).  Verifies the match and extends with bulk byte
  slices; length capped by `min(n-i, i-prev)` (non-overlap `src+L <= dest`).
  Grid positions inside an accepted span are indexed as future sources; the
  destination scan jumps by span length.
- Because only grid positions are looked up, repeat offsets/source positions
  should align to `step` (default 16); `--ldmf-step 1` finds arbitrary
  alignment at O(n) cost.  For periodic data aligned grids still find repeats
  of arbitrary period offsets (any grid position matches some source grid
  position of the same residue class).
- Old/zero runs are skipped naturally: latest occurrence of the zero key is
  within the dictionary window (`i-prev <= dict_bytes`), so normal short LZ
  handles them.  This avoids spawning huge ldmf matches for constant runs and
  keeps source ordering available for true long repeats.
- Multiple source/destination gaps are supported (source spans monotonic);
  overlapping sources are skipped (would require batch/pipeline batches or
  delta reuse, not implemented).

### 4.2 Token-skip integration **[C]**

`LdmfEncState.encode_block(ev, sdata, abs_start, spans, matcher)` mirrors
`EncState.encode_chunk` but for a chunk slice:

- At any position inside an ldmf skip span, advance over the span bytes with
  **no event emission**:
  `ring_write(cur, bytes)`, `cur += n`, `last = last byte`,
  `lit_state = dec.A2B0[lit_state] = 13`, `rel += n`.
  This mirrors the decoder's `take_match` path exactly (except decoder does
  one such iteration per descriptor piece; `A2B0` is constant 13, so final
  `lit_state`, `last`, ring and output positions are identical).
- Ordinary tokens outside spans use the original `EncState` model/token
  methods (`emit_new_match`, `emit_rep_match`, `code_literal`) and event order.
  The matcher is temporarily constrained to `chunk_end = next span start or
  chunk end`, so a token never crosses into an ldmf span.
- `hist`/rep state and all literal/match models are unchanged across skipped
  bytes.  The event vector contains only events for tokens outside ldmf
  spans; if a whole chunk is covered by ldmf, payload is an empty rANS flush
  (`x=0x800000`, 4 bytes), satisfying decoder's `payload >= 4` check while
  consuming zero events.
- Matcher in prototype: `FastMatcher(enc.Matcher)` with deduplicated rep slots,
  bulk LCP comparison and sparse insertion across long gaps (for speed on
  constant/large runs).  It emits the same valid token vocabulary; not
  byte-identical to the optimal parser.

### 4.3 Blocks, chunks, framing **[C]**

- `blockbyte = min(255, ceil(n/2 MiB)-1, max(0,4*dict_units-1))` (mtt0 block
  size ≤ dictionary/2 and 2 MiB multiples, mirroring packer validation), so
  e.g. 21 MiB with `dict=1` (16 MiB) gets byte7=3 → 8 MiB blocks.
- Blocks are outer records `[u32 L][payloads]`; each block is split into
  subchunks (default 256 KiB; configurable `--chunk-size`) because decoder
  `decode_chunk_main` cannot span descriptor pieces across chunk output
  boundaries.  One chunk header per subchunk in the shared H stream:
  - coded type 0: `A = chunk_len`, `B = payload_len`, payload events;
  - raw type `0x3f`: `A = B = chunk_len`, raw bytes appended.
- Full blocks: decoder `decode_block` stops when produced reaches
  `block_size` without consuming the end marker; only a partial final block
  reads the single final `type=0x3f, A=B=0` marker.  Prototype emits one
  marker after all chunks (unused for an exact multiple final block).
- Per-thread header: `u32 N + blob`, `u16 A_t = ceil(max block record length
  / 65536)` (at least 1 for nonempty), `u32 V + H`.  Then records in order and
  global `u32 0` terminator.  Empty input returns empty bytes (original
  behavior).
- `mtt1` forces `ldmf=0`; prototype always writes `mtt=0, mt=1`.

### 4.4 Applying the blob to pieces **[C]**

`LdmfBlobEncoder.encode_blob(total, pieces, dict_bytes)` writes fields,
history entries (regular commands), closing entry, final flush command, and
flushes the event queue.  `f1..f3` hint is `1` when `pieces` nonempty, else
`0`; `f4` formula as above.

---

## 5. Raw fallback safety (decoder skips ldmf in raw chunks)

Decoder raw `0x3f` handling (`decode_block` / `_copy_raw`) writes raw bytes
to the ring and advances `ppos`/`abs_pos` **without** calling
`_ldmf_advance` or taking matches, and without touching models/history/
`lit_state`.

Prototype rules (verified by active-match streams with 4–8 raw chunks in the
source region, including block-crossing tests):

1. **No raw chunk may intersect a match destination span** — decoder would
   copy raw bytes instead of taking the ldmf match, and later the hash entry
   would be taken at a wrong position.
2. If a raw chunk crosses one or more descriptor source-end thresholds
   (`LD0 = src_end`), those thresholds are only processed at the start of the
   next coded chunk at absolute position `C`.  The ring must still hold every
   pending source segment then:
   `min(src_start of pieces with saved_upto < src_end <= C) >= C - dict_bytes`.
   Prototype checks this at each raw chunk with `C = chunk_end`; `saved_upto`
   is updated to `chunk_end` after each coded chunk.  (Any unprocessed
   threshold within a token/match length of `chunk_end` has
   `src_start >= chunk_end - 65535 > chunk_end - 16 MiB`, so crediting coded
   chunks up to `chunk_end` is safe.)
3. Raw fallback is disabled for a chunk if rule 1 or 2 fails (it stays coded
   even if larger).  When active ldmf matches exist but a chunk is eligible
   (e.g. random prefix before a far repeat), raw fallback is still allowed.
4. Prototype also has a fast path: for an eligible chunk with no ldmf span,
   if `len(zlib.compress(chunk, 1)) >= chunk_len` it emits raw directly
   (ring write + positions advanced) rather than simulating 1M literal
   tokens.  This is an encoder heuristic only; decoder sees an ordinary raw
   chunk.  It leaves the LZ hash index un-updated for that chunk (ratio-only
   effect, never correctness).
5. If a coded chunk falls back to raw after attempted token encoding, models/
   history/lit_state are restored as in `lolz_refenc`, `ppos/abs_pos` advanced
   by chunk length (equivalent to `_copy_raw`), ring already contains input
   bytes written during the attempt.

---

## 6. Verified results

Harness scripts: `/mnt/IA_LAB/agentes/loly/work/wp25/verify_final.sh`,
`test_blob.py`, `test_active_blob.py`; logs `verify_final.log`.
Decoder checks used `python3 -I tools/ref/lolz_refdec.py` and oracle
`tools/oracle/oracle.sh unpack` (Wine `cls-lolz_x64.exe`).

### 6.1 Ldmf blob byte-identity / codec unit tests

- **No-match blobs**: `LdmfBlobEncoder.encode_blob(total, [], dict)` matched
  the original blob bytes **exactly for 14/14 no-match WP3 samples**
  (`dup64_adj_default`, `mb6m_mt1_mtb2m`, `mb6m_mtt0_mt2_mtb2m`,
  `mixed64k_default`, `mixed64k_mt4`, `mixed64k_mtt0_mt2`,
  `rand256k_default`, `text90k_default`, `z16384_default`, `z1_default`,
  `z262144_default`, `z5_default`, `z64_default`, `z8000000_default_N9`).
  This covers f4 values 0..7 and sizes 1..8,000,000, and confirms fields
  f1..f3, value codecs, model updates, entry encoding and trailing flush
  command.
- **Value codec roundtrips** (`LdmfBlobEncoder` -> `LdmfBlobDecoder`):
  - `f_2eab0`: exhaustive values 0..343, all consumed 335 bytes.
  - `f_2e630`: 34 boundary values incl. 0, 1, 16, 17, 64, 65, 96, 97, 129,
    193, 321, 577, 1089, 2113, 4161, 8257, 16449, 32833, 65535, 65568 with
    varying contexts, all consumed 60 bytes.
  - `f_2dc90` masks 0xfff and 0x3ff: random contexts/values incl. 0, 1,
    65535, 65536, 4 MiB, 22,020,096; all consumed.
- Active blob decodes to expected entries/destinations/lengths: e.g 17 pieces
  on 1 MiB repeat at dest 20 MiB blob length 80, fields (1,1,1,9), steps 19
  (17 entries + closing + flush cmd), `LD0=22,020,096`, `LD1=20,971,520`,
  `sum C=1,048,576`.  Gap/order unit pieces `(17M,0,100),(19M,5000,200)`
  decode to LD0=20M with 2 entries and ptr==len.

### 6.2 Full-stream verification (`verify_final.sh`, current code)

All 12 cases below passed **both** `lolz_refdec.py` byte-exact **and**
original `oracle.sh unpack` byte-exact (24/24 checks):

| case | input bytes | options | output bytes | refdec | oracle |
|---|---:|---|---:|---|---|
| mixed64k_ldmf1 | 35,851 | `--dict 1 --ldmf 1` | 16,856 | OK | OK |
| mixed64k_ldmf0 | 35,851 | `--dict 1 --ldmf 0` | 16,844 | OK | OK |
| text90k_ldmf1 | 90,000 | `--dict 1 --ldmf 1` | 148 | OK | OK |
| rand256k_ldmf1 | 262,144 | `--dict 1 --ldmf 1` | 262,186 | OK | OK |
| rand1k_ldmf1 | 1,000 | `--dict 1 --ldmf 1` | 1,040 | OK | OK |
| zeros17m_ldmf1 (no-match >dict) | 17,825,792 | `--dict 1 --ldmf 1` | 4,875 | OK | OK |
| l21_ldmf1 (WP3 21 MiB repeat) | 22,020,096 | `--dict 1 --ldmf 1` | 1,054,104 | OK | OK |
| l21_ldmf0 | 22,020,096 | `--dict 1 --ldmf 0` | 2,102,569 | OK | OK |
| unaligned_ldmf1 (span starts mid-chunk) | 22,024,192 | `--dict 1 --ldmf 1` | 1,054,124 | OK | OK |
| unaligned_cs1m (`--chunk-size 1048576`) | 22,024,192 | `--dict 1 --ldmf 1` | 1,053,708 | OK | OK |
| multi_ldmf1 (two non-adjacent spans) | 20,971,520 | `--dict 1 --ldmf 1` | 2,101,926 | OK | OK |
| blockcross_ldmf1 (span crosses 24 MiB block boundary) | 25,690,112 | `--dict 1 --ldmf 1` | 1,055,079 | OK | OK |

Additional verified stress cases from earlier runs (same codec/encoder
generation): `ldmf_unaligned` with `--chunk-size 65536` (1,055,029 bytes),
`ldmf_multi` ldmf0 (4,198,902), plus oracle unpack of all active cases
succeeded.  Original oracle decoder accepted streams whose blob contains
active descriptors (VM saves from ring, multiple pieces, chunk/block splits)
and whose chunks mix coded, raw and ldmf-only zero-payload chunks.

### 6.3 Sizes vs no-ldmf and original oracle pack

`refenc` = `tools/ref/lolz_refenc.py` / `lolz_refenc_opt.py --parser greedy`
(our `ldmf0` output has identical payload sizes on these small cases).
Oracle measurements: `tools/oracle/oracle.sh pack in out -mt1 -d16m ...`
(21 MiB default rerun; small inputs rerun; option variants from WP3 oracle
outputs in `/mnt/IA_LAB/agentes/loly/work/wp3/out5`, same input/options
`-mt1 -d16m`, confirmed by WP3 matrix5.py).

| input | our ldmf1 | our ldmf0 | refenc (no ldmf) | oracle ldmf1 | oracle ldmf0 |
|---|---:|---:|---:|---:|---:|
| mixed64k (35,851) | 16,856 | 16,844 | 16,844 | 16,725 | 16,713 |
| text90k (90,000) | 148 | 136 | 136 | 178 | 166 |
| rand256k (262,144) | 262,186 | 262,174 | 262,174 | 262,214 | 262,202 |
| rand1k (1,000) | 1,040 | 1,029 | 1,029 | — | — |
| zeros17m (17.8 MB) | 4,875 | 4,863 | — | — | — |
| ldmf_21m (22,020,096) | **1,054,104** | 2,102,569 | 2,133,965¹ | **1,054,527** | 2,102,334 |
| ldmf_multi (20,971,520) | 2,101,926 | 4,198,902 | — | — | — |

¹ Existing `lolz_refenc.py` single-chunk run (133 s); our ldmf0 is chunked
and raw-fallback-assisted (2,102,569, essentially original `-ldmf0` size
2,102,334).  Our ldmf1 on the 21 MiB repeat is 50.6% of refenc no-ldmf,
50.1% of oracle `-ldmf0`, and **423 bytes smaller than oracle `-ldmf1
-mt1 -d16m`** (the gain over original comes from our chunking/raw handling
and smaller descriptor blob; LZ token payload is greedy type-0 only).

Oracle option variants on `ldmf_21m` (`-mt1 -d16m` plus option; WP3 out5):

| option | oracle size | our prototype |
|---|---:|---|
| default (`-ldmf1`) | 1,054,527 | 1,054,104 (default chunk), 1,053,708 (`--chunk-size 1m`) |
| `-ldl5` | 1,054,527 | not exposed (finder uses fixed min 256, step 16) [O] |
| `-ldl12` | 1,054,776 | not exposed [O] |
| `-lde1` | 1,054,528 | not exposed (greedy matcher only) [O] |
| `-lde2` | 1,054,528 | not exposed [O] |
| `-ldc0` | 1,054,527 | memory ratio not applicable [O] |
| `-ldc9` | 1,054,778 | not exposed [O] |
| `-ldmf0` | 2,102,334 | 2,102,569 |

On small no-match inputs the ldmf1 blob adds exactly `4 + blob_len` bytes
over ldmf0/refenc (e.g +12 bytes for 8-byte blobs, +11 for 7-byte blob), as
expected; active ldmf saves ~1.048 MiB on the 21 MiB repeat and ~2.097 MiB
on the 20 MiB two-span input.

---

## 7. Command mapping quick reference (for C port)

| encoder action | decoder inverse / model | exact parameters |
|---|---|---|
| blob rANS flush | `dec.LdmfBlobDecoder.renorm` | state 0x800000, LE state prefix, 15-bit scale for sym, 14-bit binary, 16-bit bin16, raw events `(start,1,bits)` for low bits |
| `f1,f2,f3` | `f_2dc90(0xc25c0,ctx0,mask0xfff)` | values 0/1 hints |
| `f4` | `f_2eab0(0x123890)` | shift `max(0,bitlen(total)-16)` |
| regular entry b0 | `bin14(off=LD6*2,shift=5,bit=0)` | LD6 update `A72E[LD6]` |
| regular A | `f_2e160(0x20, ctx=bitlen(prevA), mask=0x3ff)` | bit15 flag, sym32, escape16, bit-tree 0x3ff |
| regular B | `f_2dc90(0x20, ctx=bitlen(prevB), mask=0xfff)` | same bank 0x20, bit-tree 0xfff |
| regular C | `f_2dc90(0xc25c0, ctx=bitlen(prevC), mask=0xfff)` | bank 2 0xc25c0 |
| copy-B b0/b1 | `bin14(LD6*2,5,1)`, `bin14(0x10,5,1)` | then A/C/piv; `LD6=A72E[LD6+16]` |
| run b0/b1/b2 | `bin14(LD6*2,5,1)`, `bin14(0x10,5,0)`, `bin14(0x12,2,0)` | `run=f_2eab0(0x123890)`, `piv=f_2e630(0x1238d4,bitlen(run))`, `LD44=~piv`, `LD6=A72E[LD6+8]` |
| flush cmd | `bin14(LD6*2,5,1)`, `bin14(0x10,5,0)`, `bin14(0x12,2,1)` | no entry; `LD0=max_high`, no VM alloc |
| active entry list | history `{A,B,C}` | `A_0=src_0`, `A_i=src_i-src_{i-1}`, `B_i=dest_i-src_i-dict`, `C_i=piece_len`, closing `A=total-src_last,B=0,C=0` |
| LZ skip | decoder `take_match` branch | no events; ring write; `lit_state=A2B0[st]=13`; `last=last byte`; advance abs/cur/rel |
| chunk header | `HeaderEncoder` (`lolz_refenc`) | type 0 `A=chunk_len,B=payload_len`; raw type 0x3f `A=B=chunk_len`; final `0x3f,0` |
| per-thread header | `[N][blob][u16 A][u32 V][H]` | `A=ceil(max block record/65536)`, records `[u32 L][record]`, `u32 0` |

---

## 8. C porting plan

1. **Shared rANS/event layer** (already in `lolz_refenc`/C port):
   `EvVec` with 8-byte events, backward flush from `x=0x800000`, and binary/
   sym16/sym32/low-bits emitters.  Add `bin16` (scale 1<<16, shift 7) and
   signed-16 update helper `s16`.
2. **ldmf model template**: reuse decoder's `0x128a14` init (same tables /
   bank offsets).  Add a `ldmf_blob_enc` context containing model bytes,
   event vector, helper functions:
   - `enc_2dc90(base,ctx,val,node_mask)`, `enc_2e160(...0x3ff)`;
   - `enc_2eab0(thr_off,val)` (MAP_A, values ≤343);
   - `enc_2e630(base,ctx,val)` (MAP_B, values ≤65568; careful raw-bit order);
   - command encoders regular/copy-B/run/flush.
   Unit-test each codec against `lolz_refdec.py` (C port can dump event bytes
   / blob and compare with Python test vectors; no-match blob bytes from WP3
   samples are exact fixtures).
3. **Descriptor planner**:
   - input ordered match pieces `(dest,src,len)` from the long-distance matcher;
     split at chunk/block boundaries and `len<=65535`;
   - validate monotonic/non-overlap/fits-in-chunk constraints; compute
     `A/B/C`, closing entry, final flush;
   - optionally implement copy-B/run selection (find previous history entry
     with same B or repeated triple; encode piv/run; update LD6 table) to
     shrink blobs for many pieces and approach original blob layout.  Note
     LD6 transitions must be simulated exactly because binary command model
     probabilities are indexed by last state.
   - no-match fast path: emit exact blob fields + `{total,0,0}` + flush cmd.
4. **Matchfinder/parser integration**:
   - Run long-distance matcher over thread chunk (hash units of `1<<ldl`
     or bytes, respect `-ldl/-lde/-ldc` effort/memory semantics as far as
     desired, monotonic source selection or extend descriptor support to
     batched/non-monotonic sources).
   - Split pieces at chunk boundaries; feed encoder token loop that skips
     spans without events and updates ring/lit_state/last exactly.
   - Greedy or optimal LZ parser should be constrained at span boundaries
     (`end` limit); `lit_state` changes to 13 at each span end.
   - Detection/special models can coexist as long as chunk headers/type and
     token loop use same decoder ordering; raw chunks obey §5 safety.
5. **Framing / threads**:
   - mtt0 mt=1 is implemented in prototype; generalize to `mt` threads:
     split input per round (`q=rem/mt`, thread0 gets remainder), per-thread
     independent EncState, blob, H, records emitted round-major/thread-minor,
     `A_t` per thread, N/V per thread in setup order.
   - `mtt1`: force ldmf off; inline `[V][H][L][data]` blocks.
   - empty input returns empty output; maxoutput/atomicity per CLI rules.
6. **Testing in C**:
   - byte-compare blob encoder outputs against 14 WP3 no-match blobs;
   - run the 12 stream cases from §6.2 through loly decoder and original
     oracle; track sizes; keep differential fuzz harness for header fields and
     geometry (mt/blockbyte/dict, chunk sizes, raw/ldmf mixes, boundary
     spans); malformed stream safety handled by decoder.

---

## 9. Pitfalls, limitations and open questions

- **Prototype limits**: single thread `mtt0 mt=1`; no `mtt1`; greedy type-0
  token path only (no detection/special/DXT/raw graphic models, no optimal
  parser integration); `FastMatcher` sparse hash insertion and `--ldmf-step`
  grid limiting ratio/alignment; `--ldmf-step` default 16 means tricky
  unaligned two-block repeats may be missed unless step 1 (or multi-offset
  grid) is used; source spans must be monotonic non-overlapping (no reuse of
  an earlier/same source range, no overlapping sources; batched pipeline
  delta reuse not implemented).
- **Blob compression gap**: prototype emits regular commands only (plus
  flush).  Original heavily uses copy-B and run commands (trace on `ldmf21m`
  default: 2 regular, ~39 copy-B, ~24 run commands, 1 flush, expanding to 110
  steps/108 entries).  Codecs `f_2e630` (piv) and `f_2eab0` (run) are
  implemented and validated, but command selection/LD6 simulation is left for
  C/next wave.  For very large numbers of pieces this affects blob size
  (bytes/piece vs original compressed runs), not stream validity; current
  streams already beat oracle total size on 21 MiB.
- **ldmf option semantics**: `-ldl/-lde/-ldc` are not exposed/reproduced;
  original option sizes in §6.3 are measurements.  C port can map them to
  matcher unit/granularity/effort heuristics without changing the wire format
  (as encoder policy, per PROJECT fidelity policy).
- **f4/bucket ordering**: hash entries are selected by minimum `val`; bucket
  key uses `val >> f4 & 0xffff`.  If `f4` is too small so `val` wraps within
  16-bit key space, bucket scanning may no longer order values globally.
  Use `max(0, bitlen(total)-16)` (and ensure closing entry `dict+total` is
  never inserted; C=0 pipeline deferral).  Entry values/contexts must stay
  within codec limits (`C<=65535`, value `<2^47`, context `<48`).
- **Pipeline deferral**: entries are inserted one flush late and
  `out[0].delta` is forced to 0 by the decoder rewrite.  Any encoder choosing
  multi-entry batches must account for this; the immediate-flush scheme
  (`A_i >= C_{i-1}`) is the simple provably-correct subset used here.
- **VM/source timing**: VM saves occur lazily at `LD0` thresholds; source
  spans must end at/before destination and remain in the dictionary ring
  until saved.  Raw chunks skip advancement, hence the §5 safety condition
  (conservative `saved_upto`/range check).  A C implementation should retain
  this check or forbid raw chunks whenever ldmf pieces exist.
- **Chunk/block boundary constraints**: descriptor piece `C` and ldmf skip
  spans cannot cross chunk output boundaries (decoder `rel` overshoot); splits
  also needed at block boundaries for block-crossing spans (same as chunk
  boundaries because chunks restart per block).  Full blocks do not consume
  the end marker; only a partial final block reads `type=0x3f,0`; an extra
  marker after a full final block is ignored by both decoders.
- **No-match blob trailing flush**: original blobs include it; our
  byte-identical tests show it is required for blob identity.  Decoder never
  consumes it on an exact-size no-match stream; keeping it is harmless.
- **Raw-bit and signed arithmetic pitfalls**: `sym16`/`sym32` threshold
  comparisons/updates use signed 16-bit wrapped differences and arithmetic
  shift; `f_2e630` raw low bits (`bits>=9`) come **before** the final
  `sym16`; `f_2eab0`/bit-tree residual bits order is MSB-first / raw-bits
  after second symbol respectively.  Wrong order desynchronizes the single
  rANS stream immediately (blob decoded fields/entries would diverge).
- **Empty input**: original packer produces 0-byte output; prototype returns
  empty bytes when `n==0` (no settings/blob), matching observed behavior.
- **Oracle check**: validated active/match streams with original
  `cls-lolz_x64.exe` under Wine via `oracle.sh unpack`; not tested with
  `cls-lolz_x86.exe` (CLS bridge wrappers not exercised by this prototype;
  format is identical, decoder handles same blob logic).
