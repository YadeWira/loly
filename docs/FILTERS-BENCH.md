# Filter benchmark: raw `.lly` vs OSREP/SREP `.llyc` containers

Reproducible benchmark `tools/bench/bench_filters.py` (stdlib-only, Python
3) comparing the current `loly` encoder without a filter (raw `.lly`) with
the `.llyc` container filter pipeline (embedded OSREP 0.0.23 and external
SREP 3.96). The campaign was measured with the 0.3.0 codec, which is
unchanged in 0.4.0; the 0.4.0 additions (OSREP v6 modes, SREP shared-library
driver, metadata/split) were not part of this measurement and the benchmark
was not re-run for 0.4.0.  It measures resulting stored bytes/ratio, encode wall time
(filter + lolz encode), decode wall time (lolz decode + inverse filter +
publish), `loly t` verification time, and byte-exact round-trip of every
case.  Full design and CLI rules for filters are in [SREP.md](SREP.md);
main codec/encoder benchmarks are in [BENCHMARKS.md](BENCHMARKS.md).

Raw results saved outside the repository:

- `/tmp/loly-wp42-bench/filters/filters_report.json` (all measurements,
  commands, `--stats` JSON, metadata)
- `/tmp/loly-wp42-bench/filters/filters_report.md` (auto-generated report
  with all per-case rows and timings)
- `/tmp/loly-wp42-bench/filters/streams/<case>/<variant>.lly|.llyc`
- `/tmp/loly-wp42-bench/filters/inputs/<generated>.bin` (deterministic inputs)
- `/tmp/loly-wp42-bench/filters/run.log`, `start.txt`, `end.txt`

## Environment and measured build

- **Date (UTC):** 2026-12-21, started 20:11:22 UTC, finished 20:18:41 UTC
  (439.6 s = 7.33 min wall clock).  Run **after** the main
  [BENCHMARKS.md](BENCHMARKS.md) campaign.
- **Host/kernel:** `pcforum`, Linux `6.12.122+deb13-amd64`, x86_64; Intel
  Xeon E5-2697A v4 @ 2.60 GHz, 64 logical CPUs, 157.1 GiB RAM.
- **Load average (start/end):** `6.28 5.83 4.76` / `27.75 18.19 10.04`
  (shared machine; load increased substantially during the run; absolute
  timings are noisy and single-run).
- **loly:** `/tmp/loly-wp42/build/loly` (same binary as the main benchmark
  snapshot), sha256
  `e250171a6eb33df0447b3d23c507e1473923b94c616a19e25e56249d3952484d`,
  version `loly 0.3.0 (lolz v22c4b stream format)`, codec core `0.3.0`,
  FreePascal 3.2.2 x86_64-Linux release, git HEAD
  `9c3868e4265af3bde61eed70da4b4bdc801cbfe9`.
- **Embedded OSREP:** `OSREP 0.0.23`, vendored MIT `-m6` memory-to-memory
  API, `.osr` v7 (`contrib/osrep/VERSION` / container `filter_version
  "OSREP 0.0.23"`).
- **External SREP:** `/home/forum/git/ytool/srep64`, sha256
  `934b167086273a369fc8bd01d9d3773b712e7f62c74ba979208c826962a06be7`,
  banner `SREP 3.96 (3.93a + ytool fixes) (November 26, 2026): input size
  0 mb, memory used 17 mb, -m3 -l512 -c512 -a4/4 -hash=vmac -b8mb`.
  3.96 is newer than the recommended 3.94; the older 3.93a binary
  (`/home/forum/git/srep/bin/srep`) was not used for the benchmark tables.
- **Python:** 3.13.5.

## Corpus (34 cases, 95,056,261 input bytes)

`--corpus full` = all 28 committed `tests/fixtures/inputs/*.bin` (684,421 B,
read-only, hashes checked unchanged after every case) + 6 deterministic
generated cases (94,371,840 B = 90 MiB total):

| case | size | deterministic construction |
|---|---:|---|
| `gen_rep_far_48m` | 48 MiB | 16 MiB base = 256 KiB PRNG tile repeated 64x (near repeats), base repeated 3x -> 16/32 MiB distance far repeats |
| `gen_near_rep_16m` | 16 MiB | 4 KiB record (2 KiB structured + 1 KiB text + 1 KiB raw32 tile) repeated 4096x |
| `gen_text_2m` | 2 MiB | deterministic word/line text (same generator as fixtures/corpus `gen_text`, no long repeats) |
| `gen_dxt_8m` | 8 MiB | one 32 KiB DXT1-like 256x256 tile (8 B blocks) repeated 256x |
| `gen_raw_8m` | 8 MiB | one 64 KiB raw32 RGBA 128x128 gradient tile repeated 128x |
| `gen_random_8m` | 8 MiB | SHAKE-256 deterministic incompressible bytes |

