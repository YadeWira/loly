# WP23 — encoder differential/robustness fuzz notes

> Historical note: measurements in this report were taken on the Wave 7 snapshot
> (version string `0.1.0` before the 0.2.0 release bump); the tool remains current.

Scope: Wave 7 bounded differential/robustness fuzz campaign against the new C
compressing encoder (`build/loly a`, Wave 6) and reusable tooling for future
encoder versions.  No `src/c/` file, existing `tests/extra/*`, `tests/encode/*`,
`tests/fixtures/*`, or existing `docs/re/*` file was modified.

New deliverables:

| path | purpose |
|---|---|
| `tests/extra/encode_fuzz.py` | Python 3 stdlib-only deterministic encoder/multi-decoder fuzz and CLI smoke tool |
| `docs/re/encode-fuzz-notes.md` | this document |
| `/mnt/IA_LAB/agentes/loly/work/wp23/` | scratch/report area: final `encode_fuzz_report.json` (827 KB) and `encode_fuzz_summary.txt` (3 KB); no huge inputs or case temp dirs remain |

All tool invocations use `python3 -I` (isolated mode; no third-party
packages, no external files, no reference-binary modifications).  The fixed
default seed is **230023**.

## Campaign result (2026-12-21)

Command (default Loly, default edge suite, 120 random fuzz cases, default
24-case oracle subset, determinism on, 9 CLI checks):

```sh
cd /home/forum/git/loly
python3 -I tests/extra/encode_fuzz.py --seed 230023 --cases 120 --quiet
```

Tested build:

- `/home/forum/git/loly/build/loly`, SHA-256
  `7c0e58f5982897b52fa41ac4719289ba25f455796e2f71f8e57d03556cd5c3dd`
- `loly 0.1.0 (lolz v22c4b stream format)`, codec core `0.1.0`
  (capabilities `decode encode inspect`), FreePascal 3.2.2 x86_64-Linux release
- Linux 6.12.122+deb13-amd64, Python 3.13.5, stdout/JSON report timestamp
  2026-12-21T06:07:33Z -> 06:10:53Z

Results (all three decoders enabled on the corresponding subset):

| metric | result |
|---|---:|
| encode cases planned / run | **167 / 167** (120 random fuzz + 47 fixed edge cases) |
| PASS / WARN / FAIL | **167 / 0 / 0** (100.0% PASS) |
| failures by stage | encoder 0, determinism 0, loly 0, refdec 0, oracle 0, temp 0 |
| encoder failures / crashes / timeouts | 0 / 0 / 0 |
| input modified during run | 0 cases |
| leftover `.loly-tmp-*` | **0** across all cases and CLI checks |
| determinism (re-encode same input+options) | **167 / 167 checked, 167 byte-identical, 0 different** |
| original Wine oracle | **24 checked, 24 PASS, 0 FAIL, 0 warnings** (143 skipped by subset) |
| CLI smoke checks | **9 PASS, 0 FAIL, 0 SKIP** |
| total wall time | ~**200.2 s** (Wine oracle ~76.8 s, Python refdec ~86.6 s) |

Aggregate byte metrics over all 167 encode cases:

- input bytes: **144,363,804 B** (~137.7 MiB); non-empty cases only:
  144,363,804 B (all three empty inputs are included with 0 input bytes)
- stream bytes: **8,937,998 B** (8,937,945 B for non-empty inputs)
- aggregate `stream/input`: **0.061913 (6.191%)**; overhead **-135,425,806 B**
  (low ratio is dominated by the 2/4/8/16 MiB zero/repeat boundary stress cases)
- per-case ratio distribution (non-empty): min **0.00025** (16 MiB zeros),
  median **0.301294**, max **29.0** (1-byte input -> 29-byte stream)
- worst ratio among inputs >= 64 KiB: **1.000458** (`edge_random_64k_fallback`,
  65,536 B -> 65,566 B, 30 B overhead); 2 MiB random fallback
  `edge_2m_exact_random_fallback`: 2,097,152 B -> 2,097,182 B
  (ratio 1.000014, 30 B overhead)
- tiny expected overhead: 1 B -> 29 B (28 B overhead), 2 B -> 30 B;
  empty input -> 23 B (default mtt0) / 15 B (`--lmode=1`)

