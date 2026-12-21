# loly v22c4b — reference encoder: improved parser, pricing and matchfinder (WP22, Wave 7)

Deliverable: `tools/ref/lolz_refenc_opt.py` (Python 3 stdlib only; derived from
`tools/ref/lolz_refenc.py`, which is untouched; imports `lolz_refdec` for
tables/targets and `lolz_refenc` for rANS/event/model/header primitives).
Purpose: prototype a cost-based parser and improved matchfinder for the
reference encoder so later C porting gets better LZ ratio and an options map
matching the original packer (`-tt`, `-oh/-os`, `-fba/-fbb`, `-mc`, `-cm`),
while keeping the **emitted token stream coded with exact model-update and
event semantics** so output decodes byte-exact.

Scratch/evidence: `/mnt/IA_LAB/agentes/loly/work/wp22/`
(`price_test.py`, `bench_final.py`, `final_results.json`, `final_bench.log`,
`verify_fixtures.py`, `oracle_all.sh`, `final/`, `oracle/`, `oracle_td/`).

---

## 1. CLI and option map

```sh
python3 -I tools/ref/lolz_refenc_opt.py <input> <output.lolz> [options]
```

| option | original analogue | meaning / default |
|---|---|---|
| `--parser greedy\|lazy\|optimal\|auto` | parser mode | default `auto` = encode greedy and optimal, keep smaller complete stream; skips optimal when greedy failed raw-fallback on every chunk |
| `--parser-paths N` (alias `--tt N`) | `-tt` (default 4) | arrivals (DP nodes) kept per position, default 4, 1..256 |
| `--oh N` | `-oh` (default 12, 8..14) | hard lookahead exponent, window = `1<<N` bytes (default 4096) |
| `--os N` | `-os` (default 8, 0..oh) | soft slice exponent, slice = `1<<N` bytes (default 256) |
| `--max-chain N` | `-mc` (original default 128) | hash-chain search depth, default 128 (baseline refenc used 64) |
| `--hash-bits N` | new alternative | 0 = exact 24-bit 3-byte hash dict (default); N>0 = fixed `2^N` bucket array with multiplicative hash and prefix verification |
| `--fba N` / `--fbb N` | `-fba` default 256 / `-fbb` default 0 | long-match threshold; effective jump threshold `max(fba,fbb)` (when `fbb>fba`, big-match jump semantics; see §3.3) |
| `--long-skip N` | big-match shortcut experiment | explicit jump threshold; 0 disables; defaults to `max(fba,fbb)=256` |
| `--rep-slots all\|distinct` | — | `all` default (22 history slots); `distinct` skips duplicate `dm1` slots per node (same text64k ratio, slightly slower in Python due to set overhead) |
| `--match-lens long\|short` | — | `long` default relaxes the candidate max length; `short` also relaxes truncated 2..9 lengths (better ratio, ~2x runtime) |
| `--cm 0\|1` | `-cm` default 1 | context mixing off/on (same as refenc) |
| `--bm/--bc/--bll/--blr/--blo N` | model header fields (defaults 4/4/8/4/8) | literal/match context shift settings; passed into settings header and EncState, verified decodable |
| `--no-lz`, `--no-raw-fallback`, `--dict F`, `--chunk-size N`, `--quiet` | — | same meaning as refenc |

Not mapped / unimplemented in this prototype: `-pc` (type-0 chunks override
`ctx_mask=0`; no effect in this mode), `-al`, `-x`, `-ac` (parser branches
that only exist with the alternate literal models / original price precompute
thread), `-lm` (alternate literal model), `-rt/-rolz` (class 11), `-ldmf*`,
detection `-dt*`/`-dmXY`/`-gmXY` special models (the separate WP20
`lolz_refenc_models.py` handles special chunk types; this file emits type-0
LZ/raw chunks only). ldmf remains a separate work item.

---

## 2. Design

### 2.1 Price model (exact pre-update token cost)

