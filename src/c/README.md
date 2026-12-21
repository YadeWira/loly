# loly C codec core

This directory holds the C side of loly: the speed-critical codec hot paths,
called from the FreePascal CLI through `loly_dec.h`. FreePascal owns argument
parsing, paths, bounds checking, output verification policy, atomic I/O and
user-facing messages; C owns the codec itself and never touches files except
reading through `loly_input_t` and writing through `loly_sink_t`.

The build (`Makefile`) compiles every `src/c/*.c` into `build/obj/*.o` and
links all of them into `build/loly`. Adding a `.c` file here is enough to pull
it into the link.

## Current state (decoder + compressing encoder implemented)

- `loly_dec.h` — the ABI: status codes, input/sink/progress/stats/error
  structs, decoder/encoder/inspect options and entry points. Stable contract;
  extend only with a new `struct_size`/reserved fields and bump
  `LOLY_ABI_VERSION` when layout changes.
- Decoder modules (WP13) implement `loly_decode`, `loly_inspect`,
  `loly_codec_version` ("0.1.0") and `loly_codec_capabilities`
  (`LOLY_CAP_DECODE | LOLY_CAP_ENCODE | LOLY_CAP_INSPECT`), porting
  `tools/ref/lolz_refdec.py`:
  - `lolz_common.c/.h` — decode context, error filling, input loading for all
    four `loly_input_t` kinds, buffered sink with `max_output` cap, progress
    and cancellation, lazy-page dictionary ring, endian/bit helpers.
  - `lolz_rans.c/.h` — adaptive rANS primitives (7/8/9/16/32-symbol and mixed
    models), model updates, price/cost helpers, raw residual code tables.
  - `lolz_framing.c/.h` — 9-byte settings block parse/validation, block size.
  - `lolz_lz.c/.h` — model template builders, per-thread state, chunk-header
    decoder, LZ token/match/rep decoder, chunk payload and block decode.
  - `lolz_models.c/.h` — detection special models: DXT1/3/5 colour/alpha
    (states 0..4), raw 8/16/24/32 (states 5..8), adaptive selectors and
    `gm` catch-up wrapper.
  - `lolz_ldmf.c/.h` — ldmf blob rANS decoder, descriptor state machine,
    in-memory paged VM and match copy.
  - `loly_dec.c` — ABI orchestration: `mtt0`/`mtt1` framing, round-robin record
    order, inspect header fields, `LOLY_DEC_F_TEST_ONLY`, stats and errors.
  - `lolz_tables.c/.h` — generated static tables (WP12; do not edit).