Timings (wall, process startup + CLI verification where applicable; per-stage
summary from the report):

| stage | count | total ms | mean ms | median ms | max ms |
|---|---:|---:|---:|---:|---:|
| encoder (first encode, incl. normal verify/fsync where not `--no-verify`) | 167 | 14,632.1 | 87.6 | 50.8 | 983.6 |
| encoder determinism re-encode | 167 | 11,660.7 | 69.8 | 24.7 | 981.5 |
| loly `x` decode | 167 | 6,616.4 | 39.6 | 21.4 | 395.3 |
| Python refdec | 167 | 86,610.2 | 518.6 | 167.4 | 5,282.3 |
| original Wine oracle | 24 | 76,844.8 | 3,201.9 | 3,174.9 | 3,536.9 |

Aggregate first-encode throughput is **9.409 MiB/s** using process wall time
(including file I/O, verification and fsync; the pure C codec is faster).
A separate 2 MiB manual timing spot check on this machine gave ~0.05 s for
zeros, ~0.06 s for highly repetitive text, ~0.81 s for random fallback, ~0.32 s
for 16 MiB zeros; this isn't a benchmark, just scale for future campaign sizing.

### Boundary/edge results (selected, all three decoders + determinism PASS)

| edge case | input | options (abbreviated) | stream | ratio |
|---|---:|---|---:|---:|
| `edge_empty_default` | 0 B | default | 23 B | n/a |
| `edge_empty_lmode1` | 0 B | `--lmode=1 --no-verify` | 15 B | n/a |
| `edge_1_zero_default` / `edge_1_zero_lmode1` | 1 B | default / `--lmode=1` | 29 B | 29.0 |
| `edge_2m_exact_zero_bs2m` | 2,097,152 B | `--level=2 --dict=16M --block-size=2M --lmode=0` | 624 B | 0.000298 |
| `edge_2m_minus1_mixed_bs2m` | 2,097,151 B | `--block-size=2M` | 36,527 B | 0.017417 |
| `edge_2m_plus1_mixed_bs2m` | 2,097,153 B | `--block-size=2M --detect=off` | 28,470 B | 0.013576 |
| `edge_2m_plus1_zero_lmode1_bs2m` | 2,097,153 B | `--lmode=1 --block-size=2M` | 638 B | 0.000304 |
| `edge_2m_exact_random_fallback` | 2,097,152 B | `--block-size=2M` | 2,097,182 B | 1.000014 |
| `edge_4m_exact_repeats_lmode1_bs4m` | 4,194,304 B | `--lmode=1 --block-size=4M` | 1,416 B | 0.000338 |
| `edge_4m_minus1_mixed_bs4m` | 4,194,303 B | `--block-size=4M` | 29,554 B | 0.007046 |
| `edge_4m_plus1_zero_bs2m` | 4,194,305 B | `--block-size=2M` | 1,145 B | 0.000273 |
| `edge_8m_exact_zero_default` | 8,388,608 B | default | 2,158 B | 0.000257 |
| `edge_8m_minus1_repeats_dict16m` | 8,388,607 B | `--dict=16M` | 2,176 B | 0.000259 |
| `edge_8m_plus1_zero_lmode1_bs2m` | 8,388,609 B | `--lmode=1 --block-size=2M` | 2,465 B | 0.000294 |
| `edge_16m_exact_zero_level1` | 16,777,216 B | `--level=1` | 4,200 B | 0.000250 |
| `edge_16m_minus1_repeats_dict16m_bs2m` | 16,777,215 B | `--dict=16M --block-size=2M` | 4,230 B | 0.000252 |
| `edge_16m_plus1_zero_lmode1_dict16m_bs2m` | 16,777,217 B | `--lmode=1 --dict=16M --block-size=2M` | 4,901 B | 0.000292 |
| `edge_6m_raw2m_zeros2m_repeat2m_bs8m` | 6,291,456 B | `--dict=16M --block-size=8M --lmode=0 --no-verify` | 2,098,316 B | 0.333518 |
| `edge_dict_wrap_16m128k_dict16m_bs2m` | 16,908,288 B | `--dict=16M --block-size=2M --lmode=0 --detect=off` | 70,486 B | 0.004169 |

