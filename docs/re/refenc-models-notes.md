# loly v22c4b — reference encoder with special data-type models (WP20, Wave 6)

Deliverable: `tools/ref/lolz_refenc_models.py` (Python 3 stdlib only; derived
from `tools/ref/lolz_refenc.py`, imports `lolz_refdec.py` for static tables,
reset templates, and the non-selected adaptive-model cost functions).
Existing `lolz_refenc.py` and `lolz_refdec.py` were not modified.

Scratch/evidence: `/mnt/IA_LAB/agentes/loly/work/wp20/`:
`inputs/` (synthetic DXT3 inputs), `streams/`, `oracle_td/` (Wine oracle
batch), `verify_final.py` + `verify_final.log` (109-case refdec matrix).

CLI:

```sh
python3 -I tools/ref/lolz_refenc_models.py <input> <output.lolz> \
    [--type N] [--aux N] [--gm N] [--dmX N] [--dmY N] \
    [--cm 0|1] [--no-lz] [--no-raw-fallback] [--match-min N] \
    [--max-chain N] [--dict F] [--chunk-size N] [--quiet]
```

`--type` accepts 0 (base LZ), 1..4 (raw 8/16/24/32), 5..7 (DXT1/3/5) and
12..15 (o1 position-context 2/4/8/16). Default is type 0, gm=0,
dmX=3, dmY=4, aux=0, raw fallback on, one chunk (or `--chunk-size`), mtt0,
ldmf=0. `--force-type` is an alias for `--type`.

---

## 1. Chunk types, masks, context rows and special states

The 9-byte stream settings header has no detection flags; only chunk headers
(type/A/B/C) and settings fields (`dmX`, `dmY`, `gm`, `pc`, `cm`, ...) affect
decoding. The encoder follows the decoder dispatch exactly:

| chunk type | context row (`ROWS_5B40`) | mask (`CHUNK_MASK_5A98`) | special states at phases | `unit` for c50 |
|---:|---|---:|---|---:|
| 0 | row 0, all ctx 0 -> sid 99 | 0 | none | 1 |
| 12 | row 12, phases 0..1 -> ctx 1..2, sid 99 | 1 | none | 1 (no aux) |
| 13 | row 13, phases 0..3 -> ctx 3..6, sid 99 | 3 | none | 1 (no aux) |
| 14 | row 14, phases 0..7 -> ctx 7..14, sid 99 | 7 | none | 1 (no aux) |
| 15 | row 15, phases 0..15 -> ctx 15..30, sid 99 | 15 | none | 1 (no aux) |
| 1 (raw8) | phase 0 -> ctx 0x37 -> sid 5 | 0 | 5 (1 byte) | 1 |
| 2 (raw16) | phase 0 -> 0x38 -> sid 6; phase 1 -> 0x39 -> sid 99 | 1 | 6 (2 bytes) | 2 |
| 3 (raw24) | phase 0 -> 0x3a -> sid 7 | 0 | 7 (3 bytes) | 3 |
| 4 (raw32) | phase 0 -> 0x3d -> sid 8; phases 1..3 -> 99 | 3 | 8 (4 bytes) | 4 |
| 5 (DXT1) | ph 0 -> 0x1f -> sid 2; ph 4 -> 0x23 -> sid 3 | 7 | 2 (4B), 3 (4B) | 2 |
| 6 (DXT3) | ph 0 -> 0x27 -> sid 4; ph 8 -> sid 2; ph 12 -> sid 3 | 15 | 4 (8B), 2, 3 | 4 |
| 7 (DXT5) | ph 0 -> 0x2f -> sid 0; ph 2 -> 0x31 -> sid 1; ph 8 -> sid 2; ph 12 -> sid 3 | 15 | 0 (2B), 1 (6B), 2, 3 | 4 |

`c50 = -(aux * unit)` (negative row stride). Chunk header tree0=A=output
length, tree1=B=payload length, tree2=C=aux only for `type < 0x10` where
`A6C7[type] != 0` (types 1..8). Types 12..15 have no aux tree. After each
non-raw chunk header the decoder sets `ctx_mask = CHUNK_MASK_5A98[type]` if
`type < 0x25`; raw chunks (`0x3f`) leave it unchanged. The encoder mirrors this
in `EncStateModels.chunk_ctx` / chunk loops.

States 9..13 (types 32..36) and type 8 have no decoder special handler / no
detector; type `0x3e` (`-dt0`) crashes the original decoder and is not emitted.
Types 12..15 have no special model (`sid == 99` sentinel) but do change the
context byte `ctx`, mask/phase, token slot and literal/match model offsets.

### 1.1 Token outcome grammar and state transitions

For every token at chunk-relative output `rel`:

