# loly v22c4b — reference encoder prototype notes (WP18, Wave 5)

Deliverable: `tools/ref/lolz_refenc.py` (Python 3 stdlib only; reuses static
tables/model templates from `tools/ref/lolz_refdec.py`).  Its purpose is to
validate the **encoding-side symmetry** of the format before porting the
encoder to C: forward model updates + recorded rANS events, backward rANS
flush, chunk-header encoding, literal and LZ token grammar, settings/framing.

CLI:

```sh
python3 -I tools/ref/lolz_refenc.py <input> <output.lolz> \
    [--cm 0|1] [--no-lz] [--no-raw-fallback] [--max-chain N] \
    [--dict N] [--chunk-size N] [--quiet]
```

Defaults: `--cm 1` (packer default), greedy LZ enabled, raw fallback enabled,
one coded chunk for the whole input, dictionary field auto-sized
(`ceil(size/16MiB)`, min 1), ldmf off, single stream mode `mtt0`.

Scratch/evidence: `/mnt/IA_LAB/agentes/loly/work/wp18/` (`streams/`,
`oracle_td/`, `packcmp/`, `big/`, `test_rans.py`, `test_header.py`).

---

## 1. Implemented encoder architecture

### 1.1 Event queue and backward rANS (`EvVec.flush`)

Every coded decision is appended as `(start, freq, bits)` in **forward decoder
order**; models are updated in place immediately after computing the interval,
exactly as the decoder updates them after decoding the symbol.  Flush walks
events from last to first:

```python
x = 0x800000
for ev in reversed(events):
    xmax = ev.freq << (31 - ev.bits)
    while x >= xmax: emit low byte ascending in reverse buffer; x >>= 8
    x = ev.start + (x // ev.freq << ev.bits) + (x % ev.freq)   # 32-bit wrap
result = le32(x) + reverse(emitted_bytes)
```

This matches `docs/re/encoder-core.md` §3.1 and the original packer's
`0x14004c010` / `0x14004ba50` / `0x140044340` flush sequences.  Verified
directly against `dec.Rans` for 14-bit binary, 15-bit binary, 16-symbol CDF,
mixed (cm=1) 16-symbol CDF, and raw `low_bits(k)` sequences
(`wp18/test_rans.py`).  Event `bits` values used: 14 (token binary outcomes,
class-2 length bit, distance final bit), 15 (chunk header binary/valtree/type
CDF, 16/8-symbol threshold CDFs), `k` (raw low bits, `freq=1`).

Model primitives implemented as forward inverses of `lolz_refdec` helpers:
- `ev_bin(mv, off, bits, shift, bit, ev)` — 14-bit token/class2/distance-tail
  binary and 15-bit header flag/valtree binary.
- `ev_sym16` / `ev_sym8` — threshold CDFs with signed-16 target difference and
  arithmetic right shift (Python `>>` on negative matches x86 `psraw` floor).
- `ev_sym16_mixed` — cm=1 mixing:
  `th[k]=((w*A[k]>>16)&0xffff)+(((-w)&0xffff)*B[k]>>16)&0xffff`, event
  `[th[sym], th[sym+1]-th[sym])`, A/B rows updated toward `tgt[sym]`, weight
  updated from **old** A/B boundary deltas (`wb <= wa` adds `0xfff`, after
  `w -= w>>4`).  cm=0 encodes/updates A only (same targets/shifts).
- `ev_low_bits(k, v, ev)` — raw k-bit event `{v, 1, k}`.

### 1.2 Length and distance encoders

- `encode_length`: inverse of `dec.decode_length` / target `TGT16_1F00` shift 6.
  Values `<8` code one symbol; `>=8` select `LEN_CODE_TABLE[s2]`, then
  `s1=8+(offset&7)`, `s2` per slot, and raw `low_bits(bits-3)=((offset-s1)>>3)`.
  Effective slot ranges are contiguous `[base+8, base+2^bits+8)`; maximum
  encodable length is **4191** (class 2/3 and rep extras).
