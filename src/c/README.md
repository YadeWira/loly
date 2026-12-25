# loly C codec core

This directory holds the C side of loly: the speed-critical codec hot paths,
called from the FreePascal CLI through `loly_dec.h`. FreePascal owns argument
parsing, paths, bounds checking, output verification policy, atomic I/O and
user-facing messages; C owns the codec itself and never touches files except
reading through `loly_input_t` and writing through `loly_sink_t`.

The build (`Makefile`) compiles every `src/c/*.c` into `build/release/obj/*.o`
(or `build/debug/obj` and `build/windows-x64/obj` for the debug/Win64 targets)
and links all of them into `build/loly` (or `build/windows-x64/loly.exe`).
Adding a `.c` file here is enough to pull it into the link.

Portability: `lolz_port.h` provides the tiny OS abstraction (mutex, thread
create/join, CPU count, monotonic microseconds) used by the encoder workers
and timing code: POSIX pthreads/`clock_gettime`/`sysconf` on Unix,
`CRITICAL_SECTION`/`_beginthreadex`/`QueryPerformanceCounter` on Win64.
`lolz_common.c` reads `LOLY_IN_FD` descriptors with `read()` on POSIX and
`_read()` on Win32; codec algorithms and tables are unchanged.  See
`docs/PLATFORMS.md`.

## Current state (decoder + compressing encoder implemented)

- `loly_dec.h` — the ABI: status codes, input/sink/progress/stats/error
  structs, decoder/encoder/inspect options and entry points. Stable contract;
  extend only with a new `struct_size`/reserved fields and bump
  `LOLY_ABI_VERSION` when layout changes. WP36 live progress appends
  `total_input`, `processed_input`, `pass` and `pass_count` after the
  original `loly_codec_progress_t` prefix (ABI version 2; prefix fields and
  layout unchanged; FreePascal `TlolyProgress` mirrors the 56-byte layout).
  Progress reports total/processed input, output bytes, stage and pass/pass
  count (the `auto` parser uses pass 1/2 greedy and 2/2 optimal; workers
  aggregate processed bytes through the shared mutex-serialised callback).
- Decoder modules (WP13) implement `loly_decode`, `loly_inspect`,
  `loly_codec_version` ("0.8.3") and `loly_codec_capabilities`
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
  - `lolz_sha256.c/.h` — SHA-256 compression function for the container
    digests (from FIPS 180-4, not part of the codec): portable C everywhere,
    x86 SHA instructions on Linux x86-64 when CPUID reports them.  Buffering
    and padding stay in `src/fpc/loly_sha256.pas`.
