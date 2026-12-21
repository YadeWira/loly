# Benchmarks: loly vs original lolz v22c4b (current main)

Reproducible benchmark suite in `tools/bench/` and the measurement campaign
run on the shared host `pcforum` on 2026-12-21 (UTC), for the v0.2.0 codec
snapshot (Wave 11: C optimal parser, C detection models, C ldmf encoder,
`--threads` multithreading / `mtt0`+`mtt1`, native FPC legacy compatibility
layer).  The detailed tables below are that v0.2.0 campaign; v0.3.0 adds the
WP38 encoder ratio candidate (encoder corpus quick 0.70898 -> 0.70851, full
0.18547 -> 0.18524, ~1.2x encode time, 0 regressions) and WP39 decoder
hot-path speedups (~2.3x-4.4x faster large-stream decode, byte-identical), so
re-run the suite for fresh 0.3.0 numbers. Raw results are saved in the WP31
scratch work directory:

- `/mnt/IA_LAB/agentes/loly/work/wp31/bench/bench_report.json`
- `/mnt/IA_LAB/agentes/loly/work/wp31/bench/bench_report.md`
- `/mnt/IA_LAB/agentes/loly/work/wp31/bench/streams/<case>/<variant>.lolz`
- `/mnt/IA_LAB/agentes/loly/work/wp31/supplement/supplement.json` (mtt1
  multi-block `--block-size=2M` spot check, 2 cases)

## Environment and measured build

- **Date (UTC):** 2026-12-21, campaign started 13:08:06 UTC.
- **Host/kernel:** `pcforum`, Linux `6.12.122+deb13-amd64`, x86_64.
- **CPU:** Intel Xeon E5-2697A v4 @ 2.60 GHz, 64 logical CPUs.
- **RAM:** 157.1 GiB (`MemTotal` 164,702,556 KiB).
- **Load average (start/end):** `16.31 21.43 21.90` / `17.90 18.10 19.75`
  (shared machine, other agents active; lower than the previous campaign's
  ~39-42, so timings are not directly comparable across campaigns).
- **loly:** snapshot of `build/loly` copied at campaign start to
  `/mnt/IA_LAB/agentes/loly/work/wp31/loly-snapshot` (never rebuilt during
  the run, so a concurrent audit rebuild could not change it).
  - sha256: `97cea8f5b9f161dd7884c247fcf303c72991fba0ad516f79f39a07c15c7601de`
  - version at measurement time: `loly 0.1.0 (lolz v22c4b stream format)`, codec core
    `0.1.0 (capabilities: decode encode inspect)`; released as 0.2.0 (same codec, only
    the version strings changed), FreePascal 3.2.2 release.
  - git HEAD: `d3d19d8565495da984268985e78993a3f433ba9d`.
  - Behavior of this snapshot: `--threads 1` gives the deterministic
    single-stream baseline; `--threads 4` (`mtt0`) splits into up to 4
    independent per-thread streams (`mt=4` in 32 cases; input-clamped to
    `mt=1` on 0/1-byte inputs and `mt=2` on the 2-byte input);
    `--lmode=1 --threads 4` stores `lmode=1, ldmf=0, threads=4` but the
    default block-size resolution yields one block on this whole corpus (see
    multithreading section).
- **Wine:** `wine-10.0 (Debian 10.0~repack-6)`.
- **Original binaries:** `tools/oracle/oracle.sh` -> lolz v22c4b
  (`lolz_x64.exe`, `cls-lolz_x64.exe`); printed banner
  `lolz v22c4b [Dec 30 2018  16:44:58]`.
- **Oracle Wine startup baseline:** `oracle.sh version` run twice at start,
  min **2259.1 ms** (runs 2440.2 / 2259.1 ms).  This is included in all
  original packer/decoder times below.  (`--version`-style invocation exits
  255 here, so the report's captured banner field is null; the banner text
  above was observed directly.)
- **Python:** 3.13.5.

## Suite and commands

Scripts:

- `tools/bench/compare_lolz.py` — stdlib-only orchestrator, now with
  `--threads`, `--ldmf-off-level`, `--mt-level`, `--mt-threads`, and
  repeatable `--variant NAME=ARGS` / `--variant-label NAME=LABEL` in
  addition to `--levels`, `--corpus`, `--filter`, `--runs`, `--oracle`/`--no-oracle`,
  `--no-oracle-verify`, `--work-dir`, `--json-out`, `--md-out`, ...;
- `tools/bench/compare_lolz.sh` — wrapper invoking `python3 -I`;
- `tools/bench/README.md` — full option/corpus reference.

Exact command templates timed by the suite (paths and options recorded per
case in the JSON report):

```sh
# loly encode, timed with verification/fsync disabled:
build/loly a --no-verify --no-sync -q -f -o <out.lolz> <variant-opts> <in>
# loly decode (single-threaded decoder):
build/loly x --no-sync -q -f -o <out.bin> <stream.lolz>
# original packer under Wine (relative names in a temporary cwd):
tools/oracle/oracle.sh pack in.bin out.lolz <orig-opts>
# original decoder under Wine (relative names in a temporary cwd):
tools/oracle/oracle.sh unpack in.lolz out.bin
```

Campaign command:

```sh
tools/bench/compare_lolz.sh \
  --corpus full --levels 1,3,5 --threads 1 \
  --detect-off-level 3 --ldmf-off-level 3 --mt-level 3 --mt-threads 4 \
  --loly /mnt/IA_LAB/agentes/loly/work/wp31/loly-snapshot \
  --work-dir /mnt/IA_LAB/agentes/loly/work/wp31/bench \
  --json-out /mnt/IA_LAB/agentes/loly/work/wp31/bench/bench_report.json \
  --md-out   /mnt/IA_LAB/agentes/loly/work/wp31/bench/bench_report.md \
  --timeout 600
```

loly variants measured (all pass explicit `--threads`):

| variant | options | label |
|---|---|---|
| `loly_l1` | `--level=1 --threads=1` | L1 greedy, ldmf off |
| `loly_l3` | `--level=3 --threads=1` | L3 default baseline |
| `loly_l5` | `--level=5 --threads=1` | L5 preset |
| `loly_l3_dt0` | `--level=3 --detect=off --threads=1` | detection ablation |
| `loly_l3_ldmf0` | `--level=3 --ldmf=off --threads=1` | ldmf ablation |
| `loly_l3_t4` | `--level=3 --threads=4` | `mtt0` 4 streams |
| `loly_l3_mtt1_t4` | `--level=3 --lmode=1 --threads=4` | `mtt1` independent blocks |

Original packer variants measured:

| variant | options | cases |
|---|---|---|
| `orig_default` | `-mt1 -d16m` (oracle wrapper default) | 13-case oracle subset |
| `orig_ldmf0` | `-mt1 -d16m -ldmf0` | 13-case oracle subset |
| `orig_ldmf1` | `-mt1 -d16m -ldmf1` | `fix_mixed_64k`, `gen_mixed_1m` |
| `orig_mtt0_mt3_d64m` | `-mtt0 -mt3 -d64m` | `fix_mixed_64k`, `gen_mixed_1m` |
| `orig_mtt1` | `-mtt1 -mt1 -d16m` | `fix_mixed_64k`, `fix_text_64k` |