```text
phase = rel & ctx_mask
ctx   = ROWS_5B40[row*16 + phase]
sid   = STATE_LOOKUP_5AC0[ctx]            (99 = sentinel, 0..8 special)
slot  = b50 + ctx*0x40 + lit_state*4
bit0  = bin14(slot)                       shift 5, total 16384
if bit0 == 1: MATCH token (new/rep classes, existing EncState grammar)
else:
    bit1 read only if sid != 99 and sid <= 8
    if bit1 == 1: SPECIAL(SID) token (writes SPECIAL_WIDTH[sid] bytes)
    else: LITERAL token (decoded byte, 1 byte)
```

Updates: literal `lit_state = A260[old]`; special `lit_state = A2A0[old]`
(all 15); match returns `A270` (classes 1/2/3), `A280` (classes 4..10,
12..15), or `A290` (class 0, not emitted by our matcher). `last` becomes the
last output byte of the token. The decoder has no token-level reset of
`lit_state`/`hist` between chunks; both persist.

The encoder's LZ token grammar was generalized from type-0 refenc to carry
`ctx` exactly as `refdec.DecoderState._literal`/`_match`:
literal high A `+ctx*0x880`, high B `+ctx*0x2200`, weights `+ctx*0x20`; low A
`+ctx*0x440`, low B `+ctx*0x2200`, low weights `+ctx*0x20`; match class A
`+ctx*0x220`; class1 s1/s2 `+ctx*0x12` / `+ctx*0x120`; class2 length bit
`+ctx*0x20`; class3 length s1 `+ctx*0x220`; rep selector `+ctx*0x220`;
rep length `+ctx*0x240`; rep extra length `+ctx*0x2200`. Rep history tail
uses `hist[21] = max(ctx_mask, 7)` on index >= 17 (mirrors decoder).
Class-0 len-1 rep matches are never emitted; class 11 (rolz) remains
unimplemented.

### 1.2 Model buffers and rollback

Per-stream state mirrors decoder: `b50` (0xE5FE8), `b58` (0x1B96C0),
`b70` DXT (0x2A7C00), `b78` raw (0x207800), plus header `b90` in
`HeaderEncoder`. `predictor_state = [b50[0xE5FE0], b50[0xE5FE2],
b50[0xE5FE4]]` initially `[0x2000, 0x6000, 0]`; `raw_last = {5:0,6:0,7:0,8:0}`.
All reset templates come from `refdec.get_template` (identical to decoder
block resets). The prototype encodes one data block (record), so buffers are
initialized once; chunks share models/history/ring.

Raw fallback (`len(payload) >= chunk_len`) snapshots and restores all four
model buffers, `hist`, `lit_state`, `ctx_mask`, `predictor_state`, `raw_last`,
while keeping ring bytes and advancing `ppos`/`abs_pos` by `chunk_len`, then
emits type `0x3f` with A=B=chunk_len (no aux tree). This is verified for
special types (including a special/raw/special multi-chunk stream).

---

## 2. Forward special-model encoders

All special encoders are exact inverses of the validated `lolz_refdec.py`
decode functions: they compute the same ring context/prediction, derive the
symbol(s)/bits that reconstruct the known input bytes, append rANS events in
decoder read order, and update the same model arrays. Events use the existing
`EvVec` backward flusher. For adaptive model modes, the selected record's
decode path is re-implemented as an event emitter returning the decoder's
non-selected price; non-selected records and catch-up reuse the decoder's cost
functions (`refdec.DecoderState._raw*_cost`, `_state0_cost`, module
`_rec0/1/2_cost`) bound to an encoder state exposing `m78`/`b70`/`ring`/
`_gauge`, so model updates and price numbers are identical.

New probability primitives (in `lolz_refenc_models.py`):

- 16-symbol threshold CDF (TGT16_1F00 shift6, TGT16_1C00 shift7/alpha price
  `P[(hi-lo)>>2]` with `hi/lo` u16; `hi` for symbol 15 is stored word 16);
- 8-symbol (TGT8_11A0 shift6, TGT8_1E40 shift8; word 8 sentinel), 7-symbol
  TGT7_10E0 shift6 (8 stored words; 7 intervals), 9-symbol TGT9_1AA0 shift6
  (10 thresholds/sentinel in 16 stored words but updates all 16 words with
  target rows of 16 shorts), 32-symbol TGT32_1260 shift7 (33 stored words,
  updates 32 words), 4-symbol TGT4_2D40 shift7 (8 stored words);
- binary models: 14-bit shift4 (DXT alpha trees with `price_kind='alpha'`,
  pshift=1), 15-bit shift5 header, 15-bit shift6 DXT alpha, 16-bit shift5
  raw rec1 trees (`PRICE_TABLE[(selected_prob>>3)]`);