- Encoder modules (Wave 6 port of `tools/ref/lolz_refenc.py`; Wave 7 adds
  special models and detection; Wave 8 adds the WP22 price model and
  greedy/lazy/optimal/auto parser; Wave 9 adds the ldmf encoder
  (`lolz_enc_ldmf.c/.h`) and its `mtt0` stream integration):
  - `lolz_enc_rans.c/.h` — generic forward event recorders (14/15-bit binary
    models, 8/16-symbol threshold CDFs with signed target updates, cm=1 mixed
    16-symbol model with weight update, raw low-bit events; event frequencies
    up to 16-bit scale), backward rANS `flush`, and the chunk-header `H`
    state/encoder (`b90` template, same-type flag, type alphabet + escape,
    value tree `val(T, value)` for A/B/C).
  - `lolz_enc_parser.c/.h` — exact pre-update price model reading the live
    `b50`/`b58` model buffers without mutation (literal outcome + nibbles,
    match class, new classes 1/2/3, rep classes 4..10/12..15, length codes,
    distance slots/tails, cm=0/cm=1 mixed CDF prices, raw low-bit cost
    `bits<<12`; context offsets generalised for o1/0x3e ctx values), plus
    token selection: `greedy` (candidate list), `lazy` (one-step lookahead),
    `optimal` (receding-horizon DP with `tt` arrivals per row, hard/soft
    windows `-oh`/`-os`, sorted arrivals, stable node arena, exact 22-word
    history MTF, long-match jump threshold from `-fba`/`-fbb`, bounded
    memory/work), and the stream-level `auto` comparison.  Also exposes
    price helpers used by the validation harness.
  - `lolz_enc_lz.c/.h` — decoder-identical `b50`/`b58`/`b70`/`b78` templates,
    token state (lazy-page ring, 22-word history MTF, `lit_state`,
    `ppos`/`abs_pos`, `ctx_mask`, `predictor_state`, `raw_last`), full
    snapshot/restore and raw rollback, hash-chain matchfinder (3-byte hash
    chain + 2-byte latest-position map, strictly increasing candidate list
    with prefix/prune checks and class length/distance limits, rep candidates
    for slots 0..3/17/18/4..21) with matcher state snapshot/restore for
    candidate trials, length/dist/class encoders, context-aware LZ token
    event encoding for types 0 and 12..15 (position-context rows/masks), and
    special chunk loops for types 1..7 (per-state match guards/phase-
    alignment truncation, special/literal/match outcomes, aux->row stride).
    LZ token loops call `lolz_enc_parser_choose`; special loops keep the
    guarded greedy matchfinder.
  - `lolz_enc_models.c/.h` — forward encoders for DXT1/3/5 special states
    0..4 (DXT5 alpha endpoints dmY 0..4 with adaptive selector, alpha index
    bits, colour endpoints dmX 0..3 with adaptive selector, colour index
    words, DXT3 explicit alpha) and raw 8/16/24/32 states 5..8 (`gm` X
    0/1/2 + Y catch-up, predictor weights/features, record 0/1 trees, raw
    code table low bits, adaptive selectors); reuses decoder-identical cost
    helpers to update non-selected models during adaptive selection.
  - `lolz_enc_rolz.c/.h` — rolz (class 11, `rt=1`, `--rolz`): a fixed block
    with the newest 128 positions per previous byte, saved and restored with
    the matcher for candidate trials; ldmf copies and predictor tokens are not
    recorded.  The optimal parser prices every length of each candidate; the
    greedy/lazy modes replace their choice when a rolz match saves more.
  - `lolz_port.h` — portable mutex/thread/CPU/monotonic-clock helpers
    (POSIX pthreads + Win32 CRITICAL_SECTION/`_beginthreadex`).
  - `lolz_enc_stream.c/.h` — block/chunk partition (`blockbyte` in 2 MiB
    units, internal per-level chunk cap), practical per-chunk detector (raw
    lag smoothness, positional periodicity/o1, DXT block endpoint smoothness
    / DDS signature), conservative candidate trial selection (snapshot/
    restore of models + matcher; special candidate must beat type-0/raw
    stored cost by a margin), per-chunk coded/raw fallback decision,
    whole-stream `auto` selection (captures the greedy and optimal complete
    streams in memory; returns the smaller one and skips the optimal run if
    greedy falls back to raw for every chunk, or for empty input), settings
    header emission (`dmX`/`dmY`/`gm`/`cm`/`mtt`/dict/blockbyte), `mtt0`
    shared-stream records and `mtt1` independent-block framing, end-marker
    chunk header, H stream flush, record capacity `A16`, raw/chunk counters,
    sink output and progress stages.  Wave 9 adds ldmf integration: plan/blob
    construction before chunk encoding, per-chunk skip-span lookup,
    type-0-only candidate restriction for span chunks, raw-fallback safety
    (`chunks with spans are never raw`; a raw chunk must not cross a pending
    descriptor source-end threshold whose source is older than the dictionary
    ring), per-thread `[N][blob]` emission before `A16/V/H`, and forcing
    ldmf off for `mtt1`.  Wave 10 implements true multithreading using
    `lolz_port.h` (POSIX pthreads on Unix, Win32 CRITICAL_SECTION/
    `_beginthreadex` on Windows): `mtt0` creates `S` independent per-thread streams (own data
    copy, model buffers, ring/history, matcher/parser, ldmf plan/blob and H
    stream), splits input round-major/thread-minor into each thread's `S`-way
    share, and emits per-thread `[blob?][A16][V][H]` then records in
    round-major/thread-minor order; `mtt1` encodes independent blocks on up to
    `min(effective_threads, blocks)` workers and emits inline
    `[V][H][L][data]` in block order.  Workers use per-thread contexts and
    deterministic result slots; progress callbacks are serialised through a
    mutex shared control block and cancellation/error propagation stops all
    workers cleanly.  The settings header `mt` field stores the effective
    stream/thread count (1..16) for both modes (decoder `mtt0` requires it;
    `mtt1` decoders ignore it and derive their own workers).  Per-stream
    dictionary/block fields are re-derived when splitting (per-stream size
    rounded to 16 MiB/2 MiB units, `mtt0` block <= `4*dict_units`), keeping
    single-stream output byte-identical to the previous encoder.
  - `lolz_enc_ldmf.c/.h` — encoder-side ldmf (Wave 9 port of
    `tools/ref/lolz_refenc_ldmf.py`): inverse ldmf blob encoder (f1..f4
    fields, model template, value codecs `f_2dc90`/`f_2e160`/`f_2eab0`/
    `f_2e630`, regular/copy-B/run/flush descriptor commands with LD6 state
    simulation, closing entry and backward rANS flush), bounded hash-grid
    long-distance match finder (16-byte keys, monotonic non-overlapping
    source spans outside the dictionary window, progress/cancel aware,
    grid step/density/memory knobs), and descriptor plan builder splitting
    matches at chunk boundaries and 65535-byte pieces while producing merged
    per-chunk skip spans.  The planner emits regular entries plus the final
    flush command (byte-identical to the prototype blob on verified cases);
    the copy-B/run command encoders are included for completeness.
  - `loly_enc.c` — `loly_encode`: ABI validation (unchanged ranges/errors),
    input loading via `lolz_common`, level/option resolution (parser mode,
    chain depth, chunk cap, tt paths, oh/os, fba/fbb long-skip, detect on
    unless `--detect=off`, special-model defaults `gm=2`, `dmX=0`, `dmY=0`),
    internal verification env hooks (`LOLY_ENC_FORCE_TYPE`, `FORCE_AUX`,
    `GM`, `DMX`, `DMY`, `MATCH_MIN`, `NO_LZ`, `NO_RAW_FALLBACK`,
    `CHUNK_MAX`, `PARSER`, `CHAIN`, `MATCH_LENS`), `threads` mapping to the
    stream/worker pool, progress/cancel, stats
    (`input_bytes`, encoded `output_bytes`, `blocks` = records/blocks,
    `elapsed_us`), sink callbacks and error mapping.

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

