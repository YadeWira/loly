# Encoder verification harness (Wave 5 / E0, WP17)

`tests/encode/` validates whatever `loly a` emits by checking that every
produced stream round-trips byte-for-byte through **three independent
decoders**: the modern `loly x` decoder, the Python reference decoder
(`tools/ref/lolz_refdec.py`), and the **original v22c4b decoder oracle**
(`tools/oracle/oracle.sh unpack` under Wine).  Stream bytes are *not*
compared with the original encoder's bytes: per `docs/PROJECT.md`, format
compatibility is "the original decoder reconstructs the input".

This harness is independent of the encoder implementation: it drives any
command template and validates the output format.  It is used first for the
minimal raw/store encoder (`build/loly a`, WP16) and then for compression
levels/options (E1+).

## Files

| path | purpose |
|---|---|
| `run_encode_diff.sh` | executable wrapper: `exec python3 -I run_encode_diff.py "$@"` |
| `run_encode_diff.py` | harness: corpus materialization, encoder run, 3 decoders, comparison, metrics, PASS/WARN/FAIL, JSON report (stdlib only) |
| `oracle_encoder_adapter.sh` | self-test adapter: encodes with the original packer via `tools/oracle/oracle.sh pack` (no reference binaries in the repo); used to validate the harness PASS logic before/alongside `loly a` |
| `README.md` | this document |

No generated corpus files or reference binaries are committed.  Committed
`tests/fixtures/inputs/*.bin` files are copied into a private scratch run
directory per case (never modified); generated inputs are written there too.

## Quick start

```sh
# default encoder template: build/loly a -q -f -o <out> <in>
tests/encode/run_encode_diff.sh --quick

# pick a level/threads/preset options (inserted at <opts>):
tests/encode/run_encode_diff.sh --quick --level 1
tests/encode/run_encode_diff.sh --quick --level 4 --threads 4 --encoder-opt=--ldmf=on

# Wine-free (skip original decoder oracle; loly + refdec only):
tests/encode/run_encode_diff.sh --quick --no-oracle

# filter case names (re.search, case-insensitive) and tune scratch/timeout:
tests/encode/run_encode_diff.sh --filter 'dxt|raw' --no-oracle --timeout 30 --keep

# custom encoder command (e.g. self-test with the original packer adapter):
tests/encode/run_encode_diff.sh --quick \
  --encoder-cmd 'tests/encode/oracle_encoder_adapter.sh <in> <out>'

# full committed+generated corpus (71 cases), keep files and custom JSON:
tests/encode/run_encode_diff.sh --keep --json-out /tmp/report.json
```

All flags: `--encoder-cmd TEMPLATE`, `--level N`, `--threads N`,
`--encoder-opt OPT` (repeatable; a value starting with `-` can be given as
`--encoder-opt=--dict=16M` or `--encoder-opt --dict=16M`), `--quick`,
`--filter REGEX`, `--no-oracle`, `--no-refdec`, `--timeout SEC` (default 60),
`--work-dir DIR`, `--keep`, `--json-out PATH`, `--list`, `--verbose`,
`--fail-fast`, `--loly PATH`, `--refdec PATH`, `--oracle PATH`,
`--fixtures-dir DIR`, `--help`.

Exit code: `0` when no case FAILed (WARN is allowed), `1` if any case FAILed,
`2` on usage errors or an empty selection.

### Encoder command template

The template is split shell-style (`shlex`) and run with cwd = repository
root.  `<in>` and `<out>` are substituted with absolute paths in the scratch
case directory; `<opts>` expands to the options from `--level`, `--threads`
and `--encoder-opt` (in that order).  The default template is exactly
`build/loly a -q -f -o <out> <in>`; when extra options are requested (and
`--encoder-cmd` is not given), the harness uses
`build/loly a -q -f <opts> -o <out> <in>`, inserting the option tokens before
`-o`.  A custom `--encoder-cmd` template must contain an `<opts>` token if
options are supplied.

Example later E1+ templates:

```sh
--encoder-cmd 'build/loly a <opts> -q -f -o <out> <in>'
--encoder-cmd 'build/loly a -q -f -o <out> <in> --threads=2'   # no <opts>
```

## Corpus

Two sources are combined, each case copied/generated into
`<work-dir>/run-<timestamp>-<pid>/cases/<case>/`:

1. **Committed fixtures** — all 28 files from `tests/fixtures/inputs/`
   (`fix_<stem>`, e.g. `fix_zero_64`, `fix_dxt1_32k`, `fix_dds_dxt1_8320`,
   `fix_mixed_64k`, `fix_raw32_64k`).  They cover 0/1/2/15/16/63/64/100 B,
   4/16/64 KiB, text, random, one-byte repeat, structured, ELF/EXE-like,
   mixed, raw 8/16/24/32-bit rasters, DXT1/DXT5/DDS.  Existing fixtures are
   reused read-only; the harness copies each one before encoding and checks
   the input is unchanged after encoding.