Corpus: **35 cases**, 14,315,909 input bytes total: all 28 committed
`tests/fixtures/inputs/*.bin` (read-only) plus 7 deterministic generated
inputs (`gen_text_1m`, `gen_mixed_1m`, `gen_zero_1m`, `gen_repeat_1m`,
`gen_random_1m`, `gen_text_4m`, `gen_mixed_4m`) = 35 cases.  The oracle
subset is the same 13 cases as the previous report: 8 content/size fixtures
(`fix_text_64k`, `fix_mixed_64k`, `fix_structured_64k`, `fix_exe_16k`,
`fix_raw32_64k`, `fix_dxt1_32k`, `fix_dxt5_16k`, `fix_random_64k`), 4
generated 1 MiB cases (`gen_text_1m`, `gen_mixed_1m`, `gen_repeat_1m`,
`gen_zero_1m`), and `gen_mixed_4m`.

Timing methodology:

- loly encode/decode wall time = **best of 3 runs** for inputs <= 2 MiB and
  **best of 1 run** for the two 4 MiB inputs; every run is a fresh CLI
  process with `--no-verify --no-sync` (encode) and `--no-sync` (decode), so
  codec + CLI work is measured separately from round-trip verification and
  fsync.  Warm caches; no explicit warm-up run.  Decode is always
  single-threaded (the CLI derives `mtt0` stream count / `mtt1` block count
  from the stream header).
- Original packer/decoder = **single run** under Wine, including Wine
  process startup and Windows path overhead; `oracle.sh version` was run
  twice at the start as a startup baseline.
- Every stream is decoded and compared by size + SHA-256 against the input:
  loly streams by `build/loly x`, original streams by both `build/loly x`
  and `oracle.sh unpack`.  loly streams on 7 representative cases
  (`fix_text_64k`, `fix_mixed_64k`, `fix_raw32_64k`, `fix_dxt1_32k`,
  `gen_text_1m`, `gen_mixed_1m`, `gen_mixed_4m`) are also unpacked by the
  original decoder for EVERY loly variant (7 x 7 = 49 checks).
- Every input's SHA-256 is checked before and after the case; no input was
  modified.  All **245** loly encodes/decodes (35 cases x 7 variants) verified
  byte-exact; all **32** original-packed streams (26 default/ldmf0 + 6
  special-variant streams) decoded byte-exact with both loly and the original
  decoder; all **49/49** original-decoder acceptance checks passed.  The
  Python reference decoder (`tools/ref/lolz_refdec.py`) is **not** used for
  timing.
- Oracle calls use relative filenames from a scratch cwd because the
  original decoder rejects Unix-absolute paths; `oracle.sh` serializes Wine
  calls with `flock`.

## Summary: aggregate stream sizes and times

loly variants over all **35 cases / 14,315,909 input bytes**:

| variant | cases | input B | stream B | ratio | encode total | encode mean | decode total | decode mean |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `loly_l1` (L1, t1) | 35 | 14,315,909 | 3,667,390 | 25.618% | 3.20 s | 91.4 ms | 1.32 s | 37.7 ms |
| `loly_l3` (L3, t1) | 35 | 14,315,909 | 3,534,681 | 24.691% | 23.66 s | 675.9 ms | 1.41 s | 40.3 ms |
| `loly_l5` (L5, t1) | 35 | 14,315,909 | 3,456,249 | 24.143% | 85.83 s | 2.45 s | 1.42 s | 40.7 ms |
| `loly_l3_dt0` (L3 detect-off, t1) | 35 | 14,315,909 | 3,640,124 | 25.427% | 20.29 s | 579.7 ms | 1.43 s | 40.9 ms |
| `loly_l3_ldmf0` (L3 ldmf-off, t1) | 35 | 14,315,909 | 3,534,278 | 24.688% | 23.49 s | 671.1 ms | 1.32 s | 37.7 ms |
| `loly_l3_t4` (L3, mtt0, t4) | 35 | 14,315,909 | 3,577,580 | 24.990% | 8.05 s | 229.9 ms | 2.06 s | 58.8 ms |
| `loly_l3_mtt1_t4` (L3, lmode=1, t4) | 35 | 14,315,909 | 3,534,270 | 24.688% | 24.55 s | 701.4 ms | 1.36 s | 38.8 ms |

Original packer/decoder variants (different case subsets; compare only
within the same subset):

| variant | cases | input B | stream B | ratio | pack total | pack mean | oracle unpack total | oracle unpack mean |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `orig_default` (`-mt1 -d16m`) | 13 | 8,781,824 | 1,421,142 | 16.183% | 41.14 s | 3.16 s | 22.71 s | 1.75 s |
| `orig_ldmf0` (`-mt1 -d16m -ldmf0`) | 13 | 8,781,824 | 1,420,986 | 16.181% | 39.43 s | 3.03 s | 22.64 s | 1.74 s |
| `orig_ldmf1` (`-mt1 -d16m -ldmf1`) | 2 | 1,114,112 | 234,256 | 21.026% | 6.77 s | 3.39 s | 3.96 s | 1.98 s |
| `orig_mtt0_mt3_d64m` (`-mtt0 -mt3 -d64m`) | 2 | 1,114,112 | 238,522 | 21.409% | 5.55 s | 2.78 s | 3.96 s | 1.98 s |
| `orig_mtt1` (`-mtt1 -mt1 -d16m`) | 2 | 131,072 | 31,903 | 24.340% | 2.14 s | 1.07 s | 1.91 s | 956.2 ms |

The L1/L3/L5/dt0 stream bytes are **identical to the previous report**
(3,667,390 / 3,534,681 / 3,456,249 / 3,640,124 B); the current main adds the
threading/ldmf/mtt measurements and the compat layer without changing the
single-stream ratio baseline.  Absolute timings are lower than the previous
campaign (L3 23.66 s vs 55.88 s, original pack 41.14 s vs 94.63 s) while the
host load was ~16-18 rather than ~39-42 and the Wine baseline 2.26 s rather
than 3.42 s; do not attribute the speed difference to code changes from this
campaign alone.

## Paired comparison on the 13-case oracle subset

Same 13 cases (8,781,824 input bytes) for loly and original variants.
"loly/orig" is the ratio of summed stream bytes; delta is relative to the
original.  "smaller/equal/larger" counts per-case stream-size outcomes.
"loly dec (own)" = loly decoding loly streams; "loly dec (orig)" = loly
decoding original streams; "orig dec" = original decoder under Wine.
"loly enc" is the subset's summed loly encode time (best-of-runs).