- Encoder modules (Wave 6, port of `tools/ref/lolz_refenc.py`; Wave 7 adds
  special models and detection):
  - `lolz_enc_rans.c/.h` — generic forward event recorders (14/15-bit binary
    models, 8/16-symbol threshold CDFs with signed target updates, cm=1 mixed
    16-symbol model with weight update, raw low-bit events; event frequencies
    up to 16-bit scale), backward rANS `flush`, and the chunk-header `H`
    state/encoder (`b90` template, same-type flag, type alphabet + escape,
    value tree `val(T, value)` for A/B/C).
  - `lolz_enc_lz.c/.h` — decoder-identical `b50`/`b58`/`b70`/`b78` templates,
    token state (lazy-page ring, 22-word history MTF, `lit_state`,
    `ppos`/`abs_pos`, `ctx_mask`, `predictor_state`, `raw_last`), full
    snapshot/restore and raw rollback, greedy hash-chain matchfinder (3-byte
    hash chain + 2-byte latest-position map, rep candidates for slots
    0..3/17/18/4..21, chain depth budget, class length/distance limits) with
    matcher state snapshot/restore for candidate trials, length/dist/class
    encoders, context-aware LZ token event encoding for types 0 and 12..15
    (position-context rows/masks), and special chunk loops for types 1..7
    (per-state match guards/phase-alignment truncation, special/literal/
    match outcomes, aux->row stride).
  - `lolz_enc_models.c/.h` — forward encoders for DXT1/3/5 special states
    0..4 (DXT5 alpha endpoints dmY 0..4 with adaptive selector, alpha index
    bits, colour endpoints dmX 0..3 with adaptive selector, colour index
    words, DXT3 explicit alpha) and raw 8/16/24/32 states 5..8 (`gm` X
    0/1/2 + Y catch-up, predictor weights/features, record 0/1 trees, raw
    code table low bits, adaptive selectors); reuses decoder-identical cost
    helpers to update non-selected models during adaptive selection.
  - `lolz_enc_stream.c/.h` — block/chunk partition (`blockbyte` in 2 MiB
    units, internal chunk cap 2 MiB), practical per-chunk detector (raw lag
    smoothness, positional periodicity/o1, DXT block endpoint smoothness /
    DDS signature), conservative candidate trial selection (snapshot/restore
    of models + matcher; special candidate must beat type-0/raw stored cost
    by a margin), per-chunk coded/raw fallback decision, settings header
    emission (`dmX`/`dmY`/`gm`/`cm`/`mtt`/dict/blockbyte), `mtt0`
    shared-stream records and `mtt1` independent-block framing, end-marker
    chunk header, H stream flush, record capacity `A16`, sink output and
    progress stages.
  - `loly_enc.c` — `loly_encode`: ABI validation (unchanged ranges/errors),
    input loading via `lolz_common`, level/option resolution (detect on
    unless `--detect=off`, special-model defaults `gm=2`, `dmX=0`, `dmY=0`),
    internal verification env hooks (`LOLY_ENC_FORCE_TYPE`, `FORCE_AUX`,
    `GM`, `DMX`, `DMY`, `MATCH_MIN`, `NO_LZ`, `NO_RAW_FALLBACK`,
    `CHUNK_MAX`), progress/cancel, stats (`input_bytes`, encoded
    `output_bytes`, `blocks` = records/blocks, `elapsed_us`), sink callbacks
    and error mapping.

### Encoder algorithm mapping

Every adaptive decision is recorded as `{start, freq, bits}` in forward
decoder order while the model buffer is updated in place exactly as the
decoder updates it; when a chunk/stream ends, `lolz_enc_rans_flush` encodes
events last-to-first from `x = 0x800000`, writing the 4-byte state prefix
followed by renormalisation bytes.  Chunk token decisions carry the chunk
type's context row/mask (`ROWS_5B40`, `CHUNK_MASK_5A98`, `STATE_LOOKUP_5AC0`):
type 0 has `ctx=0`/`state_id=99`; types 12..15 add o1 context bytes but no
special model; types 1..7 add a second outcome bit and dispatch special states
0..8 (DXT/raw).  Literal nibble models use the exact `b58` ctx-scaled offsets
and shifts (`bm=4,bc=4,bll=8,blr=4,blo=8`), match classes and rep history live
in `b50` with ctx terms, and cm=0 uses the single A model while cm=1 mixes A/B
with the weight slot.  Special-model token events (threshold CDFs for 4/7/8/
9/16/32 symbols, 14/15/16-bit binaries, raw mantissa low bits, predictor
weight updates, adaptive selectors in `predictor_state`/`b50+0xe5fe4`) are
produced by `lolz_enc_models.c`; non-selected records during adaptive
selection use decoder-identical cost helpers on `b70`/`b78`, and raw catch-up
(`gm` Y bit) runs the same skipped-pixel costs.

Raw fallback restores the full snapshot (`b50`, `b58`, `b70`, `b78`, `hist`,
`lit_state`, `ctx_mask`, `predictor_state`, `raw_last`) and advances
`ppos`/`abs_pos` by the chunk length (the ring already holds the chunk bytes
written by the attempted token simulation); the chunk header is emitted as
type `0x3f` with `A=clen` (`B=A` on decode), otherwise with the selected type,
`A=clen`, `B=payload_len` and `C=aux` where the type carries an aux tree.
Empty input emits settings + `A16=0` + a header stream containing only the end
marker + the `u32 0` terminator.

### Detection / automatic selection

