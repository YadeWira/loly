# Encoder testing strategy (Wave 5 / E0, WP17)

## Purpose and strategy

`loly a` must emit lolz v22c4b streams that are interchangeable with the
original format, but need **not** be byte-identical to the original
encoder's output (see `docs/PROJECT.md`).  The encoder validation criterion is
therefore:

1. the encoder exits 0, writes a stream, and leaves the input untouched;
2. the produced stream decodes **byte-exact to the original input** with the
   modern `loly x` decoder;
3. it decodes byte-exact with the Python reference decoder
   (`tools/ref/lolz_refdec.py`);
4. it decodes byte-exact with the **original v22c4b decoder oracle**
   (`tools/oracle/oracle.sh unpack`, Wine, flock-serialized, run with
   relative filenames from a case-local cwd because the original decoder
   rejects Unix-absolute paths).

The harness (`tests/encode/run_encode_diff.sh` / `run_encode_diff.py`, see
`tests/encode/README.md` for full flags and JSON schema) applies those checks
to every case in a small deterministic corpus:

* all 28 committed inputs from `tests/fixtures/inputs/` (copied read-only to a
  scratch work dir): 0/1/2/15/16/63/64/100 B, 4/16/64 KiB, text, random,
  one-byte repeat, structured, executable-like, mixed, raw 8/16/24/32-bit
  rasters, DXT1/DXT5/DDS;
* generated edge inputs in the scratch work dir (no committed blobs):
  sizes 0, 1, 15, 64 B, 4 KiB, 64 KiB, 1 MiB × contents zero, text, random,
  repeated, mixed, DXT-like and raw-raster-like (deterministic, stdlib-only).

`--quick` selects 20 representative cases (~11 committed + 9 generated);
the default full set is 71 cases.  Per case the harness records input/stream
sizes, ratio (`stream_bytes / input_bytes`, null for empty input),
`ratio_pct`, overhead (`stream - input`), per-command timings, and PASS/FAIL
(or WARN), plus a JSON report (`<work-dir>/encode_report.json` by default).
Decoder failures are labeled separately (`loly_*`, `refdec_*`, `oracle_*`) so
an original-decoder mismatch is never confused with a loly/refdec mismatch;
`fail_by_stage` summarizes counts per stage.  Known original-decoder defects
on streams with detection disabled (`-dt0` / `--detect=off`, type 0x3e) are
classified as an explicit `oracle_unfriendly` WARN when only the oracle
fails, while loly/refdec still must pass.  The harness checks the encoder
does not modify its input file.  Empty input is valid: the original decoder
decodes a valid empty-input stream to a 0-byte file with exit 0.

## Current status (2026-12-20)

* Harness implemented in `tests/encode/`:
  `run_encode_diff.py`, executable `run_encode_diff.sh`, self-test adapter
  `oracle_encoder_adapter.sh` (calls `tools/oracle/oracle.sh pack`, no
  reference binaries in repo), and `README.md`.
* Self-tests passed: `/bin/false` placeholder → clean 20/20 `encoder_exit`
  FAIL; `cp` placeholder → clean decoder `loly_error`/`refdec_error` FAILs;
  mismatch test → separate `loly_mismatch`/`refdec_mismatch`/`oracle_mismatch`
  labels; oracle adapter (original packer under Wine) on a 10-case
  representative set including empty/1 B/15 B/64 B/1 MiB random/mixed/DXT/
  raw → **10/10 PASS** (all three decoders); `-dt0` on `fix_mixed_64k` →
  WARN (`oracle_unfriendly`, original decoder exit 5) with loly/refdec pass;
  timeout, `--no-oracle`, `--keep`, `--filter`, `--fail-fast`,
  `--level`/`--threads`/`--encoder-opt` rendering, and all generated sizes
  exercised.