`PriceModel` computes the cost of any token from the **live encoder model
buffers** (`b50/m16` and `b58/m58`) without mutating them, using the same
static `PRICE_TABLE` (8192 u16, 4096 units/bit) and thresholds as the
decoder. Costs include the 14-bit token-outcome bit, and were validated
against the sum of actual rANS event prices (`PRICE_TABLE[freq >> (bits-13)]`
or `k<<12` for raw low bits) produced by `EncState` for 500 literals and 5,378
random match tokens in each of cm=1 and cm=0, with **0 mismatches**
(`wp22/price_test.py`).

Definitions (all model bytes/offsets identical to `EncState`; `ctx=0` type-0):

- binary 14-bit (`bin_price`, bits=14): `freq = p` (bit 0) or `16384-p`
  (bit 1); table index `freq >> 1` clamped 1..8191. (Bits-15 header models use
  `freq >> 2`, bits-16 `freq >> 3`; generic `freq >> (bits-13)`.)
- 15-bit threshold CDFs (`sym16_price`, `sym8_price`):
  `width=(hi-lo)&0xffff`, price `PRICE_TABLE[width>>2]` (clamp 0..8191).
- mixed CDF (`code_sym16_price`, cm=1): with weight `w` at `woff`,
  `wneg=(-w)&0xffff`, threshold
  `th(k) = (((w*A[k])>>16)&0xffff) + (((wneg*B[k])>>16)&0xffff) mod 65536`
  (`th(16)=0x8000`), price from `(th(sym+1)-th(sym))&0xffff >> 2`.
  cm=0 uses only the A row. Mixed models are used for literal hi/lo nibbles
  (in `b58`) and for the match class symbol + class2/class3 distance-slot
  symbol (in `b50`); class1/rep length CDFs, distance tail, length codes and
  binary bits use the non-mixed formulas exactly as `EncState`.
- raw low bits: `k << 12`.

Token price breakdown equals the encoder token path:

- literal: outcome bit0 at `b50+st*4`, high nibble mixed/single at `b58`
  (`a=(rep0s>>sh_blr)*0x22`, `b=0x26C80+(last>>sh_blo)*0x22`,
  `w=0xC1E80+(last>>sh_bc)*0x920+st*2`), low nibble with `lowctx`
  (`hi` unless `hi==rep0s>>4`, then `0x10+(rep0s&0xf)`) at
  `a2=0xE6680+lowctx*0x22`, `b2=0xF9CC0+(last>>sh_bll)*0x22`,
  `w2=0x194EC0+(last>>sh_bc)*0x920+st*2`.
- new match class 1 (len 2, `dm1<64`): outcome bit1, class symbol 1 at
  `a=0x1240+st*0x22`, `b=0xAD60+(rep0s>>sh_bm)*0x440+hist0.bit_length()*0x22`,
  `w=0x1BD60+(last>>sh_bc)*0x20+st*2`; then sym8 `s1=dm1>>3` at `0x1C560`
  and sym8 `s2=dm1&7` at `0x1CA82+(0x90 if st>9 else 0)+s1*0x12`.
- class 2 (len 3/4, slot<=15): class 2; mixed distance slot at base
  `0x225C2` (`B=base+0x44+hist0.bit_length()*0x22`, `W=base+0x484+st*2`);
  distance tail at `0x225C2` (optional extra sym16 at
  `base+0x4A4+slot*0x22`, raw `bitlen-9` bits when bitlen>=10, s3 sym16 at
  `base+0x8E4+extra*0x440+slot*0x22`, final bin14 at
  `base+0x4CE4+extra*0x40+slot*2`); length bit bin14 at
  `0x21CA2+(2 if st==0 else 0)+g`, `g=dm1.bit_length()&~3`.
- class 3 (len>=5, <=4196): class 3; distance slot at base `0x313E6`
  (slot<15 one mixed sym; slot>=15 mixed sym 15 + non-mixed sym16
  `slot-15` at `base+0x22`); distance tail at `0x313E6`; length-5 via length
  code (`off4=0x276A6+(0x22 if st==0 else 0)+((g>>2)*0x44)`,
  `off5=0x311C6+(g>>2)*0x22`, `g=dm1.bit_length()`; `<8` one sym16, else
  `s1=8+(off&7)` at off4, `s2` at off5, raw `bits-3`).