With `--detect=on` (default), `lolz_enc_stream.c` computes cheap metrics on
each chunk and builds a candidate list: type 0 always; raw type 1..4 when a
lag 1..4 byte-delta minimum is low (mean <=16); strong positional periodicity
(lags 2..64) selects an o1 type 12..15; weaker periodicity adds o1 candidate
trials 12..15; DXT1/3/5 when 8/16-byte block endpoint smoothness is low (or a
`DDS ` header is present) adds types 5/6/7.  All-same chunks and chunks <16 B
skip special candidates.  Each candidate is encoded on a full model+matcher
snapshot; the type-0/raw stored cost (min(coded payload, chunk length)) is the
baseline, and a special/o1 candidate replaces it only when its stored cost is
smaller by at least 8 bytes (conservative margin for header `H` overhead).
The winning candidate is re-encoded to commit its state; special models never
get chosen when plain type-0/raw is as small.  `--detect=off` skips all
detection and emits type-0/raw only (identical output to the Wave 6 encoder).
Special-model defaults are `gm=2` (raw record-1 adaptive/record selection),
`dmX=0`, `dmY=0` (direct table-A/B record 0; adaptive dmX=3/dmY=4 selectors
remain implemented and testable via the internal hooks).  Aux width hints are
supported via the chunk C tree and `-aux*unit` stride, with automatic detection
using aux=0 (the WP20 measurements showed no gain for the synthetic corpus).
Known oracle note: the original decoder crashes/mis-decodes some DXT3-derived
alpha blocks with adaptive dmY=1/2/4; the fixed dmY=0 default avoids this and
was oracle-verified on DXT3 input.

### Options and level mapping

`docs/CLI.md` ranges and validation are enforced in `loly_enc.c`; the
effective parameters are resolved there:

| option | mapping in the encoder |
|---|---|
| `--level=N` (default 3) | preset dict/block/parser paths from `docs/CLI.md` (1:16M/16M/1/ldmf off; 2:32M/32M/2/off; 3:64M/32M/4/on; 4:256M/64M/8/on/parser1; 5:1024M/128M/16/on/parser2) |
| `--dict=SIZE` | caps dictionary units: `min(ceil(len/16M), floor(SIZE/16M))`, clamped 1..127 (header dict field; ring is lazy-paged) |
| `--block-size=SIZE` | caps block units: `min(ceil(len/2M), floor(SIZE/2M))`, clamped 1..255; `blockbyte=units-1` |
| `--parser-paths=N` | greedy matchfinder hash-chain depth `clamp(N*16, 8, 1024)` (level 3 default 4 -> 64) |
| `--lmode=0\|1` | 0 = `mtt0` shared stream (one record per block, shared models/H); 1 = `mtt1` independent blocks (fresh state/matcher/header/H per block) |
| internal | chunk split cap 2 MiB; raw fallback always enabled; cm=1 from CLI |
| `--detect=on\|off` | on (default/`LOLY_AUTO`) = per-chunk detector + conservative candidate trials (types 0, 1..7, 12..15); off = type-0/raw only |
| special defaults | `gm=2`, `dmX=0`, `dmY=0`; settings header reflects them; internal `LOLY_ENC_GM/DMX/DMY/...` hooks override for verification |
| `--threads`, `--ldmf*`, `--oh`, `--os`, `--fba`, `--fbb` | validated and accepted; single worker, ldmf off (no blob); oh/os/fba/fbb currently accepted without modeling effect |

The internal stream encoder `lolz_enc_stream_encode` accepts `cm=0` as well;
the CLI has no `--cm` switch so it always asks for cm=1.  The cm=0 path was
validated with a direct ABI harness on small/zero/random/4 MiB streams and
decoded byte-exact by loly, refdec and the original oracle.

### Measured results (Wave 7, 2026-12-21)

Corpus harness `tests/encode/run_encode_diff.sh` (all three decoders: loly,
Python refdec and original Wine oracle):

- `--quick` (20 cases, with oracle): **20/20 PASS**, 0 WARN, 0 FAIL;
  aggregate 1,663,121 B -> 1,180,629 B, ratio **0.7099** (Wave 6 type-0
  baseline ratio 0.7787 / 1,295,047 B).  Quick fixture stream sizes now:
  dxt1 1458 (was 6015), dxt5 1115 (was 3234), raw16 435 (was 21145),
  raw32 643 (was 40316), gen_dxt 2198 (was 2271; original oracle pack 2440),
  gen_raw 8233 (was 55519), mixed 16167, text 17777, random 65566 unchanged.