Token selection (Wave 8) uses the exact pre-update price model in
`lolz_enc_parser.c`: binary outcomes and nibble/length/distance symbols are
priced from the live `b50`/`b58` model buffers with `PRICE_TABLE[8192]`
(14-bit binary `freq>>1`, 15-bit CDF `width>>2`, cm=1 mixed A/B weight
threshold interpolation, raw low bits `bits<<12`) without mutating the models.
Prices cover literal outcomes/nibbles, new-match classes 1/2/3, rep classes
4..10/12..15, length codes, distance slots/tails and rep history lengths;
ctx terms generalise the type-0 formulas to o1 (12..15) and 0x3e ctx rows.
The DP parser is a receding-horizon forward DP: each slice starts with a
`soft = min(hard, 1<<os)` row horizon (`hard = min(chunk_remaining, 1<<oh)`),
keeps up to `tt = parser-paths` arrivals per row sorted by cumulative price,
extends the horizon when an insertion lands past it, propagates `lit_state`
and the exact 22-word history MTF (including `hist[21]=max(ctx_mask,7)`), and
backtracks predecessor links from the cheapest arrival in the endpoint row.
New-match candidates come from the strictly-increasing candidate list at each
position; rep candidates scan the 22 slots in decoder MTF order.  Long matches
of length `>= max(effective fba, fbb)` jump straight to their destination row
(shortcut approximating the original big-match path; `0` disables).  Nodes
live in a stable numbered arena (realloc-safe), rows are capped at 1,048,576
entries (clamping effective `tt` by `hard`), the node arena at 524,288 nodes,
and each plan has a 20M-transition work cap; hitting a guard ends the slice at
the current reachable row so a valid token path is always returned.  Greedy
uses the candidate list directly (2-byte class-1 candidate, chain candidates
with class encodability limits, rep slots ties prefer rep/smaller index);
lazy is greedy with a one-step `pos+1` length comparison.  `auto` (default
levels 3..5) runs the encoder twice at stream level with parser mode greedy and
optimal, captures both complete streams and emits the smaller one; it skips
the optimal run when greedy falls back to raw for every chunk (or empty input),
so it cannot regress against the greedy stream.  Internal verification hooks
`LOLY_ENC_PARSER` (0..3), `LOLY_ENC_CHAIN` (1..1024) and
`LOLY_ENC_MATCH_LENS=short` force parser experiments without CLI changes.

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
| `--level=N` (default 3) | preset `dict`/`block size`/`chunk cap`/`parser mode`/`max_chain`/`parser_paths`/ldmf/ldmf_parser: 1:16M/16M/256K/greedy/16/1/off/0; 2:32M/32M/512K/lazy/32/2/off/0; 3:64M/32M/2M/auto/64/4/on/0; 4:256M/64M/2M/auto/128/8/on/1; 5:1024M/128M/2M/auto/192/16/on/2 |
| `--dict=SIZE` | caps dictionary units: `min(ceil(len/16M), floor(SIZE/16M))`, clamped 1..127 (header dict field; ring is lazy-paged) |
| `--block-size=SIZE` | caps block units: `min(ceil(len/2M), floor(SIZE/2M))`, clamped 1..255; `blockbyte=units-1`; `mtt0` also capped at `4*dict_units` (block size <= dictionary/2, original packer validation, required for oracle-decodable small-dictionary multi-block streams) |
| `--parser-paths=N` | optimal-parser DP arrivals per position (`-tt`), 1..256; used by optimal/auto (not by greedy/lazy); effective value is further capped by the row memory budget (~255 at default oh 12, 63 at oh 14, 256 at oh 8) |
| `--oh=N` | hard lookahead exponent 8..14 for the optimal DP (`1<<oh` bytes); no effect on greedy/lazy levels |
| `--os=N` | soft slice exponent 0..oh (`1<<os` bytes; 0 => 1); no effect on greedy/lazy levels |
| `--fba=N` / `--fbb=N` | long-match jump threshold `max(effective fba, fbb)` for optimal DP; when only `--fbb` is given effective fba is 0 (the switches clear each other); 0 disables; default fba 256, fbb 0; no effect on greedy/lazy |
| `--lmode=0\|1` | 0 = `mtt0` shared stream (one record per block, shared models/H); 1 = `mtt1` independent blocks (fresh state/matcher/header/H per block); both work with greedy/lazy/optimal and whole-stream auto |
| internal | raw fallback always enabled; cm=1 from CLI; chunk cap from level preset (`LOLY_ENC_CHUNK_MAX` overrides) |
| `--detect=on\|off` | on (default/`LOLY_AUTO`) = per-chunk detector + conservative candidate trials (types 0, 1..7, 12..15); off = type-0/raw only; optimal parser applies to type-0, o1 (12..15) and 0x3e LZ token loops, special types 1..7 keep the guarded greedy matchfinder |
| special defaults | `gm=2`, `dmX=0`, `dmY=0`; settings header reflects them; internal `LOLY_ENC_GM/DMX/DMY/...` hooks override for verification |
| `--ldmf=on\|off` | on = emit settings ldmf bit (byte8 bit0) + per-thread `[u32 N][blob]` + long-distance match spans + ldmf-aware token skip; off = existing stream (no blob, byte8 bit0=0); default from level preset (levels 1..2 off, 3..5 on); `mtt1` (`--lmode=1`) forces off (byte8 bit0=0, no blob) |
| `--ldmf-min-len=N` | minimum long-distance match length `1 << N` bytes (5..12; default 8 = 256); finder rejects shorter spans (also quantizes min length, approximating `-ldl` granularity) |
| `--ldmf-memory=N` | hash-table memory budget `16 MiB << min(N,4)` (0..9; default 1 = 32 MiB); table capacity is sized `min(next_pow2(2*grid), budget_slots)` and bounded probes cap work (approximates `-ldc`) |
| `--ldmf-parser=0\|1\|2` | hash grid step 16/8/4 bytes (default preset 0/1/2 for levels 3/4/5); step is doubled when the `--ldmf-memory` budget cannot hold the grid at <= ~75% load (approximates the original `-lde` matcher clones by search density) |
| `--threads` | requested worker threads (`LOLY_AUTO`, the `loly a` default: auto at levels 1-3, one stream at 4-5, with the AUTO candidate passes on helper threads whenever there is one stream; an explicit 1 is strictly serial; 0 = auto, 1..256 validated; effective cap 16 because the header `mt` field is 4 bits).  Auto resolves to `min(online CPUs, 16, floor(len / 8 MiB))`, at least 1, so every stream gets at least 8 MiB and inputs under 16 MiB stay single-stream; explicit counts split even small inputs.  In `mtt0` the count is the stream count `S` (also capped by input bytes) stored in header `mt`; each stream owns its models/ring/matcher/H/ldmf blob and records are written round-major/thread-minor.  In `mtt1` it is the worker-pool size (capped by block count) and stored in header `mt`; independent blocks keep fresh state and inline `[V][H][L][data]`.  Deterministic for fixed input/options/effective thread count; progress/cancel shared across workers. |

