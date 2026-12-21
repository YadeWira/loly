# Benchmarks: loly vs original lolz v22c4b

Reproducible benchmark suite in `tools/bench/` and the measurement campaign
run on the shared host `pcforum` on 2026-12-21 (UTC).  Raw results are saved
in the WP27 scratch work directory:

- `/mnt/IA_LAB/agentes/loly/work/wp27/bench/bench_report.json`
- `/mnt/IA_LAB/agentes/loly/work/wp27/bench/bench_report.md`
- `/mnt/IA_LAB/agentes/loly/work/wp27/bench/streams/<case>/<variant>.lolz`

## Environment and measured build

- **Date (UTC):** 2026-12-21, campaign started 08:26:28 UTC.
- **Host/kernel:** `pcforum`, Linux `6.12.122+deb13-amd64`, x86_64.
- **CPU:** Intel Xeon E5-2697A v4 @ 2.60 GHz, 64 logical CPUs.
- **RAM:** 157.1 GiB (`MemTotal` 164,702,556 KiB).
- **Load average (start/end):** `39.10 39.47 39.59` / `41.85 40.91 40.32`
  (shared machine, other agents active; absolute timings are approximate).
- **loly:** snapshot of `build/loly` built at 03:25 local time, copied to
  `/mnt/IA_LAB/agentes/loly/work/wp27/loly-snapshot` so a concurrent rebuild
  could not change the binary during the campaign.
  - sha256: `92e5dd171726537218462b2f3915816c32ee856b39b1d1dd84c8a39caf7b1260`
  - version: `loly 0.1.0 (lolz v22c4b stream format)`, codec core
    `0.1.0 (capabilities: decode encode inspect)`, FreePascal 3.2.2 release.
  - git HEAD: `3dc066e944e7c286cef45281e3545c9c7c4b1302` with the working-tree
    encoder changes present at snapshot time.
  - Snapshot behavior: single-worker; `loly info` shows `ldmf=off` at level 1
    and `ldmf=on` at levels 3/5 (the in-progress ldmf encoder was enabled in
    this build); `lmode=0`, `threads=1`.
- **Wine:** `wine-10.0 (Debian 10.0~repack-6)`.
- **Original binaries:** `tools/oracle/oracle.sh` -> lolz v22c4b
  (`lolz_x64.exe`, `cls-lolz_x64.exe`); banner
  `lolz v22c4b [Dec 30 2018  16:44:58]`.
- **Oracle Wine startup baseline:** `oracle.sh version` run twice, min
  **3421.5 ms** (runs 3421.5 / 3433.9 ms).  This is included in all original
  packer/decoder times below.
- **Python:** 3.13.5.

## Suite and commands

Scripts:

- `tools/bench/compare_lolz.py` — stdlib-only orchestrator (`--levels`,
  `--corpus`, `--filter`, `--runs`, `--oracle`/`--no-oracle`,
  `--no-oracle-verify`, `--work-dir`, `--json-out`, `--md-out`, ...);
- `tools/bench/compare_lolz.sh` — wrapper invoking `python3 -I`;
- `tools/bench/README.md` — full option/corpus reference.

Exact command templates timed by the suite (paths and options recorded per
case in the JSON report):

```sh
# loly encode, timed with verification/fsync disabled:
build/loly a --no-verify --no-sync -q -f -o <out.lolz> <variant-opts> <in>
# loly decode:
build/loly x --no-sync -q -f -o <out.bin> <stream.lolz>
# original packer under Wine (relative names in a temporary cwd):
tools/oracle/oracle.sh pack in.bin out.lolz <orig-opts>
# original decoder under Wine (relative names in a temporary cwd):
tools/oracle/oracle.sh unpack in.lolz out.bin
```

The campaign used `--loly .../loly-snapshot`, `--corpus full --levels 1,3,5`,
default `--runs 3` (inputs <= 2 MiB), `--runs-large 1` (inputs > 2 MiB), and
the default oracle subset/acceptance cases.

loly variants measured:

| variant | options |
|---|---|
| `loly_l1` | `--level=1` |
| `loly_l3` | `--level=3` (default) |
| `loly_l5` | `--level=5` |
| `loly_l3_dt0` | `--level=3 --detect=off` |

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
subset is 13 cases: 8 content/size fixtures (`fix_text_64k`, `fix_mixed_64k`,
`fix_structured_64k`, `fix_exe_16k`, `fix_raw32_64k`, `fix_dxt1_32k`,
`fix_dxt5_16k`, `fix_random_64k`), 4 generated 1 MiB cases
(`gen_text_1m`, `gen_mixed_1m`, `gen_repeat_1m`, `gen_zero_1m`), and
`gen_mixed_4m`.

Timing methodology:

- loly encode/decode wall time = **best of 3 runs** for inputs <= 2 MiB and
  **best of 1 run** for the two 4 MiB inputs; every run is a fresh CLI
  process with `--no-verify --no-sync` (encode) and `--no-sync` (decode), so
  codec + CLI work is measured separately from round-trip verification and
  fsync.  Warm caches; no explicit warm-up run.
- Original packer/decoder = **single run** under Wine, including Wine
  process startup and Windows path overhead; `oracle.sh version` was run
  twice at the start as a startup baseline.
- Every stream is decoded and compared by size + SHA-256 against the input:
  loly streams by `build/loly x`, original streams by both `build/loly x`
  and `oracle.sh unpack`.  loly streams on representative cases were also
  unpacked by the original decoder to check acceptance.
- Every input's SHA-256 is checked before and after the case; no input was
  modified.  All 140 loly encodes/decodes (35 cases x 4 variants) verified
  byte-exact; all 32 original-packed streams decoded byte-exact with both
  loly and the original decoder.  The Python reference decoder
  (`tools/ref/lolz_refdec.py`) is **not** used for timing.
- Oracle calls use relative filenames from a scratch cwd because the
  original decoder rejects Unix-absolute paths; `oracle.sh` serializes Wine
  calls with `flock`.

## Summary: aggregate stream sizes and times

loly variants over all **35 cases / 14,315,909 input bytes**:

| variant | cases | input B | stream B | ratio | encode total | encode mean | decode total | decode mean |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `loly_l1` (`--level=1`, ldmf off) | 35 | 14,315,909 | 3,667,390 | 25.618% | 9.06 s | 258.9 ms | 2.58 s | 73.6 ms |
| `loly_l3` (`--level=3`, ldmf on) | 35 | 14,315,909 | 3,534,681 | 24.691% | 55.88 s | 1.60 s | 2.40 s | 68.7 ms |
| `loly_l5` (`--level=5`, ldmf on) | 35 | 14,315,909 | 3,456,249 | 24.143% | 182.00 s | 5.20 s | 2.45 s | 69.9 ms |
| `loly_l3_dt0` (level 3, `--detect=off`) | 35 | 14,315,909 | 3,640,124 | 25.427% | 49.98 s | 1.43 s | 2.86 s | 81.6 ms |

Original packer/decoder variants (different case subsets; compare only
within the same subset):

| variant | cases | input B | stream B | ratio | pack total | pack mean | oracle unpack total | oracle unpack mean |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `orig_default` (`-mt1 -d16m`) | 13 | 8,781,824 | 1,421,142 | 16.183% | 94.63 s | 7.28 s | 57.05 s | 4.39 s |
| `orig_ldmf0` (`-mt1 -d16m -ldmf0`) | 13 | 8,781,824 | 1,420,986 | 16.181% | 90.80 s | 6.98 s | 57.04 s | 4.39 s |
| `orig_ldmf1` (`-mt1 -d16m -ldmf1`) | 2 | 1,114,112 | 234,256 | 21.026% | 12.18 s | 6.09 s | 6.85 s | 3.42 s |
| `orig_mtt0_mt3_d64m` (`-mtt0 -mt3 -d64m`) | 2 | 1,114,112 | 238,522 | 21.409% | 9.24 s | 4.62 s | 6.95 s | 3.47 s |
| `orig_mtt1` (`-mtt1 -mt1 -d16m`) | 2 | 131,072 | 31,903 | 24.340% | 6.60 s | 3.30 s | 6.49 s | 3.25 s |

## Paired comparison on the 13-case oracle subset

Same 13 cases (8,781,824 input bytes) for loly and original variants.
"loly/orig" is the ratio of summed stream bytes; delta is relative to the
original. "smaller/equal/larger" counts per-case stream-size outcomes.
"loly dec (own)" = loly decoding loly streams; "loly dec (orig)" = loly
decoding original streams; "orig dec" = original decoder under Wine.

| pair (loly / original) | cases | loly B | orig B | loly/orig | delta | smaller/equal/larger | loly enc total | loly dec (own) | loly dec (orig) | orig pack total | orig dec total |
|---|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|
| `loly_l1` / `orig_default` | 13 | 1,501,822 | 1,421,142 | 1.0568 | +5.68% | 5/0/8 | 4.32 s | 1.27 s | 1.12 s | 94.63 s | 57.05 s |
| `loly_l3` / `orig_default` | 13 | 1,485,258 | 1,421,142 | 1.0451 | +4.51% | 7/1/5 | 29.43 s | 1.18 s | 1.12 s | 94.63 s | 57.05 s |
| `loly_l5` / `orig_default` | 13 | 1,459,418 | 1,421,142 | 1.0269 | +2.69% | 7/1/5 | 84.28 s | 1.32 s | 1.12 s | 94.63 s | 57.05 s |
| `loly_l3_dt0` / `orig_default` | 13 | 1,532,282 | 1,421,142 | 1.0782 | +7.82% | 5/1/7 | 20.15 s | 1.51 s | 1.12 s | 94.63 s | 57.05 s |
| `loly_l1` / `orig_ldmf0` | 13 | 1,501,822 | 1,420,986 | 1.0569 | +5.69% | 4/0/9 | 4.32 s | 1.27 s | 1.12 s | 90.80 s | 57.04 s |
| `loly_l3` / `orig_ldmf0` | 13 | 1,485,258 | 1,420,986 | 1.0452 | +4.52% | 5/0/8 | 29.43 s | 1.18 s | 1.12 s | 90.80 s | 57.04 s |
| `loly_l5` / `orig_ldmf0` | 13 | 1,459,418 | 1,420,986 | 1.0270 | +2.70% | 5/0/8 | 84.28 s | 1.32 s | 1.12 s | 90.80 s | 57.04 s |
| `loly_l3_dt0` / `orig_ldmf0` | 13 | 1,532,282 | 1,420,986 | 1.0783 | +7.83% | 3/0/10 | 20.15 s | 1.51 s | 1.12 s | 90.80 s | 57.04 s |