- `encode_dist_tail`: inverse of `dec.decode_dist_tail` for
  `DIST_CODE_TABLE` slots (contiguous ranges `[base, base+2^bitlen)`): optional
  `extra` 16-sym symbol (`TGT16_1F00` shift 6), optional raw upper bits
  (`bitlen-9`, `freq=1`), confined 16-sym symbol (`TGT16_1C00` shift 7), final
  14-bit binary bit.
- Class 2 supports slots 0..15 only (`dm1 < 524320`, lengths 3/4); class 3
  encodes slot 15 as escape symbol 15 + s2=0 and slots 16..30 as symbol 15 +
  s2=slot-15 (lengths `decode_length+5`, max **4196**).
- Class 1 length 2 supports `dm1 < 64` via two 8-symbol codes
  (`TGT8_11A0` shift 6, `TGT8_2F20` shift 7).
- Rep classes 4..9 (slots 0..3,17,18), class 10 selector `A697`, classes
  12..15 (len 2 slots 0..3), class 0 (len 1 rep0) — length model
  `TGT8_2F20` shift 7 + extra length up to 4191 (max rep length **4201**).
  Slot 0 has `flag=0`, all others `flag=1`; history MTF and `hist[21]=7`
  (`max(ctx_mask,7)` with type 0 mask 0) mirror the decoder.

### 1.3 Chunk-header encoder

`HeaderEncoder` is the inverse of `ChunkHeaderDecoder`:
- same-type flag uses the 15-bit binary pair at `b90 + flagctx*2`
  (`shift=5`); new type uses CDFs at `+0x10` (`A6A7`) and escape `+0x32`
  (`A6B7`), `TGT16_2980` shift 5.
- value-tree encoder `encode_val(T, value)`: 15-bit binary at
  `T+0x0c+st*2` (`shift=4`, 2-bit context shift register at `T+8`), CDF at
  `T+0x2c+row*0x22` (symbol `exp = bitlen(value)-1`; escape symbol 15 plus
  `exp-15` at `T+0x46c+row*0x22`), then `exp` residual bits MSB-first through
  15-bit binary tree at `T+0x8ac+exp*0x80+node*2` (`node=(bit+2*node)&0x3f`),
  then `row = exp+1` at `T+0x0a`.
- chunk fields: type; `A=out_len` via `val(0x54)`; if not `0x3f`, `B=payload_len`
  via `val(0x1900)`; `C` via `val(0x31ac)` only when `typ<0x10` and
  `A6C7[typ]!=0` (type 0 has no C).
- **First-chunk nuance**: the decoder initialises `prev_type=0`, so a first
  type-0 chunk could theoretically be coded as a reuse bit; the original
  packer always codes the first chunk as a new type.  Initialising the encoder
  `prev_type=-1` reproduces original H streams **byte-for-byte** on all tested
  fixtures (`wp18/test_header.py`; e.g. `core_sz_64_zero`, `text_16k`,
  `mixed_64k`, `random_16k`).  Every block/stream ends with a
  `type=0x3f, A=0` marker.

### 1.4 LZ token loop and chunk framing

Type-0 chunks fix decoder `row=ROWS_5B40[0..15]` (all 0), `ctx_mask=0`,
`ctx=0`, `state_id=99`.  Therefore each token has exactly:
- one 14-bit binary outcome at `b50 + lit_state*4` (`shift=5`):
  bit 0 = literal, bit 1 = match.  The decoder's second/data-symbol bit is not
  coded because `state_id==99`.
- literal: high/low nibble coding with exact literal model offsets and shifts
  `sh_blr/sh_blo/sh_bc/sh_bll`, including low-nibble `lowctx`
  (`hi` unless `hi == rep0s>>4`, then `0x10+(rep0s&0xf)`), and `rep0s` read
  from `ring[(cur - hist[0] - 1) % dict]`.  State transitions `A260`.
- match: class symbol mixed/single at `+0x1240`, contexts from
  `rep0s>>sh_bm`, `hist[0].bit_length()`, `last>>sh_bc`; all classes 1,2,3,
  4..10, 12..15 (11/rolz unused; class 0 implemented in core table but parser
  does not emit it).  Match copy writes the decoded bytes into the simulated
  ring; `last` becomes the final copied byte; states `A270`/`A280`.

