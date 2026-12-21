# WP7 — Special data types: encoder detection records, decoder dispatch, and special probability models

Scope: `cls-lolz_x64.exe` (decoder, sha256 `d92f7c60…`) and `lolz_x64.exe` (packer,
`1a70827e…`), v22c4b. All addresses are VAs in the PE image named. Confidence tags:
**[C]** confirmed from code + reproduced stream, **[M]** strongly indicated by code,
**[H]** hypothesis/open.

Scratch/scripts and extracted tables:
`/mnt/IA_LAB/agentes/loly/work/wp7/` (`parse_hdr.py`, `parse_stream.py`,
`exp/*`, `tables/*` and `tables/manifest.json`).

Summary of the main result:

* The **detector output is not stored as a record list in the stream**. The encoder
  converts every detection record `{u32 type, u32 aux, u64 length}` into one coded
  **chunk**; the record is reconstructed from the chunk's rANS-coded header:
  `type` (special alphabet), `output_len` (first value), `payload_len` (second value),
  `aux` (third value, present for types 1..11).
* The 9-byte settings header has **no `-dt*` flags**. It does contain `pc`, `dmX`,
  `dmY`, `gm`, `cm`, `lm`, `rt` and geometry fields that directly select decoder
  model variants. `dtw..dtd` only affect the encoder detector (and thus indirectly
  which chunk types/aux values appear in the payload).
* For each output position, the current chunk type selects a 16-byte context row
  (`0x140005b40`), the current position phase selects an entry in that row, and a
  100-byte table (`0x140005ac0`) maps that entry either to the sentinel `0x63`
  (base LZ/literal model only) or to one of 14 special model states `0..13`.
  States `0..8` are handled by the special-model switch in both main decoders
  (`0x140029700` / `0x140037790`): DXT1/3/5 sub-symbols and raw 8/16/24/32-bit
  pixel symbols. States `9..13` have **no** special handler (the switch only has
  cases `0..8`); they correspond to detection classes 32..36 (`float0..4`), which
  have no segment classifier and appear to be dead/unsupported in v22c4b.

---

## 1. What the encoder emits, and how the decoder reconstructs it

### 1.1 Detection record source

* Detection driver `0x140044d70(ctx)` runs per block in the packer thread
  (`0x140044340`: `FUN_140044d70(puVar10)` when `E+0x208` (`-dt`) is nonzero;
  otherwise it builds one pseudo-record `{type=0x3e, aux=0, length=n}` at
  `0x14004448d..0x1400444b1`). **[C]**
* Records are pushed through callback `0x140042b00(state, type, length, aux)`:
  layout `+0 u32 type, +4 u32 aux, +8 u64 length` (16 bytes) **[C]**. The
  callback is passed as `param_1[2]` by the detector driver; emitted sites are in
  `0x140044d70` at `0x140045xxx` (type branch) and `0x140046xxx`/`0x140047xxx`.
* The driver emits contiguous segments whose `type` is one of:
  * `0` o1 model, `1..4` raw graphic 8/16/24/32 bit, `5..7` DXT1/3/5,
    `12..15` o1 model pos-mod 2/4/8/16, `0x3e` no-detection pseudo type,
    `0x3f` raw-stored fallback chunk.
  * Types `32..36` (display names `float0..4`) are present in the encoder model-name
    table (`0x1400a2000`, pointers to strings at `0x140093f14..`) and in the decoder
    context rows, but there is **no classifier entry** for them: the packer's
    classifier table `0x140093eb8` has only 7 entries (types 1..7), and both
    observed role/first-argument paths index `uVar19-1 < 0xb` only for types
    with classifier entries. They were never observed in packed streams. **[C/M]**
  * Type `8` (`bc5` display name) has an empty decoder row (row 8 of `0x140005b40`
    is all zero) and no classifier entry; it was never produced in controlled
    BC5-like tests (BC5-like data fell back to type 1). Treat type 8 as reserved /
    unimplemented by v22c4b's detector. **[C/M]**

### 1.2 Parameters computed from each record (encoder)

`0x14004ae40(E, records, count, total_bytes)` iterates records in order and selects
the model-context list for the segment:

| record field | encoder use |
|---|---|
| `type` (`*param_2`) | selects row of `0x14008f100` (same data as decoder `0x140005b40`), or the fixed 16-entry list `0x14008f1f0` = `0x0f..0x1e` when `dt==0`; also writes byte `0x14008eef0[type]` into `E+0x61` (chunk mask) and stores byte `0x14008eee0[type]` flag into per-block state (`E+0x?`, used by the chunk framing) **[C]** |
| `length` (`+8`) | number of input bytes of the segment; split into encoder sub-blocks (max 0x8000 / 0x7ffffff0); passed as output byte length |
| `aux` (`+4`) | passed through `0x14004ba50(..., param_5)` to `0x14004a560(..., param_6)` and written into chunk header's third value for types with `0x14008eee0[type] != 0` (types 1..11; in practice 1..8) **[C]** |

`0x14004ba50(E, data, len, type, aux, last)` calls `0x14004c010` (LZ/token coder).
If it fails to beat `len` or the staging buffer is large, it falls back to a raw
chunk (`type=0x3f`) containing the original segment bytes; otherwise it writes a
coded payload plus chunk header. Header writer **`0x14004a560`**:

1. Encodes the "same type as previous chunk?" binary decision with adaptive
   probability pairs at header model `M+0x00` / `M+0x02` (context is `M+0x4a58` =
   previous decision class 0=new/1=same; update shift 5) — a 15-bit rANS binary
   event serialized into the chunk-header rANS stream.
2. If new: encodes a 16-symbol symbol with the adaptive CDF at `M+0x10`
   (17 shorts incl. `C[16]=0x8000`, initialized with template `0x140002940`
   `{0,2048,…,30720}`, target rows `0x1400a3c20` = decoder `0x140002980`) using
   the mapping `0x14008ee60[type]`. If the map yields `0xf` (escape), a second
   16-symbol CDF at `M+0x32` encodes `0x14008eea0[type]` (escape alphabet index
    `0..8`). **Note** `0x14008ee60[0..8]=0..8`, `[12..15]=9..12`,
   `[0x3e]=14`, `[0x3f]=13`; escape is used for types `0x10..0x13` and
   `0x20..0x24` (and values >=0x25 clamp to 0xf). **[C]**
3. Encodes header values with the 3 value-tree models at `M+0x54`, `M+0x1900`,
   `M+0x31ac` (`0x14004a9b0`):
   * tree 0 (`+0x54`): **output byte length** (`record length`/sub-block bytes)
   * tree 1 (`+0x1900`): **compressed payload byte length** (includes 4-byte rANS
     state); for type 0x3f it is the raw copy byte length
   * tree 2 (`+0x31ac`, only for `type < 0x10` and `0x14008eee0[type] != 0`):
     **aux** (width hint; see §4). For type `0x3f` tree 1 is not written and the
     stored value equals tree 0 (`param_2[2]=param_3`). **[C]**
4. Copies `payload_len` bytes from the local payload buffer into the block's data
   concatenation (`E+0x128`, cursor `E+0x4c8`), so the outer container concatenates
   all chunk payloads into each `[u32 L][L bytes]` data record. **[C]**

The `0x14004a560` calls in `0x14004ba50` (lines 134, 175, 220) show the three
cases: flush accumulated coded chunk (`type`, arg4=accumulated payload len,
arg5=accumulated output len, arg6=aux), raw stored chunk (`type=0x3f`, arg4=arg5=
record length, arg6=aux), and final coded chunk from a non-flushed segment.

### 1.3 Decoder reconstruction (`0x14003afc0` + `0x14003b430`)

Decoder state `state` is allocated by `0x14003b8a0` (`0x1498` bytes). Chunk header
model pointer is `state+0xb90` → a `0x4a5c` byte buffer allocated there; it is
reset once per block by `0x14003edb0` (before the chunk loop in worker
`0x140028a40`). **[C]**