`edge_6m_raw2m_zeros2m_repeat2m_bs8m` specifically puts an incompressible
2 MiB chunk (raw type-0x3f fallback), a 2 MiB zero chunk (coded LZ), and a
repeat of the first random chunk in one shared 6 MiB block/record.  It checks
raw-fallback model/history/ring rollback followed by coded and repeated chunks.
I also manually spot-checked a 6 MiB input with this same chunk layout through
the original Wine oracle once: exit 0, byte-exact.  It is not part of the
default 24-case oracle subset because that subset favors smaller streams.

`edge_dict_wrap_16m128k_dict16m_bs2m` is >16 MiB with `--dict=16M`; a 64 KiB
deterministic block at offset 0 is repeated at offset 16 MiB (distance exactly
16 MiB) and again just after that (distance >16 MiB), with zeros in between.
This exercises the lazy-page dictionary ring boundary/wrap and codepath for
input larger than the configured dictionary unit.  Decoded byte-exact by loly
and refdec.

## Coverage of the 167 encode cases

- **Random fuzz:** 120 deterministic cases.  Content classes rotate across
  `zeros`, `onebyte`, `repeats`, `small_alpha`, `text_like`, `random`,
  `structured`, `elf_like`, `pe_like`, `dxt1_like`, `dxt5_like`, `raw8`,
  `raw16`, `raw24`, `raw32`, `mixed` (8-10 cases per class, plus edge suite).
  Sizes span 0 B through 2 MiB boundaries (0, 1, 2, 3, 4, 15/16/63/64/65,
  ... 4 KiB, 16/64/256/512 KiB, 1 MiB +/-1, 2 MiB -1/2M/+1 exact); three
  empty inputs overall (edge default, edge lmode1, one fuzz zeros).
- **Fixed edge suite:** 47 cases covering empty/1 B/tiny header-size sweep;
  2/4/8/16 MiB exact and +/-1 boundaries; `--block-size=2M`/`4M`/`8M`
  multi-block; dict wrap >16 MiB with 16M dict; raw fallback and raw-fallback
  rollback with later chunks; synthetic DXT1/DXT5 blocks; raw 8/16/24/32
  patterns; structured/text/ELF/PE/random/small-alphabet data; option-preset
  and all-option matrices.
- **Options exercised (counts over 167 cases):**
  - `--level`: 1=23, 2=17, 3=34, 4=16, 5=15; omitted on the rest (default 3)
  - `--lmode`: 0=33, 1=57 explicit
  - `--detect`: `on`/`1`=47, `off`/`0`=40 explicit; omitted otherwise
  - `--dict`: 16M=35, 32M=12, 64M=13, 128M=9, 256M=15 explicit
  - `--block-size`: 2M=27, 4M=22, 8M=12, 16M=20 explicit
  - `--threads`: 1=20, 2=26 explicit (validated/accepted)
  - `--no-verify` set on 66 cases; most remaining cases use normal loly
    verification inside `loly a`
  - `--ldmf`: on/1=27, off/0=28 explicit, with `--ldmf-min-len`,
    `--ldmf-memory`, `--ldmf-parser` variants
  - `--parser-paths`: 1/2/3/4/8/16; `--oh` 8..14 and matching `--os`;
    `--fba`/`--fbb` 0..4096 variants
  - values use both `--option=value` and separate `--option value` spellings
    (space-separated grammar specifically checked in CLI smoke).
- **Oracle subset:** deterministic, stratified by content.  The default
  24-case selection includes priority edge cases (empty default/lmode1,
  1 B default/lmode1, 64 B zero, DXT1/DXT5, raw8/16/24/32, random fallback,
  text, structured, ELF/PE, small-alpha, both all-option lmode cases) plus 5
  fuzz cases.  Selection is capped by `--oracle-cases`; `--oracle` selects
  every case (or a specified count if `--oracle-cases` is also given);
  `--no-oracle` disables Wine completely.  Wine decoding is serialized by
  `oracle.sh`'s flock and runs in a private case subdirectory with relative
  paths (`packed.lolz`, `out.bin`).