The internal stream encoder `lolz_enc_stream_encode` accepts `cm=0` as well;
the CLI has no `--cm` switch so it always asks for cm=1.  The cm=0 path was
validated with a direct ABI harness on small/zero/random/4 MiB streams and
decoded byte-exact by loly, refdec and the original oracle.

### Measured results (Wave 8, 2026-12-21)

Corpus harness `tests/encode/run_encode_diff.sh` (all three decoders: loly,
Python refdec and original Wine oracle):

- `--quick` (20 cases, with all three decoders incl. oracle): **20/20 PASS**,
  0 WARN, 0 FAIL; aggregate 1,663,121 B -> **1,178,894 B**, ratio **0.7088**
  (Wave 7 baseline 1,180,629 B / 0.7099; -1,735 B).  Quick fixture stream
  sizes: dxt1 1458, dxt5 1115, raw16 435, raw32 643, gen_dxt 2198,
  gen_raw 8233, mixed 15803 (was 16167), text 16555 (was 17777), random
  65566, gen_random_1m 1048606 unchanged.
- `--no-oracle` full 71-case corpus: **71/71 PASS**, 0 WARN, 0 FAIL;
  aggregate 8,512,437 B -> **1,577,989 B**, ratio **0.1854** (Wave 7
  baseline 1,579,987 B / 0.1856; -1,998 B).  Per-case comparison against the
  previous build showed **0 regressions** and improvements on 8 cases
  (text64k -1222, mixed64k -364, text16k -185, gen_mixed_64k -149, elf16k
  -34, exe16k -34, gen_dxt_4k -9, gen_mixed_64 -1).  The auto selector picks
  the smaller complete greedy/optimal stream, so it never grows a stream
  beyond greedy.