| pair (loly / original) | cases | loly B | orig B | loly/orig | delta | smaller/equal/larger | loly enc | loly dec (own) | loly dec (orig) | orig dec |
|---|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|
| `loly_l1` / `orig_default` | 13 | 1,501,822 | 1,421,142 | 1.0568 | +5.68% | 5/0/8 | 1.63 s | 678.6 ms | 641.6 ms | 22.71 s |
| `loly_l3` / `orig_default` | 13 | 1,485,258 | 1,421,142 | 1.0451 | +4.51% | 7/1/5 | 12.78 s | 708.1 ms | 641.6 ms | 22.71 s |
| `loly_l5` / `orig_default` | 13 | 1,459,418 | 1,421,142 | 1.0269 | +2.69% | 7/1/5 | 42.56 s | 723.4 ms | 641.6 ms | 22.71 s |
| `loly_l3_dt0` / `orig_default` | 13 | 1,532,282 | 1,421,142 | 1.0782 | +7.82% | 5/1/7 | 9.29 s | 691.5 ms | 641.6 ms | 22.71 s |
| `loly_l3_ldmf0` / `orig_default` | 13 | 1,485,102 | 1,421,142 | 1.0450 | +4.50% | 8/0/5 | 12.35 s | 670.1 ms | 641.6 ms | 22.71 s |
| `loly_l3_t4` / `orig_default` | 13 | 1,507,265 | 1,421,142 | 1.0606 | +6.06% | 0/0/13 | 4.47 s | 964.6 ms | 641.6 ms | 22.71 s |
| `loly_l3_mtt1_t4` / `orig_default` | 13 | 1,485,102 | 1,421,142 | 1.0450 | +4.50% | 8/0/5 | 12.91 s | 694.8 ms | 641.6 ms | 22.71 s |
| `loly_l1` / `orig_ldmf0` | 13 | 1,501,822 | 1,420,986 | 1.0569 | +5.69% | 4/0/9 | 1.63 s | 678.6 ms | 566.8 ms | 22.64 s |
| `loly_l3` / `orig_ldmf0` | 13 | 1,485,258 | 1,420,986 | 1.0452 | +4.52% | 5/0/8 | 12.78 s | 708.1 ms | 566.8 ms | 22.64 s |
| `loly_l5` / `orig_ldmf0` | 13 | 1,459,418 | 1,420,986 | 1.0270 | +2.70% | 5/0/8 | 42.56 s | 723.4 ms | 566.8 ms | 22.64 s |
| `loly_l3_dt0` / `orig_ldmf0` | 13 | 1,532,282 | 1,420,986 | 1.0783 | +7.83% | 3/0/10 | 9.29 s | 691.5 ms | 566.8 ms | 22.64 s |
| `loly_l3_ldmf0` / `orig_ldmf0` | 13 | 1,485,102 | 1,420,986 | 1.0451 | +4.51% | 7/1/5 | 12.35 s | 670.1 ms | 566.8 ms | 22.64 s |
| `loly_l3_t4` / `orig_ldmf0` | 13 | 1,507,265 | 1,420,986 | 1.0607 | +6.07% | 0/0/13 | 4.47 s | 964.6 ms | 566.8 ms | 22.64 s |
| `loly_l3_mtt1_t4` / `orig_ldmf0` | 13 | 1,485,102 | 1,420,986 | 1.0451 | +4.51% | 7/1/5 | 12.91 s | 694.8 ms | 566.8 ms | 22.64 s |

(loly decode/encode totals repeat across the two original columns because
they are the same loly streams; the `loly_l3_ldmf0` and `loly_l3_mtt1_t4`
streams have identical sizes but different framing/headers.)

## Per-case stream sizes (35 cases)

`L1` = `--level=1 --threads=1`; `L3` = `--level=3 --threads=1`; `L5` =
`--level=5 --threads=1`; `dt0` = `--level=3 --detect=off --threads=1`;
`ldmf0` = `--level=3 --ldmf=off --threads=1`; `L3 t4` = `--level=3
--threads=4` (mtt0); `mtt1 t4` = `--level=3 --lmode=1 --threads=4`.
Sizes are stream bytes; `L3 ratio` is L3 stream / input (empty input has no
ratio).

| case | input B | L1 | L3 | L5 | dt0 | ldmf0 | L3 t4 | mtt1 t4 | L3 ratio |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| fix_dds_dxt1_8320 | 8,320 | 964 | 975 | 975 | 3,148 | 964 | 1,660 | 964 | 11.72% |
| fix_dxt1_32k | 32,768 | 1,458 | 1,470 | 1,483 | 5,686 | 1,458 | 3,300 | 1,458 | 4.49% |
| fix_dxt5_16k | 16,384 | 1,115 | 1,127 | 1,127 | 3,134 | 1,115 | 2,195 | 1,115 | 6.88% |
| fix_elf_16k | 16,384 | 1,406 | 1,384 | 1,384 | 1,384 | 1,372 | 1,970 | 1,372 | 8.45% |
| fix_exe_16k | 16,384 | 1,391 | 1,369 | 1,369 | 1,369 | 1,357 | 1,931 | 1,357 | 8.36% |
| fix_mixed_64k | 65,536 | 16,167 | 15,815 | 15,816 | 15,815 | 15,803 | 16,196 | 15,803 | 24.13% |
| fix_onebyte_16k | 16,384 | 47 | 59 | 59 | 59 | 47 | 161 | 47 | 0.36% |
| fix_random_16k | 16,384 | 16,414 | 16,426 | 16,426 | 16,426 | 16,414 | 16,505 | 16,414 | 100.26% |
| fix_random_64k | 65,536 | 65,566 | 65,578 | 65,578 | 65,578 | 65,566 | 65,665 | 65,566 | 100.06% |
| fix_raw16_32k | 32,768 | 435 | 447 | 447 | 21,157 | 435 | 996 | 435 | 1.36% |
| fix_raw24_48k | 49,152 | 844 | 856 | 856 | 34,735 | 844 | 1,669 | 844 | 1.74% |
| fix_raw32_64k | 65,536 | 643 | 655 | 655 | 40,328 | 643 | 1,338 | 643 | 1.00% |
| fix_raw8_32k | 32,768 | 5,261 | 5,273 | 5,273 | 6,854 | 5,261 | 10,969 | 5,261 | 16.09% |
| fix_structured_16k | 16,384 | 1,458 | 1,470 | 1,470 | 1,546 | 1,458 | 2,418 | 1,458 | 8.97% |
| fix_structured_64k | 65,536 | 2,393 | 2,405 | 2,405 | 3,533 | 2,393 | 5,775 | 2,393 | 3.67% |
| fix_text_16k | 16,384 | 4,977 | 4,804 | 4,801 | 4,804 | 4,792 | 5,929 | 4,792 | 29.32% |
| fix_text_64k | 65,536 | 17,777 | 16,567 | 16,296 | 16,567 | 16,555 | 19,108 | 16,555 | 25.28% |
| fix_zero_0 | 0 | 23 | 32 | 32 | 32 | 23 | 32 | 15 | - |
| fix_zero_1 | 1 | 29 | 39 | 39 | 39 | 29 | 39 | 29 | 3900.00% |
| fix_zero_100 | 100 | 37 | 48 | 48 | 48 | 37 | 149 | 37 | 48.00% |
| fix_zero_15 | 15 | 36 | 46 | 46 | 46 | 36 | 128 | 36 | 306.67% |
| fix_zero_16 | 16 | 36 | 46 | 46 | 46 | 36 | 129 | 36 | 287.50% |
| fix_zero_16k | 16,384 | 47 | 59 | 59 | 59 | 47 | 161 | 47 | 0.36% |
| fix_zero_2 | 2 | 30 | 40 | 40 | 40 | 30 | 65 | 30 | 2000.00% |
| fix_zero_4k | 4,096 | 39 | 50 | 50 | 50 | 39 | 157 | 39 | 1.22% |
| fix_zero_63 | 63 | 37 | 47 | 47 | 47 | 37 | 145 | 37 | 74.60% |
| fix_zero_64 | 64 | 37 | 48 | 48 | 48 | 37 | 145 | 37 | 75.00% |
| fix_zero_64k | 65,536 | 77 | 89 | 89 | 89 | 77 | 197 | 77 | 0.14% |
| gen_mixed_1m | 1,048,576 | 232,076 | 229,134 | 227,093 | 229,134 | 229,122 | 230,527 | 229,122 | 21.85% |
| gen_mixed_4m | 4,194,304 | 889,945 | 905,624 | 894,934 | 905,624 | 905,612 | 908,907 | 905,612 | 21.59% |
| gen_random_1m | 1,048,576 | 1,048,612 | 1,048,618 | 1,048,618 | 1,048,618 | 1,048,606 | 1,048,705 | 1,048,606 | 100.00% |
| gen_repeat_1m | 1,048,576 | 473 | 457 | 457 | 457 | 445 | 909 | 445 | 0.04% |
| gen_text_1m | 1,048,576 | 272,423 | 244,677 | 231,825 | 244,677 | 244,665 | 250,785 | 244,665 | 23.33% |
| gen_text_4m | 4,194,304 | 1,084,722 | 968,567 | 915,978 | 968,567 | 968,555 | 977,986 | 968,555 | 23.09% |
| gen_zero_1m | 1,048,576 | 395 | 380 | 380 | 380 | 368 | 629 | 368 | 0.04% |