2. **Generated edge cases** — deterministic (stdlib only) inputs in the
   scratch work directory, `gen_<content>_<size>`:
   * sizes: empty (`gen_empty_0`), 1 B, 15 B, 64 B, 4 KiB, 64 KiB, 1 MiB;
   * contents: `zero`, `text`, `random` (SHAKE-256), `repeated` (periodic
     pattern), `mixed` (zero+text+random+structured quarters), `dxt`
     (DXT1-like 8-byte blocks with smooth endpoints/index patterns), `raw`
     (RGBA-like gradient raster rows).
   Sizes are capped at 1 MiB; no large blobs are committed.

Selectors:

| mode | cases | contents |
|---|---|---|
| `--quick` | **20** | 11 committed fixtures (`zero_1/64/4k/64k`, `text_64k`, `random_64k`, `mixed_64k`, `dxt1_32k`, `dxt5_16k`, `raw16_32k`, `raw32_64k`) + 9 generated (`empty`, `zero_1`, `text_15`, `random_64`, `repeated_4k`, `mixed_64k`, `dxt_64k`, `raw_64k`, `random_1m`) |
| default (no `--quick`) | **71** | all 28 committed + 43 generated (7 contents × 6 non-empty sizes + empty) |

`--list` prints the selected cases without running anything.  `--filter`
matches case names (for example `--filter '^gen_'`, `--filter 'dxt|raw'`).

## Per-case checks and verdicts

For each case:

1. **Encoder**: run with `--timeout`; require exit 0, a regular output stream
   file, and that the input file bytes were not modified.
2. **loly decoder**: `build/loly x -q -f -o <dec> <stream>`, require exit 0
   and byte-identical output to the original input.
3. **refdec** (unless `--no-refdec`): `python3 -I tools/ref/lolz_refdec.py
   <stream> <dec>`, require exit 0 and byte-identical output.
4. **Original decoder oracle** (unless `--no-oracle`): copies the stream into
   `<case>/oracle/packed.lolz`, then runs `tools/oracle/oracle.sh unpack
   packed.lolz out.bin` with cwd `<case>/oracle` (relative filenames are
   required: the original decoder returns exit 255 on Unix-absolute paths;
   `oracle.sh` serializes Wine calls with `flock`), require exit 0 and
   byte-identical output.  Known-good: an empty input stream decodes to a
   0-byte output file with exit 0.
5. **Metrics**: per case `in_bytes`, `stream_bytes`, `ratio =
   stream_bytes / input_bytes` (`null` for empty input), `ratio_pct`,
   `overhead = stream_bytes - input_bytes`, and timings in ms per command
   (`encoder`, `loly`, `refdec`, `oracle`, `case_ms`).

Decoder result statuses are `pass`, `mismatch`, `error`, `timeout`,
`missing_output` (or `skipped`).  Verdicts:

| verdict | condition |
|---|---|
| `PASS` | encoder ok, input unchanged, all enabled decoders pass |
| `WARN` | encoder ok and all enabled decoders except the **original oracle** pass, the oracle fails, and the encoder command/options include a known **oracle-unfriendly** setting: detection disabled (`-dt0` / `--detect=off`), whose type-0x3e streams crash the original decoder (documented original defect, see `tests/README.md` / `docs/re/stream-format.md` §6).  The warning is shown and recorded, never silently ignored. |
| `FAIL` | encoder failed/timed out/no output/modified input, or loly/refdec failed, or the oracle failed in a non-oracle-unfriendly case |

Failures are labeled by stage/decoder and kept distinct in the JSON report
and human output: `encoder_exit`, `encoder_timeout`, `encoder_no_output`,
`input_modified`, `loly_mismatch`/`loly_error`/`loly_timeout`/
`loly_missing_output`, `refdec_*`, `oracle_mismatch`/`oracle_error`/
`oracle_timeout`/`oracle_missing_output`.  Summary field `fail_by_stage`
counts failures for `encoder`, `loly`, `refdec`, `oracle` separately, so an
original-decoder mismatch is clearly distinguishable from a loly/refdec
mismatch.  Mismatches record expected/got sizes, output SHA-256 and first
differing byte offset.

Human output prints one `PASS`/`WARN`/`FAIL` line per case (with sizes,
ratio, overhead, timings, and failure reasons/warnings), a `SUMMARY` line
(counts, aggregate sizes/ratio/overhead over `encoded_cases`, total timings
and wall time) and the JSON report path.  The JSON report contains settings,
decoder commands/paths, metrics definition, every case result (`encoder`,
`metrics`, `decoders`, `failure_reasons`, `warnings`, `oracle_unfriendly`),
and `summary`.  By default it is written to
`<work-dir>/encode_report.json` (override with `--json-out`); the per-case
scratch directory is deleted after the run unless `--keep` is given.

Default `--work-dir` is `$LOLY_ENCODE_WORK` or `/tmp/loly-encode-harness`.
`--timeout` applies to each external command (encoder and each decoder);
default 60 s (Wine unpack is ~1.5–3.5 s per file; original packer via the
adapter ~1.5 s).  Oracle `--no-oracle` is Wine-free (loly + refdec only).

