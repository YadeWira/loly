# Benchmarks: loly vs original lolz v22c4b

## 0.6.0 speed and threads (2026-12-22)

Host: 64 CPUs, Linux x86_64.  Inputs are copies of files from the local corpus.
"five files" are a GenBank text, a Mach-O executable, a PostScript file, an XCF
image and an ASF audio file (1.3-2.6 MiB each; times and sizes are summed).
`rep21` is 21 copies of a 1 MiB block, `rep64` 16 copies of a 4 MiB block,
`mix8`/`big32`/`mix128` are concatenations of real files of 8, 32 and 128 MiB.

### Release 0.5.2 against 0.6.0, default options

Wall and CPU time of `loly a` (including its verification), output bytes, peak
RSS of compression and decompression.  The load column is the highest 1-minute
load average recorded for the 0.5.2 / 0.6.0 runs (the 0.5.2 runs, and the 0.6.0
L4-L5 runs, shared the host with other test jobs).

| input | level | wall s | CPU s | output B | compress RSS MB | decompress RSS MB | load |
|---|---|---:|---:|---:|---:|---:|---:|
| five files | L1 | 3.7 -> 2.6 | 3.7 -> 2.5 | 5,467,650 -> 5,513,285 (+0.8%) | 43 -> 45 | 23 -> 23 | 18/2 |
| five files | L2 | 4.8 -> 3.4 | 4.7 -> 3.3 | 5,382,610 -> 5,406,986 (+0.5%) | 50 -> 53 | 23 -> 23 | 17/2 |
| five files | L3 | 46.7 -> 16.4 | 46.6 -> 18.2 | 4,928,120 -> 4,933,981 (+0.1%) | 107 -> 123 | 23 -> 23 | 16/2 |
| five files | L4 | 240.1 -> 112.1 | 239.9 -> 172.8 | 4,896,588 -> 4,896,588 | 107 -> 175 | 23 -> 23 | 17/15 |
| five files | L5 | 433.7 -> 188.6 | 433.4 -> 294.8 | 4,888,404 -> 4,888,404 | 111 -> 187 | 23 -> 23 | 21/18 |
| big32 | L1 | 42.8 -> 4.9 | 42.8 -> 13.3 | 19,947,230 -> 20,029,637 (+0.4%) | 226 -> 343 | 55 -> 93 | 7/2 |
| big32 | L2 | 78.7 -> 5.7 | 78.7 -> 17.0 | 19,811,236 -> 19,857,195 (+0.2%) | 247 -> 376 | 70 -> 93 | 11/2 |
| big32 | L3 | 359.6 -> 19.9 | 359.6 -> 64.4 | 18,735,274 -> 18,742,669 (+0.0%) | 346 -> 589 | 69 -> 92 | 15/2 |
| big32 | L4 | 1382.0 -> 630.0 | 1381.8 -> 1010.1 | 18,706,366 -> 18,706,366 | 357 -> 711 | 70 -> 70 | 7/5 |
| big32 | L5 | 1651.1 -> 760.4 | 1650.6 -> 1231.3 | 18,697,413 -> 18,697,413 | 369 -> 689 | 70 -> 69 | 3/2 |
| rep21 | L1 | 0.7 -> 0.5 | 0.7 -> 0.8 | 466,217 -> 944,121 (+103%) | 144 -> 183 | 35 -> 48 | 9/2 |
| rep21 | L2 | 0.8 -> 0.6 | 0.8 -> 0.9 | 447,674 -> 901,308 (+101%) | 154 -> 195 | 40 -> 48 | 9/2 |
| rep21 | L3 | 5.0 -> 2.4 | 5.0 -> 4.6 | 412,341 -> 816,203 (+98%) | 162 -> 200 | 40 -> 48 | 9/2 |
| rep21 | L4 | 40.3 -> 30.1 | 40.2 -> 37.9 | 395,791 -> 395,791 | 165 -> 254 | 40 -> 40 | 9/8 |
| rep21 | L5 | 59.7 -> 41.1 | 59.7 -> 54.1 | 393,961 -> 393,961 | 164 -> 265 | 40 -> 40 | 7/9 |

### Choosing the automatic stream count (levels 1-3)

Each cell: wall time / output bytes / compression peak RSS (streams).
"2 MiB share" is the development build before the minimum was raised: one
stream per 2 MiB.  "8 MiB share" is 0.6.0.  The last column compares 0.6.0 with
`--threads=1`.  Run alone on the host, load average 1.6-6.8 before each run
(part of it decaying from the previous run of this same job).

| input | level | 2 MiB share | 8 MiB share (0.6.0) | `--threads=1` | 0.6.0 size vs one stream |
|---|---|---|---|---|---:|
| rep21 | L1 | 0.71 s / 4,703,931 / 333 MB (10) | 0.54 s / 944,121 / 186 MB (2) | 0.61 s / 474,964 / 144 MB (1) | +98.8% |
| rep21 | L2 | 0.74 s / 4,491,123 / 363 MB (10) | 0.56 s / 901,308 / 190 MB (2) | 0.66 s / 453,391 / 151 MB (1) | +98.8% |
| rep21 | L3 | 2.99 s / 4,051,317 / 504 MB (10) | 2.41 s / 816,203 / 194 MB (2) | 2.57 s / 412,341 / 162 MB (1) | +97.9% |
| mix8 | L1 | 1.16 s / 6,020,810 / 172 MB (4) | 3.04 s / 6,022,372 / 85 MB (1) | 3.05 s / 6,022,372 / 85 MB (1) | +0.0% |
| mix8 | L2 | 1.19 s / 6,001,458 / 189 MB (4) | 3.82 s / 6,002,168 / 92 MB (1) | 3.63 s / 6,002,168 / 91 MB (1) | +0.0% |
| mix8 | L3 | 5.99 s / 5,882,145 / 341 MB (4) | 10.05 s / 5,875,501 / 198 MB (1) | 12.84 s / 5,875,501 / 168 MB (1) | +0.0% |
| big32 | L1 | 2.39 s / 20,082,746 / 579 MB (16) | 5.27 s / 20,029,637 / 334 MB (4) | 12.75 s / 20,026,599 / 230 MB (1) | +0.0% |
| big32 | L2 | 2.43 s / 19,921,664 / 649 MB (16) | 5.79 s / 19,857,195 / 376 MB (4) | 27.07 s / 19,853,777 / 252 MB (1) | +0.0% |
| big32 | L3 | 7.48 s / 18,844,506 / 1088 MB (16) | 19.50 s / 18,742,669 / 590 MB (4) | 131.67 s / 18,735,274 / 335 MB (1) | +0.0% |
| mix128 | L1 | 12.14 s / 83,151,884 / 1257 MB (16) | 12.03 s / 83,151,884 / 1264 MB (16) | 66.22 s / 82,618,013 / 791 MB (1) | +0.6% |
| mix128 | L2 | 14.44 s / 82,571,872 / 1399 MB (16) | 14.84 s / 82,571,872 / 1400 MB (16) | 175.26 s / 81,926,684 / 812 MB (1) | +0.8% |
| mix128 | L3 | 48.59 s / 78,833,123 / 2332 MB (16) | 48.29 s / 78,833,123 / 2306 MB (16) | 949.94 s / 77,043,838 / 987 MB (1) | +2.3% |
| rep64 | L1 | 5.71 s / 55,186,269 / 884 MB (16) | 4.24 s / 27,603,013 / 594 MB (8) | 2.63 s / 3,465,891 / 364 MB (1) | +696.4% |
| rep64 | L2 | 7.17 s / 55,050,893 / 1052 MB (16) | 4.86 s / 27,534,829 / 615 MB (8) | 3.13 s / 3,456,466 / 385 MB (1) | +696.6% |
| rep64 | L3 | 15.96 s / 51,448,189 / 1844 MB (16) | 11.92 s / 25,745,541 / 1035 MB (8) | 8.07 s / 3,252,747 / 464 MB (1) | +691.5% |

The blocks of the input are dealt to the streams in turn and each stream has
its own history, so repeated data is often stored again by each of them:
`--threads=1` keeps the ratio.  Inputs under 16 MiB now use one
stream, so their levels 1-2 are slower than with the 2 MiB share.

## 0.5.0 measurements (2026-12-22)

Measured on the 0.5.0 tree against 0.4.0 rebuilt from tag sources on the same host.
The host was shared and heavily loaded (load average about 30-78), so **no wall
times are reported**: only stream sizes and paired CPU-time (user+sys) ratios.
All runs use `--threads=1`. Decode speed was not re-measured.

### Corpus survey (134 files, 50,986,537 B of input)

Sample of the local file-format corpus, 12 files per category (2 unknown).
Original sizes are from packing with `-mt1 -d16m`, not the original's default
options. All loly streams round-tripped with loly 0.5.0; the original unpacker
decoded all 268 L4/L5 0.5.0 streams byte-exact.

| level | 0.4.0 B | 0.5.0 B | 0.5.0 vs 0.4.0 | 0.4.0 vs orig | 0.5.0 vs orig | vs 0.4.0 smaller/equal/larger | vs orig smaller/equal/larger | CPU 0.5.0/0.4.0 (total, median, max) |
|---|---:|---:|---:|---:|---:|---|---|---|
| L1 | 33,095,966 | 33,095,966 | 0.00% | +6.71% | +6.71% | 0/134/0 | 2/0/132 | 1.00, 1.01, 1.39 |
| L3 | 31,444,671 | 31,372,854 | -0.23% | +1.38% | +1.15% | 76/11/47 | 46/1/87 | 1.02, 1.02, 1.67 |
| L4 | 31,392,844 | 31,088,435 | -0.97% | +1.22% | +0.23% | 84/50/0 | 74/0/60 | 2.88, 3.39, 6.05 |
| L5 | 31,379,382 | 31,073,364 | -0.98% | +1.17% | +0.19% | 88/46/0 | 82/0/52 | 2.73, 3.35, 5.78 |