The token encoder (`EncState`) mirrors decoder ring/history/lit_state/ppos
and model buffers `b50`/`b58` across chunks.  Raw fallback snapshots
`b50`, `b58`, `hist`, `lit_state` and rolls them back if
`len(payload) >= len(chunk)`, while advancing `ppos`/`abs_pos` by the raw
chunk length and keeping the ring bytes (decoder raw chunks do not touch token
models/history).  Type-0x3f header chunk has `A=B=raw_len` and copies raw bytes
into the record.

Parser (`Matcher`) is a greedy hash-chain matchfinder:
- 3-byte hash (`head3` + per-position `prev3`) for new matches length >=3,
  chain depth default 64, distance <= `min(pos, dict_bytes)`, lengths capped
  per class; 2-byte latest-position `head2` for class-1 length 2 within 64.
- rep candidates checked against all live history slots with valid rep class
  mapping, longest candidate preferred; ties prefer rep over new match, then
  earlier slot/smaller distance.
- no lazy/optimal parsing, no cost/price model (correctness first).

Stream assembly for mode 0, one stream, ldmf=0:
```
settings (9 bytes packed bitfields, defaults + cm/dict/blockbyte)
A16=ceil(record_len/65536) (uint16 little endian), uint32 V, V bytes H
uint32 L, L bytes data record
uint32 0 terminator
```
Empty input uses `A16=0`, `H` = only end marker, no data record, terminator.
`A_s=ceil(record_len/64KiB)` matches original samples (e.g. 256KiB raw -> 4,
21MiB ldmf max record 1050470 -> 0x11) and satisfies the decoder's
`L <= A16<<16` capacity check; this was needed for the 1MiB raw-fallback case
(initial fixed `A=1` was rejected by `lolz_refdec` as record > 64KiB).
`blockbyte = clamp(ceil(size/2MiB)-1, 0..7)`; for inputs <=16MiB one record
suffices.  Multiple chunks in one record (optional `--chunk-size`) share one
H stream and persistent models/ring/history; verified down to 1-byte chunks.

---

## 2. Verified features and test results

All checks compare output byte-for-byte against the original input.

### Reference decoder (`tools/ref/lolz_refdec.py`)
- **All 28 committed `tests/fixtures/inputs/*.bin`** (0 B, 1 B, zeros sweep
  2..64KiB, text, structured, mixed, random, onebyte, ELF/EXE, raw8/16/24/32,
  DXT1/5, DDS-DXT1): byte-exact with **cm=1** and **cm=0** (56/56).
- **Literal-only** (`--no-lz --no-raw-fallback`) small inputs + `text_16k`
  (cm0/cm1): byte-exact.  `text_16k` literal = 7876 B vs LZ = 4977 B.
- **Forced coded random** (`random_16k --no-raw-fallback`): byte-exact
  (16564 B, exercises hundreds of random hash matches/len-2 class 1).
- **Multi-chunk** (`--chunk-size`): `text_16k` (1024 B chunks), `zero_64k`
  (5000), `mixed_64k` (10000), `random_16k` (4096 raw fallback per chunk),
  and 400 one-byte chunks: all byte-exact.
- **1MiB matrix** (scratch `wp18/big/`): zeros, repeat, text-like, mixed,
  deterministic random: all byte-exact.  Ratios: zeros 368 B, repeat 380 B,
  text 18,166 B, mixed 16,510 B, raw-fallback random 1,048,606 B.

### Original decoder oracle (`tools/oracle/oracle.sh unpack`, Wine)
**30/30 streams decoded byte-exact** by `cls-lolz_x64.exe`:
- 16 representative single-chunk streams: empty, 1B, zero64, zero16k,
  text16k, text64k, structured64k, onebyte16k, random16k (raw fallback),
  mixed64k, mixed64k cm0, raw16/24/32, dxt1, dxt5.
- 4 extra paths: forced-coded random16k, literal-only text16k, zero64k cm0,
  text64k cm0.
- 5 one-MiB streams (zeros/repeat/text/mixed/raw-fallback random).
- 5 multi-chunk streams (including 400 one-byte chunks).

Note: the Wine unpacker needs relative paths inside a private cwd (Linux
absolute paths are rejected with empty output); verification used private
`oracle_td/<name>/` dirs.