Wire format (per block): the compressed side stream **H** starts with a 4-byte
initial 15-bit rANS state (`state+0xb40`), followed by renorm bytes
(`state+0xb48`). `0x14003afc0(state, out4)`:

1. **Type decision** (shared 15-bit binary rANS primitive, probability p,
   total 32768):
   * `p = M[0x4a58]*2; pval = *(u16*)(M + p)`; decode bit:
     `bit=0` if `(r&0x7fff) < pval` else `bit=1`, updating
     `r = (r&0x7fff) + (r>>15)*pval` / `r = r - (r>>15)*pval - pval`, renorm while
     `r < 0x800000`.
   * `bit=0` (different/new type): `pval += (0x8000-pval)>>5`, `M[0x4a58]=0`, then
     decode a 16-symbol adaptive CDF at `M+0x10` (see §1.4) → symbol `s0`.
     if `s0 < 15`: `type = a6a7[s0]` where decoder table `0x14000a6a7`:
     `[0..8]=0..8, [9..12]=12..15, [13]=0x3f, [14]=0x3e`;
     if `s0 == 15`: decode second 16-symbol adaptive CDF at `M+0x32` → `s1`,
     `type = a6b7[s1]` (`0x14000a6b7`:
     `[0..3]=0x10..0x13, [4..8]=0x20..0x24`).
   * `bit=1` (same type): `pval -= pval>>5`, `M[0x4a58]=1`,
     `type = prev_type` stored at `state+0x65` (persists across chunks/blocks;
     initialized 0 at block start).
   * Store `state+0x65 = type`. **[C]**
2. Decode three integer **value trees** (`0x14003b430`) from tree models at
   `M+0x54`, `M+0x1900`, `M+0x31ac`:
   * `f1 = valtree(M+0x54)` → `out[1]` (output length in bytes)
   * if `type == 0x3f`: `f2 = f1`, `f3 = 0` (raw copy length is `f2 = out[2]`;
     the worker copies `out[2]` bytes directly, no main decoder call).
   * else `f2 = valtree(M+0x1900)` → `out[2]` (payload length);
     if `type < 0x10` and `a6c7[type] != 0` (`0x14000a6c7`, true for types 1..11):
     `f3 = valtree(M+0x31ac)` → `out[3]` (aux), else `0`. **[C]**

`valtree(T)` algorithm (`0x14003b430`, mirrored by `0x14004a9b0`):
* First binary decision (`p` at `T+0xc + state*2`, state 2-bit `T+8`,
  update shift 4): `0` → value `0` and `T+0x0a=0`; `1` → continue.
* Class = `T+0x0a` (previous bit-length, 0..31), select 34-byte (`0x22`) CDF
  block at `T + class*0x22`. Decode `n = floor(log2(value))` as a 16-symbol
  adaptive CDF (thresholds at block `+0x2c`, target rows `0x140002980`, shift 5).
  If `n==15`, decode extra symbol `e` from the escape CDF at block `+0x46c`
  (same targets/shift) and set `n = 15 + e` (values up to ~2^31 supported).
* Decode `n` residual bits with binary probabilities at
  `T + 0x8ac + n*0x80 + node*2`, `node` starts 1 and updates
  `node=(bit+2*node)&0x3f`; value starts `v=1`, `v=bit+2*v`. The leading 1 bit is
  implicit, so bit-length = `n+1`. Store `T+0x0a = n+1` (used as next class).
* All probability updates are arithmetic shifts toward the target tables; see
  §1.4. **[C]** (verified by our Python parser on all WP3 samples and all
  controlled streams below; output totals match input sizes exactly).

### 1.4 Adaptive rANS primitives used by header and special models

Two classes occur:

**(a) 15-bit binary rANS** (total 32768, 15-bit low part):
```
p = prob (u16); s = r & 0x7fff;
if (s < p) { r = s + (r>>15)*p; p += (0x8000-p)>>k; bit=0; }
else       { r = r - (r>>15)*p - p; p -= p>>k; bit=1; }
renorm while r < 0x800000: r = (r<<8)|next_byte();
```
`k=5` for chunk-header type decisions and `k=4` for binary decisions inside
value trees/bit trees. Digs: 15-bit probabilities stored as `u16` (initial 0x4000
or 0x8000).

**(b) 16-symbol adaptive CDF rANS** (17 `u16` threshold entries `C[0..16]`,
`C[0]=0`, `C[16]=0x8000` fixed):
```
s = r & 0x7fff;
find smallest i in 1..16 with s < C[i]   // 16 comparisons, bit16 fallback
sym = i-1; lo=C[i-1]; hi=C[i];
r = (s - lo) + (r>>15)*(hi-lo); renorm;
update C[k] += (target[sym][k] - C[k]) >> shift  for k=0..15
```
Targets `0x140002980` (16 rows x 16 shorts) encode "impulse at symbol j":
row j has `C[k] target = 2*k` for `k<=j`, `0x8001+2*(k-1)` for `k>j`,
which saturates CDF to a distribution concentrated at symbol j while keeping
values < 32768 (checked signed-16 comparison behavior). Shift=5 normally,
shift=6/7 in some DXT models. The template CDF is `0x140002940`:
`[0,2048,4096,…,30720]` (`0x8000` implicit at C16). **[C]**

Price/cost lookup table at `0x140005e60` is a full 0x4000-byte table (8192 u16)
used by the cost/estimator functions (index `(C[j]-C[i])>>2`) to compare
predictor models. **[C]** (`tables/dec_price_5e60.bin`).

`0x140003b430`'s 8-symbol relative uses the same CDF math with 8 thresholds
(`0x140002d40`, stride 0x10, shift 7) — see `0x140033060`.

### 1.5 Decoder worker state fields (exact byte offsets)

These correct several Ghidra-index-vs-byte ambiguities in earlier notes:

| state offset | meaning |
|---:|---|
| `+0x58` (24-bit low) | current output position inside current 16 MiB block; top bits block index |
| `+0x60` | u32 model-state slot (0..15), persisted across chunks; indexes `ctx*0x40 + state*4` in model buffer `+0xb50` |
| `+0x64` | current chunk type byte; main decoder clamps it to `min(type,0x24)` (`0x140029700` entry) |
| `+0x65` | previous chunk type byte (context for chunk-header "same type" prediction) |
| `+0x68` | pointer to current context row: `0x140005b40 + min(type,0x24)*0x10` |
| `+0x70` | pointer `0x140005ac0` (100-byte model-state table) |
| `+0x84` | total output bytes produced in block (worker loop counter) |
| `+0xb38` | block compressed payload pointer |
| `+0xb40` | chunk-header rANS value; `+0xb48` chunk-header byte pointer |
| `+0xb50` | model buffer A size `0xe5fe8` (base token/literal contexts) |
| `+0xb58` | literal model buffer (`lm<3`: size `0x1b96c0`) |
| `+0xb60` | literal model buffer B (`lm 1/3`: `0x992200`; `lm 2/4`: `0x3420000`) |
| `+0xb68` | extra buffer when `rt!=0`: size `(c28+0x2000)*2+0x9c4c2` |
| `+0xb70` | **special DXT model buffer** size `0x2a7c00` (states 0..4) |
| `+0xb78` | **raw graphic model buffer** size `0x207800` (states 5..8; sub-bases 0, 0x23a38, 0x71ea0, 0xee738) |
| `+0xb90` | chunk header model buffer `0x4a5c` |
| `+0xb98` | `max(state+0xc39,7)` u32 (used by `0x140035820` match-history helper) |
| `+0xba0..` | code-length/value lookup tables (0x8a0 each; built from `0xa6d7`, `0xa6e7`, `0xa706`; `state+0xc00` is the one used by raw pixel models) |
| `+0xc20` | `dict_code<<24` |
| `+0xc24` | `cm` (header bit30; 1 selects decoder `0x140029700`, 0 selects `0x140037790`) |
| `+0xc25` | header bit29 (internal constant 1) |
| `+0xc28` | `rd_code*0x800+0x800` (default 0x10000; ring length for rt position arrays) |
| `+0xc2c` | `ldmf` flag (header byte8 bit0) |
| `+0xc34` | `rt` (header w1 bits 11..12) — enables rolz recent-position state (below) |
| `+0xc35` | `lm` (0..4) |
| `+0xc36` | `dmX` (0..3) |
| `+0xc37` | `dmY` (0..4) |
| `+0xc38` | `gm` (0..5; X=`gm>>1`, Y=`gm&1`) |
| `+0xc39` | current context mask (from `5a98[type]` if `type<0x25`; initial `(1<<pc)-1`) |
| `+0xc3a` | `8-bm` |
| `+0xc3c`, `+0xc3d`, `+0xc3e`, `+0xc3f` | `8-blo`, `8-blr`, `8-bll`, `8-bc` (literal/context geometry) |
| `+0xc41` | `mtt` (header bit31) |
| `+0xc42` | `mt` (threads) |
| `+0xc44` | `block_code*2MiB+2MiB` |
| `+0xc50` | **`-aux * mult(type)`** (24-bit sign-kept qword): line/row byte stride hint; 0 = disabled |
| `+0xc90`, `+0xc98` | 256 interleaved ring-buffer pointers (each `c28` u32 entries), allocated only when `rt!=0`; per byte-value recent positions |