* `build/loly a` at time of writing still reports
  `ERROR: ... encoder not implemented yet` (exit 1, WP16 pending).  Running
  `tests/encode/run_encode_diff.sh --quick` against the default template
  therefore reports 20/20 FAIL `encoder_exit` cleanly (exit 1, 0.07 s) and a
  valid JSON report; the harness is ready for WP16's raw/store encoder and
  for E1+ compression levels.  When `loly a` lands, run `--quick` (and then
  the oracle-enabled default full set) and expect PASS once streams roundtrip.

## Commands

```sh
# E0 smoke after loly a lands (20 cases; includes Wine oracle unpack ~60 s):
tests/encode/run_encode_diff.sh --quick
tests/encode/run_encode_diff.sh --quick --no-oracle        # Wine-free
tests/encode/run_encode_diff.sh --filter 'dxt|raw' --quick --keep
tests/encode/run_encode_diff.sh --list                     # selected cases
tests/encode/run_encode_diff.sh                            # all 71 cases

# Harness self-tests without loly a (see tests/encode/README.md):
tests/encode/run_encode_diff.sh --quick --no-oracle \
  --encoder-cmd '/bin/false <in> <out>'
tests/encode/run_encode_diff.sh --quick --no-oracle \
  --encoder-cmd 'cp <in> <out>'
tests/encode/run_encode_diff.sh \
  --filter '^(gen_empty_0|gen_zero_1|gen_text_15|gen_random_64|fix_zero_64)$' \
  --encoder-cmd 'tests/encode/oracle_encoder_adapter.sh <in> <out>'
```

The default encoder template is `build/loly a -q -f -o <out> <in>`; when
`--level`/`--threads`/`--encoder-opt` options are supplied the harness inserts
`<opts>` before `-o` (equivalent to `build/loly a -q -f <opts> -o <out> <in>`).
`--encoder-cmd` overrides it; `<in>`/`<out>` are substituted and `<opts>`
receives `--level`, `--threads` and repeatable `--encoder-opt` values.
`--timeout SEC` (default 60) bounds every external command; `--work-dir DIR`
sets scratch (default `$LOLY_ENCODE_WORK` or `/tmp/loly-encode-harness`);
`--keep` preserves per-case inputs/streams/decodes/logs; `--json-out PATH`
selects the report path.  Exit 0 iff no FAIL (WARN allowed).

### Later option/variant matrices (E1+)

Run one harness invocation per variant into separate JSON reports and
compare summary counts/ratios:

```sh
# compression levels (presets 1..5); check every stream still roundtrips
for l in 1 2 3 4 5; do
  tests/encode/run_encode_diff.sh --quick --level "$l" \
    --json-out "/tmp/loly-level$l.json"
done
# thread counts and block layout
for t in 1 2 4; do
  tests/encode/run_encode_diff.sh --quick --threads "$t" \
    --json-out "/tmp/loly-threads$t.json"
done
tests/encode/run_encode_diff.sh --quick --threads 2 --encoder-opt=--lmode=1
# model/feature toggles
tests/encode/run_encode_diff.sh --quick --encoder-opt=--ldmf=off
tests/encode/run_encode_diff.sh --quick --encoder-opt=--detect=off --no-oracle
tests/encode/run_encode_diff.sh --quick \
  --encoder-opt=--dict=16M --encoder-opt=--block-size=2M
# final full-corpus validation with Wine oracle before release
tests/encode/run_encode_diff.sh --level 3 --json-out /tmp/loly-full.json
```

For ratio comparisons against the original encoder on the same corpus, run
the oracle adapter (`--encoder-cmd
'tests/encode/oracle_encoder_adapter.sh <in> <out>'`, default packer options
`-mt1 -d16m -ldmf0`, override with `LOLY_ENCODE_ORACLE_OPTS`)
and compare the JSON `summary.ratio`/`overhead`; loly streams are not
expected to match original bytes, only to be valid and ideally smaller or
comparable across levels.  `--no-oracle` is the fast Wine-free loop; any
change touching header/framing/token/model encoding must also be run with
the oracle enabled.  Note the corpus is capped at 1 MiB (multiblock splitting
for larger block sizes is not exercised yet; extend the local generator only
if needed, without committing large blobs).