- `ev_low_bits(k, value)` for raw code-table mantissas (cost `k<<12`).
- Price helpers: `PRICE_TABLE` and `ALPHA_PRICE` are equal; alpha CDF uses
  `refdec._pdiff(lo,hi)` (32-bit width mask), table-A color CDFs use
  `refdec._price_diff`, raw CDFs use `P[(hi-lo)>>2] + RAW_BITS[sym]<<12`.

### 2.1 Raw graphic states 5..8 (types 1..4)

Model base offsets in `b78`: sid5 `0`, sid6 `0x23A38`, sid7 `0x71EA0`, sid8
`0xEE738`; widths 1/2/3/4; catch-up cap 0x100/0x200/0x300/0x400; gm header
`X=gm>>1` (0=rec0, 1=rec1, 2=adaptive rec0/rec1), `Y=gm&1` (skipped-position
catch-up).

- **Record 0** (`_enc_raw8/16/24/32_rec0`): predictor feature vectors
  `fc/frA/frB` exactly per refdec-notes §1.7, signed weights at base+8/+0x18/
  +0x28 per stage (`0x22030` stage stride for 16/24/32; lane counts 2/4/5/8
  exactly as decoder), predicted value `(dot + 0x800)>>12` sign-extended,
  CDF cell `stage_base+0x38+gauge(pred)*0x2200+gauge(cur_feat)*0x220+
  gauge(row_feat)*0x22`, symbol from `zigzag_s8(residual)` via `A706`
  `RAW_CODE_TABLE` (`sym = code_to_raw_sym(code)`, then raw low bits
  `code-base` of width `bits`), target TGT16_1C00 shift7. Weight update on
  non-zero residual: each non-zero feature adds +1 if feature sign equals
  residual sign else -1. Output relation: raw8 `b[2]+pred+res`; raw16 previous
  `[cur-2],[cur-1]` + stage deltas; raw24 previous pixel 3 bytes + deltas;
  raw32 previous pixel 4 bytes + deltas; later stages insert prior signed
  deltas into feature lanes 4/5/6.
- **Record 1** (`_enc_raw*_rec1`): context from previous pixel OR magnitude
  (`prev_bl`), zig-zagged previous-pixel gradient OR (`bsr`), top plane bits
  (`E`, 0..1/3/7/15 bits). Primary 9-symbol CDF TGT9_1AA0 shift6 at
  `base+0x44068/0x66098/0x880c8 + prev_bl*0x400/0x800/0x1000 +
  bsr*0x80/0x100/0x200 + E*0x20` (raw8: `+0x22038 + prev_bl*0x200 +
  bsr*0x40 + top*0x20`). If `sym>0`, residual bits are coded as:
  - raw8: binary 16-bit tree at `base+0x23238+bsr*0x100`, first bit at
    `+(sym-1)*0x10+top*4`, subsequent at `node+prev_bit*4` (`node -=0x10`
    when `lvl&3`), bits from zigzag r MSB-first;
  - raw16: two bits per group (channel1, channel0) binary16 tree base
    `base+0x46468+bsr*0x1000`, first group `+E*8+(sym-1)*0x80` with node
    start 1, later groups `r14=tb+(sym-2)*0x80+P2*0x400 + P2prev*8`
    (`r14-=0x80` when `g&3`);
  - raw24: 3-bit group symbols via 8-symbol CDF TGT8_1E40 shift8 at
    `tb=base+0x6a898+bsr*0x2400`, first slot `+E*0x12+(sym-1)*0x90`, later
    `tb+sg0*0x480+(g)*0x90 + ORp*0x12`, `ORp|=sg`;
  - raw32: 4-bit group symbols via 16-symbol CDF TGT16_1C00 shift7 at
    `tb=base+0x910c8+bsr*0x11000`, slots `+E*0x22+(sym-1)*0x220`, later
    `tb+sg0*0x1100+g*0x220 + ORp*0x22`.
  Output inverse `inv(r8,prev,above)`: `u=(r8+1 if even else -r8);
  out=((u+prev+above)>>1)&0xff`; `r=zigzag_s8(out - ((prev+above+1)>>1))`.
- **Adaptive X=2**: selector word `predictor_state[2]`/`b50 0xE5FE4`
  (`sel=(cell>>13)&7`, weight `cell&0x1fff`, requires sel 0/1). Encode
  selected record with price; write pixel bytes temporarily to ring so the
  other record's cost sees them; `cheaper = 1 if slot1<slot0 else 0`;
  if `cheaper==sel`: weight `>>=2`; else `wt=weight+((price_sel-min)>>1)`
  clamped 0x1fff, and if `wt>=0x1f40` switch sel and `weight>>=3`. Store
  `((nsel<<13)|(weight&0x1fff))` in both predictor_state[2] and
  `m16[0xE5FE4>>1]`.