- rep length 2 idx 0..3: class `12+idx` mixed symbol only.
- rep len>=3: class `4+idx` (idx<=3), 8 (idx17), 9 (idx18), or 10 (others in
  A697 set) with selector sym16 at `0x364CA+st*0x22` using
  `A697.index(idx)`; length sym8 at `0x3FFEA+st*0x24+flag*0x12`
  (`flag=idx!=0`), or sym8 7 + length code for `len-10` at
  `off4=0x4A42A+st*0x22+flag*0x220`, `off5=0xE562A+flag*0x22`. Rep max 4201.

Context bytes used for prices: `last = data[pos-1]` (0 before input start),
`rep0s = data[pos - hist[0] - 1]` when valid else 0 (the ring holds input
bytes), `hist0 = hist[0]`; all model updates are ignored during a DP slice
and applied exactly when tokens are actually emitted, like the original
parser's live-model pricing.

### 2.2 Matchfinder

`MatchFinder` finds candidate matches at each position over the whole input:

- 3-byte hash chain: exact 24-bit key dict by default (`--hash-bits 0`) or a
  fixed `1<<hash_bits` bucket array using multiplicative hash
  `(key*2654435761)>>32` with first-3-byte verification when colliding
  (`--hash-bits 16/18/20` tested; slightly worse ratio, deterministic).
  `prev3` int32 per position. 2-byte `head2[65536]` gives the latest
  length-2 class-1 candidate (`dist<=64`, `dm1<64`).
- Candidate list per position mirrors original `MatchList`: chain walked from
  most recent to oldest (distance increasing); candidate appended only when a
  farther match strictly improves `len`; lengths are therefore increasing and
  represent the shorter/cheaper near match vs longer/farther match tradeoff
  for the DP. Encoding caps enforced: len 3/4 only if `dm1<524320` (class 2
  slot<=15), len>=5 up to 4196, dist<=min(pos,dict_bytes), source>=0, within
  chunk remaining. 2-byte candidate is first; chain lcp starts at byte 3,
  and a cheap byte check at `pos+bestlen` prunes candidates that cannot beat
  the current best length. Long compares use 64-byte slice compare.
- Rep candidates are evaluated by the parser against each node's 22-word
  history: distances `dm1+1` in `1..pos` and `<=dict_bytes`; min length 2 for
  idx<=3 else 3; max 4201; len2 only idx<=3; exact decoder MTF update
  (new match inserts `dm1` at slot 17 shifting 17..20→18..21; rep idx>0 MTF
  shifts, idx>=17 also removes tail entry and sets `hist[21]=max(ctx_mask,7)=7`).
- Deterministic output: dict insertion order / integer arrays fixed; node
  insertion sorted by `(price, seq)` with deterministic tie handling.

### 2.3 Parsers

- **greedy**: longest candidate wins, ties prefer rep over new, then smaller
  distance/idx (same policy as refenc; improved by multiple candidates +
  default chain 128). 
- **lazy**: greedy with one-step lookahead: if the next position has a
  strictly longer match than the current match, emit a literal; otherwise
  take the current token.