## Per-case loly timings (best-of-runs wall time)

Same variant columns as above (`enc` = `loly a`, `dec` = `loly x`).  Best of
3 runs for inputs <= 2 MiB; best of 1 run for the two 4 MiB inputs (marked
with `s` values where >= 1 s).

| case | enc L1 | enc L3 | enc L5 | enc dt0 | enc ldmf0 | enc t4 | enc mtt1 | dec L1 | dec L3 | dec L5 | dec dt0 | dec ldmf0 | dec t4 | dec mtt1 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| fix_dds_dxt1_8320 | 32.4 ms | 102.8 ms | 212.4 ms | 31.8 ms | 98.1 ms | 94.8 ms | 96.8 ms | 13.5 ms | 16.6 ms | 14.2 ms | 13.8 ms | 14.4 ms | 34.9 ms | 16.1 ms |
| fix_dxt1_32k | 53.2 ms | 173.8 ms | 453.5 ms | 45.5 ms | 169.7 ms | 138.9 ms | 185.6 ms | 17.5 ms | 18.3 ms | 18.7 ms | 18.0 ms | 15.9 ms | 37.8 ms | 16.6 ms |
| fix_dxt5_16k | 37.3 ms | 192.2 ms | 525.5 ms | 52.7 ms | 198.2 ms | 123.7 ms | 197.8 ms | 12.5 ms | 16.6 ms | 16.2 ms | 16.0 ms | 15.5 ms | 35.4 ms | 14.0 ms |
| fix_elf_16k | 14.8 ms | 51.0 ms | 122.2 ms | 54.7 ms | 51.7 ms | 46.3 ms | 52.3 ms | 13.0 ms | 15.4 ms | 15.0 ms | 15.0 ms | 15.1 ms | 36.0 ms | 15.3 ms |
| fix_exe_16k | 15.0 ms | 59.2 ms | 125.2 ms | 55.7 ms | 50.0 ms | 44.6 ms | 50.4 ms | 15.5 ms | 15.4 ms | 18.6 ms | 14.5 ms | 13.4 ms | 34.0 ms | 15.9 ms |
| fix_mixed_64k | 20.9 ms | 83.7 ms | 215.9 ms | 86.3 ms | 88.1 ms | 64.5 ms | 90.2 ms | 17.8 ms | 18.6 ms | 20.3 ms | 16.4 ms | 16.5 ms | 34.4 ms | 15.2 ms |
| fix_onebyte_16k | 12.1 ms | 21.3 ms | 19.7 ms | 19.8 ms | 22.1 ms | 34.1 ms | 19.1 ms | 14.1 ms | 13.4 ms | 14.5 ms | 14.0 ms | 11.4 ms | 33.4 ms | 14.4 ms |
| fix_random_16k | 21.1 ms | 16.4 ms | 21.1 ms | 20.0 ms | 15.1 ms | 26.6 ms | 19.4 ms | 9.6 ms | 16.0 ms | 13.9 ms | 12.0 ms | 11.6 ms | 33.0 ms | 13.6 ms |
| fix_random_64k | 39.9 ms | 37.0 ms | 39.3 ms | 35.4 ms | 34.2 ms | 28.3 ms | 35.1 ms | 14.0 ms | 14.6 ms | 12.9 ms | 16.5 ms | 11.1 ms | 33.8 ms | 11.2 ms |
| fix_raw16_32k | 41.8 ms | 88.1 ms | 98.3 ms | 48.8 ms | 92.0 ms | 66.4 ms | 91.5 ms | 18.0 ms | 17.7 ms | 17.6 ms | 20.6 ms | 18.1 ms | 35.8 ms | 19.0 ms |
| fix_raw24_48k | 51.1 ms | 103.3 ms | 134.5 ms | 60.8 ms | 105.3 ms | 71.1 ms | 102.1 ms | 18.0 ms | 19.6 ms | 21.9 ms | 19.2 ms | 15.2 ms | 37.7 ms | 15.1 ms |
| fix_raw32_64k | 55.4 ms | 121.2 ms | 120.8 ms | 78.0 ms | 118.2 ms | 77.9 ms | 121.4 ms | 18.9 ms | 18.5 ms | 22.6 ms | 25.3 ms | 19.2 ms | 39.0 ms | 19.9 ms |
| fix_raw8_32k | 27.0 ms | 85.6 ms | 172.2 ms | 67.2 ms | 88.7 ms | 59.6 ms | 82.3 ms | 15.1 ms | 17.4 ms | 13.3 ms | 18.6 ms | 12.0 ms | 36.6 ms | 16.3 ms |
| fix_structured_16k | 20.1 ms | 113.8 ms | 339.7 ms | 50.6 ms | 115.9 ms | 75.5 ms | 114.8 ms | 15.1 ms | 15.1 ms | 14.5 ms | 16.7 ms | 10.6 ms | 37.6 ms | 16.3 ms |
| fix_structured_64k | 33.1 ms | 392.9 ms | 1.36 s | 145.9 ms | 408.3 ms | 150.8 ms | 399.1 ms | 15.9 ms | 16.3 ms | 17.7 ms | 21.7 ms | 18.1 ms | 40.3 ms | 17.8 ms |
| fix_text_16k | 14.5 ms | 49.2 ms | 103.1 ms | 47.2 ms | 49.9 ms | 41.4 ms | 48.7 ms | 10.7 ms | 15.2 ms | 14.9 ms | 15.9 ms | 14.7 ms | 35.5 ms | 17.0 ms |
| fix_text_64k | 22.6 ms | 148.8 ms | 409.9 ms | 149.8 ms | 143.1 ms | 67.1 ms | 149.1 ms | 19.1 ms | 19.5 ms | 20.5 ms | 19.5 ms | 17.1 ms | 36.9 ms | 18.9 ms |
| fix_zero_0 | 7.9 ms | 8.9 ms | 7.9 ms | 6.7 ms | 7.3 ms | 8.6 ms | 1.4 ms | 11.7 ms | 13.4 ms | 13.6 ms | 14.0 ms | 11.1 ms | 13.6 ms | 7.0 ms |
| fix_zero_1 | 12.3 ms | 15.5 ms | 13.9 ms | 10.2 ms | 13.4 ms | 10.2 ms | 13.0 ms | 13.2 ms | 14.1 ms | 13.9 ms | 13.8 ms | 11.3 ms | 13.4 ms | 13.3 ms |
| fix_zero_100 | 9.0 ms | 22.4 ms | 25.8 ms | 22.6 ms | 21.8 ms | 37.5 ms | 23.1 ms | 11.6 ms | 11.6 ms | 13.6 ms | 12.3 ms | 13.8 ms | 32.5 ms | 13.7 ms |
| fix_zero_15 | 13.3 ms | 21.9 ms | 23.6 ms | 23.8 ms | 20.4 ms | 20.8 ms | 20.6 ms | 12.5 ms | 15.0 ms | 14.9 ms | 14.3 ms | 12.5 ms | 34.2 ms | 12.6 ms |
| fix_zero_16 | 12.0 ms | 24.4 ms | 19.9 ms | 17.9 ms | 19.8 ms | 20.1 ms | 21.7 ms | 11.0 ms | 13.6 ms | 15.1 ms | 11.7 ms | 10.0 ms | 33.8 ms | 13.2 ms |
| fix_zero_16k | 13.6 ms | 21.3 ms | 21.4 ms | 20.5 ms | 21.3 ms | 37.4 ms | 23.0 ms | 14.2 ms | 14.0 ms | 11.6 ms | 13.9 ms | 12.6 ms | 33.0 ms | 12.2 ms |
| fix_zero_2 | 15.4 ms | 14.0 ms | 12.2 ms | 13.5 ms | 9.8 ms | 17.3 ms | 13.7 ms | 13.0 ms | 14.8 ms | 13.5 ms | 14.5 ms | 13.9 ms | 18.6 ms | 14.0 ms |
| fix_zero_4k | 11.0 ms | 20.1 ms | 24.1 ms | 21.9 ms | 22.8 ms | 36.9 ms | 20.9 ms | 12.0 ms | 14.2 ms | 13.5 ms | 13.8 ms | 11.5 ms | 34.0 ms | 13.0 ms |
| fix_zero_63 | 12.0 ms | 22.0 ms | 22.7 ms | 21.4 ms | 22.1 ms | 35.2 ms | 17.8 ms | 12.9 ms | 11.7 ms | 15.8 ms | 13.4 ms | 13.0 ms | 36.9 ms | 11.3 ms |
| fix_zero_64 | 12.9 ms | 19.8 ms | 22.5 ms | 21.2 ms | 19.4 ms | 33.8 ms | 24.2 ms | 12.9 ms | 14.6 ms | 13.6 ms | 13.7 ms | 11.0 ms | 35.1 ms | 10.7 ms |
| fix_zero_64k | 12.1 ms | 25.5 ms | 27.6 ms | 22.1 ms | 25.5 ms | 36.8 ms | 21.7 ms | 14.4 ms | 11.7 ms | 14.3 ms | 14.6 ms | 13.0 ms | 34.1 ms | 12.3 ms |
| gen_mixed_1m | 131.4 ms | 1.13 s | 3.69 s | 1.14 s | 1.13 s | 580.8 ms | 1.14 s | 82.9 ms | 81.3 ms | 83.6 ms | 85.0 ms | 78.2 ms | 100.1 ms | 84.4 ms |
| gen_mixed_4m | 966.9 ms | 7.91 s | 26.65 s | 4.94 s | 7.59 s | 2.42 s | 8.13 s | 291.1 ms | 316.1 ms | 318.5 ms | 279.8 ms | 289.7 ms | 339.4 ms | 307.3 ms |
| gen_random_1m | 418.1 ms | 383.9 ms | 385.9 ms | 385.0 ms | 397.5 ms | 122.8 ms | 421.7 ms | 26.9 ms | 26.9 ms | 31.9 ms | 27.4 ms | 27.6 ms | 47.3 ms | 27.6 ms |
| gen_repeat_1m | 35.6 ms | 57.4 ms | 59.3 ms | 62.3 ms | 58.3 ms | 54.9 ms | 59.9 ms | 57.8 ms | 56.2 ms | 56.4 ms | 58.9 ms | 57.1 ms | 77.4 ms | 57.1 ms |
| gen_text_1m | 178.8 ms | 2.41 s | 8.85 s | 2.44 s | 2.31 s | 669.8 ms | 2.30 s | 96.9 ms | 98.1 ms | 97.2 ms | 100.4 ms | 100.4 ms | 118.7 ms | 97.7 ms |
| gen_text_4m | 787.2 ms | 9.65 s | 41.44 s | 10.01 s | 9.90 s | 2.65 s | 10.39 s | 348.4 ms | 381.3 ms | 374.9 ms | 417.8 ms | 363.7 ms | 405.1 ms | 360.6 ms |
| gen_zero_1m | 37.0 ms | 59.7 ms | 58.9 ms | 59.8 ms | 57.4 ms | 48.2 ms | 54.3 ms | 18.8 ms | 18.8 ms | 20.2 ms | 19.5 ms | 17.8 ms | 37.5 ms | 18.7 ms |