### Ratios vs original packer (`wp18/packcmp`, 17 fixtures)

`oracle_def` = `oracle.sh pack` default `-mt1 -d16m` (ldmf1 + detection);
`oracle_ldmf0` = `-mt1 -d16m -ldmf0` (detection still on).  Ours always
ldmf0, type 0, greedy LZ, no detection special models.

| input | size | refenc cm1 | ratio | oracle def | oracle ldmf0 |
|---|---:|---:|---:|---:|---:|
| zero_16k | 16384 | 47 | 0.0029 | 58 | 46 |
| zero_64k | 65536 | 77 | 0.0012 | 87 | 75 |
| onebyte_16k | 16384 | 47 | 0.0029 | 59 | 47 |
| text_16k | 16384 | 4977 | 0.3038 | 4756 | 4744 |
| text_64k | 65536 | 17777 | 0.2713 | 16071 | 16059 |
| structured_64k | 65536 | 3521 | 0.0537 | 3804 | 3792 |
| mixed_64k | 65536 | 16167 | 0.2467 | 15856 | 15844 |
| random_16k | 16384 | 16414 | 1.0018 | 16427 | 16415 |
| random_64k | 65536 | 65566 | 1.0005 | 65584 | 65572 |
| raw8_32k | 32768 | 6969 | 0.2127 | 6154 | 6142 |
| raw16_32k | 32768 | 21145 | 0.6453 | 1458 | 1446 |
| raw24_48k | 49152 | 34733 | 0.7066 | 1276 | 1264 |
| raw32_64k | 65536 | 40316 | 0.6152 | 976 | 964 |
| dxt1_32k | 32768 | 6015 | 0.1836 | 1333 | 1321 |
| dxt5_16k | 16384 | 3234 | 0.1974 | 1178 | 1166 |
| exe_16k | 16384 | 1391 | 0.0849 | 1369 | 1357 |
| elf_16k | 16384 | 1406 | 0.0858 | 1384 | 1372 |

Observations:
- Literal/LZ type-0 result is competitive on general/text/executable data:
  ~0-11% larger on text (greedy parser vs original optimal parser), 1-2% on
  exe/elf, 2% on mixed64k, and **smaller** on `structured_64k` (3521 vs 3792)
  on this sample; empty/tiny/zero streams within a few bytes, and ldmf1
  default is naturally larger due to blob overhead.
- Raw raster and DXT are much larger (raw16/24/32 ~3x-40x, DXT ~2.8-4.6x)
  **as expected**: the original detects them and uses dedicated special
  models (states 0..8), while our prototype deliberately emits plain type-0
  LZ chunks without detection/special encoders.
- Raw fallback on incompressible data matches/beats oracle by a handful of
  bytes (input + 30-byte container overhead).

Speed (pure Python prototype, single thread): small/64KiB fixtures 0.01-2.6 s
encode, 0.01-2.9 s refdec decode; 1MiB compressible 0.7-1.7 s encode (text
1M 1.7 s, zeros 0.7 s); 1MiB random raw fallback still tokenizes the whole
chunk before fallback (~42 s).  Not a performance target; Python clarity is
intentional.  Original packer timings were not benchmarked (Wine startup
dominates the small sample).

---

## 3. Exact differences and limitations

Implemented: inverse rANS + event queue; 14/15-bit binaries; 16/8-symbol
threshold CDFs and cm=0/cm=1 mixing; length/distance encoders; chunk-header
tables/escape/valtree; type-0 token grammar (literal, classes 1,2,3,4..10,
12..15); 22-word history MTF and ring simulation; raw type-0x3f fallback with
model/history rollback; ldmf0 single-stream mtt0 framing; dictionary field,
blockbyte selection, A16 record capacity; optional multi-chunk encoding.

Not implemented (open gaps):
1. **Detection classifier + special model encoders** (DXT1/3/5 states 0..4,
   raw8/16/24/32 states 5..8, chunk types 1..8 and aux widths, `-dmXY/-gmXY`
   option selection).  Biggest compression gap on textures/rasters; also
   `-dt0` pseudo type 0x3e and `state_id` 9..13 contexts.