- Full default (`--no-oracle`, 71 cases): **71/71 PASS**, 0 WARN, 0 FAIL;
  aggregate 8,512,437 B -> 1,579,987 B, ratio **0.1856** (baseline 1,831,678
  B / 0.2152; ~13.7% smaller aggregate).  Detect-off run on the same 71-case
  corpus reproduces the baseline byte sizes exactly (ratio 0.2152).
- Level presets 1..5 on `--quick --no-oracle --no-refdec`: 20/20 PASS each;
  aggregate ratio improves monotonically 0.7107, 0.7103, 0.7099, 0.7097,
  0.7097 (stream bytes 1,182,006 / 1,181,240 / 1,180,629 / 1,180,331 /
  1,180,252).  `--lmode=1` quick and special mtt1 streams pass all decoders
  including oracle.
- Special-model forced matrix (internal env hooks, `--detect=off`,
  `loly x` + Python refdec): 53/53 exact-size matches against WP20 Python
  prototype for types 0, 12..15, raw 1..4 x gm 0..5 (24), DXT1 dmX 0..3,
  DXT5 dmX 0..3 x dmY 0..4 (20); plus DXT3 type 6, aux hints, raw fallback,
  chunked special/raw/special rollback and 148 no-raw-fallback arbitrary-data
  fuzz cases all encode/decode exact.  Selected oracle spot checks (DXT1/3/5,
  DDS, raw 8/16/24/32, gm/dm/aux variants, mixed multi-chunk rollback, empty,
  zero, mtt1, multi-block 2 MiB): all exact.
- Decoder regression: `tests/run_diff.sh -- tests/decoders/loly.sh`
  **112/112 passed**; `make check` **133 checks passed**; clean build zero
  warnings.

### Remaining encoder work

1. Optimal parser / price-based token selection (`-tt/-oh/-os/-fba/-fbb/-ac/-x/-mc`);
   current parser is greedy hash-chain, and special chunks use WP20's guard
   heuristics (DXT/raw match min-length plus phase alignment) rather than the
   original optimal parser.  This keeps committed DXT ratios close but leaves
   cases like `gen_dxt_64k` where o1/type-0 beats DXT special models.
2. Finer detector/segmentation and width hints: current selector is per-chunk
   (chunk cap 2 MiB), uses aux=0 and simple statistical metrics; mixed content
   inside one chunk is not segmented into per-region types, and raw/DXT width
   hints are not auto-estimated.
3. ldmf encoder (blob generation/descriptor VM, long-distance match
   dedupe/sort); stream is always ldmf=0.
4. Multithreading / multi-stream `mtt0` (`mt>1`), `--threads` worker pool;
   currently single worker, `mt=1`.
5. Model tuning `--oh/--os`, class 0/11 (rolz), `-lm` extra literal models;
   dmX/dmY defaults are fixed record 0 (adaptive selectors implemented but
   not used by default); original decoder has rare adaptive-dmY edge failures
   on DXT3-like data.

### Remaining encoder work

1. Detection classifier and special model encoders (DXT1/3/5 states 0..4,
   raw8/16/24/32 states 5..8, chunk types 1..8, aux widths, `dmXY`/`gmXY`).
2. ldmf encoder (blob generation/descriptor VM, long-distance match
   dedupe/sort); stream is always ldmf=0.
3. Optimal parser / price-based token selection (`-tt/-oh/-os/-fba/-fbb/-ac/-x/-mc`);
   current parser is greedy hash-chain.
4. Multithreading / multi-stream `mtt0` (`mt>1`), `--threads` worker pool;
   currently single worker, `mt=1`.
5. Model tuning `--oh/--os`, class 0/11 (rolz), `-lm` extra literal models;
   settings model parameters stay at defaults.

## Proposed module split (original plan, for reference)