- **Catch-up Y=1**: delta = `abs_w - raw_last[sid]` (add dict size if
  negative), store `raw_last[sid]=abs_w`; if `delta >= 2*width` round delta
  down for width 2 (`&~1`) or 4 (`&~3`), `n=min(delta,cap)`, run cost updates
  for `p_abs = abs_w-n+width .. abs_w-1` step width (`p_ring =
  blkbase+(p_abs&0xffffff)` if `abs_w==cur` else `p_abs`); X<2 uses cost[X],
  X=2 uses cost[sel] then cost[1-sel] without changing selector.
- **Encoding semantics**: raw input bytes are directly mapped to residuals via
  the four formulas above; model updates/context formulas mirror decoder.

### 2.2 DXT states 0..4 (types 5..7)

- **State 4 (sid4, type6 phase0, 8 bytes)**: neighbor `X=u32(cur-16)`,
  `Y=u32(cur-12)`, `Z=u32(cur+c50+4)` if stride else 0; feature triples per
  refdec-notes §1.8 evaluated dynamically as nibbles are known; nibbles packed
  low-first (`byte[i]=n[2i]|n[2i+1]<<4`); 16-symbol CDF TGT16_1F00 shift6 at
  `0x285C00+A*0x2200+B*0x220+C*0x22`.
- **State 2 (sid2, color endpoints 4 bytes)**:
  context `prev=cur-ctx_mask-1`, previous-block RGB565 endpoints+index word,
  row-above block at `cur+c50`; `sel_max/sel_min` from selected candidates
  (`prevcand[(pidx>>(6,14,22,30))&3]` and `rowcand[(ridx>>(24,26,28,30))&3]`
  max/min by low 16 bits; candidate interpolation `0x56/0x100`, midpoint
  `(a+b)>>1 &0x1F3F1F`). Input RGB565 pairs expand via `_expand565` to
  5/6/5-bit E fields; output bytes are `_rgb565_from_E(E0) | ...E1<<16`.
  - rec0: `features A=(tb0|tb1|tb2|tb3).bit_length`, `B=tb5.bit_length`,
    `C=(((sel_max+sel_min)>>9)&0x3f).bit_length`, base `A*0x80+B*0x10+C*0x400`;
    encode 7-symbol symbol from zigzag channel code magnitudes (`D` bits),
    then `D` 8-symbol CDFs (TGT8_11A0 shift6, table-A price) at
    `0x1C00+(D-1)*0x480+j*0x90+prev*0x12` with symbol `4*bit_ch0+
    2*bit_ch1+bit_ch2` MSB-first; then 7-symbol at `base+D*0x2000+0x3700` for
    channel triple 2 (`E` bits) and 8-symbols at `0x11700+...`.
  - rec1: channel order blue | green<<8 | red<<16; 32-symbol TGT32_1260
    shift7 primary, 8-symbol TGT8_11A0 shift6 high/low green (3 bits each),
    32-symbol red; offsets `0x13200+A*0x42+B*0x210` (A from sum>>17 bitlen,
    B from prev0 low byte bitlen), `0x15480`, `0x14280`, `0x156c0`
    (`blue*0x1080+green*0x42`), and `0x366c0/0x38100/0x36F00/0x38340` for the
    second endpoint using prev1 low byte.
  - rec2: red | green<<8 | blue<<16; 32-symbol `0x59340+sum_feat*0x42+
    red_feat0*0x420` (`sum_feat=(sel_max+sel_min)>>18`,
    `red_feat0=(prev0>>16)&0xffff`), green high/low at `0x62940`/`0x61740`,
    blue at `0x62B80+red*0x1080+green*0x42`, second endpoint at
    `0x83B80/0x855C0/0x843C0/0x85800`.
  - dmX 0..2 direct record; dmX=3 adaptive over 3 records with selector
    `predictor_state[0]` (initial 0x2000 -> sel=1), threshold 0xDAC, clamp
    `>=0x1fff`, weight `>>2` when best==sel, else `wv=(weight+(cost-sel -
    min)>>1)` clamped 0x1fff and `wv>>3` on switch; ties keep earlier index.