Generators are deterministic and stdlib-only in `tools/bench/bench_filters.py`
(written to `<work-dir>/inputs/` on first use and reused when size matches).
`gen_rep_far_48m` is a highly repetitive 48 MiB case (within the requested
16-64 MiB range); total runtime is bounded by using 2-8 MiB for text/DXT/raw/
random and 16-48 MiB only for the repetitive cases.

## Variants measured

All loly variants pass `--level=3 --threads=1` except `raw_l1`
(`--level=1 --threads=1`), plus `--no-verify --no-sync --progress=never -q
--stats --json -f` and `-o <stream>` (raw regular file -> `.lly`; filtered
regular file -> single-entry version-2 `.llyc`):

| variant | filter / options | encoded as |
|---|---|---|
| `raw_l1` | none, `--level=1` | `.lly` (loly greedy, ldmf off) |
| `raw_l3` | none, `--level=3` | `.lly` (loly default, ldmf on) |
| `osrep_def` | `--osrep` defaults `minlen=512,align=16,block=8M,digest=off` | `.llyc` OSREP |
| `osrep_l64_off` | `--osrep=minlen=64,align=1,block=64K,digest=off` | `.llyc` OSREP |
| `osrep_l64_on` | `--osrep=minlen=64,align=1,block=64K,digest=on` | `.llyc` OSREP |
| `srep_m3` | `--srep` default `-m3`, `--srep-path=/home/forum/git/ytool/srep64` | `.llyc` SREP |
| `srep_m3_l64` | `--srep=-m3 -l64`, same path | `.llyc` SREP |

Canonical stored OSREP params in the report/containers:
`minlen=512,align=16,block=8388608,digest=off` (default) and
`minlen=64,align=1,block=65536,digest=off|on`.  SREP stored params: `-m3`
and `-m3 -l64`; container `filter_version` is `OSREP 0.0.23` / `SREP 3.96`.

## Commands and verification

Exact full run:

```sh
python3 -I tools/bench/bench_filters.py \
  --work-dir /tmp/loly-wp42-bench/filters \
  --json-out /tmp/loly-wp42-bench/filters/filters_report.json \
  --md-out   /tmp/loly-wp42-bench/filters/filters_report.md \
  --srep-path /home/forum/git/ytool/srep64 \
  --timeout 600
```

Useful bounded subsets:

```sh
python3 -I tools/bench/bench_filters.py --list
python3 -I tools/bench/bench_filters.py --corpus quick            # 10 fixtures + 4 generated
python3 -I tools/bench/bench_filters.py --no-srep                  # OSREP/raw only
python3 -I tools/bench/bench_filters.py --filter '^gen_' --corpus generated
```

Per command (wall time measured once per case/variant, no best-of; `--stats`
breakdown is recorded in JSON):

```sh
# encode (filter + lolz):
loly a --no-verify --no-sync --progress=never -q --stats --json -f -o OUT \
       <variant args> IN
# decode (lolz + inverse filter + publish):
loly x --no-sync --progress=never -q --stats --json -f -o OUTDIR STREAM \
       [--srep-path=PATH]
# verify stream/manifest without writing (additional to x):
loly t --progress=never -q --json STREAM [--srep-path=PATH]
```

Every decoded output is compared by size + SHA-256 against the original
input; `loly t` must report ok for every stream; input SHA-256 is rechecked
after each case.  **Results: 0 failures; all 238 case x variant combinations
(34 x 7) decoded byte-exact with `loly x` and passed `loly t`; all inputs
unchanged.**

## Aggregate results

Stream bytes are the on-disk output file size (for `.llyc`, including the
container header and manifest, i.e. `stored_bytes`; for `.lly` the raw
stream).  Ratio = stream bytes / input bytes; empty `fix_zero_0` has no
ratio.  Times are summed wall times; "encode" includes the forward filter
for filtered variants, "decode" includes the inverse filter (and external
SREP process for SREP), "test" is `loly t`.