Model state pointers at `+0xb50..+0xb78` form an array reset at each block by
`0x14003e430`:
`FUN_14003e430(&state[0xb50], &options)` calls resets:
`0x14003c9d0` (model A), inline literal reset, `0x14003db50` (`state+0xb70` DXT
model), `0x14003cee0` (`state+0xb78` raw model). **[C]**.

---

## 2. Chunk type, context rows, masks, and special-model dispatch

### 2.1 Type → context mask (`0x140005a98`, 37 bytes)

After every chunk the worker (`0x140028a40`, pseudocode line ~327) does:
```
if (type < 0x25) state[0xc39] = table_5a98[type];
state+0xb98 = max(state[0xc39], 7);
```
For `type >= 0x25`, `c39` is unchanged (keeps previous chunk's mask or initial
`(1<<pc)-1`). Values:

```
type :  0 1 2 3 4 5 6 7 8  9 10 11 12 13 14 15 16 17 18 19 20..31 32 33 34 35 36
mask :  0 0 1 0 3 7 15 15 15 0 0 0 1 3 7 15 0 1 1 3 0…      3 3 7 3 15
```
(Note WP4/decoder-map's earlier bytes list had an off-by-one at type 1; exact
dump is in `tables/dec_mask_5a98.bin`; types 32..36 = 3,3,7,3,15.) **[C]**

### 2.2 Context row table (`0x140005b40`, 37×16 bytes) and `0x140005ac0`

At the start of each main-decoder call, `state+0x68 = &5b40[min(type,0x24)*16]`.
At each output position with chunk-relative offset `p` (phase = `(pos + (-chunk_start)) & c39`),
`ctx = row[phase]` (a byte in `0..0x48`). Then `mstate = table_5ac0[ctx]`:

* `mstate == 0x63` (99): no special model; second token-type bit is not decoded;
  literal path only (base model context class `ctx` still indexes probabilities).
* `mstate in 0..13`: the main decoder's binary token code can select the special
  model path (see §2.3); the switch dispatches on `mstate` (0..8 implemented).

Nonzero row contents (complete dump in `tables/dec_ctxrows_5b40.bin`):

| chunk type | row entries (phase -> context byte -> 5ac0 state) | meaning |
|---:|---|---|
| 1 (raw8) | phase0 `0x37 -> 5` | 1-byte pixel model every byte |
| 2 (raw16) | phase0 `0x38 -> 6`, phase1 `0x39 -> 99` | 2-byte pixel model on even phase; odd is base literal |
| 3 (raw24) | phase0 only (mask0) `0x3a -> 7` | 3-byte pixel model every 3 bytes |
| 4 (raw32) | phase0 `0x3d -> 8`, phases1..3 `0x3e..0x40 -> 99` | 4-byte pixel model every 4 bytes |
| 5 (dxt1) | ph0 `0x1f -> 2`; ph4 `0x23 -> 3`; ph1-3/5-7 `0x20..22,0x24..26 -> 99` | 4-byte RGB565 endpoints (state2) then 4-byte 2-bit index bytes (state3) |
| 6 (dxt3) | ph0 `0x27 -> 4`; ph8 `0x1f -> 2`; ph12 `0x23 -> 3`; others `0x28..2e,0x20..22,0x24..26 -> 99` | 8-byte explicit 4-bit alpha (state4), 4B color endpoints (state2), 4B color indices (state3) |
| 7 (dxt5) | ph0 `0x2f -> 0`; ph2 `0x31 -> 1`; ph8 `0x1f -> 2`; ph12 `0x23 -> 3`; others 99 | 2B alpha endpoints (state0), 6B alpha index bits (state1), 4B color endpoints (state2), 4B color indices (state3) |
| 8 (bc5) | all zero -> ctx 0 -> `5ac0[0]=0x63` | no special model; type 8 is not produced by v22c4b detector |
| 12..15 | 15 contexts each: `0x01..0x02`, `0x03..0x06`, `0x07..0x0e`, `0x0f..0x1e` -> all `0x63` | o1 model position-mod-2/4/8/16 context classes (masks 1/3/7/15) |
| 32..36 | ph0 `0x41..0x48 -> 9..13`; rest `0x42..0x44 -> 0x63` | float0..4 detector classes; states 9..13 have no decoder handler; never emitted |
| 0x24 (clamped >=0x24, except 0x3e) | ph0 `0x48 -> 13`, phases1..3 `0x42,0x43,0x44 -> 0x63` | fallback row for types >=0x24 (not produced by v22c4b) |
| 0x3e (packer -dt0 pseudo-type) | uses the fixed 16-context row `0x0f` (`0x0f..0x1e`), literal-only (no second outcome bit, like sentinel states) | **WP14 correction**: original decoder clamps to 0x24 and crashes; packer encodes with row 0x0f, so decoder must special-case `typ == 0x3e` to decode `-dt0` streams with `pc >= 3`; see `refdec-notes.md` §1.10 and `fuzz-notes.md` §1 |

Exact `5ac0` non-sentinel entries:
`[0x1f]=2,[0x23]=3,[0x27]=4,[0x2f]=0,[0x31]=1,[0x37]=5,[0x38]=6,[0x3a]=7,
[0x3d]=8,[0x41]=9,[0x45]=10,[0x46]=11,[0x47]=12,[0x48]=13`; all other 0..99
are `0x63`. Note indices 0x49..0x63 also map to 0 in the dump (but no row uses
them); treat as sentinel-safe. **[C]**

### 2.3 Main decoder token decision and switch

In both main decoders `0x140029700` (`cm=1`) and `0x140037790` (`cm=0`), each
token starts at label `0x140029e04`/`0x140037e75`:

```
ctx   = state+0x68[(pos - chunk_start) & state+0xc39]     // context byte 0..0x48
mstate= table_5ac0[ctx]
slot  = state+0xb50 + ctx*0x40 + state+0x60*4             // 2 probs at slot+0,+2
bit0  = rans_bin15(slot+0)
if bit0 == 1: token = MATCH/COPY branch (cVar34=1)
else:
  if mstate < 99:
     bit1 = rans_bin15(slot+2)
     if bit1 == 1: token = SPECIAL_MODEL branch (cVar34=2)
     else token = LITERAL branch (cVar34=0)
  else:
     token = LITERAL branch
```
After each token, `state+0x60` (slot index) is updated:
* literal: `state+0x60 = table_a260[old]` (64-byte table; observed states stay
  <=14); special: `= table_a2a0[old]` (16 bytes all 0x0f); match: `= table_a2b0[old]`
  (16 bytes all 0x0d). Tables dumped in `tables/dec_chunk_header_tables_a260_anext.bin`.