- **CLI smoke checks (9/9 PASS):**
  1. `--dry-run --stats --json`: exit 0, 2 parsed JSON lines, `dry_run:true`,
     `verify_ms:0`, valid positive `out_bytes`; **no output file and no temp**
     created; input unchanged.
  2. `--stats --json`: parsed per-file object + summary; `out_bytes` equals
     actual stream size; `stats.{codec_ms,verify_ms,write_ms,total_ms}`
     numeric/non-negative; `verify_ms > 0`; summary `ok=1, errors=0,
     exit_code=0`; stream decodes exact.
  3. `--no-verify --stats --json`: `verify_ms:0`, output still decodes exact.
  4. Default naming: `sample.bin -> sample.bin.lolz` and input already named
     `trick.lolz -> trick.lolz.lolz`; both decode exact.
  5. `-f` / no-clobber: existing output without `-f` exits 1 with
     `output already exists`, sentinel unchanged, no temp; with `-f` replaces
     output and decodes exact.
  6. `--json` error shape on refusal: exit 1, 2 JSON lines, per-file
     `ok:false` + error text, summary `errors=1, exit_code=1`; existing file
     unchanged.
  7. Space-separated option values (`--level 4 --dict 16M --block-size 2M
     --lmode 1 --parser-paths 8 --ldmf off ... --threads 2 --no-verify`)
     accepted; stream decodes exact.
  8. `--clean-temps`: stale regular `.loly-tmp-<deadpid>-<seq>` older than
     1 hour owned by current uid removed; live-pid old temp and fresh
     dead-pid temp preserved; JSON summary `temps_removed:1`; output valid.
  9. `SIGTERM` during a 16 MiB random encode: process observed with a live
     `.loly-tmp-*` temp, sent SIGTERM, exited **143 (128+15)** with stderr
     `ERROR: interrupted by signal 15`, no output published, **no temp
     leftovers**, input unchanged.

## Determinism and cleanup findings

- **Deterministic:** all **167/167** encode cases produced byte-identical
  streams on a second encode with the same input and options (same SHA-256,
  no first-diff).  Current encoder is single-worker; no timestamps/random
  state are in the stream header.  `--threads 1/2` currently does not change
  output behavior.  The check is case-level and saves both streams on a
  future mismatch; if a future encoder adds real multithreading, rerun with
  determinism enabled (default) to catch scheduling nondeterminism.
- **No temp leaks:** zero `.loly-tmp-*` files were found in any case directory
  after success, in the CLI dry-run/refusal checks, after `SIGTERM` abort, or
  in the final work directory.  Stale-temp behavior matches documented rules
  (dead pid + older than 1 hour + current uid + regular file only).
- **No encoder/decoder/oracle failures or mismatches were found in this
  campaign.**  Therefore `work/wp23/fails/` does not exist for this run; the
  tool creates it only on failure (verified separately with a failing custom
  encoder, which saved `input.bin`, `meta.json`, and `repro.txt`).

## Tool details (`tests/extra/encode_fuzz.py`)

Run:

```sh
# full default campaign (120 fuzz + 47 edge + CLI + 24 oracle subset; ~3.3 min here)
python3 -I tests/extra/encode_fuzz.py --seed 230023 --cases 120 --quiet

# fast smoke (20 fuzz cases, no edge/oracle/determinism; CLI checks still run)
python3 -I tests/extra/encode_fuzz.py --quick

# quickest iteration without CLI smoke
python3 -I tests/extra/encode_fuzz.py --quick --no-cli --work-dir /tmp/wp23-quick

# edge stress only, no Wine, no determinism (for fast boundary regression)
python3 -I tests/extra/encode_fuzz.py --cases 0 --no-cli --no-oracle --no-determinism

# future encoder binary / custom command templates
python3 -I tests/extra/encode_fuzz.py --loly /path/to/new/build/loly --cases 80
python3 -I tests/extra/encode_fuzz.py --encoder-cmd \
  'newenc a -q -f <opts> -o <out> <in>' --decoder-cmd \
  '/path/to/loly x -q -f -o <out> <in>' --cases 40 --no-oracle

# original Wine oracle on all cases (slow: ~3.2 s/case on this machine)
python3 -I tests/extra/encode_fuzz.py --oracle --cases 20 --no-edge --no-cli
# or a custom-size subset
python3 -I tests/extra/encode_fuzz.py --oracle-cases 30 --cases 60
```