Each module is plain C99 (C89-friendly where practical), no external
libraries, and keeps no mutable global state so decodes/encodes can run
concurrently. Read-only lookup tables may be `static const`. Reference docs
are under `docs/re/`.

| module | responsibility | reference |
|---|---|---|
| `loly_common.c/.h` | error filling, struct validation, checked bit/byte reader over `loly_input_t`, buffered sink writer, size arithmetic helpers, shared CRC/checksum if any | — |
| `lolz_tables.c/.h` | static tables extracted by reverse engineering (entropy/predictors/distributions). **Owned by WP12; do not edit from other WPs.** | `docs/re/entropy.md`, `lz-core.md` |
| `rans.c/.h` | adaptive byte-renormalised rANS: 14/15/16-bit models, threshold models, model resets, primitives | `docs/re/entropy.md` |
| `lz.c/.h` | LZ token grammar/state machine, 16 match classes, model buffer layouts, `cm=0` vs `cm=1` | `docs/re/lz-core.md` |
| `models.c/.h` | detection chunk/type/aux wire mapping and dispatch, DXT/raw special models, flag/width handling | `docs/re/detect-models.md` |
| `ldmf.c/.h` | long-distance match finder blob format/state machine/VM, block layout, temp spill | `docs/re/ldmf-blocks.md` |
| `framing.c/.h` | stream header parse/emit, `mtt0`/`mtt1` block framing, round-robin record order, header option bitfields | `docs/re/stream-format.md`, `encoder-options.md` |
| `loly_dec.c` | `loly_decode` and `loly_inspect`: orchestration over framing/rans/lz/models/ldmf, `max_output` enforcement, verify-only mode, progress/cancel, stats | `docs/re/decoder-map.md` |
| `loly_enc.c` | `loly_encode`: orchestration, presets/options mapping, header emission, multithread blocks, progress/cancel, stats | `docs/re/encoder-options.md` |

Suggested layering: `loly_common` → `rans`, `models`, `lz`, `ldmf`, `framing`
→ `loly_dec`/`loly_enc`. Avoid cross-calls from lower layers back into the
orchestrators; pass a context struct explicitly.

## ABI contract reminders for implementers

- Every call validates `struct_size` of every non-NULL struct and returns
  `LOLY_ERR_USAGE` on a mismatch or invalid option range (the CLI validates
  ranges too, but the C core must not trust callers blindly).
- Put a NUL-terminated English message in `error->message` for every non-OK
  return (when `error != NULL`); never include a trailing newline. Include the
  file name at the CLI level, not in the codec message.
- `loly_input_t` supports buffer, fd, `FILE *`, and path; implement all four
  by wrapping them in one internal reader. The codec does not close caller
  fds/`FILE *` and does not retain pointers after returning.
- The sink callback is called synchronously with decoded/encoded bytes. Return
  its non-OK status unchanged if it fails. Honour
  `LOLY_DEC_F_TEST_ONLY` by validating without calling the sink.
- `max_output` (when nonzero) is a hard cap: check stream-declared sizes
  before allocating or emitting, and count actual bytes delivered. Fail with
  `LOLY_ERR_FILE` and a message naming the limit — never emit more than the
  cap.
- Call the progress callback periodically (at least at stage transitions and
  during long loops) and stop promptly with `LOLY_ERR_CANCELLED` when it
  returns nonzero. The CLI's callback is how SIGINT/SIGTERM abort a long
  codec run and clean its temporary file.
- Fill `stats->output_bytes` with the total decoded size in every mode,
  including `LOLY_DEC_F_TEST_ONLY` (no sink). The CLI's `t` and encoder
  round-trip verification compare it with the expected size.
- Malformed input must produce a clean `LOLY_ERR_FILE` with no crash, no
  out-of-bounds read, and no unbounded allocation. The FreePascal layer
  handles atomic publishing and never publishes output that did not verify.
- Keep the ABI functions thread-safe and reentrant; codec threads inside one
  call are fine, but share only read-only tables across calls.
- Build with `-std=c99 -Wall -Wextra -Wpedantic -Wshadow -Wstrict-prototypes
  -Wmissing-prototypes`; warnings should stay at zero.