The worst L3 growth is +2.15 % (53,983 -> 55,146 B). L5 is larger than L3 on 5
files (871 B in total; 8 files and 2,445 B in 0.4.0).

| category (files) | L1 vs orig | L3 vs orig | L4 vs orig | L5 vs orig | L3 vs 0.4.0 | L4 vs 0.4.0 | L5 vs 0.4.0 |
|---|---:|---:|---:|---:|---:|---:|---:|
| audio (12) | +5.57% | +0.75% | +0.02% | +0.01% | -0.02% | -0.73% | -0.74% |
| document (12) | +3.08% | +0.62% | +0.39% | +0.32% | -0.07% | -0.18% | -0.15% |
| executable (12) | +3.59% | +0.61% | +0.32% | +0.26% | -0.03% | -0.21% | -0.22% |
| font (12) | +17.88% | +1.09% | +0.26% | +0.09% | -0.62% | -1.05% | -0.91% |
| image (12) | +2.42% | -0.14% | -0.21% | -0.25% | -0.13% | -0.15% | -0.17% |
| music (12) | +15.46% | +2.93% | -0.03% | -0.07% | -1.59% | -4.07% | -3.99% |
| other (12) | +11.28% | +0.85% | +0.25% | -0.04% | -0.11% | -0.18% | -0.21% |
| poly (12) | +25.94% | +4.11% | +0.10% | +0.06% | -2.19% | -5.34% | -4.98% |
| text (12) | +53.58% | +1.43% | -0.89% | -0.77% | +0.03% | -0.58% | -0.66% |
| video (12) | +5.34% | +0.92% | +0.49% | +0.41% | -0.07% | -0.28% | -0.32% |
| archive (12) | +4.70% | +1.89% | +0.28% | +0.26% | -0.19% | -1.74% | -1.77% |
| unknown (2) | +14.83% | +0.50% | +0.19% | -0.07% | -0.08% | -0.09% | -0.19% |

### 35-case campaign (14,315,909 B)

| variant | 0.4.0 B | 0.5.0 B | cases smaller/equal/larger vs 0.4.0 |
|---|---:|---:|---|
| L1 | 3,667,390 | 3,667,390 | 0/35/0 |
| L3 | 3,533,876 | 3,533,932 | 2/28/5 |
| L5 | 3,455,543 | 3,449,051 | 5/30/0 |
| L3 `--detect=off` | 3,638,900 | 3,638,962 | 5/24/6 |
| L3 `--ldmf=off` | 3,533,876 | 3,533,932 | 2/28/5 |
| L3 `--threads=4` | 3,575,233 | 3,575,331 | 3/26/6 |
| L3 `--lmode=1 --threads=4` | 3,533,868 | 3,533,924 | 2/28/5 |

A separate paired run gave L4 3,482,676 -> 3,451,381 B (-0.90 %, CPU x2.71) and
L5 CPU x3.51 for -0.19 %. Some files gain nothing: `gen_text_4m` at L5 keeps the
same size (915,966 B) at several times the encode cost.

13-case subset against the original default options (1,421,142 B):

| level | 0.5.0 B | vs original | smaller/equal/larger |
|---|---:|---:|---|
| L1 | 1,501,822 | +5.68% | 5/0/8 |
| L3 | 1,484,878 | +4.48% | 8/0/5 |
| L5 | 1,453,277 | +2.26% (0.4.0: +2.67%) | 8/0/5 |

---

The rest of this document is **historical** (0.4.0 campaign, 0.3.0 codec). Its
loly L3/L5 sizes and all encode times do not describe 0.5.0.

## Benchmarks: 0.4.0 campaign, 0.3.0 codec (historical)

Reproducible benchmark suite in `tools/bench/` and a fresh measurement
campaign run on the shared host `pcforum` on 2026-12-21 (UTC) for current
main at commit `9c3868e4265af3bde61eed70da4b4bdc801cbfe9` (branch
`wp42-bench`; version `0.3.0` pre-release version string; includes WP38
encoder model-context/ldmf improvements, WP39 decoder fast paths, WP40
`.llyc` OSREP/SREP filters and filter progress/cancellation commits). The
codec (encoder/decoder/stream format) is unchanged in the 0.4.0 release, so
these numbers apply to 0.4.0; the 0.4.0 version bump/rebuild is not a codec
change.  The entire 35-case suite including
the original packer/decoder under Wine was re-run with the same corpus,
levels, variants, run counts, and commands as the historical v0.2.0
campaign.  Filter benchmarking is separate: see [FILTERS-BENCH.md](FILTERS-BENCH.md).

Fresh raw results (saved outside the repository as the work directory):

- `/tmp/loly-wp42-bench/bench/bench_report.json`
- `/tmp/loly-wp42-bench/bench/bench_report.md`
- `/tmp/loly-wp42-bench/bench/streams/<case>/<variant>.lolz`
- `/tmp/loly-wp42-bench/bench/run.log` (full console log)
- `/tmp/loly-wp42-bench/loly-snapshot` (binary copy timed; never rebuilt during the run)
- `/tmp/loly-wp42-bench/bench-start.txt`, `/tmp/loly-wp42-bench/bench-end.txt`

Historical v0.2.0 raw results remain untouched under
`/mnt/IA_LAB/agentes/loly/work/wp31/bench/` and
`/mnt/IA_LAB/agentes/loly/work/wp31/supplement/`.

## Environment and measured build

- **Date (UTC):** 2026-12-21, campaign started 19:55:32 UTC, finished
  ~20:10:33 UTC (~15 min wall clock including Wine oracle work).
- **Host/kernel:** `pcforum`, Linux `6.12.122+deb13-amd64`, x86_64.
- **CPU:** Intel Xeon E5-2697A v4 @ 2.60 GHz, 64 logical CPUs.
- **RAM:** 157.1 GiB (`MemTotal` 164,702,556 KiB).
- **Load average (start/end):** `3.44 3.54 3.42` / `7.30 5.86 4.70`
  (shared machine; lower than the historical v0.2.0 campaign's ~16-22, but
  other agents became more active near the end).
- **loly:** snapshot of `build/loly` copied at campaign start to
  `/tmp/loly-wp42-bench/loly-snapshot`.
  - sha256: `e250171a6eb33df0447b3d23c507e1473923b94c616a19e25e56249d3952484d`
  - version: `loly 0.3.0 (lolz v22c4b stream format)`, codec core
    `0.3.0 (capabilities: decode encode inspect)`, FreePascal 3.2.2,
    x86_64-Linux release.
  - git HEAD: `9c3868e4265af3bde61eed70da4b4bdc801cbfe9`.
- **Wine:** `wine-10.0 (Debian 10.0~repack-6)`.
- **Original binaries:** `tools/oracle/oracle.sh` -> lolz v22c4b
  (`lolz_x64.exe`, `cls-lolz_x64.exe`); report banner field null as before.
- **Oracle Wine startup baseline:** `oracle.sh version` run twice at start,
  min **2483.6 ms** (runs 2483.6 / 2517.1 ms).  Included in all original
  packer/decoder times below.
- **Python:** 3.13.5.

**Cross-campaign timing caveat:** the host state differed from the v0.2.0
campaign (13:08:06 UTC, load ~16-22, Wine baseline 2259.1 ms).  Original
Wine pack/unpack totals in this run are ~1.45-1.9x slower than the historical
totals (e.g. `orig_default` pack 59.86 s vs 41.14 s; oracle unpack 42.88 s
vs 22.71 s), while loly L1 encode is faster (2.65 s vs 3.20 s).  Do not
compare absolute wall times across campaigns as if they were controlled;
stream sizes/ratios are deterministic and directly comparable.

## Suite and commands

Scripts (unchanged by this wave):

- `tools/bench/compare_lolz.py` — stdlib-only orchestrator;
- `tools/bench/compare_lolz.sh` — wrapper invoking `python3 -I`;
- `tools/bench/README.md` — full option/corpus reference (unchanged);
- `tools/bench/bench_filters.py` — separate OSREP/SREP filter benchmark.

Exact command templates timed by the suite:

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

Campaign command actually run:

```sh
tools/bench/compare_lolz.sh \
  --corpus full --levels 1,3,5 --threads 1 \
  --detect-off-level 3 --ldmf-off-level 3 --mt-level 3 --mt-threads 4 \
  --loly /tmp/loly-wp42-bench/loly-snapshot \
  --work-dir /tmp/loly-wp42-bench/bench \
  --json-out /tmp/loly-wp42-bench/bench/bench_report.json \
  --md-out   /tmp/loly-wp42-bench/bench/bench_report.md \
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

Original packer variants measured: `orig_default` (`-mt1 -d16m`) and
`orig_ldmf0` (`-mt1 -d16m -ldmf0`) on the 13-case oracle subset; plus
`orig_ldmf1` (`-mt1 -d16m -ldmf1`), `orig_mtt0_mt3_d64m`
(`-mtt0 -mt3 -d64m`) and `orig_mtt1` (`-mtt1 -mt1 -d16m`) on their
2-case special subsets.

Corpus: **35 cases**, 14,315,909 input bytes total: all 28 committed
`tests/fixtures/inputs/*.bin` (read-only) plus 7 deterministic generated
inputs (`gen_text_1m`, `gen_mixed_1m`, `gen_zero_1m`, `gen_repeat_1m`,
`gen_random_1m`, `gen_text_4m`, `gen_mixed_4m`).  Oracle subset: 13 cases
(8 content/size fixtures, 4 generated 1 MiB cases, `gen_mixed_4m`).
Original-decoder acceptance subset: 7 representative cases (`fix_text_64k`,
`fix_mixed_64k`, `fix_raw32_64k`, `fix_dxt1_32k`, `gen_text_1m`,
`gen_mixed_1m`, `gen_mixed_4m`) x 7 loly variants = 49 checks.

Timing methodology is unchanged: loly encode/decode wall time = best of 3
runs for inputs <= 2 MiB, best of 1 run for the two 4 MiB inputs, fresh CLI
processes with `--no-verify --no-sync` (encode) / `--no-sync` (decode);
original packer/decoder = single run under Wine including startup.  Every
stream is decoded and compared by size + SHA-256; Python refdec is not timed.

Verification outcome: **0 failures**; all **245** loly streams (35 cases x 7
variants) round-tripped byte-exact with `loly x`; all **32** original-packed
streams (26 default/ldmf0 + 6 special-variant streams) decoded byte-exact
with both `loly x` and the original decoder; all **49/49** original-decoder
acceptance checks passed; no input was modified.

## Summary: aggregate stream sizes and times (0.4.0 campaign, measured with 0.3.0 codec)

loly variants over all **35 cases / 14,315,909 input bytes**:

| variant | cases | input B | stream B | ratio | encode total | encode mean | decode total | decode mean |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `loly_l1` (L1, t1) | 35 | 14,315,909 | 3,667,390 | 25.618% | 2.65 s | 75.8 ms | 669.6 ms | 19.1 ms |
| `loly_l3` (L3, t1) | 35 | 14,315,909 | 3,533,876 | 24.685% | 41.88 s | 1.20 s | 691.7 ms | 19.8 ms |
| `loly_l5` (L5, t1) | 35 | 14,315,909 | 3,455,543 | 24.138% | 125.01 s | 3.57 s | 692.8 ms | 19.8 ms |
| `loly_l3_dt0` (L3 detect-off, t1) | 35 | 14,315,909 | 3,638,900 | 25.419% | 36.48 s | 1.04 s | 712.8 ms | 20.4 ms |
| `loly_l3_ldmf0` (L3 ldmf-off, t1) | 35 | 14,315,909 | 3,533,876 | 24.685% | 41.67 s | 1.19 s | 695.6 ms | 19.9 ms |
| `loly_l3_t4` (L3, mtt0, t4) | 35 | 14,315,909 | 3,575,233 | 24.974% | 14.40 s | 411.3 ms | 1.29 s | 37.0 ms |
| `loly_l3_mtt1_t4` (L3, lmode=1, t4) | 35 | 14,315,909 | 3,533,868 | 24.685% | 41.85 s | 1.20 s | 691.3 ms | 19.8 ms |

Original packer/decoder variants (different case subsets; compare only
within the same subset):

| variant | cases | input B | stream B | ratio | pack total | pack mean | oracle unpack total | oracle unpack mean |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `orig_default` (`-mt1 -d16m`) | 13 | 8,781,824 | 1,421,142 | 16.183% | 59.86 s | 4.60 s | 42.88 s | 3.30 s |
| `orig_ldmf0` (`-mt1 -d16m -ldmf0`) | 13 | 8,781,824 | 1,420,986 | 16.181% | 61.64 s | 4.74 s | 42.87 s | 3.30 s |
| `orig_ldmf1` (`-mt1 -d16m -ldmf1`) | 2 | 1,114,112 | 234,256 | 21.026% | 9.23 s | 4.62 s | 6.67 s | 3.34 s |
| `orig_mtt0_mt3_d64m` (`-mtt0 -mt3 -d64m`) | 2 | 1,114,112 | 238,522 | 21.409% | 8.29 s | 4.14 s | 6.60 s | 3.30 s |
| `orig_mtt1` (`-mtt1 -mt1 -d16m`) | 2 | 131,072 | 31,903 | 24.340% | 6.67 s | 3.33 s | 6.88 s | 3.44 s |

## Paired comparison on the 13-case oracle subset (fresh)

Same 13 cases (8,781,824 input bytes) for loly and original.  "loly/orig" is
summed stream bytes ratio; delta relative to original; "smaller/equal/larger"
counts per-case stream-size outcomes.  "loly dec (own)" = loly decoding loly
streams; "loly dec (orig)" = loly decoding original streams; "orig dec" =
original decoder under Wine.

| pair (loly / original) | cases | loly B | orig B | loly/orig | delta | smaller/equal/larger | loly enc | loly dec (own) | loly dec (orig) | orig dec |
|---|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|
| `loly_l1` / `orig_default` | 13 | 1,501,822 | 1,421,142 | 1.0568 | +5.68% | 5/0/8 | 1.29 s | 275.4 ms | 287.4 ms | 42.88 s |
| `loly_l3` / `orig_default` | 13 | 1,484,835 | 1,421,142 | 1.0448 | +4.48% | 8/0/5 | 22.70 s | 301.1 ms | 287.4 ms | 42.88 s |
| `loly_l5` / `orig_default` | 13 | 1,459,093 | 1,421,142 | 1.0267 | +2.67% | 8/0/5 | 51.84 s | 309.8 ms | 287.4 ms | 42.88 s |
| `loly_l3_dt0` / `orig_default` | 13 | 1,531,655 | 1,421,142 | 1.0778 | +7.78% | 6/0/7 | 16.73 s | 314.5 ms | 287.4 ms | 42.88 s |
| `loly_l3_ldmf0` / `orig_default` | 13 | 1,484,835 | 1,421,142 | 1.0448 | +4.48% | 8/0/5 | 21.72 s | 306.5 ms | 287.4 ms | 42.88 s |
| `loly_l3_t4` / `orig_default` | 13 | 1,506,034 | 1,421,142 | 1.0597 | +5.97% | 0/0/13 | 7.94 s | 562.4 ms | 287.4 ms | 42.88 s |
| `loly_l3_mtt1_t4` / `orig_default` | 13 | 1,484,835 | 1,421,142 | 1.0448 | +4.48% | 8/0/5 | 21.47 s | 296.4 ms | 287.4 ms | 42.88 s |
| `loly_l1` / `orig_ldmf0` | 13 | 1,501,822 | 1,420,986 | 1.0569 | +5.69% | 4/0/9 | 1.29 s | 275.4 ms | 257.6 ms | 42.87 s |
| `loly_l3` / `orig_ldmf0` | 13 | 1,484,835 | 1,420,986 | 1.0449 | +4.49% | 8/0/5 | 22.70 s | 301.1 ms | 257.6 ms | 42.87 s |
| `loly_l5` / `orig_ldmf0` | 13 | 1,459,093 | 1,420,986 | 1.0268 | +2.68% | 8/0/5 | 51.84 s | 309.8 ms | 257.6 ms | 42.87 s |
| `loly_l3_dt0` / `orig_ldmf0` | 13 | 1,531,655 | 1,420,986 | 1.0779 | +7.79% | 6/0/7 | 16.73 s | 314.5 ms | 257.6 ms | 42.87 s |
| `loly_l3_ldmf0` / `orig_ldmf0` | 13 | 1,484,835 | 1,420,986 | 1.0449 | +4.49% | 8/0/5 | 21.72 s | 306.5 ms | 257.6 ms | 42.87 s |
| `loly_l3_t4` / `orig_ldmf0` | 13 | 1,506,034 | 1,420,986 | 1.0599 | +5.99% | 0/0/13 | 7.94 s | 562.4 ms | 257.6 ms | 42.87 s |
| `loly_l3_mtt1_t4` / `orig_ldmf0` | 13 | 1,484,835 | 1,420,986 | 1.0449 | +4.49% | 8/0/5 | 21.47 s | 296.4 ms | 257.6 ms | 42.87 s |

Special original pairs (`orig_ldmf1`, `orig_mtt0_mt3_d64m`, `orig_mtt1` on
their 2-case subsets) are in the generated Markdown report and summarized
under "Special oracle variants" below; original stream sizes match the
historical numbers exactly while fresh `loly_l3` deltas are slightly
smaller (`orig_ldmf1` +4.54%, `orig_mtt0_mt3_d64m` +2.67%, `orig_mtt1`
+0.87%).

## Per-case stream sizes (35 cases, fresh)

`L1` = `--level=1 --threads=1`; `L3` = `--level=3 --threads=1`; `L5` =
`--level=5 --threads=1`; `dt0` = `--level=3 --detect=off --threads=1`;
`ldmf0` = `--level=3 --ldmf=off --threads=1`; `L3 t4` = `--level=3
--threads=4` (mtt0); `mtt1 t4` = `--level=3 --lmode=1 --threads=4`.
Sizes are stream bytes; `L3 ratio` is L3 stream / input (empty input has no
ratio).

| case | input B | L1 | L3 | L5 | dt0 | ldmf0 | L3 t4 | mtt1 t4 | L3 ratio |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| fix_dds_dxt1_8320 | 8,320 | 964 | 955 | 955 | 3058 | 955 | 1591 | 955 | 11.48% |
| fix_dxt1_32k | 32,768 | 1458 | 1449 | 1463 | 5432 | 1449 | 3226 | 1449 | 4.42% |
| fix_dxt5_16k | 16,384 | 1115 | 1096 | 1096 | 3110 | 1096 | 2112 | 1096 | 6.69% |
| fix_elf_16k | 16,384 | 1406 | 1343 | 1343 | 1343 | 1343 | 1856 | 1343 | 8.20% |
| fix_exe_16k | 16,384 | 1391 | 1330 | 1330 | 1330 | 1330 | 1823 | 1330 | 8.12% |
| fix_mixed_64k | 65,536 | 16167 | 15762 | 15761 | 15762 | 15762 | 16084 | 15762 | 24.05% |
| fix_onebyte_16k | 16,384 | 47 | 47 | 47 | 47 | 47 | 117 | 47 | 0.29% |
| fix_random_16k | 16,384 | 16414 | 16414 | 16414 | 16414 | 16414 | 16461 | 16414 | 100.18% |
| fix_random_64k | 65,536 | 65566 | 65566 | 65566 | 65566 | 65566 | 65617 | 65566 | 100.05% |
| fix_raw16_32k | 32,768 | 435 | 435 | 435 | 21015 | 435 | 952 | 435 | 1.33% |
| fix_raw24_48k | 49,152 | 844 | 844 | 844 | 34723 | 844 | 1625 | 844 | 1.72% |
| fix_raw32_64k | 65,536 | 643 | 643 | 643 | 40316 | 643 | 1290 | 643 | 0.98% |
| fix_raw8_32k | 32,768 | 5261 | 5207 | 5207 | 6748 | 5207 | 10859 | 5207 | 15.89% |
| fix_structured_16k | 16,384 | 1458 | 1432 | 1432 | 1533 | 1432 | 2357 | 1432 | 8.74% |
| fix_structured_64k | 65,536 | 2393 | 2371 | 2371 | 3521 | 2371 | 5627 | 2371 | 3.62% |
| fix_text_16k | 16,384 | 4977 | 4775 | 4773 | 4775 | 4775 | 5814 | 4775 | 29.14% |
| fix_text_64k | 65,536 | 17777 | 16418 | 16246 | 16418 | 16418 | 19031 | 16418 | 25.05% |
| fix_zero_0 | 0 | 23 | 23 | 23 | 23 | 23 | 23 | 15 | - |
| fix_zero_1 | 1 | 29 | 29 | 29 | 29 | 29 | 29 | 29 | 2900.00% |
| fix_zero_100 | 100 | 37 | 37 | 37 | 37 | 37 | 109 | 37 | 37.00% |
| fix_zero_15 | 15 | 36 | 36 | 36 | 36 | 36 | 88 | 36 | 240.00% |
| fix_zero_16 | 16 | 36 | 36 | 36 | 36 | 36 | 89 | 36 | 225.00% |
| fix_zero_16k | 16,384 | 47 | 47 | 47 | 47 | 47 | 117 | 47 | 0.29% |
| fix_zero_2 | 2 | 30 | 30 | 30 | 30 | 30 | 45 | 30 | 1500.00% |
| fix_zero_4k | 4,096 | 39 | 39 | 39 | 39 | 39 | 113 | 39 | 0.95% |
| fix_zero_63 | 63 | 37 | 37 | 37 | 37 | 37 | 105 | 37 | 58.73% |
| fix_zero_64 | 64 | 37 | 37 | 37 | 37 | 37 | 105 | 37 | 57.81% |
| fix_zero_64k | 65,536 | 77 | 77 | 77 | 77 | 77 | 149 | 77 | 0.12% |
| gen_mixed_1m | 1,048,576 | 232076 | 229122 | 227081 | 229122 | 229122 | 230253 | 229122 | 21.85% |
| gen_mixed_4m | 4,194,304 | 889945 | 905612 | 894922 | 905612 | 905612 | 908859 | 905612 | 21.59% |
| gen_random_1m | 1,048,576 | 1048612 | 1048606 | 1048606 | 1048606 | 1048606 | 1048657 | 1048606 | 100.00% |
| gen_repeat_1m | 1,048,576 | 473 | 433 | 433 | 433 | 433 | 843 | 433 | 0.04% |
| gen_text_1m | 1,048,576 | 272423 | 244665 | 231813 | 244665 | 244665 | 250688 | 244665 | 23.33% |
| gen_text_4m | 4,194,304 | 1084722 | 968555 | 915966 | 968555 | 968555 | 977938 | 968555 | 23.09% |
| gen_zero_1m | 1,048,576 | 395 | 368 | 368 | 368 | 368 | 581 | 368 | 0.04% |

## Per-case loly encode timings (best-of-runs wall time, fresh)

`enc` = `loly a` wall time. Best of 3 runs for inputs <= 2 MiB; best of 1
run for the two 4 MiB inputs.

| case | enc L1 | enc L3 | enc L5 | enc dt0 | enc ldmf0 | enc L3 t4 | enc mtt1 t4 |
|---|---:|---:|---:|---:|---:|---:|---:|
| fix_dds_dxt1_8320 | 33.1 ms | 151.9 ms | 381.5 ms | 46.5 ms | 150.3 ms | 138.8 ms | 165.5 ms |
| fix_dxt1_32k | 44.6 ms | 282.6 ms | 778.2 ms | 66.8 ms | 289.9 ms | 252.6 ms | 292.7 ms |
| fix_dxt5_16k | 36.7 ms | 356.1 ms | 944.7 ms | 90.0 ms | 288.8 ms | 199.2 ms | 298.6 ms |
| fix_elf_16k | 12.4 ms | 94.0 ms | 241.7 ms | 93.7 ms | 84.0 ms | 74.4 ms | 84.8 ms |
| fix_exe_16k | 11.1 ms | 91.4 ms | 211.1 ms | 79.6 ms | 89.6 ms | 78.1 ms | 98.7 ms |
| fix_mixed_64k | 17.0 ms | 138.1 ms | 400.6 ms | 140.4 ms | 147.6 ms | 111.8 ms | 128.5 ms |
| fix_onebyte_16k | 11.0 ms | 23.8 ms | 22.5 ms | 32.9 ms | 26.2 ms | 54.7 ms | 29.3 ms |
| fix_random_16k | 17.4 ms | 20.3 ms | 20.3 ms | 19.8 ms | 13.6 ms | 23.0 ms | 19.9 ms |
| fix_random_64k | 31.2 ms | 37.1 ms | 33.8 ms | 32.3 ms | 30.8 ms | 28.6 ms | 31.7 ms |
| fix_raw16_32k | 41.8 ms | 136.6 ms | 143.4 ms | 61.1 ms | 115.9 ms | 90.9 ms | 117.9 ms |
| fix_raw24_48k | 44.2 ms | 155.2 ms | 172.8 ms | 83.2 ms | 137.6 ms | 119.4 ms | 130.7 ms |
| fix_raw32_64k | 50.5 ms | 148.8 ms | 169.5 ms | 101.9 ms | 158.3 ms | 122.8 ms | 154.5 ms |
| fix_raw8_32k | 23.6 ms | 163.3 ms | 318.6 ms | 105.1 ms | 146.3 ms | 101.9 ms | 168.6 ms |
| fix_structured_16k | 22.9 ms | 129.2 ms | 354.4 ms | 62.1 ms | 134.8 ms | 126.4 ms | 130.0 ms |
| fix_structured_64k | 35.8 ms | 396.8 ms | 1.38 s | 156.4 ms | 416.6 ms | 194.5 ms | 437.9 ms |
| fix_text_16k | 17.4 ms | 97.8 ms | 180.8 ms | 98.6 ms | 102.1 ms | 81.1 ms | 88.5 ms |
| fix_text_64k | 24.6 ms | 265.2 ms | 724.5 ms | 321.0 ms | 265.1 ms | 122.8 ms | 263.7 ms |
| fix_zero_0 | 7.1 ms | 9.5 ms | 6.7 ms | 8.8 ms | 5.3 ms | 7.1 ms | 2.2 ms |
| fix_zero_1 | 16.1 ms | 15.0 ms | 13.2 ms | 15.8 ms | 12.9 ms | 17.8 ms | 20.5 ms |
| fix_zero_100 | 16.3 ms | 34.5 ms | 38.6 ms | 26.0 ms | 23.4 ms | 58.6 ms | 36.1 ms |
| fix_zero_15 | 15.7 ms | 31.1 ms | 32.8 ms | 32.9 ms | 35.8 ms | 22.0 ms | 26.6 ms |
| fix_zero_16 | 12.7 ms | 34.6 ms | 34.0 ms | 30.7 ms | 31.2 ms | 21.3 ms | 34.8 ms |
| fix_zero_16k | 14.9 ms | 30.3 ms | 31.7 ms | 26.6 ms | 30.8 ms | 68.4 ms | 40.9 ms |
| fix_zero_2 | 16.0 ms | 11.2 ms | 18.3 ms | 12.4 ms | 12.3 ms | 20.1 ms | 11.5 ms |
| fix_zero_4k | 17.6 ms | 33.7 ms | 32.6 ms | 31.6 ms | 40.7 ms | 60.4 ms | 28.0 ms |
| fix_zero_63 | 14.6 ms | 33.8 ms | 40.5 ms | 29.5 ms | 33.9 ms | 65.8 ms | 33.0 ms |
| fix_zero_64 | 14.5 ms | 32.8 ms | 40.9 ms | 28.4 ms | 30.2 ms | 54.0 ms | 34.2 ms |
| fix_zero_64k | 17.8 ms | 29.1 ms | 30.9 ms | 32.4 ms | 30.8 ms | 66.4 ms | 32.9 ms |
| gen_mixed_1m | 131.2 ms | 2.15 s | 6.57 s | 1.91 s | 1.89 s | 1.02 s | 1.89 s |
| gen_mixed_4m | 690.4 ms | 14.35 s | 25.48 s | 9.07 s | 13.70 s | 4.44 s | 13.42 s |
| gen_random_1m | 327.6 ms | 307.1 ms | 314.4 ms | 321.0 ms | 310.8 ms | 102.6 ms | 293.7 ms |
| gen_repeat_1m | 26.0 ms | 57.1 ms | 56.0 ms | 54.2 ms | 50.1 ms | 74.3 ms | 55.5 ms |
| gen_text_1m | 164.8 ms | 4.35 s | 15.02 s | 4.64 s | 4.34 s | 1.22 s | 4.33 s |
| gen_text_4m | 650.6 ms | 17.61 s | 70.70 s | 18.55 s | 18.44 s | 5.08 s | 18.86 s |
| gen_zero_1m | 25.6 ms | 75.6 ms | 74.3 ms | 73.8 ms | 64.5 ms | 68.0 ms | 62.2 ms |

## Per-case loly decode timings (best-of-runs wall time, fresh)

`dec` = `loly x` wall time.

| case | dec L1 | dec L3 | dec L5 | dec dt0 | dec ldmf0 | dec L3 t4 | dec mtt1 t4 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| fix_dds_dxt1_8320 | 16.8 ms | 11.2 ms | 12.1 ms | 13.7 ms | 15.8 ms | 33.1 ms | 9.5 ms |
| fix_dxt1_32k | 17.2 ms | 14.1 ms | 13.4 ms | 14.3 ms | 13.8 ms | 33.8 ms | 16.3 ms |
| fix_dxt5_16k | 15.5 ms | 12.4 ms | 14.8 ms | 14.5 ms | 9.1 ms | 32.3 ms | 21.0 ms |
| fix_elf_16k | 12.6 ms | 11.5 ms | 14.9 ms | 11.3 ms | 14.8 ms | 35.2 ms | 14.4 ms |
| fix_exe_16k | 12.3 ms | 10.8 ms | 15.2 ms | 14.1 ms | 10.4 ms | 32.9 ms | 9.4 ms |
| fix_mixed_64k | 11.2 ms | 12.2 ms | 14.4 ms | 12.9 ms | 15.5 ms | 24.4 ms | 11.8 ms |
| fix_onebyte_16k | 13.9 ms | 14.9 ms | 15.3 ms | 14.7 ms | 15.1 ms | 32.2 ms | 9.5 ms |
| fix_random_16k | 9.9 ms | 17.3 ms | 13.2 ms | 16.5 ms | 11.0 ms | 33.3 ms | 15.2 ms |
| fix_random_64k | 15.0 ms | 14.4 ms | 15.0 ms | 15.9 ms | 12.5 ms | 31.5 ms | 13.0 ms |
| fix_raw16_32k | 16.5 ms | 15.6 ms | 17.9 ms | 17.3 ms | 13.5 ms | 30.2 ms | 17.0 ms |
| fix_raw24_48k | 18.7 ms | 18.3 ms | 16.2 ms | 13.8 ms | 16.2 ms | 30.9 ms | 17.2 ms |
| fix_raw32_64k | 13.9 ms | 18.5 ms | 17.2 ms | 19.0 ms | 16.9 ms | 31.6 ms | 13.5 ms |
| fix_raw8_32k | 17.3 ms | 17.2 ms | 15.4 ms | 14.4 ms | 16.7 ms | 32.2 ms | 14.4 ms |
| fix_structured_16k | 13.7 ms | 15.2 ms | 16.1 ms | 16.6 ms | 11.4 ms | 35.5 ms | 16.2 ms |
| fix_structured_64k | 14.8 ms | 15.9 ms | 17.0 ms | 13.6 ms | 17.0 ms | 33.0 ms | 15.4 ms |
| fix_text_16k | 17.1 ms | 14.8 ms | 16.6 ms | 15.8 ms | 14.4 ms | 33.1 ms | 14.0 ms |
| fix_text_64k | 15.5 ms | 15.3 ms | 14.1 ms | 16.0 ms | 17.2 ms | 37.1 ms | 13.8 ms |
| fix_zero_0 | 11.6 ms | 9.8 ms | 10.3 ms | 9.2 ms | 9.8 ms | 10.1 ms | 8.6 ms |
| fix_zero_1 | 14.4 ms | 13.1 ms | 11.3 ms | 15.1 ms | 14.3 ms | 14.1 ms | 13.5 ms |
| fix_zero_100 | 11.1 ms | 11.3 ms | 10.3 ms | 9.3 ms | 18.1 ms | 35.7 ms | 10.4 ms |
| fix_zero_15 | 14.6 ms | 14.0 ms | 13.6 ms | 14.6 ms | 16.1 ms | 32.1 ms | 15.3 ms |
| fix_zero_16 | 10.6 ms | 14.4 ms | 10.7 ms | 10.5 ms | 14.5 ms | 30.7 ms | 13.2 ms |
| fix_zero_16k | 14.4 ms | 11.8 ms | 15.0 ms | 14.9 ms | 16.6 ms | 29.3 ms | 14.7 ms |
| fix_zero_2 | 13.4 ms | 17.0 ms | 15.4 ms | 15.3 ms | 13.4 ms | 15.6 ms | 10.7 ms |
| fix_zero_4k | 12.3 ms | 10.8 ms | 15.7 ms | 10.7 ms | 11.9 ms | 37.8 ms | 12.1 ms |
| fix_zero_63 | 11.3 ms | 15.4 ms | 15.7 ms | 14.0 ms | 15.0 ms | 32.5 ms | 13.3 ms |
| fix_zero_64 | 14.2 ms | 14.9 ms | 12.1 ms | 13.8 ms | 13.7 ms | 26.9 ms | 14.7 ms |
| fix_zero_64k | 14.8 ms | 16.0 ms | 11.1 ms | 10.9 ms | 11.0 ms | 32.9 ms | 11.1 ms |
| gen_mixed_1m | 32.5 ms | 30.8 ms | 34.5 ms | 32.5 ms | 33.8 ms | 53.2 ms | 29.6 ms |
| gen_mixed_4m | 65.8 ms | 102.0 ms | 94.5 ms | 95.2 ms | 97.9 ms | 134.5 ms | 93.1 ms |
| gen_random_1m | 16.3 ms | 14.9 ms | 16.2 ms | 19.1 ms | 13.4 ms | 30.5 ms | 16.3 ms |
| gen_repeat_1m | 12.8 ms | 10.4 ms | 14.1 ms | 15.7 ms | 14.7 ms | 32.3 ms | 10.1 ms |
| gen_text_1m | 35.7 ms | 31.5 ms | 27.5 ms | 33.0 ms | 30.7 ms | 51.2 ms | 34.3 ms |
| gen_text_4m | 98.7 ms | 91.0 ms | 87.9 ms | 106.8 ms | 92.3 ms | 108.7 ms | 113.7 ms |
| gen_zero_1m | 13.2 ms | 12.8 ms | 18.1 ms | 17.9 ms | 16.9 ms | 34.6 ms | 15.0 ms |

## Per-case original packer results (13-case oracle subset, fresh)

`orig def` = `-mt1 -d16m`; `orig ldmf0` = `-mt1 -d16m -ldmf0`.
`L3/def` and `L3/ldmf0` are loly L3 stream bytes divided by the original
stream bytes.  All decoded outputs matched the input byte-for-byte.  `pack`
and `oracle dec` are raw Wine wall times including startup overhead.

| case | input B | orig def B | pack def | oracle dec def | orig ldmf0 B | pack ldmf0 | oracle dec ldmf0 | loly L3 B | loly L3/def | L3/ldmf0 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| fix_dxt1_32k | 32,768 | 1,333 | 3.33 s | 3.35 s | 1,321 | 3.31 s | 3.38 s | 1,449 | 1.0870 | 1.0969 |
| fix_dxt5_16k | 16,384 | 1,178 | 3.46 s | 3.34 s | 1,166 | 3.45 s | 3.27 s | 1,096 | 0.9304 | 0.9400 |
| fix_exe_16k | 16,384 | 1,369 | 3.30 s | 3.31 s | 1,357 | 3.35 s | 3.27 s | 1,330 | 0.9715 | 0.9801 |
| fix_mixed_64k | 65,536 | 15,856 | 3.40 s | 3.15 s | 15,844 | 3.46 s | 3.41 s | 15,762 | 0.9941 | 0.9948 |
| fix_random_64k | 65,536 | 65,584 | 3.35 s | 3.36 s | 65,572 | 3.29 s | 3.33 s | 65,566 | 0.9997 | 0.9999 |
| fix_raw32_64k | 65,536 | 976 | 3.18 s | 3.28 s | 964 | 3.29 s | 3.40 s | 643 | 0.6588 | 0.6670 |
| fix_structured_64k | 65,536 | 3,804 | 3.82 s | 3.27 s | 3,792 | 3.64 s | 3.27 s | 2,371 | 0.6233 | 0.6253 |
| fix_text_64k | 65,536 | 16,071 | 3.34 s | 3.30 s | 16,059 | 3.49 s | 3.30 s | 16,418 | 1.0216 | 1.0224 |
| gen_mixed_1m | 1,048,576 | 218,400 | 5.86 s | 3.32 s | 218,388 | 5.81 s | 3.30 s | 229,122 | 1.0491 | 1.0492 |
| gen_mixed_4m | 4,194,304 | 875,953 | 13.60 s | 3.28 s | 875,941 | 13.55 s | 3.29 s | 905,612 | 1.0339 | 1.0339 |
| gen_repeat_1m | 1,048,576 | 474 | 3.77 s | 3.28 s | 462 | 4.01 s | 3.16 s | 433 | 0.9135 | 0.9372 |
| gen_text_1m | 1,048,576 | 219,761 | 4.97 s | 3.35 s | 219,749 | 6.60 s | 3.28 s | 244,665 | 1.1133 | 1.1134 |
| gen_zero_1m | 1,048,576 | 383 | 4.48 s | 3.30 s | 371 | 4.39 s | 3.23 s | 368 | 0.9608 | 0.9919 |

## Special oracle variants (2 cases each, fresh)

| case | variant | stream B | pack | oracle dec | loly L3 / orig | ldmf/lmode/threads | block |
|---|---|---:|---:|---:|---:|---|---:|
| fix_mixed_64k | `orig_ldmf1` (`-mt1 -d16m -ldmf1`) | 15,856 | 3.48 s | 3.32 s | 0.9941 | 1/0/t1 | 2M |
| fix_mixed_64k | `orig_mtt0_mt3_d64m` (`-mtt0 -mt3 -d64m`) | 16,217 | 3.34 s | 3.35 s | 0.9719 | 1/0/t3 | 2M |
| fix_mixed_64k | `orig_mtt1` (`-mtt1 -mt1 -d16m`) | 15,844 | 3.34 s | 3.51 s | 0.9948 | 0/1/t1 | 16M |
| fix_text_64k | `orig_mtt1` (`-mtt1 -mt1 -d16m`) | 16,059 | 3.33 s | 3.37 s | 1.0224 | 0/1/t1 | 16M |
| gen_mixed_1m | `orig_ldmf1` (`-mt1 -d16m -ldmf1`) | 218,400 | 5.75 s | 3.35 s | 1.0491 | 1/0/t1 | 2M |
| gen_mixed_1m | `orig_mtt0_mt3_d64m` (`-mtt0 -mt3 -d64m`) | 222,305 | 4.94 s | 3.25 s | 1.0307 | 1/0/t3 | 2M |

`-ldmf1` produced byte-identical streams to `orig_default` (same SHA-256) on
both tested cases.  `orig_ldmf0` streams are exactly 12 bytes smaller than
`orig_default` on every one of the 13 oracle-subset cases (1,420,986 vs
1,421,142 aggregate).  `orig_mtt1` forces `ldmf=0` and `lmode=1`.

## Changes versus the historical v0.2.0 campaign

Deterministic stream sizes and ratios:

- **L1 unchanged:** `loly_l1` is byte-size identical to the v0.2.0 table
  (3,667,390 B aggregate).  All original packer stream sizes are also
  identical to v0.2.0.
- **L3/L5/dt0/t4 smaller (WP38):** `loly_l3` 3,533,876 B vs 3,534,681
  (-805 B, -0.0228%, ratio 24.691% -> 24.685%); `loly_l5` 3,455,543 vs
  3,456,249 (-706 B); `loly_l3_dt0` 3,638,900 vs 3,640,124 (-1,224 B);
  `loly_l3_t4` 3,575,233 vs 3,577,580 (-2,347 B); `loly_l3_mtt1_t4`
  3,533,868 vs 3,534,270 (-402 B).  Per-case improvements include
  `fix_text_64k` 16,567 -> 16,418 (-149 B), `fix_dxt5_16k` 1,127 -> 1,096
  (-31 B), `fix_dxt1_32k` 1,470 -> 1,449 (-21 B), `fix_dds_dxt1_8320`
  975 -> 955 (-20 B), `fix_raw8_32k` 5,273 -> 5,207 (-66 B),
  `fix_structured_16k` 1,470 -> 1,432 (-38 B), `fix_exe_16k`
  1,369 -> 1,330 (-39 B), `fix_elf_16k` 1,384 -> 1,343 (-41 B),
  `gen_repeat_1m` 457 -> 433 (-24 B).  Many 64 KiB/1 MiB/4 MiB cases are
  exactly 12 B smaller (see ldmf note below); all 35 L3 cases are smaller or
  equal.
- **WP38 omits unused ldmf metadata:** the fresh headers for L3/L5/dt0/t4
  report `ldmf=0` on this corpus, and `loly_l3` (`--level=3`, ldmf enabled by
  preset) now produces byte-identical streams to `loly_l3_ldmf0`
  (`--ldmf=off`) on all 35 cases (3,533,876 B both).  Previously ldmf on was
  403 B larger than ldmf off (3,534,681 vs 3,534,278).  `mtt1 t4` equals
  L3/ldmf0 on all cases except empty `fix_zero_0` (15 B vs 23 B; aggregate
  -8 B).  This means the ldmf ablation no longer separates on <= 4 MiB
  inputs: there are no long-distance pieces beyond the dictionary, so WP38
  emits no ldmf bit/blob.  Long-distance benefit still needs inputs larger
  than the dictionary (see `src/c/README.md`).
- **Paired vs original:** loly/orig deltas improved slightly: L3 +4.48%
  (was +4.51%), L5 +2.67% (was +2.69%), dt0 +7.78% (was +7.82%), t4 +5.97%
  (was +6.06%); per-case smaller/equal/larger counts improved by one win
  (`fix_exe_16k` is now 1,330 vs 1,369 original): L3 8/0/5 (was 7/1/5), L5
  8/0/5 (was 7/1/5), ldmf0 8/0/5 (was 7/1/5).  Clear loly wins in fresh
  data: `fix_structured_64k` (-37.7% vs orig default), `fix_raw32_64k`
  (-34.1%), `fix_dxt5_16k` (-7.0%), `gen_repeat_1m` (-8.6%), `gen_zero_1m`
  (-3.9%), `fix_exe_16k` (-2.8%), `fix_mixed_64k` (-0.6%),
  `fix_random_64k` (-0.03%).
  Clear loly losses: `gen_text_1m` (+11.3%), `fix_dxt1_32k` (+8.7%),
  `gen_mixed_1m` (+4.9%), `gen_mixed_4m` (+3.4%), `fix_text_64k` (+2.2%).

Timings (read with the host caveat above):

- **Decode faster (WP39):** aggregate decode over 35 cases 691.7 ms (L3) vs
  1.41 s historical (~2.04x faster); L1 669.6 ms vs 1.32 s; L5 692.8 ms vs
  1.42 s; t4 1.29 s vs 2.06 s.  On the 13-case oracle subset, loly decoding
  loly streams is 301.1 ms vs 708.1 ms historical (~2.35x), and loly
  decoding original streams 287.4 ms vs 566.8 ms (~1.97x).  Largest cases:
  `gen_text_4m` 91.0 ms vs 381.3 ms, `gen_mixed_4m` 102.0 ms vs 316.1 ms,
  `gen_text_1m` 31.5 ms vs 98.1 ms, `gen_mixed_1m` 30.8 ms vs 81.3 ms.
- **Encode slower in this campaign:** aggregate encode L1 2.65 s (vs 3.20 s),
  L3 41.88 s (vs 23.66 s), L5 125.01 s (vs 85.83 s), dt0 36.48 s (vs
  20.29 s), t4 14.40 s (vs 8.05 s), mtt1 41.85 s (vs 24.55 s).  The host
  was not comparable: original Wine pack/unpack totals were 1.45-1.9x
  slower in this run (59.86 s vs 41.14 s pack; 42.88 s vs 22.71 s unpack) and
  Wine startup baseline rose from 2.26 s to 2.48 s; load was 3.4-7.3 vs
  16-22.  WP38 adds model-context candidate work / ldmf finder changes
  (documented ~1.2x encode result on the encoder corpus), so the measured
  1.77x L3 / 1.46x L5 increase combines code and host effects and should be
  re-measured on a quiet controlled host.  L1 (unchanged parser) was faster
  than historical despite the host.

## Ablations and speed breakdown (fresh)

### Detection (`--detect=off`, `dt0`)

Stream size: 3,638,900 B vs 3,533,876 B at L3 = **+105,024 B (+2.97%)**.
All extra bytes are on 9 special-content cases; the other 26 cases are
byte-size identical to L3:

| case | L3 B | dt0 B | delta |
|---|---:|---:|---:|
| fix_dds_dxt1_8320 | 955 | 3,058 | +2,103 (3.2x) |
| fix_dxt1_32k | 1,449 | 5,432 | +3,983 (3.75x) |
| fix_dxt5_16k | 1,096 | 3,110 | +2,014 (2.84x) |
| fix_raw16_32k | 435 | 21,015 | +20,580 (48.3x) |
| fix_raw24_48k | 844 | 34,723 | +33,879 (41.1x) |
| fix_raw32_64k | 643 | 40,316 | +39,673 (62.7x) |
| fix_raw8_32k | 5,207 | 6,748 | +1,541 (1.30x) |
| fix_structured_16k | 1,432 | 1,533 | +101 (1.07x) |
| fix_structured_64k | 2,371 | 3,521 | +1,150 (1.48x) |

Encode total 36.48 s vs 41.88 s with detection (12.9% faster without
detection; per case `gen_mixed_4m` 9.07 s vs 14.35 s, `fix_structured_64k`
156.4 ms vs 396.8 ms, `fix_dxt1_32k` 66.8 ms vs 282.6 ms; `gen_text_1m`
4.64 s vs 4.35 s).  Decode total 712.8 ms vs 691.7 ms.  All `dt0` streams
were accepted by the original decoder 7/7 on representative cases; known
original-decoder defects on some type-`0x3e` `-dt0` streams
(`tests/README.md`) were not triggered by this corpus.

### Long-distance match finder (`--ldmf=off`, `ldmf0`)

At L3, fresh `--ldmf=off` gives **3,533,876 B, identical to L3** (0 B delta;
headers report `ldmf=0` for both because WP38 omits ldmf metadata when no
long-distance pieces exist).  Historical v0.2.0 had ldmf on +403 B vs off.
Encode total 41.67 s vs 41.88 s (within run noise); decode 695.6 ms vs
691.7 ms.  Levels 3-5 enable ldmf internally and `--lmode=1` forces it off;
evaluating ldmf's actual compression benefit still requires inputs larger
than the dictionary (see `src/c/README.md`).

### Parser level (`L1` / `L3` / `L5`)

Aggregate: 3,667,390 B (25.618%) / 3,533,876 B (24.685%) / 3,455,543 B
(24.138%).  L3 saves 133,514 B (-3.64%) over L1; L5 saves 78,333 B (-2.22%)
over L3 and 211,847 B (-5.78%) over L1.  Encode totals 2.65 s / 41.88 s /
125.01 s (L3 15.8x L1, L5 3.0x L3 and 47.2x L1 under this campaign's host
conditions); decode totals 669.6 ms / 691.7 ms / 692.8 ms.  Gains are
concentrated on text/mixed: `gen_text_4m` 1,084,722 -> 968,555 -> 915,966 B,
`gen_text_1m` 272,423 -> 244,665 -> 231,813 B, `gen_mixed_1m`
232,076 -> 229,122 -> 227,081 B, `gen_mixed_4m` 889,945 -> 905,612 ->
894,922 B, `fix_text_64k` 17,777 -> 16,418 -> 16,246 B.  Random, zero,
repeat, DXT/raw chunks are largely L1=L3 (guarded models) apart from ldmf
metadata omission (`fix_dds_dxt1_8320` 964/955; `fix_onebyte_16k` 47 all).

### Multithreading and `lmode` (`--threads=4`, `mtt0`/`mtt1`)

**`mtt0` (`loly_l3_t4`, `--level=3 --threads=4`):** 3,575,233 B vs
3,533,876 B = **+41,357 B (+1.17%)**; encode total **14.40 s vs 41.88 s
(2.91x faster)**; decode total **1.29 s vs 691.7 ms (1.87x slower)**.
Speed `L3 -> t4`: `gen_text_4m` 17.61 -> 5.08 s (3.47x), `gen_mixed_4m`
14.35 -> 4.44 s (3.23x), `gen_text_1m` 4.35 -> 1.22 s (3.57x),
`gen_mixed_1m` 2.15 -> 1.02 s (2.11x), `gen_random_1m` 307.1 -> 102.6 ms
(2.99x).  Size: `gen_mixed_4m` +0.36%, `gen_text_4m` +0.97%,
`gen_mixed_1m` +0.49%, `gen_text_1m` +2.46%, `gen_repeat_1m` 433 -> 843 B
(+94.7%), `gen_zero_1m` 368 -> 581 B (+57.9%); small fixtures inflate
(`fix_text_64k` +15.9%, `fix_structured_64k` 2,371 -> 5,627 B, 2.37x,
`fix_raw8_32k` 5,207 -> 10,859 B, 2.08x).

**`mtt1` (`loly_l3_mtt1_t4`, `--level=3 --lmode=1 --threads=4`):**
3,533,868 B (24.685%), identical to L3/ldmf0 on all cases except empty
`fix_zero_0` (15 B vs 23 B).  Header stores `threads=4`, `lmode=1`,
`ldmf=0`; default block size resolves to 2 MiB (4 MiB on 4 MiB inputs), so
every input is one block and one worker does work.  Encode total 41.85 s vs
41.88 s L3; decode 691.3 ms vs 691.7 ms.  The WP31 supplemental
`--block-size=2M` multiblock spot check was not re-run in this campaign;
historical numbers/command remain in the v0.2.0 section below.

### Decode

loly single-thread decode totals 669.6-712.8 ms over all 35 cases (mean
19.1-20.4 ms; worst `gen_mixed_4m` 102.0 ms L3 / 134.5 ms t4,
`gen_text_4m` 91.0 ms, `gen_text_1m` 31.5 ms; small fixtures ~9-37 ms).
On the 13-case subset loly decodes loly streams in 275-310 ms and original
streams in 257-287 ms total, while the original decoder under Wine takes
42.9 s raw (~3.30 s mean, Wine baseline 2.48 s); loly has no Wine.
`mtt0` t4 streams decode ~1.87x slower in aggregate due to per-stream state
resets/headers; WP39 hot-path speedups account for the large reduction vs
v0.2.0.

## Original-decoder acceptance of loly streams (fresh)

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
round-tripped byte-exact with `build/loly x`.  No benchmark failure was
recorded (report `failures: 0`).

## Filter benchmark (separate, OSREP/SREP)

`tools/bench/bench_filters.py` and [FILTERS-BENCH.md](FILTERS-BENCH.md)
measure `.llyc` filter containers against raw `.lly` streams on committed
fixtures plus generated 2-48 MiB inputs (far/near repeats, text, DXT1-like,
raw32-like, random), with embedded OSREP defaults/tuned params and external
SREP `-m3`/`-m3 -l64`.  Summary: filters help highly repetitive/tiled data
(near repeats 16 MiB, tiled raw32 8 MiB, far repeats 48 MiB) in size and/or
encode time, though decode is much slower on large filtered entries; on all
28 fixtures, DXT-like data, text and random data they add container/filter
overhead (and decode cost).  See that document for measured numbers and
caveats.

## Conclusions (grounded in the fresh numbers above)

1. **Compression ratio improved slightly over v0.2.0 (WP38).** Aggregate
   ratio over all 35 cases: 25.62% (L1, unchanged), 24.69% (L3, -805 B),
   24.14% (L5, -706 B), 25.42% (L3 detect-off, -1,224 B), 24.69% (L3
   ldmf-off, now identical to L3), 24.97% (L3 t4, -2,347 B), 24.69% (L3
   mtt1, -402 B).  L3 saves 3.64% stream bytes over L1; L5 saves 5.78% over
   L1 and 2.22% over L3.  Unused ldmf metadata is now omitted on this
   corpus.
2. **loly vs original packer.** On the 13 paired cases, loly is 2.67% larger
   than the original at L5, 4.48% at L3, 5.68% at L1, 7.78% at L3 detection
   off, and 5.97% for mtt0 t4; ldmf-off L3 and mtt1 t4 are 4.48% larger.
   Per case, loly L3 is smaller or equal on 8/13 cases and larger on 5/13
   (L5 also 8/0/5; ldmf0 8/0/5; t4 0/0/13).  Clear loly wins:
   `fix_structured_64k` (-37.7% vs orig), `fix_raw32_64k` (-34.1%),
   `fix_dxt5_16k` (-7.0%), `gen_repeat_1m` (-8.6%), `gen_zero_1m` (-3.9%),
   `fix_exe_16k` (-2.8%), `fix_mixed_64k` (-0.6%), `fix_random_64k`
   (-0.03%).  Clear loly losses: `gen_text_1m` (+11.3% L3, +5.5% L5),
   `fix_dxt1_32k` (+8.7% / +9.8%), `gen_mixed_1m` (+4.9% / +4.0%),
   `gen_mixed_4m` (+3.4% / +2.2%), `fix_text_64k` (+2.2% / +1.1%).  The
   largest wins are special-model raw/structured data; the largest gaps are
   long text and smooth/mixed data.
3. **Detection matters for special data only.** Disabling detection at L3
   inflates DXT/raw/structured chunks (`fix_raw32_64k` 643 -> 40,316 B,
   62.7x; `fix_raw16_32k` 435 -> 21,015 B, 48.3x; `fix_dxt1_32k`
   1,449 -> 5,432 B, 3.75x; `fix_dxt5_16k` 1,096 -> 3,110 B, 2.84x) and
   leaves the other 26 cases unchanged.  It also makes encoding 12.9%
   faster overall (36.48 s vs 41.88 s).
4. **ldmf has no ratio effect on <= 4 MiB inputs.** All inputs fit the
   effective dictionary; WP38 omits the ldmf bit/blob when no
   long-distance pieces exist, so L3 (ldmf on by preset) and `--ldmf=off`
   produce identical streams (3,533,876 B) here and headers report
   `ldmf=0`.  ldmf's compression benefit needs inputs larger than the
   dictionary; validate separately with `src/c/README.md` case.
5. **Encoder speed and threading tradeoff.** Single-thread encode totals
   under this campaign's host: 2.65 s (L1), 41.88 s (L3), 125.01 s (L5),
   36.48 s (dt0), 41.67 s (ldmf0); see cross-campaign caveat above.
   `mtt0 --threads 4` cuts encode total to 14.40 s (2.91x faster) at
   +1.17% stream bytes: on 4 MiB text/mixed ~3.2-3.5x faster with
   +0.4-1.0% size, while small files lose up to 2.4x size due to per-stream
   model resets.  `mtt1 --lmode=1 --threads 4` equals `--ldmf=off` on this
   corpus because default block size yields one block.
6. **Decode much faster (WP39).** loly single-thread decode total is
   0.67-0.71 s over all 35 cases (L3 691.7 ms; mean 19.8 ms; worst
   `gen_mixed_4m` 102 ms, `gen_text_4m` 91 ms), roughly 2x faster than the
   historical 1.41 s.  On the 13-case subset loly decodes loly streams in
   301 ms and original streams in 287 ms, vs 42.9 s for the original decoder
   under Wine (baseline 2.48 s).  mtt0 t4 decode is 1.87x slower than L3
   because of per-stream resets.
7. **Compatibility unchanged.** 245/245 loly streams round-trip byte-exact,
   32/32 original streams decode byte-exact with both decoders, and 49/49
   original-decoder acceptance checks passed.

## Historical v0.2.0 campaign (2026-12-21 13:08 UTC, WP31)

Kept for comparison; all numbers in this section are historical.  Measured
snapshot: `build/loly` sha256
`97cea8f5b9f161dd7884c247fcf303c72991fba0ad516f79f39a07c15c7601de`,
version `loly 0.1.0` (released as 0.2.0 with only version strings changed),
git HEAD `d3d19d8565495da984268985e78993a3f433ba9d`.  Load 16.31-21.90 /
17.90-19.75; Wine baseline 2259.1 ms.  Raw results:
`/mnt/IA_LAB/agentes/loly/work/wp31/bench/bench_report.json`,
`bench_report.md`, `streams/<case>/<variant>.lolz`, and
`/mnt/IA_LAB/agentes/loly/work/wp31/supplement/supplement.json` (mtt1
multi-block `--block-size=2M` spot check, 2 cases: `gen_mixed_4m` 908,775 B
mtt1 t1/t4 vs 908,907 B mtt0 t4; `gen_text_4m` 971,997 B mtt1 t1/t4 vs
977,986 B mtt0 t4; t4 1.49-1.92x faster than t1; oracle accepted both
multi-block mtt1 streams).  The full old per-case tables and notes are in
git history of this file before the WP42 refresh and in the WP31 raw report.

Historical aggregate table (35 cases / 14,315,909 input bytes):

| variant | cases | input B | stream B | ratio | encode total | encode mean | decode total | decode mean |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `loly_l1` (L1, t1) | 35 | 14,315,909 | 3,667,390 | 25.618% | 3.20 s | 91.4 ms | 1.32 s | 37.7 ms |
| `loly_l3` (L3, t1) | 35 | 14,315,909 | 3,534,681 | 24.691% | 23.66 s | 675.9 ms | 1.41 s | 40.3 ms |
| `loly_l5` (L5, t1) | 35 | 14,315,909 | 3,456,249 | 24.143% | 85.83 s | 2.45 s | 1.42 s | 40.7 ms |
| `loly_l3_dt0` (L3 detect-off, t1) | 35 | 14,315,909 | 3,640,124 | 25.427% | 20.29 s | 579.7 ms | 1.43 s | 40.9 ms |
| `loly_l3_ldmf0` (L3 ldmf-off, t1) | 35 | 14,315,909 | 3,534,278 | 24.688% | 23.49 s | 671.1 ms | 1.32 s | 37.7 ms |
| `loly_l3_t4` (L3, mtt0, t4) | 35 | 14,315,909 | 3,577,580 | 24.990% | 8.05 s | 229.9 ms | 2.06 s | 58.8 ms |
| `loly_l3_mtt1_t4` (L3, lmode=1, t4) | 35 | 14,315,909 | 3,534,270 | 24.688% | 24.55 s | 701.4 ms | 1.36 s | 38.8 ms |

Historical original variants (13-case `orig_default` 1,421,142 B ratio
16.183%, 41.14 s pack / 22.71 s unpack; `orig_ldmf0` 1,420,986 B, 39.43 s /
22.64 s; `orig_ldmf1` 2 cases 234,256 B, 6.77 s / 3.96 s;
`orig_mtt0_mt3_d64m` 238,522 B, 5.55 s / 3.96 s; `orig_mtt1` 31,903 B,
2.14 s / 1.91 s).

Historical paired comparison (`orig_default`; same 13 cases, 8,781,824 B):
`loly_l1` 1,501,822 B (+5.68%, 5/0/8), `loly_l3` 1,485,258 B (+4.51%,
7/1/5), `loly_l5` 1,459,418 B (+2.69%, 7/1/5), `loly_l3_dt0` 1,532,282 B
(+7.82%, 5/1/7), `loly_l3_ldmf0` 1,485,102 B (+4.50%, 8/0/5), `loly_l3_t4`
1,507,265 B (+6.06%, 0/0/13), `loly_l3_mtt1_t4` 1,485,102 B (+4.50%,
8/0/5).  Historical ablations: detection-off +105,443 B (+2.98%) and 20.29 s
vs 23.66 s encode; ldmf-off -403 B (-0.011%, 12 B header/blob per stream);
L5 211,141 B smaller than L1; mtt0 t4 2.94x faster encode at +1.21% bytes;
loly decode 1.32-2.06 s aggregate; original decoder 22.6-22.7 s over 13
cases.  All historical verification counts (245 loly, 49/49 oracle
acceptance, 32 original streams) also passed.

## Limitations / caveats

- **Synthetic, small corpus:** 35 cases / 14.3 MB (28 fixtures <= 64 KiB
  plus 1 MiB and 4 MiB synthetic generated files).  Results are indicative
  of these content types, not real game assets or Enwik-scale data; ratio
  rankings can change on realistic data.  Filters/ldmf long-range behavior
  is not exercised on <= 4 MiB inputs.
- **Shared machine load / comparability:** load rose from 3.4 to 7.3 in this
  run (historical 16-22), yet Wine pack/unpack and loly L3/L5 encode were
  slower than historical; absolute timings vary and should not be compared
  across campaigns without a controlled host.  Ratio numbers are
  deterministic.  Single-run 4 MiB timings are especially noisy.  The
  container filter benchmark was run after this campaign under load
  ~6-7 (see [FILTERS-BENCH.md](FILTERS-BENCH.md)).
- **Wine overhead:** original pack/unpack timings include Wine 10 process
  startup (baseline 2.48 s); do not compare them as pure CPU time.
- **Timing boundaries:** loly encode timed with `--no-verify --no-sync`;
  decode with `--no-sync`; best of 3 runs for <= 2 MiB and best of 1 run
  for 4 MiB inputs.  Actual `loly a` wall time with default verify is
  higher.  Python reference decoder was not used for timing.
- **Feature coverage:** levels 1, 3, 5 plus detect-off, ldmf-off at level 3,
  mtt0 `--threads 4` and mtt1 `--lmode=1 --threads 4` were measured;
  levels 2/4 and `--threads 0` (auto) were not measured directly.
  Dictionary/block presets > 16 MiB are clamped/indistinguishable on
  <= 4 MiB inputs (headers show dict 16M).  ldmf is not stressed (all
  inputs fit dictionary; WP38 omits metadata when unused).  Multiblock mtt1
  was only spot-checked in the historical campaign (`--block-size=2M`).
- **Original variants:** `-ldmf1`, `-mtt0 -mt3 -d64m` and `-mtt1` were
  tested on two small cases each; `-ldmf1` was byte-identical to default on
  those cases.
- **Original decoder acceptance:** 49/49 checked streams accepted; other
  inputs could still hit documented original decoder defects (e.g. some
  `-dt0` type-`0x3e` streams).
- **Build snapshot:** timed binary is `/tmp/loly-wp42-bench/loly-snapshot`
  (sha256 `e250171a...`, git HEAD `9c3868e...`); the campaign did not
  rebuild it.  Later commits/rebuilds should be re-benchmarked.

## Reproducing

```sh
make                                            # build/loly
cp build/loly /tmp/loly-wp42-bench/loly-snapshot
tools/bench/compare_lolz.sh \
  --corpus full --levels 1,3,5 --threads 1 \
  --detect-off-level 3 --ldmf-off-level 3 --mt-level 3 --mt-threads 4 \
  --loly /tmp/loly-wp42-bench/loly-snapshot \
  --work-dir /tmp/loly-wp42-bench/bench \
  --json-out /tmp/loly-wp42-bench/bench/bench_report.json \
  --md-out   /tmp/loly-wp42-bench/bench/bench_report.md \
  --timeout 600

# fast Wine-free subset:
tools/bench/compare_lolz.sh --quick --no-oracle
# filter benchmark (see docs/FILTERS-BENCH.md):
python3 -I tools/bench/bench_filters.py \
  --srep-path /home/forum/git/ytool/srep64 \
  --work-dir /tmp/loly-wp42-bench/filters
```

Oracle Wine work is the slow part (~92 original pack/decoder/unpack calls
plus 49 acceptance checks in the full run; ~15 min wall here).  Streams are
saved under `<work-dir>/streams/<case>/<variant>.lolz`; transient decoded
outputs and Wine temp dirs are removed per case.  Reference binaries are
never modified; repository fixture inputs are read-only.