**Special-model branch switch** (both decoders verified by raw disassembly):
```
if (mstate > 8) goto loop_bottom_without_output;   // default 0x14002a620 / 0x1400385a7
switch (mstate) {
 case 0: out = FUN_1400351c0(...); advance 2 bytes;  // DXT5 alpha endpoints
 case 1: out = FUN_140033770(...); advance 6 bytes;  // DXT5 alpha indices
 case 2: out = FUN_140033130(...); advance 4 bytes;  // DXT1/3/5 color endpoints
 case 3: out = FUN_140031740(...); advance 4 bytes;  // DXT1/3/5 color index bytes
 case 4: FUN_14002bde0(...);       advance 8 bytes;  // DXT3 explicit alpha
 case 5: out = FUN_140030f10(...); advance 1 byte;   // raw 8-bit
 case 6: out = FUN_140030410(...); advance 2 bytes;  // raw 16-bit
 case 7: out = FUN_14002f940(...); advance 3 bytes;  // raw 24-bit
 case 8: out = FUN_14002ed20(...); advance 4 bytes;  // raw 32-bit
}
```
Advance widths match the context rows above, so phases stay aligned for the next
block/pixel. The default target (`0x14002a620`) does not consume input or output
and loops back with only probability state changed; in valid v22c4b streams the
encoder never emits `bit1=1` for mstate 9..13 (packer `0x140054040` switch has the
same cases 0..8 only). **[C from disasm, M for validity]**

For case 0/1/2/3/4 and 5..8, the returned symbol is written at the output ring and
(if `state+0xc34` = `rt` != 0) the per-position category ring arrays `+0xc90` are
updated per emitted byte with `state+0x88[byte]` counters and wrap at `state+0xc28`;
states with `state+0xc34==0` (default `rt=0`) skip this tracking. **[C]**

---

## 3. Special model families in detail

### 3.1 Common model geometry and tables

All DXT and raw special models live in two large VirtualAlloc buffers and are
reset per block:

* **DXT buffer** `state+0xb70`, size `0x2a7c00`, reset by `0x14003db50`.
  Sub-regions (derived from reset and routine offsets):
  * `0x000000..~0x0b8c00`: DXT color-endpoint predictor models (table A, 3 records)
  * `0x0a6800..~0x0b8c00`: DXT color-index models (`0x1400319f0`/`0x140033060`,
    context grid step `0x2480`, thresholds at `+0x1000`, 8-symbol targets `0x140002d40`)
  * `0x0b8c00..~0x1f0f80`: DXT alpha-endpoint predictor models (table B, 4 records)
  * `0x1f0f80..~0x285c00`: DXT5 alpha-index models (`0x140033990`; fixed base
    `0x1f0f80 + sel*0x12990`, CDFs at `+0x12000`, targets `0x1400011a0`)
  * `0x285c00..0x2a7c00`: DXT3 explicit-alpha models (`0x14002bde0`; 16-symbol
    CDFs at `+0x285c00 + c*0x2200 + b*0x220 + a*0x22`, targets `0x140001f00`)
* **Raw graphic buffer** `state+0xb78`, size `0x207800`, reset by `0x14003cee0`.
  Main decoder passes sub-bases to states 5..8:
  state5 raw8 = `+0x0`; state6 raw16 = `+0x23a38`; state7 raw24 = `+0x71ea0`;
  state8 raw32 = `+0xee738`. Within each sub-buffer the model arrays use
  3-dimensional context grids with strides:
  `offset = base + idxA*0x2200 + idxB*0x220 + idxC*0x22 + fixed`
  (`idxA/idxB/idxC` are quantized context features 0..15; some functions use
  multiplicative variants with 0x80/0x10/0x400 for the DXT-track functions).
  `0x14003cee0` initializes these arrays from templates `0x140001a60/1a70`,
  `0x140001bc0/1bd0`, `0x14000a4b0/a4b8`; target rows for residual CDF updates
  are `0x140001c00/1c10`.

**Adaptive CDF grids / target tables** (all in `tables/dec_model_tables_10e0_3000.bin`):

| address | shape | used by |
|---|---|---|
| `0x1400010e0` | stride 0x10 (8 shorts?) rows; 12 rows before next table | table-A rec0 cost/dec 0x140017090/17410/179b0 |
| `0x1400011a0` | stride 0x10 rows | table-A rec0..2, DXT5 alpha indices `0x140033990` |
| `0x140001260` (and aliases 1270/1280/1290) | stride 0x20 (16 shorts) | table-A rec1/rec2 (`0x140017ea0/18450/18b90`, `0x1400191c0/19770/19cf0`) |
| `0x140001aa0`, `0x140001ab0` | stride 0x20 | table-B rec0 (`0x14001a190/1adb0/1b200`) |
| `0x140001c00`, `0x140001c10` | stride 0x20 | table-B rec1..3 and all raw-model functions |
| `0x140001f00`, `0x140001f10` | stride 0x20 | DXT3 alpha `0x14002bde0`; generic 16-ary helpers `0x1400364c0/36730` |
| `0x140002980`, `0x140002990` | stride 0x20 | shared 16-symbol CDF targets: chunk header, value trees, helpers `0x140036b00/371d0/3a540/3ab00` |
| `0x140002d40` | 8-symbol thresholds/targets stride0x10 | DXT color-index decoder `0x140033060` |

Probability/state updates are **not** separate: the 16-symbol CDF decode functions
update their `C[0..15]` in place with signed `(target[k]-C[k])>>shift` (shift 5
for header/raw residual CDFs; shift 6 for DXT3 alpha; shift 7 for color-index
8-symbol/`0x140033060` and some table-A/B CDF updates), and binary tree bits
update their `u16` probabilities toward 0/0x8000 with shift 4. Predictor weights
(e.g. 16-short vectors at model+8/+0x18 in raw models) update with shift 7 by
XOR/compare against actual bits (`_DAT_14000a400` masks). **[C]**

### 3.2 State 2 — DXT color endpoints (4 bytes, `0x140033130`)

Called with `param_7 = state+0xc36 = dmX` (0..3) and 15-bit selector state
`ushort* param_8 = &local_128` (persisted in main decoder local `local_128`,
initialized `*(state+0xb50+0xe5fe0)`).

Context assembly (`0x140031740` analog in `0x140033130`):
1. Read 16 bytes before the current position (`pos-16..pos-1`) from the ring
   (when `pos<16`, mixed from previous block pointer via `param5`/`param6`).
2. If `state+0xc50 != 0` (line stride set from aux), also read 8 bytes at
   `pos + state+0xc50` (same column one row above).
3. Convert prior 4 bytes into two 16-bit color/pair values; expand via
   `RGB565->24bit` (`(v&0xf800)*0x20 + (v&0x07e0)*8 + (v&0x1f)`), compute
   candidates: from (c0,c1), the other pair, and if row-above present interpolate
   with `0x56/0x100` weights (2/3 rule) and rank-order via `FUN_140032fe0` /
   `FUN_140032f90`; `FUN_140032f20` chooses nearest of 4 candidates.
4. Model selection (table A `0x140002d80`, 3 records `{cost,decA,decB}`):
   * `dmX` 0..2: direct call `decB` slot `+0x28` of record `dmX`.
     (`rec0=0x1400179b0`, `rec1=0x140018b90`, `rec2=0x140019cf0`.)
   * `dmX == 3`: adaptive selector. `sel = (*param8)>>13` (0..2),
     `weight = (*param8)&0x1fff`; call `decA` slot `+0x20` record sel
     (`0x140017410/18450/19770`); call cost functions
     (`0x140017090/17ea0/191c0`) for the records to compare estimated price;
     if a different record has lower cost, update `sel`/`weight` with
     `weight += (bestCost - selectedCost)>>1`, clamp to 0x1fff, and if weight >
     0xdab switch selection; store `*param8 = weight | (sel<<13)`.
     (The exact threshold 0xda b / scaling are in `0x140033130` lines ~345-380
     and matched in state 0.)
