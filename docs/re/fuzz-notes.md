# WP14 — robustness and differential-fuzz notes (lolz v22c4b)

Scope: independent robustness / differential-fuzz campaign against the Python
reference decoder `tools/ref/lolz_refdec.py` and the format documentation, plus
reusable tooling for the upcoming C/FPC decoder (`build/loly`). No reference
binary, existing `tests/` file, or existing `docs/re/` file was modified.
Everything new lives in:

| path | purpose |
|---|---|
| `tests/extra/fuzz_diff.py` | deterministic valid-stream differential fuzz: random small inputs + random safe/valid options -> `tools/oracle/oracle.sh` pack -> refdec decode -> byte-for-byte comparison |
| `tests/extra/run_mutation_fuzz.py` | structured malformed/mutation fuzzer over valid small fixture streams; checks clean exit, bounded/absent output, tracebacks, timeouts, signals |
| `tests/extra/_exec_limited.py` | tiny `exec` wrapper used by `run_mutation_fuzz.py` to apply `RLIMIT_FSIZE`/`RLIMIT_AS`/`RLIMIT_CORE` (exit code and signals remain the decoder's own) |
| `tests/extra/feature_probes.py` | deterministic feature-gap probe suite (block boundaries, mtt0/mtt1, ldmf options/threshold, `-dtw`, DXT3 type 6, `-dmXY`, `-gmXY`, `-pc`, `-cm`, empty/1-byte, `-rt0`) |
| `/mnt/IA_LAB/agentes/loly/work/wp14/` | scratch: reports, saved probe streams/inputs, failure artifacts, logs (`< 3 MB`) |
| `/mnt/IA_LAB/agentes/loly/work/wp14/fails/` | saved failing differential-fuzz inputs/streams and `meta.json` (reproduction commands) |
| `/mnt/IA_LAB/agentes/loly/work/wp14/probes/` | `probe_report.json`, `streams/*.lolz`, `inputs/*.bin`, `fails/` |
| `/mnt/IA_LAB/agentes/loly/work/wp14/fuzz_diff_report.json` | full 100-case differential report |
| `/mnt/IA_LAB/agentes/loly/work/wp14/mutation_fuzz_report.json` | full 2589-case mutation report |

All tools are Python 3 stdlib-only and run with `python3 -I`. Fixed default
seed everywhere: **140014**.

## Tool usage

### 1. `tests/extra/fuzz_diff.py`

```sh
python3 -I tests/extra/fuzz_diff.py --seed 140014 --cases 100
python3 -I tests/extra/fuzz_diff.py --cases 60 --work-dir /tmp/wp14
python3 -I tests/extra/fuzz_diff.py --decoder-cmd "build/loly x <in> <out>"
```

* Deterministic content deck across 14 classes (`zeros`, `random`, `repeats`,
  `small_alpha`, `text`, `structured`, `mixed`, `raw8/16/24/32`, `dxt1/dxt3/dxt5`);
  inputs are generated deterministically from the seed/case id, mostly 1 B to
  4 KiB (one 16 KiB zeros case and ~1–4 KiB rasters/textures); no huge inputs.
* Random option sets drawn from a safe/valid palette: explicit dictionary
  (`-d16m/-d32m/-d64m/-d128m`), block size (`-mtb2m/4m/6m/8m`), `-mt1/2/3/4/8`,
  `-mtt0/-mtt1`, `-ldmf0/-ldmf1` with `-ldl5..12`, `-lde0..2`, `-ldc0..9`,
  `-dt0/-dt1`, `-cm0/-cm1`, `-pc0..4`, `-tt1..16`, `-fba/-fbb`, model fields
  `-bc/-bm/-blo/-bll/-blr`, `-x/-al/-ac/-oh/-os/-mc/-rmc`, `-dmXY` (X 0..3,
  Y 0..4), `-gmXY` (X 0..2, Y 0..1), and explicit `-rt0`/`-lm0`. Known
  original-decoder-defect modes (`-rt1/-rt2`, `-lm1..4`) are intentionally not
  used in the differential pass.
* Packs in a temp cwd with relative names via
  `tools/oracle/oracle.sh pack input.bin packed.lolz <options...>` (always
  explicit options, never the wrapper's implicit default; the oracle wrapper
  takes the existing Wine `flock`), then decodes with
  `python3 -I tools/ref/lolz_refdec.py <in> <out>` (or `--decoder-cmd`; tokens
  `<in>`/`<out>` are replaced after `shlex.split`, no shell is invoked).
* On failure it saves `input.bin`, `packed.lolz`, optional `got.bin` and
  `meta.json` with reproduction commands under `<work-dir>/fails/<case-id>/`.

### 2. `tests/extra/run_mutation_fuzz.py`

```sh
python3 -I tests/extra/run_mutation_fuzz.py --seed 140014 --jobs 8
python3 -I tests/extra/run_mutation_fuzz.py --decoder-cmd "build/loly x <in> <out>"
python3 -I tests/extra/run_mutation_fuzz.py --bases core_sz_64_zero --max-cases 30 --jobs 2
```

* Default base set: 11 small valid fixtures from `tests/fixtures/manifest.json`:
  `core_sz_1_zero`, `core_sz_64_zero`, `core_sz_16k_zero`,
  `core_sz_0_zero_ldmf0`, `core_sz_0_zero_mtt1`, `core_sz_0_zero_mt2_ldmf0`,
  `core_content_onebyte_16k`, `core_content_dxt1_32k`,
  `core_content_raw16_32k`, `core_content_structured_16k`,
  `core_content_mixed_64k` (streams 15 B–15.8 KiB).
* Deterministic structured mutations: truncations at many offsets (all offsets
  for the smallest streams), byte/bit flips, header settings bit flips (all 72
  bits for the two smallest bases, sampled/field-biased for others), length
  fields (`N/A/V/L`) edited to `0/1/±1/2x/0xffffffff/...`, header field/byte
  extremes (mt nibble 0/15, block code 0/7/32/255, dict 0/127, cm/mtt/ldmf/gm
  toggles), repeated concatenations, appends, tail removals, random noise
  replacement, inserts/deletes, swaps/reverses, and raw garbage.
* Runs the candidate with a per-run wall timeout (default 6 s), output cap
  `RLIMIT_FSIZE=4 MiB` (also checked after exit), address-space cap 1 GiB,
  core dumps disabled. Input/output paths are absolute; the caller's cwd is
  inherited so relative decoder command paths work.
* Flags: any timeout, signal (including `SIGXFSZ` output cap), exit outside
  `{0}`/`1..123`/`255`, uncaught Python traceback, output > cap, output file
  created with >0 bytes on nonzero exit, success without output, unexpected
  stdout/stderr or missing `decode error:` for the reference decoder on error.
  `--allow-partial-on-error` relaxes only the partial-output-on-error check;
  `--refdec-check auto|on|off` controls the refdec message check.

### 3. `tests/extra/feature_probes.py`

```sh
python3 -I tests/extra/feature_probes.py --work-dir /mnt/IA_LAB/agentes/loly/work/wp14
python3 -I tests/extra/feature_probes.py --only ldmf,pc
python3 -I tests/extra/feature_probes.py --emit-input dxt3_type6_default /tmp/dxt3.bin
python3 -I tests/extra/feature_probes.py --decoder-cmd "build/loly x <in> <out>"
```

Packs every probe with the oracle (explicit options), decodes with the
candidate (default refdec), compares byte-for-byte; saves all probe streams in
`probes/streams/`, small inputs (≤32 KiB) in `probes/inputs/`, and full details
in `probes/probe_report.json`. Large inputs are regenerated deterministically
from `recipe` (`--emit-input ID PATH`) and not stored.

## 1. Differential fuzz campaign (`fuzz_diff.py`)

Run: `python3 -I tests/extra/fuzz_diff.py --seed 140014 --cases 100 --work-dir /mnt/IA_LAB/agentes/loly/work/wp14`
(exit code 1 because of the 2 failures below).

| metric | value |
|---|---:|
| cases | 100 (14 content classes: 7–8 each) |
| input size | min 1 B, max 16,384 B, mean ~737 B |
| options | 0–15 tokens/case; all option families above exercised; header fields seen: `ldmf0/1` 44/56, `mtt0/1` 83/17, `mt1/2/3/4/8` 57/28/9/3/3, `cm0/1` 15/85, `gm0..5` 75/6/4/5/5/5, `dmX0..3` 3/6/6/85, `dmY0..4` 3/8/3/6/80, `pc0..4` 4/10/67/6/13 |
| passed | **98** |
| failed | **2** (both the same root cause, see below) |
| elapsed | 281.5 s (~2.8 s/case; Wine oracle pack dominates) |
| report | `/mnt/IA_LAB/agentes/loly/work/wp14/fuzz_diff_report.json` |

### Failures (saved in `work/wp14/fails/`)

Both failures share `-dt0` with `-pc4` (the only two such compressed cases in
this seed):

1. **`fz_0050`** — `mixed` 64 B, options
   `-pc4 -d16m -cm0 -gm01 -mt2 -ldl8 -dt0`; refdec exit 0 but output mismatch
   (got 64 B, first differing byte at input offset 23; `got.bin` saved).
   Artifacts: `work/wp14/fails/fz_0050/{input.bin,packed.lolz,got.bin,meta.json}`.
2. **`fz_0095`** — `raw32` 16×18 (1152 B), options
   `-d64m -dt0 -cm0 -al0 -ldl7 -x0 -gm01 -lde1 -pc4 -lm0 -mt2 -mtt0`;
   refdec exit 1, `decode error: rolz class 11 without rt` (clean error, no
   traceback). Artifacts:
   `work/wp14/fails/fz_0095/{input.bin,packed.lolz,meta.json}`.

Minimal reproduction (verified; `-pc0` on the same input decodes exact):

```sh
cd /mnt/IA_LAB/agentes/loly/work/wp14/fails/fz_0050
/home/forum/git/loly/tools/oracle/oracle.sh pack input.bin repro.lolz -mt1 -d16m -dt0 -pc4
python3 -I /home/forum/git/loly/tools/ref/lolz_refdec.py repro.lolz out.bin
cmp input.bin out.bin     # nonzero: refdec exits 0 but output differs
```

The saved full repro commands are in each `meta.json`.

### Root cause and validated fix (reference-decoder bug, WP9/WP7 doc gap)

`-dt0` makes the packer emit one pseudo-type `0x3e` chunk per block. The
packer encodes its tokens with the fixed 16-context model list
`0x0f..0x1e` (= context row `ROWS_5B40[0x0f]`, see
`docs/re/detect-models.md` §4.3/§4.4). `tools/ref/lolz_refdec.py` instead
clamps every type ≥ `0x24` to row `0x24`, and leaves `ctx_mask=(1<<pc)-1` from
the header. Row `0x24` only has four non-zero contexts (`0x48,0x42,0x43,0x44`
for phases 0..3); phases ≥4 read context `0`. With the default/recommended
`pc<=2` (mask ≤3) only four phases occur, and because the model template is
uniform across these literal contexts the aliasing happens to decode
identically (hence all current `-dt0` fixtures pass). With `-pc3` (mask 7) or
`-pc4` (mask 15), phases 4..7/15 are aliased to context 0 while the packer
used distinct contexts; rANS state desyncs — silently wrong output for
`fz_0050` and a spurious match class (`rolz class 11`) for `fz_0095`.

Validated fix (tested on a scratch copy, **not** applied to
`tools/ref/lolz_refdec.py` because it is WP9-owned): in
`DecoderState.decode_chunk_main` use row `0x0f` for type `0x3e`, e.g.

```python
row_off = (0x0f if typ == 0x3e else (typ if typ < 0x24 else 0x24)) * 16
```

A patched scratch copy decoded both `fz_0050`/`fz_0095`, all five `pc0..4`
`-dt0` streams, and all four committed `-dt0` fixtures byte-exact. Recommended
follow-up for WP9/WP7: apply this special case in refdec, update
`docs/re/refdec-notes.md` §1.10 and `docs/re/detect-models.md` §4.3/§4.4
(type `0x3e` uses the packer's fixed `0x0f..0x1e` row, not the clamped
`0x24` fallback), and add a `-dt0 -pc4` fixture once fixed. Note the original
`cls-lolz_x64.exe` crashes on all `-dt0` streams anyway (known oracle defect),
so this is a packer-contract / refdec compatibility gap, not a regression of
existing fixtures.

## 2. Malformed/mutation fuzz campaign (`run_mutation_fuzz.py`)

Run: `python3 -I tests/extra/run_mutation_fuzz.py --seed 140014 --jobs 8 --work-dir /mnt/IA_LAB/agentes/loly/work/wp14`
(exit code 0).

| metric | value |
|---|---:|
| base fixtures | 11 |
| mutations generated / run | **2589 / 2589** (default budget 2600, none dropped) |
| clean accepted (exit 0, bounded output) | **1118** (max output 65,536 B) |
| clean rejected (1..123/255, no timeout/signal) | **1471** (all exit 1) |
| violations (flags) | **0** |
| timeouts / signals / unexpected exits | 0 / 0 / 0 |
| uncaught Python tracebacks | **0** |
| partial >0 output left on rejection | **0** |
| output-limit hits | **0** |
| elapsed | 88.3 s with 8 jobs (~0.27 s/run wall; refdec startup ~0.11–0.22 s per process) |

Per-category results (total / accepted / clean-rejected / violations):

| category | total | accepted | clean rejected |
|---|---:|---:|---:|
| header_bit (bits 0..71) | 648 | 541 | 107 |
| truncate | 540 | 28 | 512 |
| header_extreme | 291 | 171 | 120 |
| length_field | 272 | 62 | 210 |
| byte_flip | 257 | 98 | 159 |
| random_noise | 143 | 12 | 131 |
| append_tail | 154 | 138 | 16 |
| garbage | 99 | 0 | 99 |
| concat | 88 | 66 | 22 |
| insert | 33 | 1 | 32 |
| delete | 32 | 1 | 31 |
| swap | 32 | 0 | 32 |
| **total** | **2589** | **1118** | **1471** |

Every rejection printed exactly one `decode error: ...` line on stderr (no
tracebacks), exited 1, and left no output file. Accepted mutations are expected
for a checksum-less format (trailing bytes, missing 1–3 terminator bytes,
unused header bits, header bit flips that still leave decodable rANS, etc.);
accepted outputs were bounded (max 65,536 B from the 64 KiB mixed base) and are
not expected to equal the unmutated input. No refdec bug was exposed by this
campaign; the only refdec defect found is the `-dt0 -pc>=3` row issue above.

Base breakdown (total / accepted / rejected): `core_sz_1_zero` 240/124/116,
`core_sz_64_zero` 251/122/129, `core_sz_16k_zero` 245/101/144,
`core_sz_0_zero_ldmf0` 195/108/87, `core_sz_0_zero_mtt1` 170/122/48,
`core_sz_0_zero_mt2_ldmf0` 216/103/113, `core_content_onebyte_16k`
246/105/141, `core_content_dxt1_32k` 256/84/172, `core_content_raw16_32k`
256/82/174, `core_content_structured_16k` 257/83/174,
`core_content_mixed_64k` 257/84/173.

## 3. Feature-gap probes (`feature_probes.py`)

Run: `python3 -I tests/extra/feature_probes.py --work-dir /mnt/IA_LAB/agentes/loly/work/wp14`
(plus a 12.5 s re-run of the 4 DXT3 probes at 128×128; see below).

| group | probes | pass | fail |
|---|---:|---:|---:|
| `block_boundary` (2/4/6 MiB ±1 with `-mtb2m/4m/6m`) | 6 | 6 | 0 |
| `mtt0` (mt2/mt4 uneven + tiny remainder) | 3 | 3 | 0 |
| `mtt1` (`-mtt1 -mt2` small; >16 MiB multi-block) | 2 | 2 | 0 |
| `ldmf` (threshold stream; ldl5/8/12, lde0/1/2, ldc0/1/9) | 3 | 3 | 0 |
| `dtw` (`-dtw0/1` × raw8/16/24/32) | 8 | 8 | 0 |
| `dxt` (DXT3 type 6, DXT1/DXT5 dm selector matrix) | 16 | 16 | 0 |
| `empty_small` (empty/1-byte with `-ldmf0`, `-cm0/1`) | 7 | 7 | 0 |
| `cm` (`-cm0/-cm1` on mixed/raw8/dxt1) | 6 | 6 | 0 |
| `rt` (explicit `-rt0`) | 1 | 1 | 0 |
| `pc` (`-pc0..4` with `-dt1` and `-dt0`; DXT) | 12 | 10 | **2** |
| `gm` (`-gm00..-gm21` × raw8/16/24/32) | 24 | 24 | 0 |
| **total** | **88** | **86** | **2** |

Total time 352.2 s (+12.5 s DXT3 rerun); large probe packs (2–6 MiB zeros,
17.9 MB ldmf input, 16 MiB mtt1 input) dominate; small probes ~2.4–2.8 s/pack.
Failures are **`pc3_dt0` and `pc4_dt0`** (`-mt1 -d16m -dt0 -pc3/-pc4` on 1000 B
mixed; refdec exit 1 `rolz class 11 without rt`, whereas `pc0/1/2_dt0` pass).
Same root cause as §1; the row `0x0f` patch fixes both. Saved streams/inputs:
`probes/streams/pc3_dt0.lolz`, `pc4_dt0.lolz` and
`probes/inputs/pc3_dt0.bin`, `pc4_dt0.bin`. All `pc0..4_dt1` probes and
`pc0/4_dt1_dxt1` pass (detection enabled ignores `-pc` for encoding; payloads
identical across pc values and header pc bits decode fine).

Representative probe results (`stream` bytes, `recs` = mode-0 data records or
mode-1 `[L]` block lengths; full table in `probe_report.json`):

| probe | options | input | stream | framing |
|---|---|---:|---:|---|
| `blk_2m_minus1_mtb2m` | `-mt1 -d16m -mtb2m` | 2,097,151 | 644 | recs `[600]` |
| `blk_2m_plus1_mtb2m` | `-mt1 -d16m -mtb2m` | 2,097,153 | 649 | recs `[599, 1]` |
| `blk_4m_plus1_mtb4m` | `-mt1 -d16m -mtb4m` | 4,194,305 | 1163 | recs `[1112, 1]` |
| `blk_6m_plus1_mtb6m` | `-mt1 -d16m -mtb6m` | 6,291,457 | 1683 | recs `[1628, 1]` |
| `mtt0_mt2_uneven_1001` | `-mt2 -mtt0 -mtb2m -d16m` | 1,001 | 490 | blobs N `[7,7]`, recs `[187, 232]` |
| `mtt0_mt4_uneven_4099` | `-mt4 -mtt0 -mtb2m -d16m` | 4,099 | 1475 | 4 headers, recs `[6, 520, 575, 245]` |
| `mtt1_mt2_small_1001` | `-mt1 -d16m -mtt1 -mt2` | 1,001 | 430 | header mt=2, one inline block L=399 |
| `mtt1_mt1_multi_16m_128` | `-mt1 -d16m -mtt1` | 16,777,344 | 4264 | inline blocks `[4199, 6]` (16 MiB + 128 B) |
| `ldmf_threshold_default` | `-mt1 -d16m -ldmf1 -lde0` | 17,895,360 | 70,819 | N=59, recs `[67662, 2058, 958]` |
| `ldmf_threshold_ldl5_lde1_ldc0` | `-ldmf1 -ldl5 -lde1 -ldc0` | 17,895,360 | 70,184 | N=78, recs `[67662, 2058, 304]` |
| `ldmf_threshold_ldl12_lde2_ldc9` | `-ldmf1 -ldl12 -lde2 -ldc9` | 17,895,360 | 81,600 | N=26, recs `[67662, 2058, 11770]` |
| `dxt3_type6_default` | `-mt1 -d16m` | 16,384 | 1639 | recs `[1590]`, chunks verified **type 6** (2×8192) |
| `dxt5_dm34` | `-mt1 -d16m -dm34` | 4,096 | 560 | recs `[517]`, chunk type 7 |
| `dtw0_raw8` / `dtw1_raw16` | `-dtw0` / `-dtw1` | 4,096 | 1907 / 385 | chunks type 1 / type 2 |
| `gm00_raw8` … `gm21_raw8` | `-gm00` … `-gm21` | 4,096 | 1907…1685 | chunk type 1, all gm selector values |
| `empty_ldmf0` / `one_byte_zero_ldmf0` | `-ldmf0` | 0 / 1 | 23 / 29 | no blob; recs `[]` / `[1]` |
| `pc0_dt0` / `pc2_dt0` / `pc3_dt0` / `pc4_dt0` | `-dt0 -pc0/2/3/4` | 1,000 | 434/445/450/454 | pass/pass/**FAIL**/**FAIL** |
| `pc4_dt1_dxt1` | `-dt1 -pc4` | 2,048 | 482 | recs `[439]`, chunk type 5 |

### Notable feature-gap observations

* **DXT3 type 6.** The existing corpus has no committed type-6 fixture. A
  synthetic 128×128 DXT3 image with non-zero explicit 4-bit alpha is detected
  as type 6 (two 8192-byte chunks, verified with `wp7/parse_stream.py`) and
  decodes byte-exact with refdec across default/dm00/dm10/dm20. (The same
  image at 64×64 is detected as type 13, so the probe was re-run at 128×128;
  `probe_report.json` records the 128×128 values.)
* **ldmf repeat threshold.** The probe stream repeats random slices of
  64/128/256/512/1024/2048/4096/8192/16384 B at >16 MiB distance (beyond the
  16 MiB dictionary, ldmf active). Parsing the saved probe blobs with the WP8
  emulator shows ldmf match entries begin at the 512 B slice with default
  `-ldl8`, at 64 B with `-ldl5`, and at 8192 B with `-ldl12` (64/128/256 B and
  4096 B respectively ignored). This is consistent with an effective minimum
  match length around `2^(ldl+1)` on this probe; `docs/re/ldmf-blocks.md` §2.6
  only calls `-ldl` a “min match length exponent” without the practical
  threshold/split details — worth clarifying in WP6/WP8 docs. `-lde0/1/2`,
  `-ldc0/1/9`, `-ldl5/8/12` all decode exact in refdec; only blob length and
  record sizes change. The committed small `-lde/-ldl/-ldc` fixtures use
  `mixed_64k` where ldmf finds no long matches, so active-stream coverage is
  only in the transient large tier (`lde2`, `ldl12`, `ldc9`); `ldl5`, `lde1`,
  `ldc0` were previously untested on active ldmf matches.
* **`-dtw0/1`** is absent from all committed fixture options. With raw
  8/16/24/32 images it packs and decodes exact (detected types 1/2/3/4); probe
  streams pairwise have identical sizes/bytes for dtw0 vs dtw1 on these
  smooth inputs (flag only affects detector weighting; no failure).
* **`-pc`** is accepted 0..4. With `-dt1` all values pass (streams identical
  payload); with `-dt0` values 3 and 4 expose the refdec type-`0x3e` row bug
  above.
* **`-gmXY`**: all 6 values (00,01,10,11,20,21) × all four raw widths pass
  (24/24); previously `gm00` and many cross-combinations had no committed
  fixture.
* **`-dmXY`**: all tested DXT1/DXT5/DXT3 selector combinations pass:
  DXT1 dm00/10/20/34; DXT5 dm30/31/32/33/34 + dm04/14/24; DXT3 dm00/10/20
  (default dm34). Previously only dm04, dm23, dm32 had committed fixtures.
* **Empty/1-byte `-ldmf0`** all pass (empty ldmf0 23 B, 1-byte 29 B, with
  cm0/cm1; empty default `-ldmf1` still crashes the packer and was not run).
* **`-mtt1` multi-block**: 16,777,344 B zeros with `-mt1 -d16m -mtt1` produces
  two inline blocks 16 MiB+128 B, H `[21,7]`, data `[4199,6]`, decoded exact.
  Small `-mtt1 -mt2` packs to a single inline block with header mt=2; both are
  refdec-exact. Existing committed fixtures only have `-mtt1` with `-mt1`.
* **Block boundaries**: 2/4/6 MiB −1/ +1 with `-mtb2m/4m/6m` yield 1/2/1/2/1/2
  records as expected; all exact.
* **`-cm0/-cm1`** on mixed/raw8/DXT1 all pass; **explicit `-rt0`** passes
  (trivial, same as default).

### Fixture recommendations (do not modify `tests/fixtures` from WP14)

Highest value (small committed fixtures, reuse existing inputs where noted):

1. **DXT3 type-6 fixture(s)**: commit the 16 KiB synthetic 128×128 DXT3 input
   (recipe in `feature_probes.py`) and at least `-mt1 -d16m` plus one `-dmXX`
   variant; this is the only special model state with zero committed coverage
   (`probe streams 1639/1623/3451/3452 B`).
2. **`-dtw0/-dtw1` fixtures** on existing `raw8_32k` / `raw16_32k` inputs
   (streams ~0.4–1.9 KiB) — option currently absent from corpus.
3. **`-gmXY` completeness**: add at least `gm00` on raw8/raw16 and one missing
   adaptive selector per raw width (probe streams ~0.25–1.9 KiB each; all 24
   pass).
4. **`-dmXY` matrix**: add representative DXT1 `dm00/dm10/dm34` and DXT5
   `dm30/dm31/dm33/dm34/dm04/dm14/dm24` fixtures reusing existing
   `dxt1_32k`/`dxt5_16k` inputs (streams ~0.5–1.0 KiB each).
5. **Compact mtt coverage**: `mtt1_mt2_small_1001` (430 B stream),
   `mtt0_mt4_uneven_4099` (1475 B stream), and optionally `core_sz_1_zero_ldmf0`
   (29 B stream; empty-lmf0 exists but 1-byte ldmf0 does not).
6. **`-dt0 -pc3/-pc4` fixture**: do not add as `expect=exact` until refdec gets
   the `0x0f` row fix (currently fails); once fixed, add one small mixed input
   case. `-pc1/-pc2/-pc3` with `-dt1` are safe to add if desired (currently
   only `-pc4` with dt1 and `-pc0` with dt0 are in the corpus).

Lower priority / large tier:

7. **Active ldmf option variants**: add transient large fixtures for
   `big_ldmf_long` + `-ldl5`, `-lde1`, `-ldc0` (currently active coverage is
   only default, `lde2`, `ldl12`, `ldc9`, `ldmf0`, `mt2`; pack ~20–27 s,
   ~1 MB stream each), and optionally the 17.9 MB repeat-threshold stream
   (70–82 KiB streams) to exercise small-threshold match pieces.
8. **2/4/6 MiB ±1 boundary fixtures** (streams 0.6–1.7 KiB; inputs regenerated
   deterministically like the existing large tier) and **`-cm0` on raw8/DXT1**
   (existing committed cm0 fixtures are mixed/zeros only). Explicit `-rt0`
   needs no fixture.

## Performance observations

* Oracle packing (Wine, serialized by `oracle.sh`'s flock): small probes/cases
  ~1.6–2.8 s each (dominated by Wine startup; some 2.4–2.8 s during this run);
  2 MiB zeros 4.8 s, 4 MiB 6.9 s, 6 MiB 9.1 s, 16 MiB zeros 18.6 s, 17.9 MB
  ldmf input 20–23 s. Prefer small inputs for repeated campaigns; large ldmf
  probes are inherently ⇔16 MiB input because the repeat distance must exceed
  the dictionary.
* Refdec: tiny fixtures ~0.11–0.22 s per invocation (process startup +
  template construction dominates); 4 KiB raw/DXT ~0.26–0.47 s; 16 MiB zeros
  stream 0.34 s; 17.9 MB ldmf threshold stream 0.49–0.96 s (17.9 MB output;
  exploratory 17 MiB multi-segment stream 2.0 s). Python reference decoder is
  compute-bound on large mixed streams (~30 s for 6 MiB mixed per WP9 notes),
  not on small fuzz streams.
* Mutation fuzzer: 2589 subprocess runs / 8 workers = 88.3 s wall (~0.27 s/run
  average; ~2.2 s CPU per run incl. Python startup + `_exec_limited.py` exec
  wrapper); 1118 full decodes accepted, 1471 rejected mostly quickly. Output
  limit helper kept everything bounded; no huge intermediate files.
* Disk: `work/wp14/` total ~2.4 MB (`du -sh`; reports ~1.4 MB; 572 KB of 88
  probe streams; 360 KB of 78 probe inputs; 40 KB of two differential fail
  dirs; 32 KB logs). Large probe inputs and temporary fuzz cases live in
  `/tmp` and are deleted; scratch stays far below the 200 MB budget.

## Commands for `build/loly` once WP13 delivers it

```sh
# 1. Existing corpus harness (112 committed core fixtures; add --all for large)
tests/run_diff.sh build/loly d

# 2. Differential random campaign, same seed/cases as WP14
python3 -I tests/extra/fuzz_diff.py \
  --decoder-cmd "build/loly x <in> <out>" \
  --seed 140014 --cases 100 \
  --work-dir /mnt/IA_LAB/agentes/loly/work/wp14/loly_diff

# 3. Mutation robustness campaign (2589 cases, 8 jobs)
python3 -I tests/extra/run_mutation_fuzz.py \
  --decoder-cmd "build/loly x <in> <out>" \
  --seed 140014 --jobs 8 \
  --work-dir /mnt/IA_LAB/agentes/loly/work/wp14/loly_mut

# 4. Feature-gap probes (repacks with oracle; use --only for a fast subset)
python3 -I tests/extra/feature_probes.py \
  --decoder-cmd "build/loly x <in> <out>" \
  --work-dir /mnt/IA_LAB/agentes/loly/work/wp14/loly_probes
# e.g. fast subset:
python3 -I tests/extra/feature_probes.py --only pc,empty_small \
  --decoder-cmd "build/loly x <in> <out>" \
  --work-dir /mnt/IA_LAB/agentes/loly/work/wp14/loly_probes_quick
```

Notes for running against the C/FPC decoder:

* `--decoder-cmd` is a `shlex`-split template; every token containing `<in>`
  or `<out>` is substituted with the absolute input/output paths; no shell is
  invoked. If `build/loly` takes options in another position, use e.g.
  `--decoder-cmd "build/loly x -o <out> <in>"`; relative paths resolve from
  the caller's cwd. The default (no `--decoder-cmd`) remains
  `python3 -I tools/ref/lolz_refdec.py <in> <out>`.
* `run_mutation_fuzz.py` defaults to output cap 4 MiB and timeout 6 s; for a
  fast C decoder lower `--timeout` (e.g. 2) if desired; `--max-output-bytes`
  can be raised if testing larger bases. `--refdec-check auto` turns the
  reference-decoder-specific stderr format check off automatically for
  non-refdec templates, while traceback checking is always on. Expect modern
  `loly x` to return nonzero (ideally 1 for malformed input, per CLI contract)
  without publishing output on rejection; `--allow-partial-on-error` is only
  for legacy wrappers that deliberately leave partial files.
* `fuzz_diff.py` and `feature_probes.py` still pack with the original oracle
  (to test the real format streams); `feature_probes.py --emit-input ID PATH`
  regenerates any large probe input without packing.
* The two `pc3_dt0`/`pc4_dt0` failures (and differential `fz_0050`/`fz_0095`)
  will also apply to `build/loly` if it copies refdec's clamped `0x24` row for
  type `0x3e`; implement the `0x0f` row before treating those streams as
  expected-exact. The reference-decoder traceback check found **no** traceback
  bugs in refdec across all 2589 mutation cases.

## 4. WP14 re-run against `build/loly` (C decoder, WP13)

WP13 delivered a full C decoder. Re-ran all three WP14 tools with the modern
CLI template `"build/loly x -q -f -o <out> <in>"` (seed 140014; commands were
run concurrently, so wall times include `oracle.sh` flock sharing):

| tool | result | elapsed | report |
|---|---|---:|---|
| `fuzz_diff.py --cases 100`, seed 140014 | **100 / 100 pass, 0 fail** | 586.7 s (shared Wine lock) | `work/wp14/loly_run_diff/fuzz_diff_report.json` |
| `feature_probes.py` (full 88) | **84 pass, 4 fail** | 553.5 s (shared Wine lock) | `work/wp14/loly_run_probes/probes/probe_report.json` |
| `run_mutation_fuzz.py --jobs 8` | **2589 run, 0 violations** (784 accepted, 1805 clean rejected) | 8.8 s | `work/wp14/loly_run_mut/mutation_fuzz_report.json` |

Reports, logs, summary, and all failure artifacts are copied under
`/mnt/IA_LAB/agentes/loly/work/wp14/loly_fails/` (`summary.json`,
`probe_report.json`, `fuzz_diff_report.json`, `mutation_fuzz_report.json`,
`feature_probes/dxt5_dm*/`, `mutation_stricter_header_examples/`,
`loly_run_*.log`). `feature_probes.py` was also updated in this pass to save
`stream.lolz`/`input.bin`/`meta.json` for every failure reason (not only
output mismatch).

### Fixed vs WP14 refdec findings

`build/loly` correctly implements the `-dt0` type-`0x3e` row `0x0f` behavior:
the two previously failing differential streams `fz_0050` and `fz_0095` and
the `pc3_dt0` / `pc4_dt0` probes all decode byte-exact in `build/loly`, and
all 100 differential-fuzz cases pass. No discrepancy remains there.

### 4 failures: `build/loly` DXT5 adaptive alpha (`dmY=4`)

All four feature-probe failures are the DXT5 64×64 synthetic input (4,096 B,
`seed=9` in `feature_probes.py`) with the adaptive alpha selector (`dmY=4`)
for every `dmX` value 0..3:

| probe | options | stream | result |
|---|---|---:|---|
| `dxt5_dm34` | `-mt1 -d16m -dm34` (also default) | 560 B | exit 1, `ERROR: ...: rolz class 11 without rt` |
| `dxt5_dm04` | `-mt1 -d16m -dm04` | 543 B | same |
| `dxt5_dm14` | `-mt1 -d16m -dm14` | 1,012 B | same |
| `dxt5_dm24` | `-mt1 -d16m -dm24` | 1,012 B | same |

`tools/ref/lolz_refdec.py` decodes all four streams byte-exact; `build/loly`
exits 1 with no output. `dxt5_dm30/31/32/33` (`dmY` 0..3 direct records) pass,
and the committed `core_content_dxt5_16k` (default `dm34`) and
`core_content_dxt5_16k` `dm32` fixtures pass. This isolates the defect to the
`dmY=4` adaptive alpha endpoint selector (state 0 adaptive path), specifically
a stream that triggers selector/cost comparison across records.

Minimal repro (single saved 560 B stream; all four `dxt5_dm*` failure dirs have
the same layout under `work/wp14/loly_fails/feature_probes/`):

```sh
D=/mnt/IA_LAB/agentes/loly/work/wp14/loly_fails/feature_probes/dxt5_dm34
/home/forum/git/loly/build/loly x -q -f -o /tmp/d5.out "$D/stream.lolz"
# exit 1: ERROR: .../stream.lolz: rolz class 11 without rt (no output file)
python3 -I /home/forum/git/loly/tools/ref/lolz_refdec.py "$D/stream.lolz" /tmp/d5.ref
cmp "$D/input.bin" /tmp/d5.ref && echo ref-exact
# pack from scratch: $D/input.bin with options -mt1 -d16m -dm34 (or -dm04/-dm14/-dm24)
```

Likely cause (static read of C source; **not modified**): in
`src/c/lolz_models.c` `state0_cost(rec==0)` lines 1326–1327 compute
`yA = alpha_zig(out0 - E) & 0xFF` and `yB = alpha_zig(out1 - F) & 0xFF`.
`alpha_zig()` is the *inverse* zigzag (used in decode paths at lines 1004/1005,
1173/1175); refdec `_state0_cost` uses the *forward* zigzag
`zz(d) = ((d<<1) if d >= 0 else ((-d<<1)-1)) & 0xFF`. Using the inverse
zigzag in the cost makes the record-0 price (and therefore adaptive selector
updates) diverge on streams where record 0 participates in cost comparison,
while direct `dmY=0..3` records and streams whose selector never switches
continue to pass. This is a **C-decoder bug** (format stream from the original
packer, refdec byte-exact), not an expectation mismatch. WP13 should fix the
forward zigzag in `state0_cost` (rec 0) and re-run the 4 `dxt5_dm*` probes.

### Mutation-fuzz discrepancies vs refdec (not violations / expectation mismatch)

- `build/loly`: 784 accepted (exit 0, bounded output max 65,536 B), 1,805
  cleanly rejected (all exit 1), **0 flags/violations**: no timeout, signal,
  traceback, partial >0 output on rejection, output-limit hit, or unexpected
  exit. rc histogram `{0: 784, 1: 1805}`.
- On the 784 streams accepted by both refdec and `build/loly`, outputs are
  **byte-identical** (0 diffs in a direct comparison).
- 334 mutations accepted by refdec were cleanly rejected by `build/loly`
  (exit 1, no output). All are header mutations only (`header_bit` 209,
  `header_extreme` 80, `byte_flip` 40, `random_noise` 5); their loly errors
  are `invalid stream header (reserved byte 4)` 125, `invalid stream header
  parameters` 116, `invalid stream header (reserved byte 8 bits)` 61,
  `invalid stream header (reserved bits 28-29)` 29, `zero dictionary size` 3.
  No cases where loly accepted and refdec rejected; non-header categories
  (truncate/append_tail/concat/length_field/insert/delete/swap/garbage) have
  identical accept/reject decisions. This is **expected stricter header
  validation**, not a C-decoder bug: these are malformed mutated headers
  outside documented model ranges / reserved constant bits, and clean
  rejection is the desired safe behavior. Six representative repros are saved
  under `work/wp14/loly_fails/mutation_stricter_header_examples/` with
  `meta.json` and `mutation_stricter_header_examples.json`.

### Commands used for the WP13 re-run

```sh
python3 -I tests/extra/fuzz_diff.py \
  --decoder-cmd "build/loly x -q -f -o <out> <in>" \
  --seed 140014 --cases 100 \
  --work-dir /mnt/IA_LAB/agentes/loly/work/wp14/loly_run_diff

python3 -I tests/extra/feature_probes.py \
  --decoder-cmd "build/loly x -q -f -o <out> <in>" \
  --work-dir /mnt/IA_LAB/agentes/loly/work/wp14/loly_run_probes

python3 -I tests/extra/run_mutation_fuzz.py \
  --decoder-cmd "build/loly x -q -f -o <out> <in>" \
  --seed 140014 --jobs 8 \
  --work-dir /mnt/IA_LAB/agentes/loly/work/wp14/loly_run_mut
```

## Original packer defect: `-mt>1 -dt0` with ldmf stores wrong data

`lolz_x64.exe` can write a stream that does not contain the input. No decoder
can recover the original from such a stream; loly decodes exactly what is
stored (the format has no checksum, so there is no error to report).

Observed (v22c4b under Wine) on one 160 MiB input made of 48 MiB of mixed
corpus data, 64 MiB of other mixed data and the first 48 MiB again:

| options | result of `loly x` against the input |
|---|---|
| `-mt4 -dt0 -d16m` (two runs) | differs from offset 120 MiB on |
| `-mt4 -dt0 -d16m -ldmf0` | identical |
| `-mt4 -d16m` (detection on) | identical |
| `-mt1 -dt0 -d16m` | identical |
| `-mt4 -dt0` (auto dictionary 48 MiB) | identical |

Evidence that the packer is at fault:

- The wrong region holds raw (type `0x3F`) chunks, whose bytes are stored
  verbatim in the stream. Those 32 KiB runs are found byte for byte in the
  `.lolz` file and are not the input at that position: they come from about
  111.92 MiB earlier in the input.
- Every coded chunk of the stream ends with all payload bytes consumed and the
  rANS state back at `0x800000`, so the decoder stays in step with the encoder.

The original unpacker cannot be used as a cross-check because it page-faults on
`-dt0` streams. The cause inside the packer was not traced, and the exact
trigger conditions are not known beyond the table above. Do not use `-dt0` with
more than one thread in the original packer unless the result is verified
against the input. `loly a --detect=off` is not affected: it emits only type 0
and raw chunks, and large multi-threaded outputs unpack correctly with the
original unpacker.