- Content-group ratios (full 71-case corpus, before -> after): text 23,772 ->
  22,365 B (-5.92%), executable 2,797 -> 2,729 B (-2.43%), mixed 304,398 ->
  303,884 B (-0.17%), DXT 10,061 -> 10,052 B (-0.09%); structured 3,851,
  raw 32,727, random 1,200,442, zero 1,014, repeated 855 and onebyte 47
  unchanged.  On the WP22 1 MiB benchmark inputs: text_1m 18,166 -> 16,980 B
  (-6.53%, 0.47 s incl. CLI verification), mixed_1m 16,510 -> 16,431 B
  (-0.48%, 0.33 s).  Harness-generated 1 MiB cases (zero 368, generated text
  493, random 1,048,606, repeated 445, mixed 268,464, dxt 2,573, raw 16,058)
  are unchanged because baseline/auto already select the same greedy/special
  path or the stream is already minimal.
- Level presets 1..5 on `--quick --no-oracle`: **20/20 PASS** each; aggregate
  ratios improve monotonically 0.7099, 0.7097, 0.7088, 0.7087, 0.7087
  (stream bytes 1,180,635 / 1,180,238 / 1,178,894 / 1,178,735 / 1,178,637;
  previous level ratios 0.7107/0.7103/0.7099/0.7097/0.7097).  `--lmode=1`
  spot cases and multi-block `mtt0`/`mtt1` streams (3 MiB, 2 MiB blocks)
  decode byte-exact by loly, refdec and the original oracle.  `--detect=off`
  quick spot cases decode byte-exact by loly/refdec (type-0 optimal path).