## Per-case original packer results (13-case oracle subset)

`orig def` = `-mt1 -d16m`; `orig ldmf0` = `-mt1 -d16m -ldmf0`.
`L3/def` and `L5/def` are loly L3/L5 stream bytes divided by original
default stream bytes.  All decoded outputs matched the input byte-for-byte.
`pack` and `oracle dec` are raw Wine wall times including startup overhead.

| case | input B | orig def B | pack def | oracle dec def | orig ldmf0 B | pack ldmf0 | oracle dec ldmf0 | loly L3 B | loly L5 B | L3/def | L5/def |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| fix_dxt1_32k | 32,768 | 1,333 | 3.11 s | 3.01 s | 1,321 | 3.11 s | 3.03 s | 1,470 | 1,483 | 1.1028 | 1.1125 |
| fix_dxt5_16k | 16,384 | 1,178 | 3.15 s | 3.00 s | 1,166 | 3.22 s | 3.07 s | 1,127 | 1,127 | 0.9567 | 0.9567 |
| fix_exe_16k | 16,384 | 1,369 | 3.25 s | 3.08 s | 1,357 | 3.19 s | 3.05 s | 1,369 | 1,369 | 1.0000 | 1.0000 |
| fix_mixed_64k | 65,536 | 15,856 | 1.11 s | 948.0 ms | 15,844 | 1.10 s | 910.4 ms | 15,815 | 15,816 | 0.9974 | 0.9975 |
| fix_random_64k | 65,536 | 65,584 | 983.8 ms | 881.4 ms | 65,572 | 995.3 ms | 955.0 ms | 65,578 | 65,578 | 0.9999 | 0.9999 |
| fix_raw32_64k | 65,536 | 976 | 935.2 ms | 955.6 ms | 964 | 954.2 ms | 913.1 ms | 655 | 655 | 0.6711 | 0.6711 |
| fix_structured_64k | 65,536 | 3,804 | 2.29 s | 915.9 ms | 3,792 | 1.26 s | 908.4 ms | 2,405 | 2,405 | 0.6322 | 0.6322 |
| fix_text_64k | 65,536 | 16,071 | 981.2 ms | 881.8 ms | 16,059 | 934.4 ms | 965.7 ms | 16,567 | 16,296 | 1.0309 | 1.0140 |
| gen_mixed_1m | 1,048,576 | 218,400 | 5.53 s | 3.06 s | 218,388 | 5.57 s | 3.07 s | 229,134 | 227,093 | 1.0491 | 1.0398 |
| gen_mixed_4m | 4,194,304 | 875,953 | 11.86 s | 965.6 ms | 875,941 | 10.93 s | 918.6 ms | 905,624 | 894,934 | 1.0339 | 1.0217 |
| gen_repeat_1m | 1,048,576 | 474 | 1.34 s | 915.5 ms | 462 | 1.37 s | 874.1 ms | 457 | 457 | 0.9641 | 0.9641 |
| gen_text_1m | 1,048,576 | 219,761 | 4.60 s | 3.14 s | 219,749 | 4.79 s | 3.06 s | 244,677 | 231,825 | 1.1134 | 1.0549 |
| gen_zero_1m | 1,048,576 | 383 | 1.99 s | 944.4 ms | 371 | 2.00 s | 931.2 ms | 380 | 380 | 0.9922 | 0.9922 |

