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
- Encoder modules (Wave 6, port of `tools/ref/lolz_refenc.py`):
  - `lolz_enc_rans.c/.h` — generic forward event recorders (14/15-bit binary
    models, 8/16-symbol threshold CDFs with signed target updates, cm=1 mixed
    16-symbol model with weight update, raw low-bit events), backward rANS
    `flush`, and the chunk-header `H` state/encoder (`b90` template, same-type
    flag, type alphabet + escape, value tree `val(T, value)` for A/B/C).
  - `lolz_enc_lz.c/.h` — decoder-identical `b50`/`b58` templates, token state
    (lazy-page ring, 22-word history MTF, `lit_state`, `ppos`/`abs_pos`),
    rollback snapshot, greedy hash-chain matchfinder (3-byte hash chain +
    2-byte latest-position map, rep candidates for slots 0..3/17/18/4..21,
    chain depth budget, class length/distance limits), length/dist/class
    encoders and type-0 token event encoding (literal hi/lo nibbles, match
    classes 1, 2, 3, 4..10, 12..15).
  - `lolz_enc_stream.c/.h` — block/chunk partition (`blockbyte` in 2 MiB
    units, internal chunk cap 2 MiB), per-chunk coded/raw fallback decision,
    settings header emission (`cm`/`mtt`/dict/blockbyte), `mtt0` shared-stream
    records and `mtt1` independent-block framing, end-marker chunk header,
    H stream flush, record capacity `A16`, sink output and progress stages.
  - `loly_enc.c` — `loly_encode`: ABI validation (unchanged ranges/errors),
    input loading via `lolz_common`, level/option resolution, progress/cancel,
    stats (`input_bytes`, encoded `output_bytes`, `blocks` = records/blocks,
    `elapsed_us`), sink callbacks and error mapping.

### Encoder algorithm mapping

Every adaptive decision is recorded as `{start, freq, bits}` in forward
decoder order while the model buffer is updated in place exactly as the
decoder updates it; when a chunk/stream ends, `lolz_enc_rans_flush` encodes
events last-to-first from `x = 0x800000`, writing the 4-byte state prefix
followed by renormalisation bytes.  Type-0 chunks fix `ctx=0`, `ctx_mask=0`
and `state_id=99`, so each token is a 14-bit outcome bit (literal vs match)
followed by literal or match events.  Literal nibble models use the exact
`b58` offsets and shifts (`bm=4,bc=4,bll=8,blr=4,blo=8`), match classes and
rep history live in `b50`, and cm=0 uses the single A model while cm=1 mixes
A/B with the weight slot.  Raw fallback restores `b50`, `b58`, `hist`,
`lit_state`, `ppos` and `abs_pos` from a snapshot (the ring already holds the
chunk bytes written by the attempted token simulation); the chunk header is
then emitted as type `0x3f` with `A=clen`, otherwise type `0x00` with
`A=clen`/`B=payload_len`.  Empty input emits settings + `A16=0` + a header
stream containing only the end marker + the `u32 0` terminator.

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
| `--threads`, `--ldmf*`, `--detect`, `--oh`, `--os`, `--fba`, `--fbb` | validated and accepted; single worker, ldmf off (no blob), type-0 chunks (no detection/special models), default model parameters — not applied yet |

The internal stream encoder `lolz_enc_stream_encode` accepts `cm=0` as well;
the CLI has no `--cm` switch so it always asks for cm=1.  The cm=0 path was
validated with a direct ABI harness on small/zero/random/4 MiB streams and
decoded byte-exact by loly, refdec and the original oracle.

### Measured results (Wave 6, 2026-12-21)

Corpus harness `tests/encode/run_encode_diff.sh` (all three decoders: loly,
Python refdec and original Wine oracle):

- `--quick` (20 cases): **20/20 PASS**, 0 WARN, 0 FAIL; aggregate input
  1,663,121 B -> streams 1,295,047 B, ratio **0.7787** (raw-store baseline was
  ~1.000).  Quick fixture stream sizes match `lolz_refenc.py` (e.g. DXT1 6015,
  DXT5 3234, mixed_64k 16167, text_64k 17777, random_64k 65566, raw16 21145,
  raw32 40316, zero_64k 77, empty 23).
- Full default (71 cases, all fixtures + 7x6 generated incl 1 MiB): **71/71
  PASS**, 0 WARN, 0 FAIL; aggregate input 8,512,437 B -> streams 1,831,678 B,
  ratio **0.2152** (overhead -6,680,759 B); encoder total 3.5 s.
- Level presets 1..5 on `--quick --no-oracle`: 20/20 PASS each; aggregate
  ratio improves monotonically 0.7795 (1), 0.7792 (2), 0.7787 (3), 0.7785 (4),
  0.7784 (5) as hash-chain depth grows.  `--lmode=1` quick: 20/20 PASS, ratio
  0.7787.
- Forced-coded random (raw fallback disabled via internal harness) cm=1/cm=0
  (16 KiB and 64 KiB) decoded byte-exact by loly/refdec/oracle; multi-block,
  multi-chunk, exact block boundary (2 MiB/4 MiB zero, `--block-size=2M`),
  empty/1-byte, mtt1 and oracle spot checks all passed.
- Ratios on raw raster/DXT remain much larger than the original packer for the
  reason documented in `docs/re/refenc-notes.md`: the original detects them
  and uses dedicated special models; general/text/executable type-0 ratios
  are close to (and sometimes smaller than) the original's ldmf0 output.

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