- **optimal**: receding-horizon forward DP modelled on the original
  `FUN_140054040` geometry:
  - slice at current position with `hard=min(remaining_chunk,1<<oh)`,
    `soft=min(hard,1<<os)`. `rows[0..hard]` each hold up to `--parser-paths`
    nodes, sorted ascending by cumulative price (insert if row not full or
    `price < worst`; equal prices keep the earlier arrival, shifting later
    ones). Node stores `price, kind, len, arg, pred, lit_state, hist[22]`.
    Plain bytes `last`/`rep0s` are derived from absolute input position and
    `hist[0]`; history uses a tuple per node only when a node is inserted.
  - start node row0 price 0 with current `lit_state` and history tuple.
    Initial horizon = `soft`. For p=0..horizon-1, for each node:
    literal transition to p+1; all new-match candidates at p (outcome/class/
    distance/length prices from `PriceModel`); all 22 rep slots (max matched
    length; `--match-lens short` additionally relaxes truncated lengths 2..9).
    Any inserted node whose destination exceeds the current horizon extends
    the horizon (mirrors original dynamic `arena_end` extension; slices
    consume between soft and hard bytes, long matches push the endpoint
    forward instead of being split at soft). Destination rows never exceed
    `hard`.
  - after p reaches horizon, endpoint is row `horizon` cheapest node (index 0);
    backtrack `pred` pointers into a token list (literal = `None` interface to
    `EncState`; new = `('new',len,dm1)`; rep = `('rep',len,idx)`), verify total
    length == horizon; emit tokens with `EncState` (exact model updates and
    rANS events). Next slice re-prices from the updated live models.
  - `--long-skip N` (default derived from `fba/fbb`=256): when a new/rep match
    of length >= N is actually inserted at a destination > p+1, jump the DP
    loop directly to that destination (skipping intermediate transition rows).
    This approximates the original big-match/fbb shortcut (`-fba/-fbb`) and
    is essential for Python runtime on long runs (onebyte_16k optimal
    4.9s→0.02s; mixed64k 10.7s→3.2s; impact on measured ratios <=0.02%, see §3).
- **auto** (CLI default): encode with greedy and optimal token streams and
  keep the smaller complete stream; if greedy fell back to raw (`raw_chunks`
  == `chunks`) skip optimal and return greedy (same as baseline; random
  inputs). This guards against local-price attractors where the optimal DP
  under stale within-slice model prices selects a more expensive long-term
  pattern than greedy longest-match (observed on `structured_64k`: pure
  optimal 4903 vs greedy/auto 3521; see gaps §4).

All parser modes feed the unchanged `EncState.encode_chunk` loop through
`ParserAdapter.choose`; raw-fallback snapshot/rollback, headers and framing
are identical to `lolz_refenc.py`.

---

## 3. Measurements

All commands run from `/home/forum/git/loly`; outputs verified byte-exact with
`python3 -I tools/ref/lolz_refdec.py <stream> <out>` + `cmp` (`verify: OK`
in every row below). Baseline is `python3 -I tools/ref/lolz_refenc.py <in>
<out> --quiet` (default cm=1, greedy, max-chain=64). Opt commands use
`python3 -I tools/ref/lolz_refenc_opt.py <in> <out> <mode options> --quiet`
(defaults: max-chain=128, paths=4, oh=12, os=8, long-skip=256).

### 3.1 Required fixture inputs (sizes in bytes, times in seconds)

| input | size | base refenc | greedy (mc128) | lazy | optimal | auto | best delta vs base |
|---|---:|---:|---:|---:|---:|---:|---:|
| text_64k | 65536 | 17777 (1.16s) | 17455 (0.85s) | 17205 (1.05s) | 16392 (6.55s) | 16392 (7.15s) | -7.79% |
| mixed_64k | 65536 | 16167 (0.97s) | 16168 (0.84s) | 16162 (0.89s) | 15802 (3.19s) | 15802 (4.00s) | -2.26% |
| exe_16k | 16384 | 1391 (0.19s) | 1390 (0.17s) | 1357 (0.20s) | 1357 (1.40s) | 1357 (1.52s) | -2.44% |
| structured_64k | 65536 | 3521 (0.98s) | 3521 (0.69s) | 5578 (1.12s) | 4903 (7.11s) | 3521 (7.17s) | +0.00% |
| random_64k | 65536 | 65566 (2.84s) | 65566 (2.84s) | 65566 (2.89s) | 65566 (3.33s) | 65566 (2.87s) | +0.00% |

### 3.2 1 MiB samples