- **State 0 (sid0, DXT5 alpha endpoints 2 bytes)**:
  context from `cur-16..cur-9` + row above `cur+c50..+c50+7` (A,B row pair;
  C,D prev bytes; D1/D2 prev index planes; `_pal8` candidate min/max E,F).
  dmY 0..3 direct table-B records, dmY=4 adaptive over 4 with
  `predictor_state[1]` initial 0x6000 (sel=3), threshold 0xFA0, clamp `>0x1fff`.
  - rec0: 9-symbol TGT9_1AA0 shift6 at `0xB8C00+h1*0x120+h2*0x20`
    (`h1=((|A-B|+|C-D|)>>1).bit_length`, `h2=(|E-F|&0xff).bit_length`);
    if sym>0, `sym` levels of 14-bit binary shift4 pairs at
    `0xB9620+h2*0x800+(sym-1)*0x100 + lev*0x20+node*8` (bitA, then
    bitB at +2+2*bitA); accumulators are zigzag inverse of out-E/out-F.
  - rec1: `S=|C-D|+|A-B|`, base `(S>>7)*0x22+((E+F)>>3)*0x88`; two 16-symbol
    CDFs (`+0xDFE20`, `+symA*0x2200+0xBDE20`) combine as
    `comb=16*symA+symB`; one 15-bit binary shift6 at `0xE2020+bl*4+
    (2 if C<=D)`, then two 16-symbol CDFs keyed by comb/b/symD
    (`0x126040`, `0xE2040`); `v=±comb2`, outputs
    `out0=comb+ceil(v/2)`, `out1=out0-v` (mod 256). Encoder picks signed
    candidate `v` from byte difference and derives comb/base bytes; price uses
    alpha CDF `_pdiff` and binary pshift2 (`_aprice(p>>2)`).
  - rec2: binary flag at `0x12A440+bl1*4+flag*2`, pairs at `0x14C480`/
    `0x12A480` (comb), then output pair at `0x15F680`/`0x14E680`; same
    `v=±comb` combination with out0 base + ceil(v/2).
  - rec3: four 16-symbol CDFs at `0x1A4780/0x160780/0x1ECB80/0x1A8B80`
    encoding nibbles of out0/out1 with capF/capB1 context; no binary.
- **State 1 (sid1, DXT5 alpha indices 6 bytes)**: input 48-bit little word
  contains 16 3-bit symbols (`s_i=(word>>(3*(i-1)))&7`, inverse of `_pack8`
  rotate-add). Context: `a=ring[cur-2]`, `b=ring[cur-1]` pal/perm; bucket
  from `|a-b|` (0 if equal, else bitlen<5?bl:bl-1), base
  `0x1F0F80+bucket*0x12990`; R-type CDF8 at `base+0x12000+row*0x90+
  nearest(campal,target)*0x12`, P-type at `base+plane*0x2400+ctx*0x12`;
  `_refl` piecewise context mapping and `c[i]=sym+1` exact sequence
  (16 calls, target TGT8_11A0 shift6). No selector.
- **State 3 (sid3, color index block 4 bytes)**: input 32-bit little word
  holds 16 2-bit symbols low-to-high (`(word>>(2*i))&3`, verified by
  monkeypatch/dummy experiment: first decoded symbol -> bit 0, symbol 15 ->
  bit 30). Encoder is a mechanical copy of decoder `_state3` obfuscated offset
  selection (`_colors_fe0/_colors_f90/_nearest4`, prev block at
  `cur-ctx_mask-5`, row at `cur-4+c50`, context bits 6/14/22/30 and
  24/26/28/30), replacing each `_dec4_2d40` with `ev_sym4_2d40`
  (TGT4_2D40 shift7, 8 stored words) using the known symbol; final ror-pack
  chain is asserted to reproduce the input word.

### 2.3 Token selection in detection chunks (prototype heuristics)

For special-model chunks the encoder can interleave match tokens with
special/literal tokens exactly like the original parser (verified essential:
oracle raw8/dxt streams use many matches). Our prototype uses a greedy
`refenc.Matcher` plus guards rather than the original price-based optimal
parser:

- endpoint/alpha-endpoint states (0,2,4) accept only long matches
  (`min_len=max(8,4*width)`), preserving cheap special endpoint coding;
- index states (1,3) accept matches covering the token (`min_len=width`);
- raw states 5..8 use `min_len=2` for width 1 (raw8), `8*width` otherwise
  (record models beat short matches on raw16+);
- matches in detection chunks are truncated to the largest encodable length
  whose end phase maps to a special state (`STATE_LOOKUP_5AC0 <= 8`), avoiding
  literal sentinel tails and keeping DXT block/pixel phases aligned;
- `--match-min N` overrides these guards for experiments.

Without truncation/alignment guards DXT1 encoded ~2.9 KB; with them ~1.46 KB
(oracle 1.33 KB) and DXT5 ~1.12 KB (oracle 1.18 KB) on the committed
fixtures.

---

## 3. Verified cases

All decodes compare output bytes to original input byte-for-byte.

- **Reference decoder (`lolz_refdec.py`)**: consolidated script
  `wp20/verify_final.py` -> **109 / 109 PASS**:
  - types 0,12,13,14,15 x text/structured/mixed/random + cm0 + literal-only
    + 1000-byte chunking;
  - raw types 1..4 x all six gm (0..5) = 24/24 + chunked + random fallback;
  - random fallback for types 1..7;
  - DXT1 dmX 0..3 (4/4), DXT1 aux0/256, DXT5 dmX 0..3 x dmY 0..4 (20/20),
    DXT5 aux0/128, DXT3 synthetic/from-DXT5 dmX 0/3 aux0/64, chunked DXT
    (block-aligned and unaligned), mixed special/raw/special chunks.