- Option effects validated on `text_64k`/`zero_64k`/`repetitive`/`mixed_64k`
  (sizes in bytes): `--parser-paths` 1/2/4/8/16 -> 16553/16536/16555/16531/
  16541; `--os` 0/4/8/12 -> 16541/16601/16555/16613; `--oh` 8/10/12/14
  (with os 6) -> 16725/16583/16553/16703; `--fba` 0/64/256 on pure optimal
  `mixed_64k` 15798/15803/15803 and `zero_64k` 77/83/83 (0 disables the
  long-match jump and is slower: ~1.0 s vs 0.05 s on zero_64k);
  out-of-range `--oh`/`--os` still exit 2.  `--threads` was still a validated
  no-op in the Wave 9 single-worker encoder (ldmf options became active in
  Wave 9; multithreading landed in Wave 10 below).
- Price model validation: C vs Python `PriceModel` on 200,000 random cases
  per cm mode (cm=0/1, literals/new/rep, raw low bits) -> **0 mismatches**;
  C price vs actual C encoder event sums (`PRICE_TABLE` / `bits<<12`) on 3,000
  random tokens per cm x ctx pair, ctx in {0,1,8,15,22,29} -> **0 mismatches**.
  ASan+UBSan harness over 6 fixtures x levels 1/2/3/5: clean, all decode exact.
  Forced o1 types 12..15 with level-3 auto encode/decode exact by loly and
  refdec; type-12 text_64k oracle unpack OK.  Oracle spot checks: the 20-case
  quick suite (text, mixed, DXT/raw, empty incl. empty 0-byte output), plus
  multi-block `mtt0` (17,614 B) and `mtt1` (34,278 B) 3 MiB streams all
  decode byte-exact through `tools/oracle/oracle.sh unpack`.
- Decoder regression: `tests/run_diff.sh -- tests/decoders/loly.sh`
  **112/112 passed**; `make check` **133 checks passed**; clean `make`
  zero warnings.

### Wave 9 ldmf encoder results (2026-12-21)

- `lolz_enc_ldmf.c/.h` ported WP25's `tools/ref/lolz_refenc_ldmf.py`:
  no-match blobs are byte-identical to the Python prototype for totals
  0/1/64/1000/65536/17.8M/21M (e.g. 65536 -> `ae0fa1013012e3c1`,
  empty -> `5` bytes `781dd51a20`); active blobs are byte-identical on the
  21 MiB repeat (88-byte blob on 256 KiB chunking, 80 bytes on 2 MiB chunks)
  and all produced streams decode byte-exact with loly, Python refdec and the
  original Wine oracle.
- 21 MiB repeat (`l21`, `--dict=16M`): ldmf on vs off vs oracle pack
  `-ldmf1 -mt1 -d16m` (input 22,020,096 B):
  - default level 3 (`--ldmf=on`, auto, detect, 2 MiB chunks, 8 MiB blocks):
    **1,063,884 B** vs ldmf0 **2,112,371 B** (50.4%), oracle **1,054,527 B**
    (default blockbyte is now capped to 8 MiB for dict 16 MiB, matching the
    original packer validation and making both ldmf0/ldmf1 oracle-decodable).
  - level 1 greedy/detect-off (`--level=1 --detect=off --ldmf=on`):
    **1,054,104 B** (same blob as prototype; 423 B smaller than oracle).
  - forced 256 KiB chunks (`LOLY_ENC_CHUNK_MAX=262144` with level 3):
    **1,054,045 B** (482 B smaller than oracle).
  - ldmf0 level 1: **2,102,569 B** (same as prototype).
- WP25 active-match corpus (level 1, detect off, 256 KiB chunks, ldmf on):
  unaligned 1,054,124 B, multi 2,101,927 B, blockcross 1,055,079 B,
  zeros17m 4,875 B; ldmf0 counterparts 2,105,724 / 4,198,903 / 2,103,540 /
  4,863 B.  All loly x, refdec and oracle unpack exact (python refdec also
  verified on the 21 MiB default stream and blockcross).  Raw-safety stress
  (21 MiB random with a repeated 1 MiB tail and thousands of raw chunks,
  forcing the raw-unsafe chunk to be coded): loly and oracle exact.