5. Result: 4-byte value (two 16-bit RGB565/pair values, inverse-expanded back).

The table-A routines' model-content:
* `0x140017090` (cost rec0) updates/decodes CDFs at model offsets `0x1c00` and
  `0x11700` using context offsets built from previous bytes and row-above; uses
  targets `0x1400010e0/11a0` and price table `0x140005e60`.
* `0x140017410`/`0x1400179b0` (decA/decB rec0) are the 4-arg rANS decode versions
  using the same offsets (`0x1c00`, `0x11700`, per-context grid `0x3700` etc).
* Records 1 and 2 (`0x140017ea0...` and `0x1400191c0...`) use wider model areas
  `0x13200..0x38380` and `0x59340..0x85840` and targets `0x1400011a0`,
  `0x140001260..1290`, with extra output offsets `0x1080` predicate flags.
  All three are structurally identical adaptive color predictors with different
  context quantizers/initial priors; `dmX` chooses which is used. **[C structure,
  M exact formula transcription]**

### 3.3 State 0 — DXT5 alpha endpoints (2 bytes, `0x1400351c0` → `0x1400353a0`)

* Signature through main: `FUN_1400351c0(state, &rans, &inptr, pos, block_end,
  block_base, ?, dmY=state+0xc37, &local_128+2)`.
* Reads 16 bytes before pos plus (if `c50 != 0`) 8 bytes at `pos + c50`
  (with ring-wrap handling), packs a 16-byte context struct
  (bytes at -16,-15, ints at -14/-11, etc.).
* `FUN_1400353a0` computes candidate 16-bit pairs from the two prior pairs using
  SIMD coefficient tables `0x14000a444..0x14000a494` (different branch when
  `c50==0`), ranks/orders candidates, then:
  * `dmY` 0..3: direct call `decB` of table B record `dmY`:
    `rec0=0x14001b200`, `rec1=0x14001c010`, `rec2=0x14001d040`,
    `rec3=0x14001de70`.
  * `dmY == 4`: adaptive selector over 4 records: `sel = (*state9)>>13` (0..3),
    `weight = (*state9)&0x1fff`; call `decA`
    (`0x14001adb0/1b940/1c980/1d910`) of selected record, then cost functions
    (`0x14001a190/1b5f0/1c600/1d630`) of records (skipping some conditions in
    code) to compare and update selector/weight with the same `>>1`, clamp 0x1fff,
    threshold 0xda b heuristic; write `*state9 = weight | (sel<<13)`.
* Table B record model regions are disjoint in `state+0xb70`: rec0 `0xb8c00..`,
  rec1 `0xbde20..`, rec2 `0x12a440..`, rec3 `0x160780..`; each record updates
  16-short CDFs with targets `0x140001aa0/1aa8` (rec0) or `0x140001c00/1c10`
  (rec1..3), shift 5-ish; the cost functions use 0x140005e60 price table.
* Return value is packed as `low16 + high16<<16` (two alpha endpoint bytes in
  the actual stream order). **[C structure, M math details]**

### 3.4 State 1 — DXT5 alpha index bits (6 bytes, `0x140033770` → `0x140033990`)

* `0x140033770` builds 18-byte history context (bytes at -18..-1 and row-above
  bytes at pos+c50-2.. via c50), calls `0x140033990(base=state+0xb70,
  0,&rans,&inptr,&context18)`.
* `0x140033990` (5.6 KB; heavy SIMD) decodes 12 nibbles (6 bytes) of the DXT5
  6-byte alpha index block. Helper functions:
  * `0x140035030(a,b,out[8])` / `0x140034f80(a,b,out[8])`: produce 8 candidate
    bytes (endpoint pair/interpolation tables) from 16-bit neighbor pairs, like
    the color endpoint helpers but for 4-bit alpha values.
  * `0x1400350f0`: final cell/nibble extractor.
  * CDF contexts use grid offsets `0x1f0f80 + sel*0x12990 + 0x12000 + ...`,
    target table `0x1400011a0`, and a 16-symbol rANS CDF; selector state in
    `*param5` (15-bit weight + selector) is updated via cost comparisons.
* Output return packs 6 bytes (`local_34 + local_30<<24`? in pseudocode return
  low/high parts; main writes 6 bytes and advances 6). **[C structure]**

### 3.5 State 3 — DXT color index bytes (4 bytes, `0x140031740` → `0x1400319f0`)

* `0x140031740` gathers 16 neighbor bytes: bytes pos-16..pos-1 (with ring wrap)
  plus 8 bytes at `pos+c50` if `c50!=0` (row above), then calls
  `0x1400319f0(*(state+0xb70), 0, &rans, &inptr, &history16)`.
* `0x1400319f0` (5.4 KB, SIMD-heavy) decodes a 4-byte DXT color-index word:
  * Uses helpers `0x140032fe0` / `0x140032f90` to derive RGB565 channel candidates
    (c0,c1,(2c0+c1)*0x56>>8,(c0+2c1)*0x56>>8; `0x56` = 86) from previous endpoint
    pairs; `0x140032f20` picks nearest of 4 candidates to a target byte.
  * Per-byte/per-bit context selects adaptive probability from model at
    `state+0xb70` grid (offsets `+0xa6800 + sel*0x2480`, thresholds at `+0x1000`,
    targets for 8-symbol choices `0x140002d40` used in `0x140033060`).
  * `0x140033060(rANS, inptr, thresholds8)` decodes an 8-symbol adaptive rANS
    selector with shift-7 target updates from `0x140002d40`; it updates the
    running selector state (`param_5+2`) and returns an index used to choose
    among candidate blends/bit patterns.
* Result 4 bytes (color index bytes for a DXT block). **[C call graph/helpers,
  M exact blending]**

### 3.6 State 4 — DXT3 explicit alpha (8 bytes, `0x14002bde0`)

* Called with `param_5 = local_1b8` (16-byte neighbor context built in main
  decoder from bytes pos-16 etc plus row-above at `pos+c50`).
* Decodes 16 4-bit alpha nibbles packed into 8 bytes. Context features are three
  4-bit values (`(a>>c)&0xf`, `>>0x1c`, `>>0x10&0xf`, `>>0x14&0xf` etc) selected
  from the 16-byte history; model address:
  `base(state+0xb70) + 0x285c00 + featA*0x2200 + featB*0x220 + featC*0x22`.
* Each nibble is decoded by a 16-symbol adaptive CDF with thresholds 16 shorts and
  target rows `0x140001f00`/`1f10`, adaptation shift 6; inline SIMD decode for
  most nibbles and `0x14002d070` (15-bit 16-symbol rANS decoder/updater with
  16 thresholds) for the remaining 3 calls at the end. **[C structure]**

### 3.7 States 5..8 — raw graphics 8/16/24/32-bit (`0x140030f10/30410/2f940/2ed20`)

Called from main decoder switch cases 5..8 with
`(state, model_base=*(state+0xb78)+offset, &rans, &inptr, block_idx, pos,
block_end_ptr, block_base_ptr, &selector_state)`; offsets:
state5 `+0`, state6 `+0x23a38`, state7 `+0x71ea0`, state8 `+0xee738`.