| scope | variant | cases | input B | stream B | ratio | encode total | decode total | test total |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| all | `raw_l1` | 34 | 95,056,261 | 9,359,033 | 9.846% | 24.86 s | 874.2 ms | 1.20 s |
| all | `raw_l3` | 34 | 95,056,261 | 9,300,546 | 9.784% | 51.52 s | 888.9 ms | 1.19 s |
| all | `osrep_def` | 34 | 95,056,261 | 9,303,573 | 9.787% | 64.93 s | 7.43 s | 7.48 s |
| all | `osrep_l64_off` | 34 | 95,056,261 | 9,307,093 | 9.791% | 28.36 s | 7.91 s | 7.50 s |
| all | `osrep_l64_on` | 34 | 95,056,261 | 9,312,242 | 9.797% | 30.54 s | 9.42 s | 9.30 s |
| all | `srep_m3` | 34 | 95,056,261 | 9,302,302 | 9.786% | 58.71 s | 13.03 s | 12.36 s |
| all | `srep_m3_l64` | 34 | 95,056,261 | 9,302,770 | 9.787% | 73.37 s | 12.33 s | 11.28 s |
| fixtures | `raw_l1` | 28 | 684,421 | 138,744 | 20.272% | 735.2 ms | 541.4 ms | 498.5 ms |
| fixtures | `raw_l3` | 28 | 684,421 | 136,515 | 19.946% | 3.31 s | 537.4 ms | 491.4 ms |
| fixtures | `osrep_def` | 28 | 684,421 | 156,796 | 22.909% | 3.53 s | 586.3 ms | 643.5 ms |
| fixtures | `osrep_l64_off` | 28 | 684,421 | 155,968 | 22.788% | 3.54 s | 622.0 ms | 581.1 ms |
| fixtures | `osrep_l64_on` | 28 | 684,421 | 157,766 | 23.051% | 3.64 s | 654.9 ms | 617.2 ms |
| fixtures | `srep_m3` | 28 | 684,421 | 155,108 | 22.663% | 4.80 s | 1.73 s | 1.72 s |
| fixtures | `srep_m3_l64` | 28 | 684,421 | 155,309 | 22.692% | 4.83 s | 1.81 s | 1.76 s |
| generated | `raw_l1` | 6 | 94,371,840 | 9,220,289 | 9.770% | 24.13 s | 332.8 ms | 700.0 ms |
| generated | `raw_l3` | 6 | 94,371,840 | 9,164,031 | 9.711% | 48.21 s | 351.5 ms | 697.5 ms |
| generated | `osrep_def` | 6 | 94,371,840 | 9,146,777 | 9.692% | 61.40 s | 6.84 s | 6.83 s |
| generated | `osrep_l64_off` | 6 | 94,371,840 | 9,151,125 | 9.697% | 24.82 s | 7.28 s | 6.92 s |
| generated | `osrep_l64_on` | 6 | 94,371,840 | 9,154,476 | 9.700% | 26.89 s | 8.76 s | 8.68 s |
| generated | `srep_m3` | 6 | 94,371,840 | 9,147,194 | 9.693% | 53.91 s | 11.30 s | 10.64 s |
| generated | `srep_m3_l64` | 6 | 94,371,840 | 9,147,461 | 9.693% | 68.54 s | 10.52 s | 9.52 s |

The all-case aggregate ratio is dominated by the 8 MiB incompressible
`gen_random_8m` (8.39 MB stored, ~100%) and is therefore ~9.8% for every
variant; small aggregate byte differences (+3,027 B osrep_def vs raw_l3 =
+0.033%; +1,756 B srep_m3 = +0.019%; raw_l1 +58,487 B = +0.63%) hide the
per-case picture below.  The fixture-only aggregate is the clearest overhead
summary: raw L3 136,515 B vs 155,108-157,766 B filtered (+13.6% to +15.6%,
never smaller on any fixture); `raw_l1` 138,744 B is also smaller than every
filter on fixtures.

## Generated large-case results

`rt` = byte-exact round-trip with `loly x` and `loly t` (all rows `ok`);
ratios are stream/input.  Full per-case timings are in
`filters_report.md`/`.json`.