2. **ldmf** (`ldmf=1` blob generation/descriptor VM command encoding, long
   distance match dedupe/sort).  We always emit ldmf=0, so no ldmf blob and
   matches are limited to dictionary window (`dict` field auto <=127*16MiB,
   but matchfinder/ring state for >16MiB not fully tested).
3. **Multithreading/multi-block framing**: only mode 0 `mt=1`, one stream,
   one data record (chunks inside).  `mtt1` inline per-block headers, `mt>1`
   balanced chunk split, and inputs > effective block size/16MiB requiring
   multiple records are not emitted (a single huge chunk may exceed decoder
   block loop assumptions for original >16MiB; test matrix max 1MiB).
4. **Optimal parser/prices**: greedy hash-chain only, no lazy matching,
   no `-tt/-oh/-os/-fba/-fbb/-ac/-x/-mc` tuning, no cost-based class/rep
   selection.  Length caps 4196 (class3) / 4201 (rep) mean very long runs
   are split; greedy handles them correctly but not optimally.
5. **Settings/options**: `-lm`, `-rt`, `-dm`, `-gm` are not exposed; settings
   fields keep defaults (`bm=4,bc=4,bll=8,blr=4,blo=8,pc=2,dm=...,cm`),
   only `cm`, `dict`, `blockbyte`, `ldmf=0`, `mtt=0` are meaningful/varied.
   Class 0 (short-rep len 1) and class 11 (rolz) never emitted.  `--chunk-size`
   is extra test/experiment knob, not an original option.
6. **Original byte-identical output** is not a goal; chunk headers/event
   encoding are byte-exact for the same symbol sequence, while token choices
   are greedy and raw fallback differs.

---

## 4. C porting plan (mirror the decoder core; encoder-side blueprint)

The C encoder should mirror the decoder modules one-to-one and reuse
`src/c/lolz_tables.{c,h}` and `lolz_models` reset templates:

1. **Events (`lolz_rans_enc.c`)**:
   ```c
   typedef struct { uint32_t start; uint16_t freq; uint16_t bits; } RansEvent;
   ```
   Growable arrays per chunk (token events) / per stream (header events).
   Implement `ev_flush()` exactly as the Python/`ev_flush` pseudocode:
   `x=0x800000; for i=n-1..0 { xmax=(uint32)freq << (31-bits); while(x>=xmax)
   emit x&0xff descending; x >>=8; x = start + ((x/freq)<<bits) + (x%freq); }`
   Write 4-byte LE state before emitted bytes.  Use 32-bit wrapping operations;
   `freq` must be nonzero (assert in debug).
2. **Forward probability helpers (`lolz_models_enc.c`)**: implement
   `enc_bin14/enc_bin15/enc_sym16/enc_sym8/enc_sym16_mixed`
   mirroring the decoder functions in `src/c/lolz_models.c` arithmetic:
   signed-16 difference `(int16_t)(target-old)`, arithmetic shift right
   (explicit floor helper or signed `>>` as original x86 `psraw`), `uint16_t`
   wrap, but compute event `start/freq` from the **pre-update** model then
   update.  Mixed weight update uses old A/B boundary words and `wb<=wa`
   adding `0xfff` after `w-=w>>4` (write new weight to weight slot).
   Map original encoder VAs for cross-checking:
   `0x140053e20/0x1400514e0` binary14, `0x14004a560` header/type/bin15,
   `0x14004a9b0` valtree, `0x1400538f0` 16-sym/mixed class CDFs,
   `0x140064c30/0x140065370` token decisions, `0x14004e400/0x14004e610/
   0x140064530/0x1400648f0/0x140065590` literal nibbles,
   `0x140062d80` classes1/2/3, `0x140062980` reps, `0x140051370/0x140051420`
   mix weight helpers.
3. **Length/distance encoders (`lolz_lz_enc.c`)**: port `encode_length`,
   `encode_dist_tail`, slot selection from `lolz_tables.c` (`LEN_CODE_TABLE`,
   `DIST_CODE_TABLE`); keep code constants for class caps
   (`dm1<64`, slot<=15/`dm1<524320`, length caps 4196/4201, LEN_MAX=4191).
   Implement match classes 1/2/3/4..10/12..15 with the same history MTF
   (`idx>=17` tail `hist[21]=max(ctx_mask,7)`) and state tables.
