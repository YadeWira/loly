# Benchmark harness: loly vs original lolz v22c4b

`tools/bench/compare_lolz.py` (and the `compare_lolz.sh` wrapper, which runs
it with `python3 -I`) is a deterministic, stdlib-only benchmark comparing the
current `build/loly` encoder/decoder with the original v22c4b binaries
(`lolz_x64.exe` packer and `cls-lolz_x64.exe` decoder) driven under Wine via
`tools/oracle/oracle.sh`.

It measures stream sizes/ratios, encode and decode wall times, round-trip
verification with both decoders, and whether the original decoder accepts
loly-produced streams.  It writes a JSON report and a Markdown report.

Authoritative results and measurement caveats: `docs/BENCHMARKS.md`.

## Quick start

```sh
# build loly first (make), then:
tools/bench/compare_lolz.sh --quick --no-oracle        # Wine-free smoke run
tools/bench/compare_lolz.sh --quick                    # quick corpus + oracle
tools/bench/compare_lolz.sh                            # full corpus + oracle

# full campaign (Wave 11 report, 2026-12-21) written to a scratch work dir:
tools/bench/compare_lolz.sh \
  --corpus full --levels 1,3,5 --threads 1 \
  --detect-off-level 3 --ldmf-off-level 3 --mt-level 3 --mt-threads 4 \
  --work-dir /mnt/IA_LAB/agentes/loly/work/wp31/bench \
  --json-out /mnt/IA_LAB/agentes/loly/work/wp31/bench/bench_report.json \
  --md-out   /mnt/IA_LAB/agentes/loly/work/wp31/bench/bench_report.md
```

The script never modifies sources, fixtures, or reference binaries.  It does
not commit/push anything.

## Corpus (`--corpus`)

| preset | cases | contents |
|---|---:|---|
| `full` (default) | 35 | all 28 committed `tests/fixtures/inputs/*.bin` (read-only) + 7 generated inputs |
| `fixtures` | 28 | committed fixture inputs only |
| `generated` | 7 | generated inputs only |
| `quick` | 14 | representative fixtures + the 1 MiB generated cases |
| `oracle` | 13 | the curated subset paired with the original packer |

Generated inputs are deterministic (stdlib-only generators matching
`tests/gen_corpus.py` contents) and written to `<work-dir>/inputs/`:

- `gen_text_1m`, `gen_mixed_1m`, `gen_zero_1m`, `gen_repeat_1m`,
  `gen_random_1m` (1 MiB each: words/lines text, mixed sections, zeros,
  61-byte periodic repeat, SHAKE-256 random);
- `gen_text_4m`, `gen_mixed_4m` (4 MiB multi-MiB cases).

Fixture case names are `fix_<stem>` (e.g. `fix_text_64k`, `fix_dxt1_32k`).
`--filter REGEX` applies a case-insensitive `re.search` filter to case names;
`--list` prints the selected cases without running them.

## Encoder variants

loly (`build/loly a ...`, timed with `--no-verify --no-sync`).  The default
variant set is built from the flags below and always passes an explicit
`--threads` value to the baseline level variants so the ratio baseline stays
deterministic on machines with many CPUs / inputs >= 2 MiB:

- `--levels` (default `1,3,5`, `--threads` default `1`): one variant per
  level, `loly_l<N>` with `--level=<N> --threads=<threads>` (`--threads=0`
  selects auto);
- detect-off variant: `loly_l<detect-off-level>_dt0` with
  `--level=<N> --detect=off --threads=<threads>` (default level 3);
- ldmf-off ablation: `loly_l<ldmf-off-level>_ldmf0` with
  `--level=<N> --ldmf=off --threads=<threads>` (default level 3;
  `--ldmf-off-level 0` disables it);
- multithread variants (default `--mt-level 3 --mt-threads 4`):
  - `loly_l<mt-level>_t<mt-threads>` with
    `--level=<N> --threads=<T>` (`mtt0` interleaved shared-stream blocks; it
    splits into `T` per-thread streams even for small inputs, resetting models
    per stream, so ratios on small files can be worse);
  - `loly_l<mt-level>_mtt1_t<mt-threads>` with
    `--level=<N> --lmode=1 --threads=<T>` (`mtt1` independent blocks; the
    format forces ldmf off);
  - `--mt-threads 0` disables both.

For arbitrary variants, pass repeatable `--variant NAME=ARGS` (for example
`--variant 'loly_l4_auto=--level=4 --threads=0'`); `--variant-label
NAME=LABEL` overrides a display label.  `--variant` replaces the automatic
set entirely.  Config JSON records each variant's `name`, `label`, `args`
(and `level` for built-ins).