| case | input B | variant | stream B | ratio | enc | dec | test | filter params |
|---|---:|---|---:|---:|---:|---:|---:|---|
| gen_dxt_8m | 8,388,608 | `raw_l1` | 3,828 | 0.046% | 4.03 s | 46.7 ms | 71.6 ms | - |
| gen_dxt_8m | 8,388,608 | `raw_l3` | 3,607 | 0.043% | 7.20 s | 31.6 ms | 69.6 ms | - |
| gen_dxt_8m | 8,388,608 | `osrep_def` | 5,521 | 0.066% | 997.9 ms | 677.2 ms | 639.0 ms | minlen=512,align=16,block=8388608,digest=off |
| gen_dxt_8m | 8,388,608 | `osrep_l64_off` | 5,329 | 0.064% | 993.6 ms | 782.2 ms | 622.4 ms | minlen=64,align=1,block=65536,digest=off |
| gen_dxt_8m | 8,388,608 | `osrep_l64_on` | 5,443 | 0.065% | 1.13 s | 842.7 ms | 766.6 ms | minlen=64,align=1,block=65536,digest=on |
| gen_dxt_8m | 8,388,608 | `srep_m3` | 5,339 | 0.064% | 1.06 s | 681.8 ms | 661.8 ms | -m3 |
| gen_dxt_8m | 8,388,608 | `srep_m3_l64` | 5,872 | 0.070% | 1.00 s | 699.8 ms | 693.7 ms | -m3 -l64 |
| gen_near_rep_16m | 16,777,216 | `raw_l1` | 5,906 | 0.035% | 6.58 s | 58.7 ms | 105.1 ms | - |
| gen_near_rep_16m | 16,777,216 | `raw_l3` | 5,499 | 0.033% | 5.92 s | 46.8 ms | 120.8 ms | - |
| gen_near_rep_16m | 16,777,216 | `osrep_def` | 1,804 | 0.011% | 1.41 s | 1.23 s | 1.29 s | minlen=512,align=16,block=8388608,digest=off |
| gen_near_rep_16m | 16,777,216 | `osrep_l64_off` | 1,805 | 0.011% | 1.35 s | 1.25 s | 1.28 s | minlen=64,align=1,block=65536,digest=off |
| gen_near_rep_16m | 16,777,216 | `osrep_l64_on` | 1,859 | 0.011% | 1.70 s | 1.50 s | 1.46 s | minlen=64,align=1,block=65536,digest=on |
| gen_near_rep_16m | 16,777,216 | `srep_m3` | 1,782 | 0.011% | 1.42 s | 1.32 s | 1.30 s | -m3 |
| gen_near_rep_16m | 16,777,216 | `srep_m3_l64` | 1,795 | 0.011% | 1.53 s | 1.37 s | 1.30 s | -m3 -l64 |
| gen_random_8m | 8,388,608 | `raw_l1` | 8,388,663 | 100.001% | 9.78 s | 35.0 ms | 33.1 ms | - |
| gen_random_8m | 8,388,608 | `raw_l3` | 8,388,644 | 100.000% | 11.57 s | 36.4 ms | 38.6 ms | - |
| gen_random_8m | 8,388,608 | `osrep_def` | 8,389,139 | 100.006% | 41.17 s | 666.3 ms | 650.2 ms | minlen=512,align=16,block=8388608,digest=off |
| gen_random_8m | 8,388,608 | `osrep_l64_off` | 8,391,171 | 100.031% | 7.84 s | 666.0 ms | 621.0 ms | minlen=64,align=1,block=65536,digest=off |
| gen_random_8m | 8,388,608 | `osrep_l64_on` | 8,393,249 | 100.055% | 8.67 s | 828.2 ms | 799.0 ms | minlen=64,align=1,block=65536,digest=on |
| gen_random_8m | 8,388,608 | `srep_m3` | 8,389,069 | 100.005% | 35.91 s | 672.8 ms | 693.2 ms | -m3 |
| gen_random_8m | 8,388,608 | `srep_m3_l64` | 8,389,079 | 100.006% | 48.18 s | 692.0 ms | 752.7 ms | -m3 -l64 |
| gen_raw_8m | 8,388,608 | `raw_l1` | 2,927 | 0.035% | 1.49 s | 30.6 ms | 92.7 ms | - |
| gen_raw_8m | 8,388,608 | `raw_l3` | 2,745 | 0.033% | 2.23 s | 28.8 ms | 63.2 ms | - |
| gen_raw_8m | 8,388,608 | `osrep_def` | 1,192 | 0.014% | 888.0 ms | 621.4 ms | 704.3 ms | minlen=512,align=16,block=8388608,digest=off |
| gen_raw_8m | 8,388,608 | `osrep_l64_off` | 1,190 | 0.014% | 765.3 ms | 597.9 ms | 656.5 ms | minlen=64,align=1,block=65536,digest=off |
| gen_raw_8m | 8,388,608 | `osrep_l64_on` | 1,266 | 0.015% | 976.0 ms | 726.3 ms | 698.8 ms | minlen=64,align=1,block=65536,digest=on |
| gen_raw_8m | 8,388,608 | `srep_m3` | 1,079 | 0.013% | 915.2 ms | 684.6 ms | 713.7 ms | -m3 |
| gen_raw_8m | 8,388,608 | `srep_m3_l64` | 1,093 | 0.013% | 852.9 ms | 724.5 ms | 627.8 ms | -m3 -l64 |
| gen_rep_far_48m | 50,331,648 | `raw_l1` | 275,530 | 0.547% | 1.54 s | 67.0 ms | 290.2 ms | - |
| gen_rep_far_48m | 50,331,648 | `raw_l3` | 277,611 | 0.552% | 3.64 s | 105.4 ms | 291.0 ms | - |
| gen_rep_far_48m | 50,331,648 | `osrep_def` | 262,764 | 0.522% | 3.58 s | 3.42 s | 3.30 s | minlen=512,align=16,block=8388608,digest=off |
| gen_rep_far_48m | 50,331,648 | `osrep_l64_off` | 265,039 | 0.527% | 3.90 s | 3.76 s | 3.52 s | minlen=64,align=1,block=65536,digest=off |
| gen_rep_far_48m | 50,331,648 | `osrep_l64_on` | 265,221 | 0.527% | 4.99 s | 4.55 s | 4.66 s | minlen=64,align=1,block=65536,digest=on |
| gen_rep_far_48m | 50,331,648 | `srep_m3` | 263,446 | 0.523% | 4.64 s | 7.65 s | 6.96 s | -m3 |
| gen_rep_far_48m | 50,331,648 | `srep_m3_l64` | 263,008 | 0.523% | 7.92 s | 6.76 s | 5.87 s | -m3 -l64 |
| gen_text_2m | 2,097,152 | `raw_l1` | 543,435 | 25.913% | 706.2 ms | 94.9 ms | 107.1 ms | - |
| gen_text_2m | 2,097,152 | `raw_l3` | 485,925 | 23.171% | 17.66 s | 102.4 ms | 114.2 ms | - |
| gen_text_2m | 2,097,152 | `osrep_def` | 486,357 | 23.191% | 13.35 s | 233.5 ms | 251.5 ms | minlen=512,align=16,block=8388608,digest=off |
| gen_text_2m | 2,097,152 | `osrep_l64_off` | 486,591 | 23.202% | 9.98 s | 224.9 ms | 223.6 ms | minlen=64,align=1,block=65536,digest=off |
| gen_text_2m | 2,097,152 | `osrep_l64_on` | 487,438 | 23.243% | 9.43 s | 316.4 ms | 296.6 ms | minlen=64,align=1,block=65536,digest=on |
| gen_text_2m | 2,097,152 | `srep_m3` | 486,479 | 23.197% | 9.97 s | 290.9 ms | 316.5 ms | -m3 |
| gen_text_2m | 2,097,152 | `srep_m3_l64` | 486,614 | 23.204% | 9.05 s | 268.6 ms | 270.7 ms | -m3 -l64 |