## Self-testing the harness (before/without `loly a`)

No reference binaries are copied into the repository; the original binaries
remain in `/mnt/IA_LAB/agentes/loly/ref` and are reached via
`tools/oracle/oracle.sh`.

```sh
# 1. Failing placeholder encoder: clean all-encoder_exit FAIL, exit 1
tests/encode/run_encode_diff.sh --quick --no-oracle \
  --encoder-cmd '/bin/false <in> <out>'

# 2. Copy placeholder: encoder "succeeds", decoders fail cleanly with labeled
#    loly_error/refdec_error (no crashes/hangs), exit 1
tests/encode/run_encode_diff.sh --filter 'gen_empty_0|gen_zero_1' --no-oracle \
  --encoder-cmd 'cp <in> <out>'

# 3. Reference encoder adapter (original packer under Wine; -mt1 -d16m -ldmf0):
#    validates PASS across loly + refdec + original oracle and metrics.
tests/encode/run_encode_diff.sh \
  --filter '^(fix_zero_64|fix_dxt1_32k|gen_empty_0|gen_zero_1|gen_text_15|gen_random_64|gen_mixed_64k|gen_dxt_64k|gen_raw_64k|gen_random_1m)$' \
  --encoder-cmd 'tests/encode/oracle_encoder_adapter.sh <in> <out>'

# 4. Oracle-unfriendly WARN classification (original packer with -dt0):
tests/encode/run_encode_diff.sh --filter '^fix_mixed_64k$' --timeout 30 \
  --encoder-cmd 'tests/encode/oracle_encoder_adapter.sh <in> <out> -dt0'
```

`oracle_encoder_adapter.sh <in> <out> [extra packer options...]` stages the
input in a temp cwd, calls `oracle.sh pack in.bin out.lolz` with explicit
default options `-mt1 -d16m -ldmf0` (override via
`LOLY_ENCODE_ORACLE_OPTS='...'`), and copies the result to `<out>`.
`-ldmf0` is used because the original packer page-faults on empty input with
default ldmf1; with `-ldmf0` it emits a valid 23-byte stream.

WP17 self-test results (2026-12-20):

* `/bin/false` placeholder: 20/20 FAIL `encoder_exit`, exit 1 in ~0.07 s.
* `cp` placeholder: 3/3 FAIL with `loly_error` + `refdec_error`, exit 1.
* Mismatch test (fixed 64-zero stream emitted for other input): all three
  decoders reported `loly_mismatch`/`refdec_mismatch`/`oracle_mismatch`
  separately.
* Oracle adapter representative set (10 cases incl. empty, 1 B, 15 B, 64 B,
  1 MiB random, mixed, DXT, raw, committed DXT1/zero): 10/10 PASS, exit 0,
  with loly/refdec/oracle all `pass`.
* Oracle-unfriendly test (`-dt0` on `fix_mixed_64k`): WARN (`oracle_unfriendly`,
  original decoder exit 5 page fault), loly/refdec pass, exit 0.
* Timeout / `--no-oracle` / `--keep` / `--filter` / `--fail-fast` /
  `--level`/`--threads`/`--encoder-opt` placeholder rendering and all 43
  generated-input sizes were exercised.

## Using it for E1+ (compression levels/ratios)

Each level/option variant is a separate harness run; compare JSON reports
or summary ratios, never require byte-identical encoder output.

```sh
for l in 1 2 3 4 5; do
  tests/encode/run_encode_diff.sh --quick --level "$l" \
    --json-out "/tmp/loly-level$l.json"
done
# threads/layout variants:
for t in 1 2 4; do
  tests/encode/run_encode_diff.sh --quick --threads "$t" \
    --json-out "/tmp/loly-threads$t.json"
done
tests/encode/run_encode_diff.sh --quick --encoder-opt=--lmode=1 --threads 2
# feature/option toggles:
tests/encode/run_encode_diff.sh --quick --encoder-opt=--ldmf=off
tests/encode/run_encode_diff.sh --quick --encoder-opt=--detect=off --no-oracle
tests/encode/run_encode_diff.sh --quick --encoder-opt=--dict=16M --encoder-opt=--block-size=2M
```

For a quick sanity check, summary `ratio = sum(stream_bytes) /
sum(input_bytes)` (over cases that produced a stream) and `overhead` are in
the JSON and printed on the `SUMMARY` line.  For full runs use no `--quick`
(71 cases) before final validation.  `--no-oracle` keeps iteration fast;
run with the oracle (default) for any format-affecting change (header,
framing, new token/model paths).  To compare against the original encoder's
ratio on the same corpus, run the oracle adapter (`-mt1 -d16m -ldmf0` or set
`LOLY_ENCODE_ORACLE_OPTS` to explicit packer options) and compare JSON
`summary` fields; the adapter measures the original packer, not loly.
`--encoder-opt=--detect=off` is reported as WARN because the original
decoder itself crashes on type-0x3e streams; use `--no-oracle` for such
runs if you do not want the warning noise.