(loly/ldmf0 loly-enc totals are identical to loly/default because they are
the same loly streams; per-pair loly enc columns are repeated for readability
only.  The JSON `by_pair` also contains the low-count special-variant pairs.)

## Per-case stream sizes and loly timings (35 cases)

`L1` = `--level=1`, `L3` = `--level=3`, `L5` = `--level=5`, `dt0` =
`--level=3 --detect=off`.  Sizes are stream bytes; ratio is L3 stream /
input (empty input has no ratio).  Times are best-of-runs wall ms.

| case | input B | L1 B | L3 B | L5 B | dt0 B | L3 ratio | L1 enc | L3 enc | L5 enc | dt0 enc | L3 dec |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| fix_dds_dxt1_8320 | 8,320 | 964 | 975 | 975 | 3,148 | 11.72% | 103.3 ms | 273.3 ms | 502.5 ms | 69.7 ms | 36.7 ms |
| fix_dxt1_32k | 32,768 | 1,458 | 1,470 | 1,483 | 5,686 | 4.49% | 146.9 ms | 441.8 ms | 624.6 ms | 112.7 ms | 33.6 ms |
| fix_dxt5_16k | 16,384 | 1,115 | 1,127 | 1,127 | 3,134 | 6.88% | 118.7 ms | 435.0 ms | 1.23 s | 108.4 ms | 34.8 ms |
| fix_elf_16k | 16,384 | 1,406 | 1,384 | 1,384 | 1,384 | 8.45% | 39.5 ms | 117.8 ms | 252.8 ms | 116.4 ms | 41.4 ms |
| fix_exe_16k | 16,384 | 1,391 | 1,369 | 1,369 | 1,369 | 8.36% | 37.5 ms | 118.1 ms | 251.9 ms | 117.7 ms | 42.5 ms |
| fix_mixed_64k | 65,536 | 16,167 | 15,815 | 15,816 | 15,815 | 24.13% | 53.4 ms | 133.9 ms | 447.1 ms | 196.6 ms | 32.0 ms |
| fix_onebyte_16k | 16,384 | 47 | 59 | 59 | 59 | 0.36% | 36.1 ms | 64.8 ms | 63.1 ms | 62.4 ms | 37.3 ms |
| fix_random_16k | 16,384 | 16,414 | 16,426 | 16,426 | 16,426 | 100.26% | 53.4 ms | 58.4 ms | 59.7 ms | 57.5 ms | 42.5 ms |
| fix_random_64k | 65,536 | 65,566 | 65,578 | 65,578 | 65,578 | 100.06% | 100.4 ms | 106.4 ms | 101.5 ms | 103.3 ms | 40.9 ms |
| fix_raw16_32k | 32,768 | 435 | 447 | 447 | 21,157 | 1.36% | 128.5 ms | 267.2 ms | 292.0 ms | 134.3 ms | 48.5 ms |
| fix_raw24_48k | 49,152 | 844 | 856 | 856 | 34,735 | 1.74% | 155.4 ms | 319.2 ms | 368.7 ms | 171.6 ms | 48.4 ms |
| fix_raw32_64k | 65,536 | 643 | 655 | 655 | 40,328 | 1.00% | 172.2 ms | 356.0 ms | 356.8 ms | 198.4 ms | 54.1 ms |
| fix_raw8_32k | 32,768 | 5,261 | 5,273 | 5,273 | 6,854 | 16.09% | 87.7 ms | 224.4 ms | 290.9 ms | 144.2 ms | 46.7 ms |
| fix_structured_16k | 16,384 | 1,458 | 1,470 | 1,470 | 1,546 | 8.97% | 54.5 ms | 278.3 ms | 679.6 ms | 53.5 ms | 44.2 ms |
| fix_structured_64k | 65,536 | 2,393 | 2,405 | 2,405 | 3,533 | 3.67% | 44.7 ms | 850.5 ms | 1.92 s | 281.2 ms | 33.1 ms |
| fix_text_16k | 16,384 | 4,977 | 4,804 | 4,801 | 4,804 | 29.32% | 37.9 ms | 124.1 ms | 235.5 ms | 115.2 ms | 32.5 ms |
| fix_text_64k | 65,536 | 17,777 | 16,567 | 16,296 | 16,567 | 25.28% | 51.5 ms | 353.9 ms | 916.2 ms | 320.1 ms | 41.1 ms |
| fix_zero_0 | 0 | 23 | 32 | 32 | 32 | - | 16.3 ms | 16.0 ms | 15.6 ms | 17.2 ms | 27.7 ms |
| fix_zero_1 | 1 | 29 | 39 | 39 | 39 | 3900.00% | 26.6 ms | 33.7 ms | 34.8 ms | 32.6 ms | 31.4 ms |
| fix_zero_100 | 100 | 37 | 48 | 48 | 48 | 48.00% | 28.9 ms | 58.0 ms | 64.9 ms | 53.8 ms | 31.0 ms |
| fix_zero_15 | 15 | 36 | 46 | 46 | 46 | 306.67% | 33.2 ms | 55.6 ms | 52.4 ms | 51.0 ms | 28.7 ms |
| fix_zero_16 | 16 | 36 | 46 | 46 | 46 | 287.50% | 25.8 ms | 54.8 ms | 52.3 ms | 48.2 ms | 28.9 ms |
| fix_zero_16k | 16,384 | 47 | 59 | 59 | 59 | 0.36% | 29.4 ms | 44.0 ms | 57.3 ms | 55.6 ms | 30.2 ms |
| fix_zero_2 | 2 | 30 | 40 | 40 | 40 | 2000.00% | 32.9 ms | 27.1 ms | 27.2 ms | 28.3 ms | 26.2 ms |
| fix_zero_4k | 4,096 | 39 | 50 | 50 | 50 | 1.22% | 30.8 ms | 53.5 ms | 52.2 ms | 57.8 ms | 29.8 ms |
| fix_zero_63 | 63 | 37 | 47 | 47 | 47 | 74.60% | 23.6 ms | 57.0 ms | 57.8 ms | 52.7 ms | 31.4 ms |
| fix_zero_64 | 64 | 37 | 48 | 48 | 48 | 75.00% | 26.9 ms | 40.4 ms | 48.7 ms | 45.5 ms | 25.2 ms |
| fix_zero_64k | 65,536 | 77 | 89 | 89 | 89 | 0.14% | 32.4 ms | 59.4 ms | 63.9 ms | 63.9 ms | 33.8 ms |
| gen_mixed_1m | 1,048,576 | 232,076 | 229,134 | 227,093 | 229,134 | 21.85% | 266.8 ms | 1.76 s | 5.18 s | 1.78 s | 111.3 ms |
| gen_mixed_4m | 4,194,304 | 889,945 | 905,624 | 894,934 | 905,624 | 21.59% | 2.68 s | 20.22 s | 55.97 s | 11.49 s | 507.0 ms |
| gen_random_1m | 1,048,576 | 1,048,612 | 1,048,618 | 1,048,618 | 1,048,618 | 100.00% | 1.51 s | 1.41 s | 1.50 s | 933.1 ms | 61.6 ms |
| gen_repeat_1m | 1,048,576 | 473 | 457 | 457 | 457 | 0.04% | 68.1 ms | 109.7 ms | 115.1 ms | 110.2 ms | 72.5 ms |
| gen_text_1m | 1,048,576 | 272,423 | 244,677 | 231,825 | 244,677 | 23.33% | 484.4 ms | 4.40 s | 17.04 s | 5.20 s | 138.9 ms |
| gen_text_4m | 4,194,304 | 1,084,722 | 968,567 | 915,978 | 968,567 | 23.09% | 2.23 s | 22.81 s | 92.96 s | 27.47 s | 458.3 ms |
| gen_zero_1m | 1,048,576 | 395 | 380 | 380 | 380 | 0.04% | 89.7 ms | 142.6 ms | 132.2 ms | 127.5 ms | 39.3 ms |