## Fixture cases (all 28, sizes only)

All 28 committed fixture inputs were measured with all 7 variants; every
fixture combination round-tripped byte-exact with `loly x` and `loly t`.
Sizes below are stream bytes (raw L3 ratio shown for input context); full
per-variant timings are in `filters_report.json/.md`.

| case | input B | raw_l1 | raw_l3 | osrep_def | osrep_l64_off | osrep_l64_on | srep_m3 | srep_m3_l64 | raw L3 ratio |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| fix_dds_dxt1_8320 | 8,320 | 964 | 955 | 3,375 | 3,367 | 3,438 | 3,330 | 3,337 | 11.478% |
| fix_dxt1_32k | 32,768 | 1,458 | 1,449 | 5,602 | 5,141 | 5,262 | 5,312 | 5,191 | 4.422% |
| fix_dxt5_16k | 16,384 | 1,115 | 1,096 | 3,359 | 3,348 | 3,382 | 3,310 | 3,318 | 6.689% |
| fix_elf_16k | 16,384 | 1,406 | 1,343 | 1,792 | 1,799 | 1,849 | 1,742 | 1,772 | 8.197% |
| fix_exe_16k | 16,384 | 1,391 | 1,330 | 1,777 | 1,780 | 1,833 | 1,727 | 1,761 | 8.118% |
| fix_mixed_64k | 65,536 | 16,167 | 15,762 | 16,245 | 16,227 | 16,310 | 16,176 | 16,248 | 24.051% |
| fix_onebyte_16k | 16,384 | 47 | 47 | 497 | 487 | 537 | 454 | 460 | 0.287% |
| fix_random_16k | 16,384 | 16,414 | 16,414 | 16,908 | 16,900 | 16,946 | 16,832 | 16,842 | 100.183% |
| fix_random_64k | 65,536 | 65,566 | 65,566 | 66,061 | 66,053 | 66,098 | 65,985 | 65,995 | 100.046% |
| fix_raw16_32k | 32,768 | 435 | 435 | 904 | 893 | 948 | 847 | 857 | 1.328% |
| fix_raw24_48k | 49,152 | 844 | 844 | 1,327 | 1,315 | 1,361 | 1,320 | 1,331 | 1.717% |
| fix_raw32_64k | 65,536 | 643 | 643 | 1,108 | 1,095 | 1,146 | 1,051 | 1,060 | 0.981% |
| fix_raw8_32k | 32,768 | 5,261 | 5,207 | 5,667 | 5,662 | 5,718 | 5,621 | 5,633 | 15.891% |
| fix_structured_16k | 16,384 | 1,458 | 1,432 | 1,895 | 1,888 | 1,947 | 1,851 | 1,862 | 8.740% |
| fix_structured_64k | 65,536 | 2,393 | 2,371 | 2,845 | 2,835 | 2,893 | 2,801 | 2,801 | 3.618% |
| fix_text_16k | 16,384 | 4,977 | 4,775 | 5,189 | 5,246 | 5,279 | 5,126 | 5,117 | 29.144% |
| fix_text_64k | 65,536 | 17,777 | 16,418 | 17,006 | 16,792 | 17,043 | 16,850 | 16,851 | 25.052% |
| fix_zero_0 | 0 | 23 | 23 | 465 | 456 | 491 | 409 | 419 | - |
| fix_zero_1 | 1 | 29 | 29 | 471 | 462 | 522 | 430 | 439 | 2900.000% |
| fix_zero_100 | 100 | 37 | 37 | 477 | 474 | 533 | 433 | 443 | 37.000% |
| fix_zero_15 | 15 | 36 | 36 | 475 | 465 | 526 | 431 | 442 | 240.000% |
| fix_zero_16 | 16 | 36 | 36 | 475 | 465 | 525 | 432 | 442 | 225.000% |
| fix_zero_16k | 16,384 | 47 | 47 | 485 | 475 | 534 | 449 | 454 | 0.287% |
| fix_zero_2 | 2 | 30 | 30 | 473 | 464 | 525 | 430 | 440 | 1500.000% |
| fix_zero_4k | 4,096 | 39 | 39 | 482 | 473 | 532 | 447 | 453 | 0.952% |
| fix_zero_63 | 63 | 37 | 37 | 476 | 466 | 527 | 432 | 442 | 58.730% |
| fix_zero_64 | 64 | 37 | 37 | 476 | 466 | 527 | 432 | 442 | 57.812% |
| fix_zero_64k | 65,536 | 77 | 77 | 484 | 474 | 534 | 448 | 457 | 0.117% |

