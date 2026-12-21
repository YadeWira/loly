# loly reference decoder (`lolz_refdec.py`)

Python 3 reference decoder for **lolz v22c4b** streams. It is a standalone,
stdlib-only implementation (`python3 -I`, no third-party modules) intended to
mirror the structure of the eventual FPC+C decoder modules.

## Usage

```sh
python3 -I tools/ref/lolz_refdec.py <input.lolz> <output.bin>
```

- Exit `0`: stream decoded successfully; output is written to `<output.bin>`.
- Exit `1`: malformed/unsupported stream or I/O error; a single clear
  `decode error: ...` message is written to stderr (no traceback).
- Exit `2`: wrong command-line arguments.
- The decoder reads the whole input into memory, bounds-checks container and
  model/bitstream lengths, and never executes external programs.

## Decoder structure

The single file is organized into numbered sections (search for `# Section`):

1. **Static tables/constants** — model targets (`TGT16`, `TGT8`, `TGT7`,
   `TGT9`, `TGT32`, `TGT4`), context tables, code tables, and model reset
   templates (`TPL*`, `MODEL*`, `PAIR*`, `BIN*`).
2. **rANS primitives and models** — `Rans` byte-renormalizing rANS state
   (`threshold 0x800000`), 14-bit outcome primitive, 15-bit header/value
   primitives, 16/8/32-symbol adaptive CDF decoders, binary/price variants,
   and signed-16 helpers (`s16`).
3. **Model templates** — builders for the thread model buffers `b50`, `b58`,
   `b70`, `b78`, `b90` and the `ModelBuffer` wrapper (`u16` views).
4. **Chunk-header decoder** — `ChunkHeaderDecoder` (`0x14003afc0` /
   `0x14003b430`), including the same-type reuse context and value-tree
   decoder.
5. **LZ helper decoders** — `decode_length`, distance decoders for match
   classes 2/3, and ring/match history helpers.
5b. **ldmf (long-distance match finder)** — blob rANS model construction
   (`_ldmf_build_model`), `LdmfBlobDecoder`, descriptor state machine
   `LdmfState` (hash-ring entries, sorted buckets, staging pipeline, 8 MiB VM
   pages), and main-loop integration hooks. Includes the `LD1 =
   UINT64_MAX` no-match sentinel and copy-B `0x3ff` A-context mask.
6. **Ring buffer and main LZ decoder** — `Ring` (64 KiB paged ring), and
   `DecoderState`:
   - `_literal`, `_match`, match classes 0..15, rep MTF/history, classes
     12..15 short reps;
   - special detection models:
     - states 0/1: DXT5 alpha endpoints and 3-bit alpha indices;
     - states 2/3: DXT colour endpoint/index blocks (direct `dmX` 0..2 and
       adaptive `dmX=3`);
     - state 4: DXT3 explicit-alpha nibbles;
     - states 5..8: raw 8/16/24/32-bit graphics models (direct records,
       catch-up `Y=1`, adaptive `X=2`);
   - per-thread `ldmf` advance/save/take-match branch;
   - raw `0x3f` chunk copy path and chunk-header loop.
7. **Container framing and top-level decode** — `parse_settings` (9-byte
   packed settings), `decode_stream` for mode-0 (per-thread ldmf blob +
   round-major records) and mode-1 (`mtt1` inline blocks), validation, and
   CLI `main`.

The implementation details, exact model offsets, and Wave 2 specification
corrections are documented in `docs/re/refdec-notes.md`.

## Supported stream features

- 9-byte settings: block size, dictionary size, `mtt0`/`mtt1`, thread count,
  `cm0/cm1`, `dmX/dmY`, `gm`, `lm/rt` rejection as appropriate.
- Per-thread ldmf blob decoding/application and descriptor VM path.
- Chunk headers, raw chunks (`0x3f`), `-dt0` type `0x3e` literal-only path.
- Main LZ token grammar: literal/modelled literal decoding, all match classes
  0..15, rep-distance history, length/distance decoding.
- Detection special models: DXT1/3/5 (states 0..4) and raw graphics 8/16/24/32
  (states 5..8) including `-dmX/-dmY` direct/adaptive and `-gm` record,
  catch-up and adaptive variants.
- Multi-record/multi-thread streams, missing-zero-terminator tolerance of
  1..3 bytes after at least one record, trailing bytes ignored.
- Clean rejection of structural malformed streams (bad lengths, truncated
  streams/records/headers, record exceeding thread buffer capacity, etc.).

## Test results

All tests were run against `tools/ref/lolz_refdec.py` using the committed or
transient fixtures and oracle-generated streams.

| test set | result |
|---|---|
| Committed core fixtures (`tests/run_diff.sh -- python3 -I tools/ref/lolz_refdec.py`, 112 fixtures: 61 exact valid + 3 safe valid + 6 exact edge + 42 malformed/safe) | **112 / 112 passed** |
| Transient large fixtures (`tests/run_diff.sh --all --filter big_`, 17 fixtures: 14 exact, 2 fail, 1 safe) | **17 / 17 passed** |
| WP3 samples (`/mnt/IA_LAB/agentes/loly/work/wp3/samples`, all 23 streams mapped to known inputs) | **23 / 23 byte-exact** |
| Extra oracle-generated DXT1/DXT3/DXT5 streams (`/tmp/agent_color`, `/tmp/agent_alpha`: dm00/10/20/34, dm00..04, varied row-above/perturbed/adaptive inputs, nonzero-alpha DXT3) | **44 / 44 byte-exact** |
| Oracle raw-gm option matrix (`-gm00/01/10/11/20/21` across raw8/16/24/32, `/tmp/wp9_gm_matrix`) | **24 / 24 byte-exact** |

Exact committed fixture expectations include:
- 61 valid `exact` fixtures + 3 `safe` original-decoder-defect streams
  (`-lm1`, `-lm4`, `-rt1`: clean failure accepted), 6 tolerated edge cases and
  42 malformed fixtures (`fail` clean nonzero exit; `safe` may cleanly reject
  or reproduce exact bytes; the malformed/safe tier includes `safe` entries
  that may either cleanly reject or decode byte-exact).
- `-dt0` streams decode byte-exact to the input even though the original
  decoder crashes on them (the reference decoder implements the packer's
  literal-only convention for states 9..13).

### Notes on limitations

- Original decoder defects (`-lm1/-lm4`, `-rt1`, `-dt0`, malformed inputs) are
  handled by clean rejection or exact decoding as required by the corpus;
  the decoder does not intentionally crash/hang.
- The decoder is pure Python and optimized for clarity/correctness rather than
  speed; the 21 MiB ldmf fixtures decode in ~1 s and 6 MiB mixed fixtures in
  ~30 s in this environment.
- No fixture hashes are special-cased; all behavior is decoded from the stream.