Per-case loly decode times (best-of-runs wall ms, same variants):

| case | L1 dec | L3 dec | L5 dec | dt0 dec |
|---|---:|---:|---:|---:|
| fix_dds_dxt1_8320 | 27.5 ms | 36.7 ms | 31.4 ms | 29.2 ms |
| fix_dxt1_32k | 36.3 ms | 33.6 ms | 28.2 ms | 35.1 ms |
| fix_dxt5_16k | 34.3 ms | 34.8 ms | 34.3 ms | 33.2 ms |
| fix_elf_16k | 36.7 ms | 41.4 ms | 39.0 ms | 41.8 ms |
| fix_exe_16k | 38.8 ms | 42.5 ms | 38.7 ms | 38.2 ms |
| fix_mixed_64k | 40.9 ms | 32.0 ms | 45.3 ms | 48.4 ms |
| fix_onebyte_16k | 34.2 ms | 37.3 ms | 35.9 ms | 35.7 ms |
| fix_random_16k | 34.3 ms | 42.5 ms | 41.1 ms | 38.9 ms |
| fix_random_64k | 38.4 ms | 40.9 ms | 38.8 ms | 45.5 ms |
| fix_raw16_32k | 47.5 ms | 48.5 ms | 52.4 ms | 51.2 ms |
| fix_raw24_48k | 48.0 ms | 48.4 ms | 46.8 ms | 51.5 ms |
| fix_raw32_64k | 44.1 ms | 54.1 ms | 51.1 ms | 56.6 ms |
| fix_raw8_32k | 39.7 ms | 46.7 ms | 37.1 ms | 34.7 ms |
| fix_structured_16k | 37.1 ms | 44.2 ms | 20.1 ms | 17.4 ms |
| fix_structured_64k | 29.9 ms | 33.1 ms | 31.8 ms | 41.8 ms |
| fix_text_16k | 32.5 ms | 32.5 ms | 37.6 ms | 35.2 ms |
| fix_text_64k | 37.6 ms | 41.1 ms | 44.0 ms | 35.4 ms |
| fix_zero_0 | 22.3 ms | 27.7 ms | 30.9 ms | 25.2 ms |
| fix_zero_1 | 27.0 ms | 31.4 ms | 27.8 ms | 28.0 ms |
| fix_zero_100 | 26.6 ms | 31.0 ms | 30.7 ms | 35.7 ms |
| fix_zero_15 | 28.6 ms | 28.7 ms | 30.6 ms | 33.0 ms |
| fix_zero_16 | 24.6 ms | 28.9 ms | 33.6 ms | 30.4 ms |
| fix_zero_16k | 26.3 ms | 30.2 ms | 34.6 ms | 25.9 ms |
| fix_zero_2 | 24.3 ms | 26.2 ms | 26.3 ms | 23.6 ms |
| fix_zero_4k | 27.4 ms | 29.8 ms | 30.9 ms | 29.1 ms |
| fix_zero_63 | 28.2 ms | 31.4 ms | 29.8 ms | 31.9 ms |
| fix_zero_64 | 20.4 ms | 25.2 ms | 24.7 ms | 31.7 ms |
| fix_zero_64k | 35.4 ms | 33.8 ms | 29.6 ms | 30.4 ms |
| gen_mixed_1m | 116.0 ms | 111.3 ms | 107.3 ms | 110.3 ms |
| gen_mixed_4m | 532.9 ms | 507.0 ms | 591.8 ms | 746.6 ms |
| gen_random_1m | 55.6 ms | 61.6 ms | 44.2 ms | 50.3 ms |
| gen_repeat_1m | 90.5 ms | 72.5 ms | 92.0 ms | 99.5 ms |
| gen_text_1m | 188.0 ms | 138.9 ms | 167.1 ms | 172.6 ms |
| gen_text_4m | 619.9 ms | 458.3 ms | 414.1 ms | 634.1 ms |
| gen_zero_1m | 45.8 ms | 39.3 ms | 47.3 ms | 48.7 ms |