| input | size | base refenc | optimal | auto | best delta vs base |
|---|---:|---:|---:|---:|---:|
| text_1m | 1048576 | 18166 (1.75s) | 16914 (7.34s) | 16914 (8.56s) | -6.89% |
| mixed_1m | 1048576 | 16510 (1.67s) | 16433 (4.11s) | 16433 (5.47s) | -0.47% |
| zero_1m | 1048576 | 368 (0.76s) | 387 (0.55s) | 368 (1.13s) | +0.00% |
| repeat_1m | 1048576 | 380 (0.77s) | 398 (0.69s) | 380 (1.30s) | +0.00% |
| random_1m | 1048576 | 1048606 (42.83s) | 1048606 (57.87s) | 1048606 (43.83s) | +0.00% |

### 3.3 Oracle original packer reference

`tools/oracle/oracle.sh pack <in> <out> -mt1 -d16m` (default oracle: detection
+ ldmf1; Wine timing includes startup). Also `-ldmf0` listed as a
non-ldmf-blob reference. Oracle output uses the original detector (which may
select type 12–15 position-context or special-model chunks); our streams here
are always type-0 LZ or raw 0x3f.

| input | oracle default (`-mt1 -d16m`) | oracle `-ldmf0` | ours auto | ours optimal | auto vs oracle def |
|---|---:|---:|---:|---:|---:|
| text_64k | 16071 (2.19s) | 16059 (1.14s) | 16392 | 16392 | +2.00% |
| mixed_64k | 15856 (1.15s) | 15844 (1.16s) | 15802 | 15802 | -0.34% |
| exe_16k | 1369 (1.07s) | 1357 (1.02s) | 1357 | 1357 | -0.88% |
| structured_64k | 3804 (1.38s) | 3792 (1.41s) | 3521 | 4903 | -7.44% |
| random_64k | 65584 (1.04s) | 65572 (1.05s) | 65566 | 65566 | -0.03% |
| text_1m | 16442 (1.82s) | 16430 (1.76s) | 16914 | 16914 | +2.87% |
| mixed_1m | 16652 (3.38s) | 16640 (3.22s) | 16433 | 16433 | -1.32% |
| zero_1m | 383 (2.14s) | 371 (2.10s) | 368 | 387 | -3.92% |
| repeat_1m | 426 (2.01s) | 414 (2.02s) | 380 | 398 | -10.80% |
| random_1m | 1048690 (2.43s) | 1048678 (2.40s) | 1048606 | 1048606 | -0.01% |

### 3.4 Option/tuning sweeps on text_64k (optimal unless noted)

| input | variant / options | output bytes | time |
|---|---|---:|---:|
| text_64k | --parser optimal --max-chain 32 | 16967 | 5.64s |
| text_64k | --parser optimal --max-chain 64 | 16562 | 6.07s |
| text_64k | --parser optimal --max-chain 128 | 16392 | 7.17s |
| text_64k | --parser optimal --max-chain 256 | 16322 | 7.58s |
| text_64k | --parser optimal --parser-paths 2 | 16395 | 4.86s |
| text_64k | --parser optimal --parser-paths 4 | 16392 | 6.11s |
| text_64k | --parser optimal --parser-paths 8 | 16360 | 8.39s |
| text_64k | --parser optimal --os 7 | 16380 | 6.16s |
| text_64k | --parser optimal --os 8 | 16392 | 6.33s |
| text_64k | --parser optimal --os 10 | 16421 | 6.51s |
| text_64k | --parser optimal --oh 11 | 16432 | 7.18s |
| text_64k | --parser optimal --oh 12 | 16392 | 6.63s |
| text_64k | --parser optimal --match-lens short | 16079 | 12.26s |
| mixed_64k | --parser optimal --long-skip 0 | 15800 | 10.94s |
| mixed_64k | --parser optimal --long-skip 256 | 15802 | 3.43s |
| text_64k | --parser greedy --max-chain 128 --hash-bits 0 | 17455 | 0.83s |
| text_64k | --parser greedy --max-chain 128 --hash-bits 16 | 17457 | 0.91s |
| text_64k | --parser greedy --max-chain 128 --hash-bits 18 | 17457 | 0.92s |
| text_64k | --parser greedy --max-chain 128 --hash-bits 20 | 17457 | 1.22s |