Common algorithm (exact pseudocode for 1-byte case `0x140030f10`):
```
X = state[0xc38] >> 1; Y = state[0xc38] & 1;        // gm XY
if (Y) {  // catch-up: update model for positions skipped since last processed
  for p in last_pos+1 .. pos-1:
     if X < 2: call record[X].cost(history_struct for byte at p)
     else:     adaptive compare/update using selector state
  last_pos = pos
}
// decode current pixel at pos using model sub-base matching pixel width
if (X < 2):
   call record[X].decB(history_struct, 0, rans, inptr)   // direct model
else: // X==2 adaptive model selection between record0 and record1
   sel = (*selector_state)>>13; weight=(*selector_state)&0x1fff;
   call record[sel].decA(...); call cost fns / compare estimated prices;
   update sel/weight (threshold 7999, weight>>3) and write selector_state
```
Each byte/pixel decode internally:
* Builds a prediction from previous bytes in the current row and previous row
  (offsets `pos + c50` and `pos + 2*c50`; code explicitly multiplies
  `state+0xc50` by 2 for the row-above pointer in these token decoders).
* Prediction weights are two 16-short vectors at model base `+8` and `+0x18`;
  they are updated with shift 7 against actual decoded bits.
* Computes three quantized context features (0..15) and indexes a 16-symbol
  adaptive CDF at
  `base + featA*0x2200 + featB*0x220 + featC*0x22` (thresholds at `+0x30`..),
  target rows `0x140001c00/1c10`, adaptation shift 7; lookup table at
  `state+0xc00` (built from `0x14000a706`) maps decoded symbol to residual
  magnitude and number of extra mantissa bits; extra bits come from the rANS
  stream, sign bit from model; output byte = clipped prediction + residual.
* Records and function triples (table `0x140002b80`, base; record stride 0x30):

| raw width | record 0 | record 1 |
|---|---|---|
| 8-bit (state5) | `1e340` cost, `1e620` decA, `1e920` decB | `1ed10`, `1f0b0`, `1f5a0` |
| 16-bit (state6) | `1fa20`, `20050`, `205e0` | `20da0`, `21b40`, `220b0` |
| 24-bit (state7) | `22590`, `22ed0`, `23670` | `24210`, `24520`, `24a60` |
| 32-bit (state8) | `24f30`, `25b00`, `26620` | `274a0`, `27870`, `27e60` |

`gm` bits therefore mean: `X=gm>>1` (0/1 = fixed model record 0/1; 2 = adaptive
selection between records 0 and 1), `Y=gm&1` (1 = catch-up/update model over
skipped positions before decoding; 0 = skip). Default `gm=00` uses record0 direct
without catch-up. **[C structure, M exact predictor math]**

### 3.8 Helper functions assigned

| VA | role | confidence |
|---|---|---|
| `0x140031740` | gather 16-byte neighbor context + ring row-above (`c50`), call `0x1400319f0`; state 3 DXT color indices | C |
| `0x1400319f0` | DXT color-index 4-byte predictor/adaptive decoder; model grid `0xa6800+...`, uses helpers below | C |
| `0x140032f20` | nearest of 4 candidate bytes (L1 absolute distance) for DXT color blend | C |
| `0x140032f90` | produce 4 interpolated candidate channel values from two 16-bit colors (`(2a+b)*0x56>>8` etc) | C |
| `0x140032fe0` | same candidate generation plus ranking/order codes; returns abs(c0-c1) | C |
| `0x140033060` | 8-symbol 15-bit adaptive rANS selector (thresholds 8 shorts, target `0x140002d40`, shift 7); updates selector state | C |
| `0x140033130` | state2 DXT color endpoints 4-byte predictor; table A dispatch on `dmX` | C |
| `0x140033770/33990` | state1 DXT5 alpha indices 6-byte predictor; helpers `0x140034f80`, `0x140035030`, `0x1400350f0`; model region `0x1f0f80` | C/M |
| `0x1400351c0/353a0` | state0 DXT5 alpha endpoints (2 bytes); table B dispatch on `dmY` | C |
| `0x14002bde0` | state4 DXT3 explicit alpha (8 bytes / 16 nibbles); uses `0x14002d070` | C |
| `0x140030f10/30410/2f940/2ed20` | states5..8 raw 1/2/3/4-byte pixel decoders; table `0x140002b80` | C |
| `0x1400364c0/36730` | generic 15-bit binary/16-ary CDF helpers (targets `0x140001f00`/`2980`), used by match handler and DXT5 alpha indices | C |
| `0x140036b00/371d0` | generic adaptive **value** decoders (16-symbol CDF + bit tree, targets `2980`, `1c00`, `1f00`), used by `0x140035820` match/copy decode (`cm=1` path) | C role, M semantic field (WP6 overlap) |
| `0x14003a540/3ab00` | alternate versions of the same value decoders used by `0x140039ae0` (`cm=0` path) | C role |
| `0x140035820` / `0x140039ae0` | match/copy branch helpers (decode match length/offset/rep state and copy bytes; also field `state+0xc34` rt tracking); WP6 core overlap | C caller / M internals |
| `0x14003c9d0/3db50/3cee0` | per-block model-buffer resets (model A/literal; DXT `+0xb70`; raw `+0xb78`) | C |
| `0x14003e430` | reset dispatcher called at each block start by worker | C |
| `0x14003afc0/3b430` | chunk header type/1-3 value decoder and shared adaptive value tree | C |
| `0x14004a560/4a9b0` (packer) | chunk header encoder and value-tree encoder (exact inverse of `0x14003afc0/3b430`) | C |
| `0x14004ae40/4ba50/4c010` (packer) | record list → segment coder wiring, LZ encode, chunk framing | C |

---

## 4. Width detection (`dtw`) and the transmitted width hint (`aux`)

* The detector's per-segment classifiers (`0x140003500`, `0x140006830`,
  `0x140009d00`, `0x14000d1c0`, `0x1400106b0`, `0x1400110d0`, `0x140011b00`,
  table `0x140093eb8`; one per type 1..7) search candidate row strides and store
  the best stride into the record `aux` field (`entry+8`). The classifier search
  is gated by `dtw` (driver flag `ctx+0x20` at `0x140046f8a`, `0x1400473d9`,
  `0x1400475da`, `0x140047abc`). In our packs:
  * `-dtw0` left chunk types intact but forced `f3=0` (e.g. DXT1 stream type 5
    with aux 0 instead of 256; raw8 stream aux 0 instead of 64/32).
  * So **width selection is purely an encoder detector decision**; the decoder
    does not estimate width from statistics. It receives `aux` in the chunk
    header's third value (for types where `0x14000a6c7[type] != 0`) and computes
    `state+0xc50 = -aux * mult(type)` in the worker:
    `mult(type) = type` for types 1..4; `{2,4,4}` for types 5..7
    (`0x14000a510`); `1` for type 8 and others.
* Semantics of `aux` verified against controlled image widths:
  * raw8 (type1): aux = width in bytes (row8 width64 -> aux64);
  * raw16/raw24/raw32: aux = width in pixels when detected; often 0 when the
    classifier finds no beneficial stride (our smooth raw16/24/32 samples had
    aux=0 while raw8 width64 had aux=64);
  * DXT1 (type5, block 8 bytes, mult2): aux = row_bytes/2 = 4*width_blocks
    (64-block-wide DXT1 -> aux 256, c50=-512 bytes);
  * DXT3/5 (types6/7, block 16 bytes, mult4): aux = row_bytes/4 =
    4*width_blocks (32-block-wide DXT5 -> aux128, c50=-512).
  * `state+0xc50 = -row_bytes`; DXT predictors read `pos + c50` (previous row);
    raw pixel decoders read `pos + 2*c50` and `pos + c50` for row-above contexts.
    If aux=0, row-based context terms are skipped (`c50==0` branches). **[C]**
* Detector width/type interaction observed: asking for an 8-bit pattern with
  width 128 produced chunk type 2 (2-byte model) with aux=64
  (`c50=-128`), i.e. the detector may choose a wider pixel model that fits the
  data better than the nominal bit depth; type numbers mean *model chosen*, not
  ground truth. The decoder just follows the transmitted type/aux. **[C/M]**