## Per-case original packer results (13-case oracle subset)

`orig def` = `-mt1 -d16m`; `orig ldmf0` = `-mt1 -d16m -ldmf0`.
`loly L3/orig` and `loly L5/orig` are stream-byte ratios against orig def.
`loly dec orig` = loly decoding the original default stream (best of runs);
`oracle dec` = original decoder under Wine (single run).  All decoded
outputs matched the input byte-for-byte.

| case | input B | orig def B | orig ldmf0 B | loly L3 B | loly L5 B | L3/orig def | L5/orig def | pack def | pack ldmf0 | oracle dec def | oracle dec ldmf0 | loly dec orig | L3 enc |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| fix_dxt1_32k | 32,768 | 1,333 | 1,321 | 1,470 | 1,483 | 1.1028 | 1.1125 | 4.86 s | 4.69 s | 4.68 s | 4.60 s | 41.6 ms | 441.8 ms |
| fix_dxt5_16k | 16,384 | 1,178 | 1,166 | 1,127 | 1,127 | 0.9567 | 0.9567 | 4.79 s | 4.83 s | 4.70 s | 5.72 s | 37.8 ms | 435.0 ms |
| fix_exe_16k | 16,384 | 1,369 | 1,357 | 1,369 | 1,369 | 1.0000 | 1.0000 | 4.99 s | 4.98 s | 4.54 s | 5.01 s | 40.4 ms | 118.1 ms |
| fix_mixed_64k | 65,536 | 15,856 | 15,844 | 15,815 | 15,816 | 0.9974 | 0.9975 | 1.98 s | 2.00 s | 1.81 s | 1.86 s | 36.6 ms | 133.9 ms |
| fix_random_64k | 65,536 | 65,584 | 65,572 | 65,578 | 65,578 | 0.9999 | 0.9999 | 4.93 s | 5.10 s | 4.96 s | 5.02 s | 46.4 ms | 106.4 ms |
| fix_raw32_64k | 65,536 | 976 | 964 | 655 | 655 | 0.6711 | 0.6711 | 5.10 s | 5.03 s | 4.77 s | 4.72 s | 57.3 ms | 356.0 ms |
| fix_structured_64k | 65,536 | 3,804 | 3,792 | 2,405 | 2,405 | 0.6322 | 0.6322 | 5.48 s | 5.09 s | 5.43 s | 4.70 s | 39.0 ms | 850.5 ms |
| fix_text_64k | 65,536 | 16,071 | 16,059 | 16,567 | 16,296 | 1.0309 | 1.0140 | 4.62 s | 4.67 s | 4.74 s | 4.63 s | 48.4 ms | 353.9 ms |
| gen_mixed_1m | 1,048,576 | 218,400 | 218,388 | 229,134 | 227,093 | 1.0491 | 1.0398 | 10.93 s | 9.02 s | 4.93 s | 4.79 s | 110.4 ms | 1.76 s |
| gen_mixed_4m | 4,194,304 | 875,953 | 875,941 | 905,624 | 894,934 | 1.0339 | 1.0217 | 28.03 s | 29.23 s | 4.91 s | 4.70 s | 418.7 ms | 20.22 s |
| gen_repeat_1m | 1,048,576 | 474 | 462 | 457 | 457 | 0.9641 | 0.9641 | 5.29 s | 5.26 s | 4.88 s | 4.72 s | 92.7 ms | 109.7 ms |
| gen_text_1m | 1,048,576 | 219,761 | 219,749 | 244,677 | 231,825 | 1.1134 | 1.0549 | 8.04 s | 6.88 s | 4.91 s | 4.83 s | 115.8 ms | 4.40 s |
| gen_zero_1m | 1,048,576 | 383 | 371 | 380 | 380 | 0.9922 | 0.9922 | 5.59 s | 4.02 s | 1.79 s | 1.74 s | 37.0 ms | 142.6 ms |