### 3.5 Verification summary

- Price model unit test: `wp22/price_test.py` — cm=1 and cm=0, 500 literal +
  5,378 match tokens each, 0 price mismatches.
- All 28 committed fixtures via `--parser auto` decoded byte-exact by
  `lolz_refdec.py`: 28/28 PASS (`wp22/verify_fixtures.py`, 69.9s).
- Final benchmark matrix: all 40 streams (5 fixtures × 5 modes, 5 big × 3
  modes) decoded byte-exact by `lolz_refdec.py` (40/40 OK, script
  `wp22/bench_final.py`, results `wp22/final_results.json`).
- Extra syntax/mode checks decoded byte-exact: multi-chunk optimal
  (text_64k `--chunk-size 1024`, mixed_64k `--chunk-size 10000`), cm=0
  optimal, `--hash-bits 18` optimal, forced-coded random16k optimal
  (`--no-raw-fallback`), lazy on zero_16k/exe_16k, greedy exe_16k,
  `--bm 3 --blr 3` optimal.
- Original decoder oracle (`oracle.sh unpack`) on representative streams:
  19/19 streams decoded byte-exact (script `wp22/oracle_unpack_verify.py`, 61.6s): text64k auto/optimal/cm0/chunk1024/hb18; mixed64k auto/chunk10000; exe16k auto/bm3blr3; structured64k auto/greedy; random64k auto raw; random16k forced-coded optimal; zero0; 1MiB text optimal, mixed optimal, zero auto, repeat auto, random auto raw.

---

## 4. Exact differences, behaviour notes and gaps

1. **Within-slice prices ignore model updates** (same live-model pricing
   model as original parse slice): on strongly stereotyped data, static-price
   DP can pick a self-consistent but globally worse token pattern than greedy
   longest-match (structured_64k pure optimal 4903 vs greedy 3521). `auto`
   hybrid removes that regression by selecting the smaller complete stream;
   pure `optimal` is kept for experiments/C-port comparison. A future parser
   can propagate price updates along nodes or rescan per emitted token.
2. **Long-match shortcut / fba/fbb is approximate**: `long_skip` jumps
   intermediate rows only when the long-match node is actually inserted; it
   changes long-run segmentation slightly (zero_1m pure optimal 387 vs greedy
   368; auto selects greedy 368; onebyte 50 vs 47). Original exact
   `fba/fbb` `big_flag` / rollback semantics (encoder-core §2.3) were not
   fully replicated.
3. **Match lengths and class caps**: new max 4196 (class3), rep max 4201,
   class2 len3/4 only slot<=15, class1 len2 only dm1<64; class 0 (len-1
   rep0) and class 11 (rolz) are not emitted. `MatchList` candidates are
   strictly-increasing-length only (no duplicate-length distances); truncated
   lengths only with `--match-lens short`.
4. **Matchfinder distance/window**: dictionary ring assumed not to wrap for
   sources when input > dict_bytes (all tests <=1MiB with auto dict=16MiB);
   `--dict` smaller than input not tested for optimal/rep source indexing.
   Hash-bits fixed table is deterministic and verified but slightly worse
   than exact dict and slower in Python.
5. **Scope unchanged from refenc**: type-0 LZ chunks + raw 0x3f fallback,
   mtt0 single stream, ldmf=0, no detection/special models, no multi-record/
   mtt1/multithread; `--lm`, `-al`, `-x`, `-ac`, `-pc`, `-rt` not implemented.
6. **Python performance**: optimal DP is Python-loop bound; long-skip keeps
   repetitive inputs fast, but random_1m still tokenizes/times ~58s optimal
   / 43s greedy (auto skips optimal when greedy all-raw); typical text/mixed
   1MiB optimal 4–7s with long-skip. Small/medium fixtures 0.1–7s.