* `dtp` ("probs propagate") and `dtb` ("brute detect") are additional detector
  scoring/fallback knobs; our sweeps on raw8/16/24/32, DXT1, float, text and
  random showed no change in chunk type or aux (they only affect borderline
  detector decisions). `dta` and `dtf` are undocumented (`-dta` default0, `-dtf`
  default0) and gate subsets of the 16 raw-graphic worker result channels
  (`ctx+0x24/.25`, result flags at `+0x1119..+0x1579`) and the 4 extra workers
  (`ctx+0x26`, table `0x1400a2d00`); no observable effect on our tested samples;
  likely extra heuristic detectors (names unknown). **[C flags/workers, H exact
  algorithm]**
* `dtm` ("raw graphic mm detect") gates selection of raw graphics chunk types
  1..4: `-dtm0` turned our raw16 → type12, raw32 → type13, raw8/raw24 → type0
  (pure o1 models); `dtd` gates DXT types5..7 (`-dtd0` turned DXT1 into type14);
  `dto` gates o1 position-context types12..15 (`-dto0` turned text type14 into
  type0); `-dt0` disables detection entirely and emits one pseudo-record
  `type=0x3e` per block with `f1=block_len`, `f2=compressed_len`, `f3=0`. **[C
  empirical + code]**

### 4.1 Header-visible parameters that affect decoding

From `0x14003b8a0` and header parser (`0x140013da0`), exact 9-byte field map
(confirmed in WP4/PROJECT):

| header bits | name | decoder effect |
|---|---|---|
| 0..3 / 4..7 / 8..11 / 12..15 / 16..19 | `bm,bc,bll,blr,blo` | context geometry shifts `+0xc3a, c3f, c3e, c3d, c3c`; used by base/literal model (WP6) |
| 20..22 | `pc` | initial `state+0xc39 = (1<<pc)-1`; overwritten by first chunk type<0x25's mask; matters for `-dt0` type0x3e (clamped row 0x24) and malformed/high types |
| 23..25 | `dmY` | state `+0xc37`; DXT5 alpha endpoint model selector (0..3 direct record, 4 adaptive over 4) |
| 26..28 | `dmX` | state `+0xc36`; DXT color endpoint model selector (0..2 direct, 3 adaptive over 3) |
| 29 | internal 1 | state `+0xc25` (constant) |
| 30 | `cm` | state `+0xc24`; selects decoder variant `0x140029700` (1) / `0x140037790` (0); both implement same special switch, differ in context-mix/match helper wrappers and some state tables |
| 31 | `mtt` | block mode |
| 32..36 | `rd` | `state+0xc28 = rd*0x800+0x800` (ring size for rt arrays) |
| 40..42 | `lm` | literal model variant/buffer sizes (`+0xc35`) (WP6) |
| 43..44 | `rt` | `+0xc34`; nonzero enables rolz recent-position rings (c90/c98 allocated, 256×c28 u32) and match-handler case 0xb lookup; in practice `-rt1` packs mostly same payload (undefined encoder rolz) but decoder accepts it |
| 45..47 | `dict_code` | dictionary size `dict<<24` (`+0xc20`) |
| 52..55 | `mt-1` | thread count |
| 56..58 | block code | block size (2MiB units, `+0xc44`) |
| 64 | ldmf | ldmf blob/side channel presence |
| 65..67 | `gm` | `+0xc38`: X=gm>>1 model mode/selector, Y=gm&1 catch-up flag for raw pixel models (states5..8) |

No header field exists for `dtw,dtp,dtb,dto,dta,dtm,dtf,dtd` or for detection
type/aux; those travel only as chunk headers inside the payload. **[C]**

---

## 5. C-ready pseudocode (special dispatch + models)

```c
/* ---- shared adaptive primitives (exact for this decoder) ---- */
static inline uint32_t renorm15(uint32_t r, const uint8_t **in) {
    while (r < 0x800000) r = (r << 8) | *(*in)++;
    return r;
}
/* binary: prob in 15-bit, total 32768 */
static uint8_t rbin15(uint16_t *p, uint32_t *r, const uint8_t **in, int shift) {
    uint32_t s = *r & 0x7fff, pr = *p, bit;
    if (s < pr) { *r = s + (*r >> 15) * pr; *p = pr + ((0x8000 - pr) >> shift); bit = 0; }
    else        { *r = *r - (*r >> 15) * pr - pr; *p = pr - (pr >> shift); bit = 1; }
    *r = renorm15(*r, in);
    return bit;
}
/* 16-symbol CDF: C[0..16] with C[0]=0, C[16]=0x8000; target rows 16xuint16 */
static uint8_t rsym16(uint16_t C[17], const uint16_t target[16], uint32_t *r,
                      const uint8_t **in, int shift) {
    uint32_t s = *r & 0x7fff; int i = 1;
    while (i <= 16 && s >= C[i]) i++;
    if (i > 16) i = 16;
    uint32_t lo = C[i-1], hi = C[i];
    *r = (s - lo) + (*r >> 15) * (hi - lo);
    *r = renorm15(*r, in);
    for (int k = 0; k < 16; k++)
        C[k] = (uint16_t)(C[k] + ((int16_t)target[i-1][k] - (int16_t)C[k]) >> shift);
    return (uint8_t)(i - 1);
}

/* ---- chunk header value tree (0x14003b430 / inverse 0x14004a9b0) ---- */
struct valtree { uint8_t state2; uint8_t pad; uint8_t class; uint8_t pad2;
                 uint16_t p4[4]; /* +0x0c */ /* +0x2c: CDF[32] class x 17 shorts */
                 /* +0x46c: escape CDF 32 x 17; +0x8ac: bit probs 16*0x80 bytes */ };
uint32_t valtree_decode(uint8_t *T, uint32_t *r, const uint8_t **in) {
    uint8_t bit = (uint8_t)rbin15((uint16_t *)(T + 0xc + T[8]*2), r, in, 4);
    T[8] = (uint8_t)((bit + T[8]*2) & 3);
    if (!bit) { T[0xa] = 0; return 0; }
    uint8_t cls = T[0xa], *blk = T + 0x22 * cls;
    uint8_t n = rsym16((uint16_t *)(blk + 0x2c), target_2980, r, in, 5);
    if (n == 15) n = (uint8_t)(15 + rsym16((uint16_t *)(blk + 0x46c),
                                          target_2980, r, in, 5));
    uint32_t v = 1; uint32_t node = 1;
    uint8_t *pb = T + 0x8ac + 0x80u * n;
    for (int k = 0; k < n; k++) {
        uint8_t b = rbin15((uint16_t *)(pb + node*2), r, in, 4);
        node = (node*2 + b) & 0x3f; v = v*2 + b;
    }
    T[0xa] = (uint8_t)(n + 1);
    return v;
}
/* type decode one chunk: returns {type,f1,f2,f3} */
struct chunkhdr { uint32_t type, f1, f2, f3; };
struct chunkhdr read_chunk_header(uint8_t *M, uint8_t *prev_type,
                                  uint32_t *r, const uint8_t **in) {
    uint32_t c = *(uint32_t*)(M + 0x4a58);
    uint8_t same = (uint8_t)rbin15((uint16_t *)(M + c*2), r, in, 5);
    uint8_t type;
    if (same) { *(uint32_t*)(M+0x4a58)=1; type = *prev_type; }
    else {
        *(uint32_t*)(M+0x4a58)=0;
        uint8_t s = rsym16((uint16_t *)(M + 0x10), target_2980, r, in, 5);
        if (s < 15) type = A6A7[s];
        else type = A6B7[rsym16((uint16_t *)(M + 0x32), target_2980, r, in, 5)];
    }
    *prev_type = type;
    struct chunkhdr h = { .type=type };
    h.f1 = valtree_decode(M + 0x54, r, in);
    if (type == 0x3f) { h.f2 = h.f1; h.f3 = 0; }
    else {
        h.f2 = valtree_decode(M + 0x1900, r, in);
        h.f3 = (type < 0x10 && A6C7[type]) ?
               valtree_decode(M + 0x31ac, r, in) : 0;
    }
    return h;
}

/* ---- main decoder per-token dispatch ---- */
static void decode_token_decoder(State *st, uint32_t pos) {
    uint8_t phase = (uint8_t)((pos - st->chunk_start) & st->c39);
    uint8_t ctx   = ctxrow[phase];               /* row = 5b40 + min(type,0x24)*16 */
    uint8_t ms    = state5ac0[ctx];              /* 0..13 or 0x63 */
    uint16_t *slot = st->base_probs + ctx*0x40 + st->slot*4;
    if (rbin15(slot+0, &rans, &in, 5)) { match_branch(st); st->slot = a2b0[st->slot]; return; }
    int special = (ms < 99) ? rbin15(slot+2, &rans, &in, 5) : 0;
    if (!special) { literal_branch(st); st->slot = a260[st->slot]; return; }
    switch (ms) {
      case 0: write2(st, dxt_alpha_endpoints(st, pos)); pos += 2; break;
      case 1: write6(st, dxt_alpha_indices(st, pos));   pos += 6; break;
      case 2: write4(st, dxt_color_endpoints(st, pos)); pos += 4; break;
      case 3: write4(st, dxt_color_indices(st, pos));   pos += 4; break;
      case 4: write8(st, dxt3_alpha(st, pos));          pos += 8; break;
      case 5: write1(st, raw_decode(st, pos, 1));       pos += 1; break;
      case 6: write2(st, raw_decode(st, pos, 2));       pos += 2; break;
      case 7: write3(st, raw_decode(st, pos, 3));       pos += 3; break;
      case 8: write4(st, raw_decode(st, pos, 4));       pos += 4; break;
      default: break; /* 9..13: no handler, no progress */
    }
    st->slot = a2a0[st->slot]; /* 0x0f */
}

/* ---- raw pixel model selector, gm = state[0xc38] ---- */
static uint32_t raw_decode(State *st, uint32_t pos, int width) {
    int X = st->gm >> 1, Y = st->gm & 1;
    ModelBase *base = st->raw_models + raw_offsets[width-1];
    if (Y) catch_up_costs(st, base, pos, width, X); /* 1-arg cost fns per byte */
    if (X < 2) return rec_decode_direct(st, base, X, width, pos);
    else       return rec_decode_adaptive(st, base, width, pos); /* compare rec0/1 */
}
/* Each rec has {cost(1arg), decA(4arg), decB(4arg)} at model-buffer pointers
   from table 2b80 (raw), 2d80 (DXT color), 2e20 (DXT alpha).  The 4-arg
   functions take (struct,0,&rans,&inptr); the 1-arg cost functions update the
   same model arrays from the actual history byte and return an estimated price
   via table 0x140005e60. */
```