Header inspection (`loly info`): all original default/ldmf0 streams use
`dict=16M`, `lmode=0`, `threads=1`, `block=2M` (4 MiB block for
`gen_mixed_4m`); loly streams show `dict=16M`, `lmode=0`, `threads=1`, block
2 MiB (4 MiB for the 4 MiB inputs), with `ldmf=0` for L1 and `ldmf=1` for
L3/L5/dt0.  The original packer clamps dictionary/block settings by input
size; presets above 16 MiB are therefore not distinguishable on this corpus.

## Special original variants (2 cases each)

| case | variant | stream B | loly L3 / orig | pack | oracle dec | header ldmf/lmode/threads |
|---|---|---:|---:|---:|---:|---|
| fix_mixed_64k | `orig_ldmf1` | 15,856 | 0.9974 | 2.11 s | 1.87 s | 1/0/t1 |
| fix_mixed_64k | `orig_mtt0_mt3_d64m` | 16,217 | 0.9752 | 2.09 s | 1.92 s | 1/0/t3 |
| fix_mixed_64k | `orig_mtt1` | 15,844 | 0.9982 | 2.01 s | 1.95 s | 0/1/t1 |
| fix_text_64k | `orig_mtt1` | 16,059 | 1.0316 | 4.59 s | 4.54 s | 0/1/t1 |
| gen_mixed_1m | `orig_ldmf1` | 218,400 | 1.0491 | 10.07 s | 4.98 s | 1/0/t1 |
| gen_mixed_1m | `orig_mtt0_mt3_d64m` | 222,305 | 1.0307 | 7.15 s | 5.03 s | 1/0/t3 |

Notes:
- `-ldmf1` produced byte-identical streams to `orig_default` (same SHA-256)
  on both tested cases.
- `orig_ldmf0` streams are exactly 12 bytes smaller than default on every
  one of the 13 oracle-subset cases (1,420,986 vs 1,421,142 aggregate):
  ldmf header/blob overhead without offsetting long-distance matches on this
  (<= 4 MiB) corpus.
- `-mtt1` forces `ldmf=0` and `lmode=1` (`threads=1`), matching `ldmf0`
  sizes on `fix_mixed_64k` and `fix_text_64k`; `-mtt0 -mt3 -d64m` sets
  `threads=3` and is larger on both tested mixed cases (+2.3% / +1.8%)
  though faster to pack in the 1 MiB case (7.15 s vs 10.93 s default).

## Original-decoder acceptance of loly streams

Representative cases checked (7): `fix_text_64k`, `fix_mixed_64k`,
`fix_raw32_64k`, `fix_dxt1_32k`, `gen_text_1m`, `gen_mixed_1m`,
`gen_mixed_4m`.  Every loly variant on each case (28 streams total) was
decoded by `oracle.sh unpack` and compared byte-for-byte:

| loly variant | checked | accepted | rejected | failed |
|---|---:|---:|---:|---:|
| `loly_l1` | 7 | 7 | 0 | 0 |
| `loly_l3` | 7 | 7 | 0 | 0 |
| `loly_l5` | 7 | 7 | 0 | 0 |
| `loly_l3_dt0` | 7 | 7 | 0 | 0 |

All 32 original-packed streams (26 default/ldmf0 + 6 special-variant
streams) were also decoded byte-exact by both `build/loly x` and
`oracle.sh unpack`.  The `--detect=off` streams produced here were accepted
by the original decoder on these inputs; the project still documents known
original-decoder crashes on some type-`0x3e` `-dt0` streams (`tests/README.md`),
which this corpus did not trigger.

## Conclusions (grounded in the numbers above)

1. **Compression ratio.** On all 35 cases, loly's aggregate stream ratio is
   25.62% (L1), 24.69% (L3), 24.14% (L5), and 25.43% (L3 detect-off).
   L3 saves 3.62% stream bytes over L1; L5 saves 5.76% over L1 and 2.22%
   over L3; disabling detection at L3 increases stream bytes by 2.98%.
   Most L3->L5 gain is on text (`gen_text_1m` -5.25%, `gen_text_4m` -5.43%,
   `fix_text_64k` -1.6%) and mixed (`gen_mixed_1m` -0.9%,
   `gen_mixed_4m` -1.2%); incompressible, raw, DXT, zero and repeat inputs
   are essentially unchanged by level.

2. **loly vs original packer.** On the 13 paired cases, loly is 2.69% larger
   than the original at L5, 4.51% at L3, 5.68% at L1, and 7.82% at L3 with
   detection off (all aggregate stream bytes).  Per case, loly L3/L5 is
   smaller or equal on 8/13 cases and larger on 5/13.  Clear loly wins:
   `fix_structured_64k` (**-36.8%** vs orig), `fix_raw32_64k` (**-32.9%**),
   `fix_dxt5_16k` (-4.3%), `gen_repeat_1m` (-3.6%), `gen_zero_1m` (-0.8%),
   `fix_mixed_64k` (-0.3%), `fix_random_64k` (-0.01%), `fix_exe_16k` (tie).
   Clear loly losses: `gen_text_1m` (+11.3% L3, +5.5% L5), `fix_dxt1_32k`
   (+10.3% / +11.3%), `gen_mixed_1m` (+4.9% / +4.0%), `gen_mixed_4m`
   (+3.4% / +2.2%), `fix_text_64k` (+3.1% / +1.4%).  The largest wins are
   special-model raw/structured data (where loly's detector/encoder beats
   the original) and the largest gaps are long text and smooth/mixed data
   where the original's match-finder/parser still has an edge.

3. **Detection matters for special data.** At L3, `--detect=off` inflates
   `fix_dxt1_32k` 1,470 -> 5,686 B (3.9x), `fix_dxt5_16k` 1,127 -> 3,134 B
   (2.8x), `fix_raw16_32k` 447 -> 21,157 B (47x), `fix_raw24_48k` 856 ->
   34,735 B (41x), `fix_raw32_64k` 655 -> 40,328 B (62x), and leaves
   text/mixed/random/zero/exe sizes unchanged.  Detection also costs time:
   L3 detect-off totals 49.98 s encode vs 55.88 s with detection (and on
   `gen_mixed_4m`, 11.49 s vs 20.22 s), because candidate trials are skipped.

4. **Encoder speed.** loly encode totals over all 35 cases: L1 9.06 s, L3
   55.88 s, L5 182.00 s, L3 detect-off 49.98 s (best-of-runs, `--no-verify`
   `--no-sync`).  L5 cost is dominated by text/mixed 4 MiB and 1 MiB cases
   (`gen_text_4m` 92.96 s, `gen_mixed_4m` 55.97 s, `gen_text_1m` 17.04 s).
   On the 13-case oracle subset loly encode totals are 4.32 s (L1), 29.43 s
   (L3), 84.28 s (L5), 20.15 s (dt0), versus original pack totals 94.63 s
   (default) / 90.80 s (ldmf0) **including Wine overhead**: each original
   pack averages 7.28 s and the `oracle.sh version` startup baseline is
   3.42 s; subtracting that rough baseline puts pure original pack work near
   ~50 s for the subset.  Under that approximation L1 (~11x) and L3 (~1.7x)
   are faster than the original, while L5 is slower (~1.7x), mainly on
   4 MiB text.  loly is single-threaded; original `-mt3` packed
   `gen_mixed_1m` in 7.15 s vs 10.93 s default (still under shared-host
   load).