Header inspection (`loly info`): all loly streams have `dict=16M`, block 2 MiB
(4 MiB on the two 4 MiB inputs), `lmode=0`, `threads=1` for the t1 variants,
`ldmf=0` for L1/ldmf0 and `ldmf=1` for L3/L5/dt0/t4; `mtt1` streams have
`lmode=1`, `ldmf=0`, `threads=4`, `mt` in the header, block 2 MiB (4 MiB on
the two 4 MiB inputs).  `mtt0` t4 has `threads=4` on 32 cases, `threads=2` on
`fix_zero_2`, `threads=1` on `fix_zero_0`/`fix_zero_1` (input-size clamp).
Original default/ldmf0 streams use `dict=16M`, `lmode=0`, `threads=1`,
`block=2M` (4 MiB block for `gen_mixed_4m`); the original packer clamps
dictionary/block settings by input size, so presets above 16 MiB are
indistinguishable on this corpus.

## Special original variants (2 cases each)

| case | variant | stream B | loly L3 / orig | pack | oracle dec | header ldmf/lmode/threads | block |
|---|---|---:|---:|---:|---:|---|---:|
| fix_mixed_64k | `orig_ldmf1` (`-mt1 -d16m -ldmf1`) | 15,856 | 0.9974 | 1.12 s | 914.0 ms | 1/0/t1 | 2M |
| fix_mixed_64k | `orig_mtt0_mt3_d64m` (`-mtt0 -mt3 -d64m`) | 16,217 | 0.9752 | 1.04 s | 928.4 ms | 1/0/t3 | 2M |
| fix_mixed_64k | `orig_mtt1` (`-mtt1 -mt1 -d16m`) | 15,844 | 0.9982 | 1.16 s | 960.5 ms | 0/1/t1 | 16M |
| fix_text_64k | `orig_mtt1` (`-mtt1 -mt1 -d16m`) | 16,059 | 1.0316 | 979.7 ms | 951.9 ms | 0/1/t1 | 16M |
| gen_mixed_1m | `orig_ldmf1` (`-mt1 -d16m -ldmf1`) | 218,400 | 1.0491 | 5.65 s | 3.04 s | 1/0/t1 | 2M |
| gen_mixed_1m | `orig_mtt0_mt3_d64m` (`-mtt0 -mt3 -d64m`) | 222,305 | 1.0307 | 4.51 s | 3.03 s | 1/0/t3 | 2M |

Notes:
- `-ldmf1` produced byte-identical streams to `orig_default` (same SHA-256)
  on both tested cases; the header shows `ldmf=1` in both.
- `orig_ldmf0` streams are exactly 12 bytes smaller than `orig_default` on
  every one of the 13 oracle-subset cases (1,420,986 vs 1,421,142 aggregate):
  ldmf header/blob overhead without offsetting long-distance matches on this
  (<= 4 MiB) corpus.
- `-mtt1` forces `ldmf=0` and `lmode=1` (`threads=1`, 16 MiB block on the
  64 KiB cases), producing the same sizes as `-ldmf0` on both tested cases;
  `-mtt0 -mt3 -d64m` sets `threads=3` and is larger on both tested mixed
  cases (+2.3% / +1.8%) though faster to pack (e.g. 4.51 s vs 5.53 s on
  `gen_mixed_1m`).

## Ablations and speed breakdown

### Detection (`--detect=off`, `dt0`)

Stream size: 3,640,124 B vs 3,534,681 B at L3 = **+105,443 B (+2.98%)**.
All extra bytes are on 9 special-content cases; the other 26 cases are
byte-size identical to L3:

| case | L3 B | dt0 B | delta |
|---|---:|---:|---:|
| fix_dds_dxt1_8320 | 975 | 3,148 | +2,173 (3.2x) |
| fix_dxt1_32k | 1,470 | 5,686 | +4,216 (3.9x) |
| fix_dxt5_16k | 1,127 | 3,134 | +2,007 (2.8x) |
| fix_raw16_32k | 447 | 21,157 | +20,710 (47x) |
| fix_raw24_48k | 856 | 34,735 | +33,879 (41x) |
| fix_raw32_64k | 655 | 40,328 | +39,673 (62x) |
| fix_raw8_32k | 5,273 | 6,854 | +1,581 (1.3x) |
| fix_structured_16k | 1,470 | 1,546 | +76 (1.05x) |
| fix_structured_64k | 2,405 | 3,533 | +1,128 (1.47x) |

Detection costs encode time when candidates are present/tried: total encode
20.29 s vs 23.66 s without detection (14% faster without detection; per case
`gen_mixed_4m` 4.94 s vs 7.91 s, `fix_structured_64k` 145.9 ms vs 392.9 ms,
`fix_dxt1_32k` 45.5 ms vs 173.8 ms; `gen_text_1m` unchanged ~2.4 s).
Decode total 1.43 s vs 1.41 s (same order).  `--detect=off` streams still
decode byte-exact with loly and were accepted by the original decoder 7/7 on
the representative acceptance cases; the project still documents known
original-decoder crashes on some other type-`0x3e` `-dt0` streams
(`tests/README.md`), not triggered by this corpus.

### Long-distance match finder (`--ldmf=off`, `ldmf0`)

At L3, `--ldmf=off` gives 3,534,278 B vs 3,534,681 B = **-403 B (-0.011%)**.
Streams >= 16 KiB are exactly 12 bytes larger with ldmf on (the header flag
+ minimal no-match blob per stream; tiny/empty streams differ by 9-11 B),
with no compensating long-distance matches: all inputs are <= 4 MiB and the
effective dictionary is 16 MiB, so ldmf spans beyond the dictionary are never
exercised.  Encode total 23.49 s vs 23.66 s (within run noise);
decode total 1.32 s vs 1.41 s (smaller/faster without the blob).  Level 1
and level 2 presets leave ldmf off; levels 3-5 enable it; `--lmode=1` forces
it off (see below).  Evaluating ldmf's compression benefit needs inputs
larger than the dictionary (e.g. the 21 MiB repeat documented in
`src/c/README.md`: 1,063,884 B ldmf on vs 2,112,371 B ldmf off, oracle
1,054,527 B).

### Parser level (`L1` / `L3` / `L5`)

Aggregate: 3,667,390 B (25.618%) / 3,534,681 B (24.691%) / 3,456,249 B
(24.143%).  L3 saves 132,709 B (-3.62%) over L1; L5 saves 78,432 B (-2.22%)
over L3 and 211,141 B (-5.76%) over L1.  Encode totals 3.20 s / 23.66 s /
85.83 s (L3 is 7.4x L1, L5 is 3.6x L3 and 26.8x L1); decode totals 1.32 s /
1.41 s / 1.42 s.  Gains are concentrated on text/mixed: `gen_text_4m`
1,084,722 -> 968,567 -> 915,978 B, `gen_text_1m` 272,423 -> 244,677 ->
231,825 B, `gen_mixed_1m` 232,076 -> 229,134 -> 227,093 B, `gen_mixed_4m`
889,945 -> 905,624 -> 894,934 B, `fix_text_64k` 17,777 -> 16,567 -> 16,296 B.
Incompressible, random, zero, repeat and special-model chunks are largely
unchanged apart from parser/ldmf differences (`gen_random_1m` is 1,048,618 B
at L3 vs 1,048,606 B with ldmf0; `fix_dds_dxt1_8320` is 964 B for both L1 and
ldmf0; DXT/raw chunks use the guarded greedy path so L1 equals L3 with ldmf
off).

### Multithreading and `lmode` (`--threads=4`, `mtt0`/`mtt1`)

**`mtt0` (`loly_l3_t4`, `--level=3 --threads=4`, ldmf on):** 3,577,580 B vs
3,534,681 B = **+42,899 B (+1.21%)**; encode total **8.05 s vs 23.66 s
(2.94x faster)**; decode total **2.06 s vs 1.41 s (1.46x slower)**.  Explicit
`--threads 4` splits even small inputs into up to four independent streams,
resetting models/H/ldmf per stream, so small files pay a ratio penalty while
1-4 MiB files gain speed with small ratio loss:

- Speed (`L3` -> `t4`): `gen_text_4m` 9.65 -> 2.65 s (3.64x), `gen_mixed_4m`
  7.91 -> 2.42 s (3.27x), `gen_text_1m` 2.41 -> 0.67 s (3.59x),
  `gen_mixed_1m` 1.13 -> 0.58 s (1.95x), `gen_random_1m` 383.9 -> 122.8 ms
  (3.13x); small fixtures mostly 1.3-2.6x faster on compressible text/DXT/
  structured, but `fix_onebyte_16k` 21.3 -> 34.1 ms and `fix_random_16k`
  16.4 -> 26.6 ms are slower (thread setup overhead).
- Size: larger 1-4 MiB cases are close (`gen_mixed_4m` +0.36%,
  `gen_text_4m` +0.97%, `gen_mixed_1m` +0.61%, `gen_text_1m` +2.50%,
  `gen_random_1m` +0.01%), while repetitive/zero data suffers most
  (`gen_repeat_1m` 457 -> 909 B, +98.9%; `gen_zero_1m` 380 -> 629 B,
  +65.5%) and small fixtures inflate (`fix_text_64k` +15.3%,
  `fix_structured_64k` 2,405 -> 5,775 B, 2.4x; `fix_raw8_32k` 5,273 ->
  10,969 B, 2.08x; tiny zero files +~80-150 B).  `fix_zero_0`/`zero_1`/`zero_2`
  keep mt=1/1/2 and are mostly unchanged in size.
- Decode is single-threaded and processes the extra stream headers/resets:
  per-case decode roughly doubles on small files (e.g. 16 -> 35 ms) and grows
  on 4 MiB (`gen_mixed_4m` 316 -> 339 ms, `gen_text_4m` 381 -> 405 ms).

**`mtt1` (`loly_l3_mtt1_t4`, `--level=3 --lmode=1 --threads=4`):** 3,534,270 B
(24.688%), essentially identical to `loly_l3_ldmf0` (3,534,278 B; same bytes
on all non-empty cases, `fix_zero_0` 15 B vs 23 B).  `mtt1` forces `ldmf=0`,
and on this corpus the resolved block size is 2 MiB (4 MiB on the two 4 MiB
inputs), so **every input is one block**: the header stores `threads=4`,
`lmode=1`, `ldmf=0`, but only one worker does work.  Encode total 24.55 s vs
23.66 s for L3 t1 (slightly slower, worker overhead/no multi-block); decode
total 1.36 s vs 1.41 s.  Per-case sizes equal ldmf0 (e.g. `gen_text_4m`
968,555 B vs L3 968,567 B with ldmf overhead).

Supplemental spot check with `--block-size=2M --dict=16M` on the two 4 MiB
inputs (`/mnt/IA_LAB/agentes/loly/work/wp31/supplement/supplement.json`), which
yields two blocks:

| case | variant | stream B | enc | dec | loly round-trip | oracle unpack |
|---|---|---:|---:|---:|---|---|
| gen_mixed_4m | mtt1 t1, bs2M | 908,775 | 7.45 s | 297.7 ms | exact | - |
| gen_mixed_4m | mtt1 t4, bs2M | 908,775 | 5.01 s | 281.0 ms | exact | exact (3.20 s) |
| gen_mixed_4m | mtt0 t4, bs2M | 908,907 | 2.40 s | 307.0 ms | exact | - |
| gen_text_4m | mtt1 t1, bs2M | 971,997 | 9.25 s | 390.5 ms | exact | - |
| gen_text_4m | mtt1 t4, bs2M | 971,997 | 4.82 s | 358.0 ms | exact | exact (11.84 s) |
| gen_text_4m | mtt0 t4, bs2M | 977,986 | 2.68 s | 369.4 ms | exact | - |

`mtt1` t4 is 1.49-1.92x faster than t1 with byte-identical output (two
blocks reset state vs the single-block default: 908,775 vs 905,612 B mixed,
971,997 vs 968,555 B text, so block splitting costs ~0.35-0.36% on these
cases), and the original decoder accepted both multi-block `mtt1` streams
byte-exact.  `mtt0` t4 with two blocks remains fastest (2.40-2.68 s) at
908,907/977,986 B with ldmf on.

## Original-decoder acceptance of loly streams

Representative cases checked (7): `fix_text_64k`, `fix_mixed_64k`,
`fix_raw32_64k`, `fix_dxt1_32k`, `gen_text_1m`, `gen_mixed_1m`,
`gen_mixed_4m`.  Every loly variant on each case (**49 streams total**) was
decoded by `oracle.sh unpack` and compared byte-for-byte:

| loly variant | checked | accepted | rejected | failed |
|---|---:|---:|---:|---:|
| `loly_l1` | 7 | 7 | 0 | 0 |
| `loly_l3` | 7 | 7 | 0 | 0 |
| `loly_l5` | 7 | 7 | 0 | 0 |
| `loly_l3_dt0` | 7 | 7 | 0 | 0 |
| `loly_l3_ldmf0` | 7 | 7 | 0 | 0 |
| `loly_l3_t4` | 7 | 7 | 0 | 0 |
| `loly_l3_mtt1_t4` | 7 | 7 | 0 | 0 |

All **32 original-packed streams** (26 default/ldmf0 + 6 special-variant
streams) were also decoded byte-exact by both `build/loly x` and
`oracle.sh unpack`, and all **245 loly streams** (35 cases x 7 variants)
round-tripped byte-exact with `build/loly x`.  The `--detect=off` streams
were accepted here; the project still documents known original-decoder
defects on some type-`0x3e` `-dt0` streams (`tests/README.md`), not triggered
by this corpus.

## Conclusions (grounded in the numbers above)

1. **Compression ratio is stable on the previous baseline.** Aggregate ratio
   over all 35 cases: 25.62% (L1), 24.69% (L3), 24.14% (L5), 25.43% (L3
   detect-off), 24.69% (L3 ldmf-off), 24.99% (L3 t4 mtt0), 24.69% (L3 mtt1).
   L3 saves 3.62% stream bytes over L1; L5 saves 5.76% over L1 and 2.22% over
   L3.  These L1/L3/L5/dt0 byte counts match the previous report exactly;
   current main adds measured threading, lmode and ldmf ablations.
2. **loly vs original packer.** On the 13 paired cases, loly is 2.69% larger
   than the original at L5, 4.51% at L3, 5.68% at L1, 7.82% at L3 with
   detection off; ldmf-off L3 and mtt1 t4 are 4.50% larger, and mtt0 t4 is
   6.06% larger.  Per case, loly L3 is smaller or equal on 8/13 cases and
   larger on 5/13 (ldmf-off L3: 8/0/5; L5: 7/1/5).  Clear loly wins:
   `fix_structured_64k` (**-36.8%** vs orig), `fix_raw32_64k` (**-32.9%**),
   `fix_dxt5_16k` (-4.3%), `gen_repeat_1m` (-3.6%), `gen_zero_1m` (-0.8%),
   `fix_mixed_64k` (-0.3%), `fix_random_64k` (-0.01%), `fix_exe_16k` (tie).
   Clear loly losses: `gen_text_1m` (+11.3% L3, +5.5% L5), `fix_dxt1_32k`
   (+10.3% / +11.3%), `gen_mixed_1m` (+4.9% / +4.0%), `gen_mixed_4m`
   (+3.4% / +2.2%), `fix_text_64k` (+3.1% / +1.4%).  The largest wins are
   special-model raw/structured data; the largest gaps are long text and
   smooth/mixed data.