Fixture timing summary: raw L3 encode 3.31 s / decode 537.4 ms; OSREP
variants encode 3.53-3.64 s / decode 586-655 ms; SREP variants encode
4.80-4.83 s / decode 1.73-1.81 s (external driver process spawn + decode
adds ~50-70 ms per fixture); `raw_l1` encode 735 ms / decode 541 ms.
Per-fixture container overhead is roughly 400-500 B (e.g. empty
`fix_zero_0`: raw 23 B vs OSREP 456-491 B / SREP 409-419 B); DXT fixtures
inflate ~3.4-3.8x (`fix_dxt1_32k` 1,449 B raw -> 5,141-5,602 B filtered)
because OSREP/SREP stream headers are not discovered by loly's DXT detection
model; text/mixed/structured/raw fixtures add ~3-15%, random adds ~0.5-0.8%.

## Where filters help vs where they add overhead

Compare every variant against raw `raw_l3` (`--level=3`, ldmf on) over the
34 cases:

| variant | smaller than raw_l3 | larger than raw_l3 | equal | which cases win |
|---|---:|---:|---:|---|
| `raw_l1` | 1 | 16 | 17 | `gen_rep_far_48m` (-0.7%) |
| `osrep_def` | 3 | 31 | 0 | `gen_near_rep_16m` -67.2%, `gen_raw_8m` -56.6%, `gen_rep_far_48m` -5.3% |
| `osrep_l64_off` | 3 | 31 | 0 | `gen_near_rep_16m` -67.2%, `gen_raw_8m` -56.6%, `gen_rep_far_48m` -4.5% |
| `osrep_l64_on` | 3 | 31 | 0 | `gen_near_rep_16m` -66.2%, `gen_raw_8m` -53.9%, `gen_rep_far_48m` -4.5% |
| `srep_m3` | 3 | 31 | 0 | `gen_near_rep_16m` -67.6%, `gen_raw_8m` -60.7%, `gen_rep_far_48m` -5.1% |
| `srep_m3_l64` | 3 | 31 | 0 | `gen_near_rep_16m` -67.4%, `gen_raw_8m` -60.2%, `gen_rep_far_48m` -5.3% |