- Harness results with new build: `--quick` with all three decoders **20/20
  PASS**, 0 WARN/FAIL, aggregate **1,179,121 B ratio 0.7090** (baseline
  1,178,894 / 0.7088; the +227 B is blob overhead on no-match small cases);
  full 71-case `--no-oracle` **71/71 PASS**, **1,578,779 B ratio 0.1855**
  (baseline 1,577,989 / 0.1854; +790 B blob overhead); `--ldmf=off` quick
  streams are byte-identical SHA-256 to baseline and full 71/71 returns
  **1,577,989 B / 0.1854**.  Level presets 1/2 emit ldmf=0, levels 3/4/5 emit
  ldmf=1 (mixed64k streams: 16,167 / 16,163 / 15,815 / 15,818 / 15,816 B,
  all oracle OK); level 4/5 presets apply ldmf-parser 1/2 (an 8-byte-aligned
  17 MiB repeat is found by levels 4/5 and missed by level 3).
- Option/boundary checks: `--ldmf-min-len` 5..10 accept a 1024-byte span at
  17 MiB distance and 11/12 reject it (5,924 vs 6,903 B); `--ldmf-parser`
  0 misses an 8-byte-aligned span, 1/2 find it (6,905 vs 5,925 B), and
  parser 1 with `--ldmf-memory=0` clamps back to step 16; `--ldmf-memory`
  0..9 accepted; out-of-range CLI values exit 2; `--lmode=1 --ldmf=on`
  forces ldmf=0 and byte8 bit0=0 (3 MiB multi-block oracle OK, identical to
  ldmf off); `--threads=4` was a byte-identical no-op in Wave 9 (superseded
  in Wave 10); empty input emits valid
  stream with total=0 blob and decodes by loly/refdec/oracle.
- Decoder regression: `tests/run_diff.sh -- tests/decoders/loly.sh`
  **112/112 passed**; `make check` **133 checks passed**; clean `make` zero
  warnings.  Debug build (`make debug`, FPC range/overflow checks) spot
  cases (small mixed, active 17 MiB spans, mtt1, empty) clean.

### Wave 10 multithreading results (2026-12-21)

- True workers/multi-stream framing implemented as described above.  Default
  auto `--threads` (0 from the CLI) resolves to 1 for inputs <16 MiB and to
  `min(online CPUs,16,floor(len/8MiB))` otherwise; explicit 1..256 is capped
  to 16.  `mtt0` splits input round-major/thread-minor (including the final
  partial round q/r share with thread 0 getting the remainder, capped at one
  block) with independent per-thread state/H/ldmf blobs and verifies record
  counts; `mtt1` workers pull block indices through a mutex and write into
  deterministic per-block result slots.  `lolz_port.h` maps this to pthreads
  on POSIX and CRITICAL_SECTION/`_beginthreadex` on Win64 (see
  `docs/PLATFORMS.md`).