7. **Options**: model context knobs (`bm/bc/bll/blr/blo`) verified decodable
   and small sweeps show only byte-level differences (defaults retained);
   `cm=0` works and is larger on text (see sweeps).

---

## 5. C port plan (data structures, DP nodes, price table)

### 5.1 Module split

- `lolz_mf.c`: matchfinder over block buffer. Arrays: `u32 head3[1<<hb]`
  (hb 16–18, multiplicative or 2-byte bucket per original) or original
  2-byte hash + BST `prev/next` links; `int32_t prev3[n]`; `int32_t
  head2[65536]`; chain budget `mc` (default 128); per-position candidate
  list `{u32 count; struct {u32 len, dm1;} c[count]; u8 big_flag;}`.
  Implement lcp with 4/8-byte loads, start at 3 (2 for rep), encodability
  limits, byte-at-bestlen prune, distance `<=min(pos,dict)` and chunk end;
  positions inserted monotonically; deterministic traversal.
- `lolz_price_enc.c`: reuse decoder `PRICE_TABLE[8192]` and model structs.
  Helpers: `price_bin14/15/16`, `price_sym16/8`, `price_sym16_mixed`
  (`w`, `wneg`, threshold formula), `price_length`, `price_dist_tail`,
  `price_literal`, `price_match_class`, `price_new_match`,
  `price_rep_match`; exact constants/offsets from §2.1; return `uint32_t`
  price (INF `0xffffffff`); optional small per-slice cache keyed by
  `(st,last,rep0s,h0,len,arg)`.
- `lolz_parser_enc.c`: `DPNode` ~124 bytes matching original layout:
  `u32 price; u8 ctx/state; u8 kind; u16 len; u32 arg1(dm1/idx); u32 arg2;
  u32 hist[22]; s16 pred_row? / link fields` (original node 124 B at
  `E+0xcd8`, stride `tt*0x7c`). Rows `(1<<oh)+1` × `tt` sorted by price,
  insertion shifts; horizon/`arena_end`; endpoint row horizon node0;
  backtrack pred into token buffer or forward-link chain (original writes
  outgoing len/index at node+0x18/+0x1a).  Transitions: literal, new
  candidates, 22 rep slots with exact MTF histories, optional long-skip
  jump; slice emission returns token array then token coder updates models.
  State per node only `lit_state` + 22-word history (88 bytes); last/rep0s
  derived from input position/ring.
- `lolz_enc.c` driver: call parser per slice (soft window `1<<os` arena
  extension to `1<<oh`), emit tokens via existing event/model encoder,
  keep raw-fallback snapshots; parser matchfinder state is independent of
  model rollback. Implement `--parser auto` by encoding both greedy and
  optimal buffer candidates and selecting smaller (or skip optimal if greedy
  all raw).
- Options mapping/defaults: `tt` paths=4, `oh`=12, `os`=8, `mc`=128,
  `fba`/`fbb`→long-skip=256 (0 off), `cm`=1, model fields defaults. Implement
  `fba/fbb` big_flag/rollback in the parser once exact original path is
  pinned; `pc` irrelevant for type 0, `al/x/ac/lm` only after alternate
  literal models exist.
- Integration with detection/special models later: parser switch on context
  state (`ROWS_5B40`/`STATE_LOOKUP_5AC0`) and special price functions from
  WP20/encoder-core §2.4; ldmf candidates become extra node kinds. Keep
  type-0 parser as safe base.

### 5.2 Recommended C milestones

1. Port exact price helpers + 3-byte chain matchfinder; validate prices
   against encoder event sums and decode/refdec on fixtures.
2. Port DP slice parser with tt rows, horizon extension, rep history, auto
   hybrid; target ratio table in §3 (text/exe/mixed improvements ~2–8%,
   no regression structured/random/empty).
3. Add `-fba/-fbb` exact shortcut, short-length relaxation option, model
   tuning knobs; benchmark speed vs original.
4. Integrate special models + detection prices (WP20 hooks) and ldmf; test
   DXT/raw fixtures with oracle decoder.