- **Independent matrices**: raw gm 6x4 = 24/24 exact; DXT dmX 4 + DXT5
  dmX/dmY 4x5 = 24/24 exact; DXT3 nonzero alpha 4 combos exact.
- **Original decoder oracle (`tools/oracle/oracle.sh unpack`, Wine)**:
  **33 / 33 streams decoded byte-exact**: types 12,13,14,15; raw8 (gm0, gm3
  aux64, gm3 aux320, gm5), raw16 gm0/gm2, raw24 gm0/gm2, raw32 gm4/gm2;
  DXT1 dm0/dm3 aux0/aux256, chunked DXT1; DXT5 dm00/dm34 aux0/aux128 and
  dmY1/2/3/4; DXT3 dm0/dm3 (two synthetic inputs); mixed special/raw/special
  chunk stream. Streams are in `wp20/oracle_td/batch/`.
- **Raw fallback & rollback**: random data forced to types 1 and 5 falls back
  to a raw 0x3f chunk and decodes exact; mixed special/raw/special multi-chunk
  restores models/history/selector correctly.
- **Wine path note**: oracle.sh warp works with absolute paths via `winepath`;
  private `oracle_td/batch` dirs were used.

---

## 4. Compression ratios (synthetic inputs)

Default oracle = `oracle.sh pack` default (`-mt1 -d16m`, detection+ldmf1).
Type-0 = `lolz_refenc_models --type 0` (same as Wave 5 refenc). Raw-store =
uncompressed input bytes (a raw-fallback stream adds ~30 bytes header).
Ours-default = correct chunk type, aux=0, library defaults (`gm=0`,
`dmX=3`, `dmY=4`, raw fallback on). Ours-best = best tested option on that
input (gm/dmX/dmY or aux variation; aux=0 in all cases below). DXT3 input is
`wp20/inputs/dxt3_from_dxt5.bin` (16 KiB, 1024 blocks, nonzero explicit alpha
and DXT color blocks; original detector chose type15 for it; our type6 wins).

| input | size | raw-store | type0 refenc | oracle default | ours default | ours best (option) |
|---|---:|---:|---:|---:|---:|---:|
| raw8 64x512 (`raw8_32k`) | 32768 | 1.000 | 6969 (0.213) | 6154 (0.188) | 5638 (0.172) | 4712 gm5 (0.144) |
| raw16 128x128 (`raw16_32k`) | 32768 | 1.000 | 21145 (0.645) | 1458 (0.0445) | 1186 (0.0362) | 435 gm2 (0.0133) |
| raw24 128x128 (`raw24_48k`) | 49152 | 1.000 | 34733 (0.707) | 1276 (0.0260) | 919 (0.0187) | 844 gm2 (0.0172) |
| raw32 128x128 (`raw32_64k`) | 65536 | 1.000 | 40316 (0.615) | 976 (0.0149) | 963 (0.0147) | 643 gm2 (0.00981) |
| DXT1 256x256 (`dxt1_32k`) | 32768 | 1.000 | 6015 (0.1835) | 1333 (0.0407) | 1460 (0.0446) | 1458 dmX0 (0.0445) |
| DXT3 128x128 (`dxt3_from_dxt5`) | 16384 | 1.000 | 3534 (0.2157) | 2995 (0.1828) | 2652 (0.1619) | 2639 dmX0 (0.1611) |
| DXT5 128x128 (`dxt5_16k`) | 16384 | 1.000 | 3234 (0.1974) | 1178 (0.0719) | 1128 (0.0688) | 1115 dm00 (0.0681) |

Additional variant sizes (`--type` correct, aux=0):
- raw8 gm0/1/2/3/4/5 = 5638/5161/5261/4768/5242/4712; aux64 = 6494 (gm0),
  aux320 gm3 = 6040.
- raw16 gm0/1/2/3/4/5 = 1186/1186/435/435/437/437.
- raw24 gm0..5 = 919/919/844/844/909/909; raw32 = 963/963/643/643/701/701.
- DXT1 dmX0..3 = 1458/8096/7430/1460; DXT1 dm3 aux256 = 1713.
- DXT5 dmX0 dmY0..4 = 1115/1158/1154/1155/1116; dmX3 dmY0..4 =
  1128/1171/1167/1168/1128; DXT5 aux128 dm34 = 1244.
- Other synthetic DXT3 (`dxt3_synth.bin`, 16 KiB, regular nibbles): oracle
  default chose type12 at 4867, type0 4874, type6 default 5868
  (best dmX0 5763); this input is LZ/type12 friendly and does not reflect
  typical DXT3 textures; both DXT3 inputs still decode byte-exact with refdec
  and original decoder for our type6 streams.