- Verification with `build/loly` (clean rebuild, 0 warnings):
  - `make check`: **133 checks passed**; `tests/run_diff.sh --
    tests/decoders/loly.sh`: **112/112 passed**.
  - `tests/encode/run_encode_diff.sh --quick` (oracle): **20/20 PASS**,
    0 WARN, 0 FAIL, 1,179,121 B -> ratio **0.7090** (matches Wave 9
    baseline; default auto resolves 1 stream on this corpus).  Full
    `--no-oracle` 71 cases: **71/71 PASS**, 1,578,779 B -> ratio **0.1855**
    (exact Wave 9 baseline).
  - `--quick --no-oracle --threads 4`: **20/20**, ratio 0.7183 (larger due to
    per-stream model resets; expected mtt0 tradeoff); `--threads 2`: **20/20**
    ratio 0.7130; `--lmode=1 --threads 4`: **20/20** ratio 0.7088.
  - Oracle acceptance: mtt0 `mt=4` on mixed/zero/text/random/raw16/DXT1
    (`--ldmf=on/off`), mtt0 multi-block 3 MiB with `--block-size=2M --dict=16M`
    at threads 1/2/4, mtt1 multi-block 3 MiB at threads 2/4 (and lmode1
    `--ldmf=on` forcing ldmf off), 34 MiB multi-stream with active per-thread
    ldmf spans (both blobs N=76, size 10,449 B ldmf-on vs 11,715 B off),
    16.3 MiB default auto (8 streams, 271,864 B), uneven final-round edges
    (`4 MiB+1` 2 streams -> records t0,t1,t0; 10 B/16 threads; 100 B/16
    threads), and empty/1-byte inputs — all decoded byte-exact by loly,
    Python refdec and original Wine oracle.  `mtt1` headers store the
    effective worker count but decoders ignore it (refdec/loly decode fresh
    inline blocks; original decoder derives its own thread count).
  - Determinism: repeated runs (3x) of mtt0 threads4, mtt1 threads4, mtt0/mtt1
    multi-block and auto produced identical SHA-256.  SIGINT during level-5
    mtt0 threads4 and mtt1 threads4 runs exited 130 with no output/temp left.
  - 8 MiB benchmark (`--no-verify --no-sync`, level 3 default auto):
    threads1 0.71 s/RSS 73 MB, threads4 0.54 s/RSS 143 MB, auto(4) 0.52 s;
    mtt1 multi-block (`--block-size=2M --dict=16M`) threads1 1.78 s vs
    threads4 0.50 s (3.6x).  Memory peaks modest for moderate inputs (auto
    16 streams on 34 MiB ~466 MB; per-thread ldmf hash budget dominates).
  - ASan+UBSan C ABI harness (scratch) over fixtures, 3 MiB multi-block,
    empty/1-byte, threads 0/2/4, lmode 0/1, ldmf on/off, detect off, cm=0/1
    direct stream calls, sink-failure and progress-cancel paths: clean, no
    leaks; TSan on mixed/3 MiB cases: clean.

### Remaining encoder work

1. Finer detector/segmentation and width hints: current selector is
   per-chunk (chunk cap from level preset, 256K..2M), uses aux=0 and simple
   statistical metrics; mixed content inside one chunk is not segmented into
   per-region types, and raw/DXT width hints are not auto-estimated.  Special
   chunks (DXT/raw types 1..7) still use guarded greedy matching rather than
   price-based optimal parsing; `gen_dxt_64k` remains a case where o1/type-0
   can beat DXT special models.
2. ldmf encoder gaps: descriptor command selection currently emits regular
   entries plus the flush command (copy-B/run encoders exist but the planner
   does not choose them yet); the finder uses a single latest grid candidate
   per 16-byte key (no hash-chain search), approximates `-lde/-ldc/-ldl` via
   grid step / memory budget / min-length threshold, and requires aligned
   grid destinations (parser level 0 step 16; 1/2 step 8/4).  ldmf spans
   restrict their chunks to type-0 (special/detected chunk types are not mixed
   with ldmf spans), and raw chunks with spans are never emitted.  Per-thread
   ldmf blobs/spans now work for mtt0 `mt>1`; `mtt1` still forces ldmf off.
3. Multithreading refinements: `mtt0` auto uses multiple streams on inputs
   >=16 MiB, which resets models per stream and can reduce compression on
   highly repetitive data (a format property; explicit `--threads=1` keeps
   single-stream output).  `mtt1` parallelism is limited by block count
   (existing block-size resolution can yield one block on moderate inputs
   unless `--block-size` is set).  Progress caches are serialised through a
   global mutex per run; per-worker ldmf hash tables dominate memory at high
   thread counts.
4. Parser/model tuning beyond the exposed knobs: `rt=2`, `-ac/-x/-al`, `-lm` extra literal models, model context
   fields (`-bm/-bc/-bll/-blr/-blo`) exposed only as fixed defaults, and
   further optimal-DP improvements (within-slice price updates, exact
   fba/fbb big-match rollback, special-model DP prices).
5. Legacy compatibility CLI/CLS bridge: the file-mode/`CLS.ini`/`arc.ini` layer is
   implemented natively in FreePascal (`src/fpc/loly_compat.pas`); a Windows CLS
   transfer worker/DLL remains future work.

## Proposed module split (original plan, for reference)

Each module is plain C99 (C89-friendly where practical), no external
libraries (the encoder uses the `lolz_port.h` thread layer for its workers),
and keeps no
mutable global state so decodes/encodes can run concurrently. Read-only
lookup tables may be `static const`. Reference docs are under `docs/re/`.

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