3. **Detection matters for special data only.** Disabling detection at L3
   inflates DXT/raw/structured chunks dramatically (`fix_raw32_64k` 655 ->
   40,328 B, 62x; `fix_raw16_32k` 447 -> 21,157 B, 47x; `fix_dxt1_32k`
   1,470 -> 5,686 B, 3.9x; `fix_dxt5_16k` 1,127 -> 3,134 B, 2.8x) and
   leaves the other 26 cases unchanged.  It also makes encoding 14% faster
   overall (20.29 s vs 23.66 s) because candidate trials are skipped.
4. **ldmf has no ratio benefit on <= 4 MiB inputs.** All inputs fit the
   16 MiB effective dictionary, so ldmf on only adds its header + no-match
   blob (~12 B per stream, 403 B total, +0.011%); `--ldmf=off` is slightly
   smaller and slightly faster to encode/decode.  Levels 3-5 enable ldmf and
   `mtt1` forces it off; ldmf is intended for long-distance redundancy on
   inputs larger than the dictionary (validated separately in
   `src/c/README.md`).
5. **Encoder speed and threading tradeoff.** Single-thread encode totals:
   3.20 s (L1), 23.66 s (L3), 85.83 s (L5), 20.29 s (dt0), 23.49 s (ldmf0).
   `mtt0 --threads 4` cuts encode total to 8.05 s (2.94x faster) at +1.21%
   stream bytes: on 4 MiB text/mixed it is ~3.3-3.6x faster with +0.4-1.0%
   size, while small files lose up to 2.4x size due to per-stream model resets
   and tiniest cases can encode slightly slower from thread setup.  Use
   `--threads 1` for the deterministic ratio baseline; `auto` only splits
   inputs >= 2 MiB.  `mtt1 --lmode=1 --threads 4` equals `--ldmf=off` on this
   corpus because default block size yields one block; with `--block-size=2M`
   it parallelizes blocks 1.5-1.9x on 4 MiB input with identical t1/t4 bytes.
6. **Decode.** loly single-thread decode totals 1.32-2.06 s over all 35 cases
   (mean 37.7-58.8 ms; worst `gen_text_4m` 0.35-0.42 s, `gen_mixed_4m`
   0.28-0.34 s; small fixtures ~10-40 ms).  On the 13-case subset loly decodes
   loly streams in 0.67-0.96 s and original streams in 0.57-0.64 s total
   (~50 ms mean), while the original decoder under Wine takes 22.6-22.7 s raw
   (~1.75 s mean, much of it Wine process startup; baseline 2.26 s); loly has
   no Wine.  Decoding is single-threaded; mtt0 t4 streams decode 1.46x slower
   in aggregate due to more per-stream state resets/headers.
7. **Compatibility.** Every loly stream (245/245) round-trips byte-exact, all
   32 original streams decode byte-exact with both decoders, and the original
   decoder accepted 49/49 checked loly streams (including mtt0 t4 and mtt1 t4
   on representative cases) plus the two supplemental multi-block mtt1
   streams.

## Limitations / caveats

- **Synthetic, small corpus:** 35 cases / 14.3 MB (28 fixtures <= 64 KiB
  plus 1 MiB and 4 MiB synthetic generated files).  Results are indicative
  of these content types, not of real game assets or Enwik-scale data; ratio
  rankings can change on realistic data.
- **Shared machine load / comparability:** other agents were active (load
  average ~16-22 on 64 logical CPUs, lower than the previous report's
  ~39-42).  Absolute timings vary run-to-run; only best-of runs are reported
  and ratio numbers are deterministic.  Single-run 4 MiB timings are
  especially noisy, and timings should not be compared across campaigns
  without matching load/Wine baseline.
- **Wine overhead:** original pack/unpack timings include Wine 10 process
  startup and Windows path conversion (`oracle.sh version` baseline
  2259.1 ms; original pack mean 3.16 s, unpack mean 1.75 s).  Do not compare
  them as pure CPU time; loly timings have no Wine.  Subtracting the baseline
  from pack times is only a rough approximation (the baseline invokes the
  packer banner path, not an empty pack/unpack).
- **Timing boundaries:** loly encode timed with `--no-verify --no-sync`
  (excludes round-trip verification and fsync), decode with `--no-sync`;
  best of 3 runs for <= 2 MiB and best of 1 run for 4 MiB inputs; Python
  reference decoder was not used for timing.  Actual `loly a` default wall
  time is higher because the CLI verifies the encoded temp stream before
  publishing.
- **Feature coverage:** levels 1, 3, 5 plus detect-off/ldmf-off at level 3,
  mtt0 `--threads 4` and mtt1 `--lmode=1 --threads 4` were benchmarked;
  levels 2/4 and `--threads 0` (auto) were not measured directly in the main
  campaign.  Dictionary/block presets > 16 MiB are clamped/indistinguishable
  on <= 4 MiB inputs (headers show dict 16M).  `ldmf` was not stressed (all
  inputs fit the dictionary).  `mtt0 --threads 4` explicitly splits even
  small inputs (header threads clamped on tiny inputs); default auto behavior
  is documented in `docs/CLI.md`/`src/c/README.md`.  `mtt1` default block
  size gives one block on this corpus; multiblock `mtt1` was only
  spot-checked on the two 4 MiB inputs with `--block-size=2M`.
- **Original variants:** `-mtt0 -mt3 -d64m`, `-ldmf1` and `-mtt1` were only
  tested on the two listed small cases each; `-ldmf1` was byte-identical to
  default on those two cases.  Original `-mtt1` forces ldmf off and block
  16 MiB on small inputs.  Original multithread timing under shared load is
  noisy.
- **Original decoder acceptance:** checked on 7 representative cases x 7 loly
  variants = 49 streams, all accepted byte-exact, plus 2 supplemental
  multi-block mtt1 streams.  Other inputs could still hit documented original
  decoder defects (e.g. some `-dt0` type-`0x3e` streams).
- **Build snapshot:** the measured binary was a copy of `build/loly`
  (sha256 `97cea8f5...`, git HEAD `d3d19d85...`); the campaign did not rebuild
  it.  Later commits/rebuilds should be re-benchmarked with the suite.

## Reproducing

```sh
make                                            # build/loly
tools/bench/compare_lolz.sh --quick             # quick 14-case subset + oracle
tools/bench/compare_lolz.sh --quick --no-oracle # fast Wine-free subset
tools/bench/compare_lolz.sh --corpus full --levels 1,3,5 --threads 1 \
  --detect-off-level 3 --ldmf-off-level 3 --mt-level 3 --mt-threads 4 \
  --work-dir /mnt/IA_LAB/agentes/loly/work/wp31/bench \
  --json-out /mnt/IA_LAB/agentes/loly/work/wp31/bench/bench_report.json \
  --md-out   /mnt/IA_LAB/agentes/loly/work/wp31/bench/bench_report.md
```

To benchmark a specific built binary consistently while other builds run,
copy it first and pass `--loly /path/to/snapshot/loly` as done for this
campaign.  Oracle Wine work is the slow part (~64 original pack/decoder calls
plus 49 acceptance checks); `--no-oracle` runs loly locally only.  Streams are
saved under `<work-dir>/streams/<case>/<variant>.lolz`; transient decoded
outputs and Wine temp dirs are removed per case (`--clean-streams` removes
streams and generated inputs after reporting).  Reference binaries are never
modified; repository fixture inputs are read-only.