Original packer (`tools/oracle/oracle.sh pack in out [opts...]`), on the
curated oracle subset:

| variant | options | cases |
|---|---|---|
| `orig_default` | `-mt1 -d16m` | all 13 oracle-subset cases |
| `orig_ldmf0` | `-mt1 -d16m -ldmf0` | all 13 oracle-subset cases |
| `orig_ldmf1` | `-mt1 -d16m -ldmf1` | `fix_mixed_64k`, `gen_mixed_1m` |
| `orig_mtt0_mt3_d64m` | `-mtt0 -mt3 -d64m` | `fix_mixed_64k`, `gen_mixed_1m` |
| `orig_mtt1` | `-mtt1 -mt1 -d16m` | `fix_mixed_64k`, `fix_text_64k` |

Note: the original packer validates/clamps dictionary and block size against
the input size, and `-mtt1` forces `ldmf=0` (see `docs/re/encoder-options.md`,
`docs/PROJECT.md`).  The oracle subset covers text, mixed, structured, exe,
raw32, dxt1, dxt5, random, zero/1 MiB cases and the 4 MiB mixed case.

## Metrics and timing methodology

Per stream:
- `stream_bytes`, `sha256`, ratio = `stream_bytes / input_bytes` (empty input
  has no ratio);
- loly encode wall time = best of `--runs` (default 3) runs for inputs up to
  `--large-bytes` (default 2 MiB) and best of `--runs-large` (default 1) above
  that; command uses `--no-verify --no-sync -q -f`, isolating codec + CLI
  work from round-trip verification and fsync;
- loly decode wall time = best of the same run count with
  `build/loly x --no-sync -q -f -o <tmp> <stream>` (decoder is single-threaded;
  the CLI derives `mtt0` stream count / `mtt1` block count from the stream
  header);
- original packer/decoder wall time = single run under Wine (includes Wine
  process startup; `oracle.sh version` is measured twice at start as a
  startup baseline and recorded in the report);
- every decoded output (from both decoders) is compared by size + SHA-256
  with the original input; inputs are checked unchanged after each case;
- stream headers are inspected with `build/loly info --json` (dict, block,
  ldmf, lmode, threads);
- with `--oracle` (default) and `--oracle-verify` (default), loly streams on
  representative cases are also unpacked by the original decoder and compared
  (`--no-oracle-verify` skips this); original packer streams are decoded by
  both `loly x` and `oracle.sh unpack`.

The Python reference decoder (`tools/ref/lolz_refdec.py`) is **not** used for
timing.  Oracle pack/unpack calls use relative filenames from a temporary
working directory because the original decoder rejects Unix-absolute paths;
`oracle.sh` serializes Wine calls with `flock`.  Temp decoded outputs and
Wine temp dirs are removed after each case; streams are saved under
`<work-dir>/streams/<case>/<variant>.lolz` (use `--clean-streams` to delete
streams/inputs after reports are written).

## Options

`--corpus {full,quick,fixtures,generated,oracle}`, `--filter REGEX`,
`--levels LIST`, `--detect-off-level N`, `--threads N` (baseline variant
thread count, default 1, 0 = auto), `--ldmf-off-level N` (default 3, 0 =
disable), `--mt-level N`, `--mt-threads N` (defaults 3 / 4, 0 disables the
multithread variants), `--variant NAME=ARGS` (repeatable, overrides the
automatic variant set), `--variant-label NAME=LABEL` (repeatable),
`--runs N`, `--runs-large N`, `--large-bytes N`, `--timeout SEC`,
`--work-dir DIR`, `--json-out PATH`, `--md-out PATH`, `--loly PATH`,
`--oracle-sh PATH`, `--fixtures-dir DIR`, `--oracle` / `--no-oracle`
(enable/disable Wine work; default enabled), `--no-oracle-verify`,
`--clean-streams`, `--list`, `--help`.

Notes:
- `--oracle` is the enable switch (mutually exclusive with `--no-oracle`);
  the wrapper script path is `--oracle-sh` (default
  `tools/oracle/oracle.sh`) to avoid the name clash with the existing
  encoder harness's `--oracle PATH` convention.
- Default work dir is `$LOLY_BENCH_WORK` or `/tmp/loly-bench`; reports default
  to `<work-dir>/bench_report.json` and `<work-dir>/bench_report.md`.
- Exit status: 0 if all local loly encodes/decodes/verifications and original
  packer operations succeeded; 1 otherwise; 2 on usage errors.  Original
  decoder acceptance failures are recorded in the report as notes (known
  original decoder defects such as `-dt0` stream crashes are not local
  benchmark failures) rather than aborting the run.