Important flags:

- `--loly PATH` (default `build/loly`; used for both encoder and loly decoder),
  `--encoder-cmd TEMPLATE`, `--decoder-cmd TEMPLATE` with placeholders
  `<in>`, `<out>`, `<opts>`, `<loly>`.  `--encoder-cmd` must contain `<opts>`
  so random options are passed; `--decoder-cmd` must contain `<in>`/`<out>`.
- `--refdec PATH` (default `tools/ref/lolz_refdec.py`), `--oracle-script PATH`
  (default `tools/oracle/oracle.sh`).
- `--seed N` (default 230023), `--cases N` (default 120), `--no-edge`,
  `--no-cli`, `--quick`, `--no-determinism`, `--fail-fast`, `--keep-cases`.
- `--oracle` / `--no-oracle` / `--oracle-cases N` (default subset 24 if
  neither flag; `--oracle` without an explicit count = all cases; `--no-oracle`
  = disabled).
- `--timeout SEC` (default 60 for encoder/loly/refdec), `--oracle-timeout SEC`
  (default 60), `--work-dir DIR`, `--json-out PATH`, `--summary-out PATH`,
  `--quiet`.

For each encode case the tool:

1. Generates deterministic input from `seed + case id` using SHAKE-256 and
   simple deterministic formulas (no `/dev/urandom`, no fixture files needed).
2. Runs encoder with default argv
   `build/loly a -q -f <options...> -o OUT IN` (absolute paths in a private
   case dir, timeout, process-group kill on timeout).
3. Checks encoder exit 0, no timeout/signal, output regular/non-empty,
   input SHA-256 unchanged, no unexpected output on success, and no output
   left on a failed encode.
4. Re-encodes to a second file with identical input+options (unless disabled)
   and compares stream bytes/SHA-256/first-diff.
5. Decodes the stream with `build/loly x -q -f -o DEC OUT` and with
   `python3 -I tools/ref/lolz_refdec.py OUT DEC`, requiring exit 0 and
   byte-exact equality with the input (records output size/SHA/first-diff).
6. On the selected oracle subset (or all with `--oracle`), copies the stream
   to `<case>/oracle/packed.lolz` and runs
   `tools/oracle/oracle.sh unpack packed.lolz out.bin` from that directory,
   requiring exit 0 and byte-exact output.  Nonzero oracle failures on
   `--detect=off/0` cases where loly and refdec both passed and there is no
   output mismatch are classified as warning
   `oracle_known_detect_off_defect`, not FAIL (the original decoder's known
   type-0x3e crash/hang defect may matter if a future encoder emits type
   `0x3e` for detection-disabled streams; current encoder ignores `--detect`
   and emits type 0, so no warnings occurred here).
7. Scans the case tree for any `.loly-tmp-*` leftovers.
8. Records per-case metrics (input/stream size, stream/input ratio, ratio %,
   overhead, stage wall timings, stdout/stderr excerpts) and verdict
   PASS/WARN/FAIL.  On FAIL it saves exact repro artifacts under
   `<work-dir>/fails/<case-id>/`: `input.bin` (when <=32 MiB; larger inputs
   keep the deterministic recipe in `meta.json`), `stream.lolz`,
   `stream2.lolz` if present, decoder outputs/logs if present, copied
   leftover files, `meta.json` with commands/recipe, `repro.txt`, and for
   default loly runs a `repro.sh` (uses saved `input.bin`, original options,
   loly/refdec/oracle and `cmp`).  Successful case directories are removed
   unless `--keep-cases`; the run scratch directory is removed at the end.

Report files:

- JSON: `<work-dir>/encode_fuzz_report.json` (top-level `tool`,
  `report_version`, `seed`, `settings`, `summary`, `cases`, `cli_checks`;
  each case has encode/determinism/loly_decode/refdec_decode/oracle_decode,
  metrics, failures/warnings, temp leftovers, recipe/options/tags).
- Text summary: `<work-dir>/encode_fuzz_summary.txt` (counts, stage
  breakdown, ratios, worst ratios, timings, failures/warnings).