Only three synthetic repetitive/tiled cases benefit in size; all 28
fixtures, DXT-like, text and random cases are larger filtered (31/34):

- **Near/tiled repeats (large win):** `gen_near_rep_16m` and `gen_raw_8m`
  shrink 56-68% with every filter, and encode is also 1.5-4.9x faster
  because loly compresses a much smaller/deduped stream.  Decode is
  20-32x slower (0.6-1.5 s vs 29-59 ms) because the inverse filter must
  reconstruct the 8-16 MiB original in memory.
- **Far repeats above 4 MiB (small win):** `gen_rep_far_48m` (48 MiB,
  16/32 MiB distances) is 4.5-5.3% smaller filtered than raw L3
  (`raw_l3` 277,611 B; best `osrep_def` 262,764 B / `srep_m3_l64` 263,008 B)
  and ~4.6% smaller than raw L1 (275,530 B).  Raw L1 is slightly smaller
  than raw L3 here (277,611 B; ldmf metadata/parser difference on this
  input).  Filters are not free: encode 3.6-7.9 s vs 1.5-3.6 s raw, and
  decode 3.4-7.7 s vs 67-105 ms (OSREP decode alone ~3.4 s for 48 MiB;
  SREP spawns an external process).  The win is modest compared to raw
  loly+ldmf, which already captures most of the far repeat; OSREP/SREP
  remove the second/third copy more completely.
- **DXT-like repeated data:** `gen_dxt_8m` is 48-63% *larger* filtered
  (raw L3 3,607 B vs 5,329-5,872 B) even though encode is faster
  (0.99-1.13 s vs 4.03-7.20 s) and decode is 15-27x slower.
- **Text (no long repeats):** `gen_text_2m` is 0.09-0.31% larger filtered
  than raw L3 (raw L3 485,925 B; filters 486,357-487,438 B), raw L1 is far
  larger (543,435 B) so L3 text modelling dominates; encode was faster
  filtered in this run (9.0-13.4 s vs 17.7 s, load caveat) but decode is
  2.2-3.1x slower (225-316 ms vs 95-102 ms).
- **Random:** `gen_random_8m` is 100.000% raw L3 (8,388,644 B) vs
  100.005-100.055% filtered (8,389,069-8,393,249 B); encode varied wildly
  (raw 9.78-11.57 s, tuned OSREP 7.84-8.67 s, default OSREP 41.17 s,
  SREP 35.9-48.2 s; load rose during the run), and decode is 666-828 ms
  vs 35-36 ms.  Filters add container/stream overhead and ~18-23x decode
  cost on incompressible data.
- **Fixtures (all 28):** every filter is larger; overhead is dominated by
  the `.llyc` container header + OSREP/SREP stream headers (~400-500 B
  minimum).  OSREP decode is close to raw decode (~586-655 ms total for 28
  fixtures vs 537 ms raw L3), while SREP decode is ~3.2-3.4x slower
  (1.73-1.81 s) due to per-entry external driver process spawn.

Parameter observations:

- OSREP default (`minlen=512,align=16,block=8M,digest=off`) was slightly
  better than the tuned `minlen=64,align=1,block=64K` on the 48 MiB far
  repeats (262,764 vs 265,039 B, -0.86%) and DXT tile (5,521 vs 5,329 B
  tuned better there); tuned-64 was better on fixtures in aggregate
  (155,968 vs 156,796 B, -828 B) and slightly better on `gen_raw_8m`
  (1,190 vs 1,192 B), but larger on random (+2,032 B) and text (+234 B).
  `digest=on` added bytes on every generated case (near +54 B, raw +76 B,
  far +182 B, DXT +114 B, text +847 B, random +2,078 B) without improving
  ratio or speed here.