Observations: special models give dramatic gains on raw16/24/32 (up to ~49x
smaller than type0 on raw16) and match/beat the original packer on most
synthetic inputs (raw16 gm2 3.3x smaller than oracle; raw24 1.5x; raw32 1.5x;
DXT5 slightly smaller; DXT1 ~9% larger due to greedy parser vs original optimal
parser). Raw8 and DXT1/DXT5 benefit greatly from interleaved match tokens;
without them type6 DXT3/etc would be much larger. `gm2`/`gm3` (record 1) is
much better than default `gm0` on the synthetic raw16/24/32 inputs, so exposure
of `--gm` is valuable even though original default is gm0.

---

## 5. C porting guidance (exact algorithms/constants/quirks)

1. **Reuse decoder modules one-to-one**: `lolz_tables` (targets, code maps,
   rows, masks, state lookup), `lolz_models` reset templates for `b50/b58/
   b70/b78/b90`. Encoder needs byte-addressable model buffers with a u16
   little-endian view. Model-buffer sizes: b50 0xE5FE8, b58 0x1B96C0, b70
   0x2A7C00, b78 0x207800, b90 0x4A5C.
2. **Event encoder primitives**:
   - `enc_bin(mv, off, bits, shift, bit)` with pre-update event
     `{0,p,bits}` or `{p,(1<<bits)-p,bits}` and update
     `p += ((1<<bits)-p)>>shift` / `p -= p>>shift` (uint16 wrap).
   - `enc_symN(mv, off, tgt, shift, sym)` with thresholds `mov[wi+sym]`,
     `mov[wi+sym+1]` (sentinel at word N or stored word N; e.g. 16-symbol
     stored word16 sentinel and update words 0..15; 8-symbol word8 sentinel
     update 0..7; 7-symbol 8 words update 0..7; 4-symbol 8 words update 0..7;
     9-symbol stored word9 sentinel/10 thresholds but update 16 words with
     TGT9_1AA0; 32-symbol word32 sentinel update 0..31). Event frequency uses
     `(hi-lo) & 0xffff` (rANS low 15-bit base); threshold comparisons in
     decoder use signed-16 (`s16`), updates use signed-16 target diff shifted
     arithmetically (`int16_t` floor shift).
   - `enc_low_bits(k,v)` event `{v,1,k}` (decoder reads k low bits).
   - Flush backwards from `x=0x800000`: `xmax=freq<<(31-bits); while x>=xmax
     emit low byte descending, x>>=8; x=start+((x/freq)<<bits)+(x%freq)`;
     result little-endian 4-byte state + reversed bytes.
3. **Token/chunk loop**: context row `ROWS_5B40[min(type,0x24)*16 + (rel &
   ctx_mask)]` (special `typ==0x3e` uses row 0x0f; unsupported here); state
   lookup; 14-bit outcome slot `b50 + ctx*0x40 + lit_state*4`; second bit
   `slot+2` only for sid 0..8; match grammar with ctx terms as listed §1.1;
   `lit_state` updates A260/A2A0/A270/A280/A290; `last`, ring, mask update
   per chunk header. First chunk `prev_type=-1` sentinel for header encoder.