- Exit code: 0 if no encode case FAIL and no CLI check FAIL (WARN allowed),
  1 if any FAIL, 2 on setup/usage error.

## Known limitations / expectations for future versions

- **Scope boundary:** this tool validates encoder *output format correctness*
  through three decoders and robustness/determinism/CLI behavior.  It does not
  compare streams byte-for-byte with the original encoder (per
  `docs/PROJECT.md`, format compatibility is "original decoder reconstructs
  the input") and it does not judge compression-ratio parity against original
  `lolz_x64.exe`.  It also does not test malformed-stream decoder fuzzing
  (covered separately by WP14's `tests/extra/run_mutation_fuzz.py`).
- **Current no-op options vs future changes:** in the Wave 6 encoder,
  `--threads`, `--detect`, `--ldmf*`, `--oh/--os`, `--fba/--fbb` are
  validated/accepted but currently do not change the single-worker type-0,
  ldmf-off stream; `--level` changes dictionary/block/parser-path caps and
  produced small stream-size differences; `--lmode` changes mtt0/mtt1 framing.
  Future encoder implementations may make these options effective.  The tool
  already passes and records them; rerun after any encoder/CLI change.
- **`--detect=off` and original oracle:** an original `cls-lolz_x64.exe`
  defect crashes/hangs on type-`0x3e` streams.  Current loly ignores
  `--detect` and emits type-0 chunks that oracle accepts.  If future detection
  work emits type `0x3e`, the tool's non-mismatch oracle failure for
  `--detect=off` is reported as a known-defect WARNING; still investigate any
  mismatch/timeout/crash, especially with detection on.
- **Oracle subset cost:** Wine startup/decode is ~3.0-3.5 s per case here, so
  the default subset is 24 small/moderate cases.  Large boundary cases are
  not oracle-checked by default; use `--oracle` or raise `--oracle-cases` if
  large-stream compatibility needs confirmation (all selected cases are
  checked serially through `oracle.sh`'s Wine flock).
- **Python refdec speed:** pure-Python decoding dominates campaign wall time
  (~86.6 s / 167 cases; max 5.3 s).  Large `mixed` inputs in the generator
  intentionally keep literal/incompressible sections small (random literals
  capped; rest repeating/zeros) so the refdec stays bounded; large `repeats`
  avoid the slow per-block counter variant.  The encoder/loly decoders are
  fast.  `--quick` and `--no-oracle` are useful for iteration; keep the full
  run for releases.
- **RNG/content determinism:** inputs depend only on `--seed` and case id;
  same seed+tool version reproduces the same inputs/recipes.  Changing tool
  generator logic changes generated bytes for the same seed (unlike committed
  fixtures), so treat `seed + tool commit/version + loly SHA-256` as the
  reproducibility tuple.  Failure artifacts save `input.bin` when <=32 MiB
  and always record the recipe/case key.
- **Custom encoder template:** placeholders are `shlex`-split tokens, no shell
  is invoked; `<opts>` expands to case options, and is mandatory in
  `--encoder-cmd`.  Default failure repro script is generated only for the
  default loly encoder path; custom-template failures save exact argv in
  `meta.json`/`repro.txt` plus `input.bin`.
- **Disk:** default successful runs remove all per-case inputs/streams; only
  reports (~830 KB) and any failure dirs remain.  The current scratch
  `/mnt/IA_LAB/agentes/loly/work/wp23/` was cleaned of benchmark/manual files
  and temporary case dirs (final size <1 MiB).

## Suggested follow-ups

1. Run this tool against future encoder releases (same seed 230023 and
   `--cases 120`) and compare JSON summary ratios, level behavior, and any
   newly effective `--detect`/`--ldmf`/`--threads` options.
2. Add dedicated oracle checks for future type-`0x3e` / detection streams
   (requires handling the known original decoder defect carefully, as
   `tests/encode/run_encode_diff.py` already warns for `--detect=off`).
3. If an encoder bug appears, use the saved `fails/<id>/repro.sh` (or
   `repro.txt`/`meta.json`) as a minimal regression seed and add the case to
   a focused fixture/test rather than editing this fuzz tool's generator.
4. Decoder malformed-input robustness remains under WP14 mutation tooling;
   re-run that separately after decoder changes.