- SREP `-m3` vs `-m3 -l64`: `-l64` was very slightly better on
  `gen_rep_far_48m` (263,008 vs 263,446 B, -0.17%), slightly worse on DXT
  (+533 B), near (+13 B), raw (+14 B), text (+135 B), random (+10 B) and
  fixtures (+201 B); default `-m3` was faster overall (58.71 s vs 73.37 s
  aggregate encode).  Keep default `-m3` unless tuning to short repeats.
- `srep_m3` beat OSREP default on `gen_raw_8m` (1,079 vs 1,192 B, -9.5%)
  and `gen_near_rep_16m` (1,782 vs 1,804 B, -1.2%); OSREP default beat
  SREP default on `gen_rep_far_48m` (262,764 vs 263,446 B, -0.26%), at
  much lower decode cost (3.42 s vs 7.65 s).  OSREP is in-process and
  decoder-only builds can decode OSREP containers; SREP requires the
  external driver for both encode and decode.

## Limitations / caveats

- **Synthetic corpus:** 6 generated cases are deterministic tiled/PRNG
  constructions designed to exercise near/far repeats, DXT/raw-like tiles,
  text and random; 28 fixtures are <= 64 KiB.  These are not real game
  assets; ratio outcomes depend strongly on data structure.  Aggregate
  ratios are skewed by the 8 MiB random case.
- **Shared machine / rising load:** load average rose from ~6 to ~28 over
  the 7.3 min run; times are single-run (no best-of) and include process
  startup and I/O.  Especially the `gen_random_8m` and `gen_text_2m`
  encode times (later in the run) are noisy and should be re-measured on a
  quiet host.  Stream sizes/ratios are deterministic and unaffected by
  load.  Fixture timings (~10-100 ms) are dominated by startup noise.
- **Filter stage attribution:** `loly a --stats` records a single
  `codec_ms`/`total_ms` covering filter + lolz encode; the benchmark times
  the whole encode wall time (filter + LOLZ + process) rather than
  separate forward-filter CPU time.  Decode wall includes LOLZ decode +
  inverse filter + publish; `loly t` is timed separately.
- **OSREP (`-m6`) memory-based single-threaded:** reads the original into
  memory, encodes into an output buffer, decodes in memory; `--threads=1`
  was used and `--threads` parallelizes only the inner loly stream stages.
  No solid/multi-file dedup; each file is an independent single-entry
  container for regular-file inputs; at measurement time (0.3.0 codec) no v6
  OSREP streams were exposed — 0.4.0 adds v6 `m0..m5`/`mx` modes with the same
  unchanged codec.  Memory scales with file size (48 MiB tested; larger
  inputs need proportionally more RAM).
- **SREP external driver:** one external process per entry encode/decode
  (isolated temp dir, no shell), driver needed at decode too
  (`--srep-path`); version 3.96 used (newer than recommended 3.94; older
  3.93a not benchmarked), Linux x86_64 binary; absolute times include
  process spawn (~50-70 ms per fixture), decode of large containers
  spends seconds in the external driver.
- **Container overhead:** `.llyc` files include container header/manifest
  (`manifest_bytes` recorded in JSON) plus filter stream headers; on small
  fixtures/tiny files this dominates, so raw `.lly` is preferable.  Both
  OSREP and SREP are opt-in (`--osrep`/`--srep`); default `loly a`
  remains raw `.lly` for regular files and `.llyc` with `filter: none` for
  directories (unchanged).
- **Only level 3 raw baseline / seven variants:** `raw_l1` is included for
  context; L5, multithreaded encoding, DXT/raw-specific loly filter options
  or other SREP switch combinations were not benchmarked here.  All
  measurements ran on one binary snapshot and one host.

## Reproducing

```sh
make                                            # build/loly
python3 -I tools/bench/bench_filters.py --list  # show 34 cases
python3 -I tools/bench/bench_filters.py --no-srep \
  --work-dir /tmp/loly-wp42-bench/filters-nosrep
python3 -I tools/bench/bench_filters.py \
  --srep-path /home/forum/git/ytool/srep64 \
  --work-dir /tmp/loly-wp42-bench/filters \
  --json-out /tmp/loly-wp42-bench/filters/filters_report.json \
  --md-out   /tmp/loly-wp42-bench/filters/filters_report.md
```

The script never modifies sources, fixtures, or reference binaries; it
writes generated inputs, streams, and reports only under `--work-dir`.