4. **Raw models**:
   - bases/caps/widths table; gm X/Y semantics; predictor weight arrays are
     signed-16 words in `b78` at stage_base+8/+0x18/+0x28; dot products
     assembled in 32-bit signed wrapping `(dot+0x800)>>12`; weight updates
     only for non-zero residual and non-zero feature by ±1; `_gauge(v)` =
     `(v<0?8:0)+min(bitlen((uint32)v^(-1 if v<0 else 0)),7)` (see refdec
     `_gauge`; C use `v<0 ? 8+min(bitlen(~(uint32)v),7) : min(bitlen((uint32)v),7)`).
   - Raw code table A706 maps 16 ranges `base,bits` covering 0..255; residual
     `res` signed byte -> zigzag `code` 0..255; encode symbol then `bits` raw
     low bits = `code-base`; price adds `bits<<12`.
   - Rec0/rec1 exact formulas and stage offsets are in §2.1 / refdec §1.7;
     do not omit the `frA/frB` feature masks (raw24 lanes 6,7 zero; raw16
     stage2 current vector 5 lanes; raw32 stage vector lengths 4/5/6/8).
   - Catch-up uses absolute block position (`ppos_start & 0xffffff)+rel` and
     per-sid `raw_last` stored in model base header in original binary;
     delta modulo dictionary size; caps/rounding per width.
   - Adaptive selector: compare pre-update prices; store selector in
     `b50[0xE5FE4]` and local state; price functions must use same formulas
     (raw CDF price + raw bits; binary16 price `PRICE_TABLE[sel>>3]`).
5. **DXT models**:
   - State2 rec0/1/2 exact offsets and symbol derivations in §2.2; rgb565
     expansion `(v&0xf800)<<5 | (v*8)&0x3f00 | v&0x1f`; ensure little-endian
     16-bit words; `sel_max/sel_min` row-above/prev candidate selection uses
     low 16-bit keys only; row-above candidates selected with `ridx` top byte
     bits 24/26/28/30 and previous with `pidx` bits 6/14/22/30.
   - RGB565 rec0 channel masks 5/6/5 bits and zigzag code magnitudes drive
     7/8-symbol CDFs; rec1/2 are straight byte/nibble symbol sequences (do not
     reorder: rec1 blue, green high, green low, red; rec2 red, green high,
     green low, blue; second endpoint same order).
   - State0 records: rec0 accumulator tree bit order MSB-first per level;
     rec1/2 sign bit b + comb/comb2 decomposition; rec3 nibbles direct. For
     adaptive dmY=4, cost functions update the three non-selected records with
     actual output bytes; price uses `_pdiff` and binary pshift 2/1. Note
     selector update uses `if wv > 0x1fff` clamp (not `>=` like state2) and
     threshold 0xFA0; state2 uses `wv >= 0x1fff` and threshold 0xDAC; raw uses
     `wt > 0x1fff` and threshold 0x1F40.
   - State1 packing: 16 symbols of 3 bits are stored sequentially into a
     48-bit little-endian word (3-bit little-order groups: s1 bits0..2, ...,
     s16 bits45..47); `_pack8` inverse is just extracting 3-bit chunks (low
     24 bits = s1..s8, high 24 = s9..s16).
   - State3 packing: 16 2-bit symbols in 32-bit little word bits `2*i`;
     copy the decoder's obfuscated variable flow verbatim in C (do not try to
     simplify without cross-checking all 16 CDF cell offsets); CDF target
     TGT4_2D40 shift7, stored 8 words; 4-symbol interval event width must be
     `(hi-lo)&0xffff` and update all 8 words including sentinel index 4.
   - State4 feature triples must be evaluated in decode order (later triples
     use previously decoded nibble values).
   - DXT block phase alignment: type5 mask7 phases 0/4, type6 mask15 phases
     0/8/12, type7 mask15 phases 0/2/8/12; special widths 2/4/6/8 advance phases
     onto the next special phase.
6. **Raw fallback**: C encoder should attempt special/LZ coding into a
   staging event list; if payload bytes >= output length, restore model
   buffers, predictor selectors/raw_last/hist/lit_state/ctx_mask, keep ring
   bytes/positions advanced, emit header type 0x3f with A=B=rawn, copy raw
   bytes into record. End marker type 0x3f A=0 appended.
7. **Parser improvement path**: C implementation should implement the original
   price-based optimal parser (`encoder-core.md` §2.3/§2.4, special price
   functions `0x140059ad0/0x14005a040/0x14005a5b0/...`) rather than our greedy
   matcher+guards; that will recover the DXT1 ~9% gap and avoid heuristic
   match selection. The exact event/model machinery here is the verified
   encoder-side blueprint for those price functions.

---

## 6. Open gaps / limitations

1. No encoder-side detector classifier/segmenter implemented (`dt*` flags,
   width search, candidate scoring); caller supplies `--type`/`--aux`/`--gm`/
   `--dmX`/`--dmY`, and chunks are uniform (whole input by default). The
   original splits segments with per-segment type/aux (e.g. raw8 fixture had
   3 segments with aux 64/320/0); a C encoder needs the detector for best
   ratios on mixed content.
2. Only single data block/record, mtt0, ldmf=0, single stream (inherited
   from refenc); ldmf blobs, mtt1 framing, multi-record/multi-block, rt/rolz,
   lm/price options are not implemented.
3. Type 0x3e (`-dt0`) is not emitted (original decoder crashes on it); type 8
   (BC5) and types 32..36 (float0..4, states 9..13) are dead in v22c4b and
   unsupported. No special handler for states 9..13.
4. Greedy matchfinder instead of optimal parser; no length-1 rep class 0;
   match-length/phase heuristics are prototype choices, not part of format.
   Unaligned `--chunk-size` or aux values can hurt ratios (DXT blocks best
   chunk multiples of 8/16; raw pixel rows benefit from detector aux).
5. Aux width semantics are passed through unchanged; our synthetic smooth
   data often compressed worse with aux nonzero (record predictor features
   are quirky, see refdec-notes), while the original detector still supplies
   width hints; do not assume aux always helps.
6. DXT3 detector behavior: original detector often prefers type12/15 for
   synthetic DXT3-like data; our type6 stream is valid and oracle-decodable
   but would only be chosen if the encoder explicitly selects type6 (or a
   future detector decides it is best).