4. **Chunk header encoder (`lolz_header_enc.c`)**: port `ChunkHeaderEncoder`
   (inverse of `dec_chunk`/`_val`), `prev_type` sentinel so first chunk is
   always new-type, type maps `A6A7/A6B7`, aux map `A6C7`, valtree formula
   `exp=bitlen-1`, row `T[0x0a]=exp+1`, tree node mask `0x3f`.  Reuse b90
   reset template from `lolz_models`.
5. **Token/chunk driver (`lolz_enc.c`)**: maintain per-thread `b50/b58`
   model buffers, 22-word hist, `lit_state`, ring (dictionary-sized), ppos,
   abs_pos; commit chunk as type 0 with A=out_len/B=payload_len, or raw type
   0x3f with rollback snapshots of model buffers + hist/lit_state (not ring;
   advance ppos/abs_pos); append end marker `type=0x3f,A=0`; assemble H then
   settings + `A16=ceil(record/65536)` + `V,H` + record length/data + `u32 0`.
6. **Parser/matchfinder**: port greedy hash-chain first (or implement the
   original 2-byte hash/BST + optimal parser later); enforce distance <=
   dictionary and match length caps; validate each match against input before
   committing (important for overlaps and ring semantics); handle rep slots
   and history updates identically.
7. **Later extensions (separate modules)**: detection chunk classifier and
   special encoders (states 0..4 DXT / 5..8 raw, chunk types/aux, selectors
   including price-table cost functions), ldmf blob finalizer/descriptor VM,
   mode-1/mutti-thread framing and multi-block records, price table/optimal
   parser (`0x14008fa60`, DP functions `0x14005...`).

---

## 5. Pitfalls found (for the C port)

- **Event ordering vs model updates**: events must be appended in exact
  decoder read order (e.g. match class symbol → distance slot → distance
  extra → raw bits → confined symbol → final bit; class 3 length s1 → s2 →
  low bits), with each model updated immediately after its event, because
  subsequent events in the same token depend on updated models/contexts
  (e.g. mixed weight updated before next symbol; valtree row/ctx after value).
- **Signed threshold arithmetic**: target rows contain values `>=0x8000`
  interpreted as negative signed 16-bit; diff and shift must be signed
  arithmetic (`s16(row-old) >> shift` floor), not unsigned.
- **Sentinel and threshold word 16**: 16-symbol stride is `0x22` (17 words,
  word 16 sentinel `0x8000`); 8-symbol stride `0x12` (9 words, word 8
  sentinel); mixed model weight offset writes separately from A/B.
- **Context expressions**: literal `sh_* = 8 - option`; high A uses
  `rep0s>>sh_blr`, high B `last>>sh_blo`, low B `last>>sh_bll`, weights
  `last>>sh_bc`, match B `rep0s>>sh_bm` and `hist[0].bit_length()` where
  `hist[0]` is distance-minus-1 (not distance).  Literal low-nibble special
  context compares `hi == rep0s >> 4` (fixed 4, not `sh_blr`).
- **Chunk header first reuse ambiguity**: decoder starts `prev_type=0`;
  encoder must treat first chunk as new type (`prev_type=-1`) to match
  original and to avoid context surprises; H re-encoding then matches original
  bytes exactly.
- **Raw fallback rollback**: decoder raw chunks do not update token models,
  lit_state or history, but do write ring bytes and advance ppos/abs_pos;
  restore b50/b58/hist/lit_state only and advance position manually.  Ring
  contents written during attempted token coding equal raw bytes (tokens
  decoded equal input), so no ring restore is needed.
- **Stream record capacity**: original stream header `A` byte (low byte of
  `A16`) is `ceil(max_record_bytes/64KiB)`; `A=1` fails for raw records >64KiB.
- **Type 0 simplicity**: type-0 row/context map fixes `ctx=0`, mask=0 and
  `state_id=99`, so no second outcome/data-symbol bits and no special model
  branches; this is the safe non-detection chunk type accepted by both
  decoders.
- **Wine oracle paths**: original decoder/packer reject Linux absolute paths
  under Wine in this environment; run from a private dir with relative names.