The four 1-arg cost functions / 4-arg decode functions for each model record
share the same model layout formulas shown above; the full SIMD expressions are
mechanical translations of `0x140017090..0x140027e60` and can be generated from
the extracted target tables and constants in `tables/dec_simdconst_a3c0.bin`.

---

## 6. Empirical verification

Python reimplementation of `0x14003afc0`/`0x14003b430` + model reset
(`/mnt/IA_LAB/agentes/loly/work/wp7/parse_stream.py`) was checked against WP3
samples and controlled packs.

* `z1_default.lolz`: chunk 0 `type=0x3f f1=1 f2=1` (raw 1 byte) — total 1. **[match]**
* `z64_default.lolz`: chunk 0 `type=0x0 f1=64 f2=6` (o1 model, 64 bytes) — total
  64. **[match]**
* `mixed64k_ldmf0.lolz` (35851 bytes): chunks
  `type0 f1=32768 f2=15527`, `type0x3f f1=1025 f2=1025`,
  `type3 f1=2058 f2=122 f3=0` — total exactly 35851, matching the input's
  zeros/text/random/incrementing sections. **[match]**
* Controlled inputs packed via `tools/oracle/oracle.sh pack ... -mt1 -d16m -ldmf0`:
  * raw16 smooth 128×128 → `type2 f1=32768 f2=3000 f3=0`
  * raw24 smooth 128×128 → `type3 f1=49152 f2=5858 f3=0`
  * raw32 smooth 128×128 → `type4 f1=65536 f2=4472 f3=0`
  * DXT1 64×64 blocks (32 KiB) → `type5 f1=32768 f2=3523 f3=256`
  * DXT5 32×32 blocks (16 KiB) → `type7 f1=16384 f2=1494 f3=128`
  * raw8 width64 variants → `type1 f1=8192 f2=228 f3=64` then
    `type1 f1=24576 f3=0` (or type2 with aux64 depending on pattern);
  * `-dtw0` on DXT1 → `type5 ... f3=0`; on raw8 width64 →
    `type4 f1=32768 f3=0` (single chunk, width context disabled)
  * `-dtm0` raw16/32 → `type12/type13` (o1 pos-mod models, f3=0); raw8/24 → type0
  * `-dtd0` DXT1 → `type14` (o1 pos-mod8)
  * `-dto0` text → type0 instead of type14; `-dt0` → one `type=0x3e` chunk per
    block (`f1=block size`, `f3=0`).
  * DXT3/BC5 synthetic patterns sometimes failed DXT detection and fell back to
    raw type1/2 chunks; BC5 never produced type8 (consistent with no classifier/
    empty row8).
* Verification of wire layout: `f1` is output byte count in all coded chunks
  (`worker` passes `f1` to main decoder and stops at output total), `f2` is
  consumed compressed payload bytes, `f3` is aux; totals matched inputs
  byte-explicitly in every parsed stream. **[C]**

---

## 7. Open questions / uncertainties

1. **Exact detector heuristics/classifier math** (the large SIMD classifiers
   `0x140003500/6830/9d00/d1c0/106b0/110d0/11b00`) are only summarized here by
   their aux/width contract and cost tables; the per-byte candidate search loops
   remain a substantial WP4/WP7-C transcription. In particular, why smooth
   raw16/24/32 produced `aux=0` while raw8 width64 produced nonzero aux is a
   classifier-threshold detail.
2. **Properties of `-dta` and `-dtf`** are only partially mapped: they gate
   distinct detector-worker result channels (`ctx+0x24..0x26`), but no input in
   this work caused a chunk type uniquely attributable to them; their exact data
   classes and names are unresolved (strings only name dto/dtm/dtw/dtp/dtb/dtd).
3. **States 9..13 / types 32..36 (`float0..4`)** are dead in the decoder switch;
   whether any encoder path (e.g. a non-default option) could emit them was not
   found; packer classifier table and model switch also stop at 8. Treat as
   unsupported/reserved.
4. **Type 8 (BC5)**: decoder row8 is zero and no classifier exists; BC5 data
   falls back to raw models. If a stream ever contained type8, the decoder would
   process it as base-literal contexts with `c50=-aux` (mult=1) and no special
   model; not verified against an original-produced type8 stream (none produced).
5. **Exact predictor equations** in the large SIMD routines (`0x140017090..`
   `0x140027e60`, `0x140033990`, `0x1400319f0`, `0x14002bde0`, raw models) are
   documented structurally with all model offsets and tables; a line-by-line
   transcript of each function's SIMD blend constants remains for WP9/C
   implementation. The extracted SIMD constants (`tables/dec_simdconst_a3c0.bin`)
   and target tables make this mechanical.
6. `0x140035820`/`0x140036b00`/`0x1400371d0` overlap WP6's LZ core; their exact
   bitstream semantics (match length/distance split, rep state) belong to WP6;
   here only their shared adaptive CDF/value-tree structure and target tables
   are identified.
7. `cm=0` alternate decoder (`0x140037790`, `0x1400399a0/39ae0`, `0x14003a540/
   3ab00`) has the same detection dispatch and special switch (verified in
   disasm) but its context-mixing/match wrappers differ; core differences are
   WP6/WP5 territory.
