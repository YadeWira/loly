# loly C codec core

This directory holds the C side of loly: the speed-critical codec hot paths,
called from the FreePascal CLI through `loly_dec.h`. FreePascal owns argument
parsing, paths, bounds checking, output verification policy, atomic I/O and
user-facing messages; C owns the codec itself and never touches files except
reading through `loly_input_t` and writing through `loly_sink_t`.

The build (`Makefile`) compiles every `src/c/*.c` into `build/obj/*.o` and
links all of them into `build/loly`. Adding a `.c` file here is enough to pull
it into the link.

## Current state (decoder + minimal raw/store encoder implemented)

- `loly_dec.h` — the ABI: status codes, input/sink/progress/stats/error
  structs, decoder/encoder/inspect options and entry points. Stable contract;
  extend only with a new `struct_size`/reserved fields and bump
  `LOLY_ABI_VERSION` when layout changes.
- Decoder modules (WP13) implement `loly_decode`, `loly_inspect`,
  `loly_codec_version` ("0.1.0") and `loly_codec_capabilities`
  (`LOLY_CAP_DECODE | LOLY_CAP_INSPECT`), porting `tools/ref/lolz_refdec.py`:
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
  `loly_codec_capabilities` reports `DECODE | ENCODE | INSPECT`.
- Encoder modules (WP16, Wave 5 E0–E1 raw/store mode):
  - `lolz_enc_rans.c/.h` — forward event recording + backward rANS encoder for
    the chunk-header `H` stream (inverse of decoder `ChunkHeaderDecoder`:
    15-bit binary models shift 5/4, 16-symbol threshold models target
    `0x2980` shift 5, value tree zero flag + level1/escape + 32-bit tree,
    same-type context/previous-type state, adaptive updates).
  - `loly_enc.c` — `loly_encode`: validates ABI structs and all option ranges,
    accepts all four `loly_input_t` kinds via `lolz_common`, emits a valid
    `mtt0` single-stream ldmf-off v22c4b stream (9-byte settings, u16 A,
    u32 V + H, `[u32 L][raw bytes]` records per type-`0x3f` chunk, u32 0
    terminator), raw chunks split in 2 MiB units up to 8 MiB; sink callbacks,
    progress/cancel, error messages and stats (`input_bytes`, encoded
    `output_bytes`, `blocks`, `elapsed_us`). Compression options are accepted
    and validated but not yet applied (stores raw).
- `lolz_tables.c/.h` — generated static tables (WP12; do not edit).

## Proposed module split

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