5. **Decoder and compatibility.** loly decode totals 2.40-2.86 s over all 35
   cases (mean 69-82 ms; worst `gen_mixed_4m` ~0.51 s, `gen_text_4m` ~0.46 s,
   small fixtures ~25-55 ms).  On the 13-case subset loly decode mean is
   91-116 ms and loly decoded the original default streams in 1.12 s total
   (~86 ms mean), while the original decoder took 57.05 s raw (~4.39 s mean
   under Wine).  Much of the original time is Wine: the measured startup
   baseline is ~3.42 s; even after subtracting it, loly is still roughly an
   order of magnitude faster in raw wall time, and loly decode times are
   measured without Wine.  All loly streams verified with `loly x`; the
   original decoder accepted 28/28 checked loly streams and both decoders
   reproduced all 32 original streams byte-for-byte.

6. **ldmf / mtt observations.** The measured snapshot has ldmf enabled at
   L3/L5 (headers `ldmf=1`) and off at L1 (`ldmf=0`); because all inputs are
   <= 4 MiB and effective dictionaries are 16 MiB, long-distance matches
   beyond the dictionary were not exercised.  Original default vs `-ldmf0`
   differ by only 12 bytes per stream (ldmf on slightly larger), and `-ldmf1`
   is byte-identical to default, so ldmf effect needs a > 16 MiB long-range
   corpus to evaluate properly.  `-mtt1` forces `lmode=1, ldmf=0`; original
   `-mtt0 -mt3 -d64m` is multithreaded (`threads=3`) but slightly larger on
   the two mixed cases.

## Limitations / caveats

- **Synthetic, small corpus:** 35 cases / 14.3 MB (28 fixtures <= 64 KiB
  plus 1 MiB and 4 MiB synthetic generated files).  Results are indicative
  of these content types, not of real game assets or Enwik-scale data; ratio
  rankings can change on realistic data.
- **Shared machine load:** other agents were active (load average ~39-42 on
  64 logical CPUs).  Absolute timings vary run-to-run; only best-of runs are
  reported and ratio numbers are deterministic.  Single-run 4 MiB timings
  are especially noisy.
- **Wine overhead:** original pack/unpack timings include Wine 10 process
  startup and Windows path conversion (`oracle.sh version` baseline
  3421.5 ms; original unpack mean 4.39 s, pack mean 7.28 s).  Do not compare
  them as pure CPU time; loly timings have no Wine.  The baseline is a
  packer-version invocation, not a separate empty-unpack baseline, so
  subtracting it is only an approximation.
- **Timing boundaries:** loly encode timed with `--no-verify --no-sync`
  (excludes round-trip verification and fsync), decode with `--no-sync`;
  best of 3 runs for <=2 MiB and best of 1 run for 4 MiB inputs; Python
  reference decoder was not used for timing.
- **Feature coverage:** loly snapshot is single-worker (`--threads` no
  effect), lmode 0 only; only levels 1, 3, 5 plus `--detect=off` at level 3
  were benchmarked (not levels 2/4).  Dictionary/block presets > 16 MiB are
  clamped/indistinguishable on <= 4 MiB inputs (headers show dict 16M).
  ldmf was not stressed (all inputs fit in dictionary).  Original
  multithread and `-mtt1` variants were only spot-checked on 2 cases.
  Original `-mtt1` forcing ldmf off and size validation clamps are as
  documented in `docs/re/encoder-options.md`.
- **Original decoder acceptance:** checked on 7 representative cases x 4 loly
  variants = 28 streams; all accepted byte-exact.  Other inputs could still
  hit the documented original decoder defects (e.g. some `-dt0` type-`0x3e`
  streams);
- **Build snapshot:** the measured binary was a copy of the working-tree
  build (sha256 `92e5dd17...`); later commits/rebuilds (e.g. further WP26
  work) should be re-benchmarked with the suite for updated numbers.

## Reproducing

```sh
make                                            # build/loly
tools/bench/compare_lolz.sh --quick             # quick 14-case subset + oracle
tools/bench/compare_lolz.sh --quick --no-oracle # fast Wine-free subset
tools/bench/compare_lolz.sh --corpus full --levels 1,3,5 \
  --work-dir /mnt/IA_LAB/agentes/loly/work/wp27/bench \
  --json-out /mnt/IA_LAB/agentes/loly/work/wp27/bench/bench_report.json \
  --md-out   /mnt/IA_LAB/agentes/loly/work/wp27/bench/bench_report.md
```

To benchmark a specific built binary consistently while other builds run,
copy it first and pass `--loly /path/to/snapshot/loly` as done for this
campaign.  Oracle Wine work is the slow part (~30 original packer runs plus
verifications); `--no-oracle` runs loly locally only.  Streams are saved under
`<work-dir>/streams/<case>/<variant>.lolz`; transient decoded outputs and
Wine temp dirs are removed per case (`--clean-streams` removes streams and
generated inputs after reporting).  Reference binaries are never modified;
repository fixture inputs are read-only.
