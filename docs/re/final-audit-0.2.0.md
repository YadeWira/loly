# Final release-readiness audit — loly 0.2.0 (decoder + encoder milestone)

Audit performed by **WP32** on **2026-12-21** (UTC), on the shared host
`pcforum` (`Linux 6.12.122+deb13-amd64`, x86_64, 64 logical CPUs).

- **Audit baseline commit:** `d3d19d8565495da984268985e78993a3f433ba9d`
  (`v0.1.0-21-gd3d19d8`, branch `main`).  The working tree was clean at audit
  start.
- **HEAD observed at audit completion:** `f21eee2dc231ddf9a932cf64c513c5e5ddbe8357`
  (`docs(bench): refresh 35-case benchmarks for current main`).  That commit
  only changes `docs/BENCHMARKS.md`, `tools/bench/README.md` and
  `tools/bench/compare_lolz.py`; `src/`, `tests/` and all other docs are
  identical to `d3d19d8`.  The benchmark update was produced concurrently by
  WP31; it was not reviewed in this audit except for the `--threads 0`
  contract issue below.
- **Build under test:** `build/loly`, sha256
  `97cea8f5b9f161dd7884c247fcf303c72991fba0ad516f79f39a07c15c7601de`, built from
  `d3d19d8` with `make clean && make` (release).
- **Environment:** gcc `14.2.0-19` (Debian 14.2.0), FreePascal `3.2.2`,
  Python `3.13.5`, Wine `10.0 (Debian 10.0~repack-6)`.  Reference binaries in
  `/mnt/IA_LAB/agentes/loly/ref` were read-only; SHA-256 values verified
  against `docs/PROJECT.md` (`lolz_x64.exe` `1a70827e…`, `cls-lolz_x64.exe`
  `d92f7c60…`).
- **Scratch/logs:** all logs, scratch inputs and sanitizer builds are under
  `/mnt/IA_LAB/agentes/loly/work/wp32/`.  No source, test, doc or reference
  file was modified except this audit document.

## 0. Verdict

**The codec, CLI and test suites are functionally release-ready:** every
required decoder, encoder, compatibility and CLI test passed, with zero
failures and zero sanitizer findings.  However, **tagging/releasing 0.2.0 is
blocked by release-metadata and packaging/documentation issues**, not by
codec defects:

1. Version strings are still `0.1.0` in both FPC and the C codec core, and
   `tests/cli/cli_smoke.sh` asserts `0.1.0` (`--version` prints `loly 0.1.0` /
   `codec core: 0.1.0`).
2. `NEWS` has no `0.2.0` section; `README.md` still describes `0.1.0` as the
   decoder milestone and compression as "in development"/"in progress".
3. Several documentation and code comments still claim the encoder is a stub /
   not implemented or that the legacy compatibility layer is not started.
4. `tools/compat/{lolz_x64.exe,cls-lolz_x64.exe,cls-lolz_x86.exe}` are
   ignored by `.gitignore` (`*.exe`) and untracked, so a clean clone lacks
   documented prototype wrappers and `tools/compat/test_compat.py` crashes on
   import/run in a fresh clone.

A secondary, non-blocking contract inconsistency exists around explicit
`--threads=0` (rejected by `loly`, accepted/documented as auto by
`tools/bench/compare_lolz.py`); it does not affect the default auto behavior.

No test failed or timed out in the final runs.  See §6 for two audit-command
environment anomalies that are documented transparently, and §7 for the
blocking list with repros.

## 1. Build and hygiene

### Commands and results

| check | command | result | time |
|---|---|---|---:|
| clean release build | `make clean && make` | **PASS**, 0 C warnings, 10 FPC notes (benign "marked as inline is not inlined"), exit 0 | 15.26 s |
| debug build | `make debug` | **PASS**, 0 warnings, exit 0 | 2.28 s |
| debug selftest | `./build/loly selftest` | **PASS**, 40 checks passed, 0 failed (codec capabilities 7) | <0.1 s |
| CLI smoke | `make check` / `tests/cli/cli_smoke.sh` | **PASS**, 133/133 checks | 0.79 s |
| clean-clone build+check | `git clone` (local `--no-hardlinks`) then `make && make check` | **PASS**, 0 warnings, 133/133 checks (no untracked files needed for the main build) | 17.12 s |
| tables self-check | `python3 -I tools/tables/verify.py` | **PASS**, 28 checks; 15 historical WP5/6/7 artifact flags are informational (documented in `tools/tables/README.md`) | 0.23 s |
| docs link/path check | scripted Markdown-link + backticked repo-path check | **PASS**, no missing links/paths | <1 s |

`make clean` removes `build/` and stray `src/fpc/*.{ppu,o,a}`.  `make debug`
writes the same `build/loly` path as release by design (separate
objects/units); release was rebuilt before all performance/functional runs.

### Version strings and metadata

`./build/loly --version`:

```
loly 0.1.0 (lolz v22c4b stream format)
codec core: 0.1.0 (capabilities: decode encode inspect)
build: FreePascal 3.2.2, x86_64-Linux release
compat: native legacy lolz_x64.exe / cls-lolz_*.exe CLI (loly compat pack|unpack)
```

- FPC constant `LOLY_VERSION = '0.1.0'` (`src/fpc/loly_defs.pas:16`).
- C codec `loly_codec_version()` returns `"0.1.0"` (`src/c/loly_dec.c:305`).
- `loly_codec_capabilities()` returns 7 = `LOLY_CAP_DECODE | LOLY_CAP_ENCODE |
  LOLY_CAP_INSPECT`; matches declared capabilities and `--version` text.
- ABI version `LOLY_ABI_VERSION` = 1 (header structs unchanged).
- `NEWS` only has the `0.1.0 (2026-12-20)` entry; **no 0.2.0 section**.
- `tests/cli/cli_smoke.sh:138,143` hard-code `expect_stdout_has "loly 0.1.0"`.
- `docs/BENCHMARKS.md` records the measured snapshot as `0.1.0` (matches the
  actual binary string; will need updating with the version bump).
- Prototype wrapper `tools/compat/legacy_cli.py` also carries
  `LOLY_VERSION = "0.1.0"`.

### Repository hygiene

- `git status` clean at audit start and end; `git status --ignored` lists
  `build/`, `credenciales.md`, `lolz22c4b.7z`, `__pycache__/` and
  `tools/compat/{lolz_x64,cls-lolz_x64,cls-lolz_x86}.exe`.
- `credenciales.md` is mode 600 and ignored; not committed.
- No reference binaries, `.7z` archives, private keys, passwords or tokens
  tracked (`git ls-files` scan; the only "token" matches are prose about LZ
  tokens).  `tests/fixtures/inputs/elf_16k.bin` and `exe_16k.bin` are
  documented synthetic 16 KiB test inputs, not reference binaries.
- No large leftovers tracked; largest files are source/reference Python
  (~206 KB) and test fixtures (~2 MB total).
- Executable bits: every script invoked directly is `100755`; auxiliary
  Python tools (`tests/extra/*.py`, `tools/ref/*.py`, `tools/tables/*.py`)
  are `100644` with shebangs but are documented/run via `python3 -I` (minor
  consistency only).
- `.gitignore` is otherwise correct, but `*.exe` accidentally ignores the
  three tiny shell-script compat wrappers that `docs/compat.md` documents as
  deliverables (see blocking issue B4).
- Workspace leftover: empty untracked `xtest/` directory (not tracked, no
  effect).

## 2. Decoder verification

| suite | command | result | time |
|---|---|---|---:|
| core differential fixtures | `tests/run_diff.sh -- tests/decoders/loly.sh` | **112/112 PASS**, 0 failed | 2.20 s |
| large fixtures | `tests/run_diff.sh --all --filter 'big_' -- tests/decoders/loly.sh` | **17/17 PASS** (14 exact, 2 fail, 1 safe clean behavior) | 3.53 s |
| oracle reproducibility quick | `tests/oracle_ref.sh --quick` | **26/26 PASS** (repack + mutation replay + original unpack; oracle-unpack-skipped cases marked) | 34.78 s |
| differential fuzz (sample) | `python3 -I tests/extra/fuzz_diff.py --cases 10 --seed 32020 --decoder-cmd 'build/loly x -q -f -o <out> <in>' --work-dir ...` | **10/10 PASS** | 30.13 s |
| mutation fuzz (sample) | `python3 -I tests/extra/run_mutation_fuzz.py --decoder-cmd 'build/loly x -q -f -o <out> <in>' --refdec-check off --seed 32020 --max-cases 300 --jobs 8` | **300 run: 90 accepted, 210 clean rejected, 0 violations** | 1.05 s |
| mutation fuzz (full) | same with `--seed 140014 --jobs 8` (no `--max-cases`) | **2,589 generated/run: 784 accepted, 1,805 clean rejected, 0 violations** | 8.57 s |
| DXT feature probes | `python3 -I tests/extra/feature_probes.py --only dxt --decoder-cmd 'build/loly x -q -f -o <out> <in>' ...` | **20/20 PASS** | 63.11 s |
| static tables | `python3 -I tools/tables/verify.py` | **PASS** (28 checks) | 0.23 s |

The transient large fixture corpus was present under
`/mnt/IA_LAB/agentes/loly/work/wp10/corpus/packed/` at audit time, so all 17
large fixtures ran (inputs regenerated deterministically).  No timeouts.  The
README/NEWS claims of 112/112, 17/17, 2,589 mutations with 0 violations and
20/20 DXT probes were reproduced (mutation count in `NEWS` says ~5,500 from
the older decoder wave while README says 2,589; both refer to different
historical campaigns — note for docs consistency only).

Sanitizer spot-check (see §5 methodology): an ASan+UBSan scratch build ran
112/112 decoder fixtures clean in 5.98 s, 20/20 encoder quick cases clean in
21.09 s, 277/277 compat checks clean in 16.18 s, and 300/300 mutation cases
clean (0 violations) with an enlarged address-space limit.

## 3. Encoder verification

All runs used `build/loly` (release) unless noted.  `--no-oracle` runs still
verify every stream with both `loly x` and the Python reference decoder
(`tools/ref/lolz_refdec.py`), and check the input is unmodified.

| variant | command | result | ratio | time |
|---|---|---|---:|---:|
| quick + oracle | `tests/encode/run_encode_diff.sh --quick` | **20/20 PASS**, 0 WARN/FAIL; original decoder 20/20; `--threads 4` quick in README matched by separate run | 0.7090 (1,179,121 B) | 110.86 s |
| full corpus, no oracle | `tests/encode/run_encode_diff.sh --no-oracle` | **71/71 PASS** | 0.1855 (1,578,779 / 8,512,437 B) | 48.55 s |
| full corpus, `--ldmf=off`, no oracle | `... --no-oracle --encoder-opt=--ldmf=off` | **71/71 PASS** | 0.1854 (1,577,989 B) | 44.67 s |
| quick, `--threads 2`, no oracle | `... --quick --threads 2 --no-oracle` | **20/20 PASS** | 0.7130 (1,185,819 B) | 13.38 s |
| quick, `--threads 4`, no oracle | `... --quick --threads 4 --no-oracle` | **20/20 PASS** | 0.7183 (1,194,657 B) | 14.14 s |
| oracle subset, `--threads 4` | `... --quick --threads 4 --filter 'fix_zero_64\|fix_mixed_64k\|fix_dxt1_32k\|gen_empty_0\|gen_random_1m'` | **6/6 PASS** (all three decoders) | 0.8813 subset | 48.13 s |
| quick, `--lmode=1 --threads 4`, no oracle | `... --quick --no-oracle --encoder-opt=--lmode=1 --threads 4` | **20/20 PASS** | 0.7088 (1,178,886 B) | 10.85 s |
| oracle subset, `--lmode=1 --threads 4` | same with oracle | **6/6 PASS** (original decoder accepts mtt1 streams) | 0.8792 subset | 19.50 s |
| quick, `--detect=off`, no oracle | `... --quick --no-oracle --encoder-opt=--detect=off` | **20/20 PASS** | 0.7774 (1,292,924 B) | 17.40 s |
| quick, `--ldmf=off`, no oracle | `... --quick --no-oracle --encoder-opt=--ldmf=off` | **20/20 PASS** | 0.7088 (1,178,894 B) | 10.79 s |
| levels 1..5, quick, no oracle | `... --quick --level N --no-oracle` (N=1..5) | **20/20 PASS each** | 0.7099 / 0.7097 / 0.7090 / 0.7089 / 0.7088 | 10.01 / 9.93 / 12.34 / 12.99 / 14.27 s |
| encoder fuzz campaign | `python3 -I tests/extra/encode_fuzz.py --loly build/loly --work-dir ... --seed 230023 --cases 120` | **167/167 PASS** (120 fuzz + 47 edge), 0 WARN/FAIL; CLI checks 9/9; determinism 167/167; oracle 24/24; 0 crashes/timeouts/input-modified/temp-leaks | aggregate 11,091,230 / 144,363,804 B = 0.076828 | 254.22 s |

Notes: `--detect=off` type-`0x3e` streams are verified by loly and refdec
(original decoder crashes on the type-`0x3e` defect, so no oracle run was
attempted for that variant).  `--lmode=1` forces ldmf off and was confirmed in
info output.  The encoder fuzz campaign ran all 120 fuzz cases plus the fixed
edge/boundary suite; all 167 re-encoded byte-identically.  README's claimed
71/71 ratios 0.1855 (ldmf on) and 0.1854 (off) are verified.

## 4. Compatibility / CLI verification

| check | result | time |
|---|---|---:|
| `tests/cli/compat_smoke.sh` | **277/277 checks passed** | 9.00 s |
| `tools/compat/test_compat.py` (working tree, wrappers present) | **109 passed, 0 failed** | 15.98 s |
| `tools/compat/test_compat.py` (clean clone) | **FAIL** — `FileNotFoundError: .../tools/compat/lolz_x64.exe` (blocking issue B4) | 0.11 s |
| `make check` modern CLI smoke | **133/133 checks passed** | 0.79 s |

### Modern CLI edge checks (all exercised in scratch `wp32/cli/`)

- **Exit codes:** usage errors exit 2 (unknown command/option, glued
  `-th4`, explicit `--threads=0`, missing value, bad/overflowing size,
  `--os` > `--oh`, encoder option on `x`, `--max-output` on `a`, `-o` +
  `--output-dir`, multi-input `-o` file, conflicting output names); file
  errors exit 1 (missing input, output == input even with `-f`, existing
  output without `-f`, malformed stream in `x`/`t`/`info`, `--max-output`
  exceeded, unwritable directory temp creation); no-arg invocation prints
  help to stdout and exits 2; `--help`/`--version` exit 0.
- **`--json` / `--stats`:** valid one-JSON-object-per-line output plus
  summary for `a` (dry and real), `x`, `t`, `info`, `list`, `bench`;
  `--stats` adds numeric `stats` object; errors remain on stderr and JSON
  records `ok:false` with `error`; multi-file mixed success/failure summary
  counts and exit code are correct.  All outputs parsed with `json.loads`.
- **`--dry-run`:** `a -n` and `x -n` create no output file and no temp file;
  existing output is still refused without `-f`; `a -n` skips round-trip
  verification as documented and reports correct `output`/`dry_run` JSON.
- **Temporary cleanup:** no `.loly-tmp-*` left after success, failure,
  write-permission failure, dry-run, or SIGINT (SIGINT during a slow level-5
  `--threads 4` encode exited 130, no output, no temp).  `--clean-temps`
  removed one stale dead-pid temp older than 1 h and preserved a live-pid
  temp.
- **Output naming / policy:** `.lolz` suffix stripping case-insensitive,
  `NAME.out` fallback, `-o` directory vs file, `--output-dir`, multi-input
  collision detection, output==input refusal, existing non-regular output
  refusal, `--max-output=0` unlimited, `--max-output=1k` refusal without
  leaving output — all match `docs/CLI.md`.
- **Compat layer:** `loly compat --print-json` pack/unpack/CLS-transfer
  records parse as valid JSON and report expected argv/config/CLS.ini values;
  `loly compat --print-command` prints equivalent modern command; `loly compat
  cls e - - -idx=07` is cleanly refused with exit 1 (Windows-only message);
  `loly compat --version/--help` work.
- **Simulated FreeArc `arc.ini` command:** symlinked `lolz_x64.exe` and
  `cls-lolz_x64.exe` aliases ran
  `lolz_x64.exe -mtt0 -mt3 -d64m in.bin fa.lolz` and
  `cls-lolz_x64.exe fa.lolz fa.bin` with exit 0 and byte-exact round-trip;
  placeholder-named `$arcdatafile$.tmp` / `$arcpackedfile$.tmp` round-trip
  also exact.  No-arg alias prints legacy banner/settings and exits 0 as
  documented.
- **Explicit `--threads=0`:** actual behavior is **usage error exit 2**
  (`ERROR: --threads: a number from 1 to 256, not "0"`).  Auto is only
  obtained by omitting the option (CLI passes 0 internally).  `docs/CLI.md`'s
  switch table says `1..256 (default: auto, passed as 0 to the codec)`, and
  `tools/bench/compare_lolz.py --threads 0` documents `0 = auto` and passes
  `--threads=0`; running that tool fails 5 baseline variants with `ENCODE
  FAILED` (minimal repro in §8).  This is a doc/tool/CLI contract mismatch
  rather than a codec bug; the C encoder validation already accepts `0..256`.
- **Other observations:** `info`/`list` report `original_size: 0` (the v22c4b
  header has no original-size field; oracle streams also report 0) and
  `dict_size`/`block_size` reflect effective header values capped to input
  size rather than the configured preset maximum; `loly x --threads=N` and
  `t --threads=N` are accepted but the C decoder is single-threaded (unused
  option in codec options).  Minor doc clarifications suggested in §8.

## 5. Code review sampling

- `git diff v0.1.0..HEAD --stat` (at `f21eee2`): 47 files changed, +34,128
  / -126 lines.  New C encoder modules total ~13,500 lines
  (`src/c/lolz_enc_*.c`), native compat layer `src/fpc/loly_compat.pas`
  ~2,859 lines, plus tests/tools/docs.
- **Static safety scan:** no `strcpy`, `strcat`, `sprintf`, `vsprintf`,
  `gets`, `scanf`, `system`, `popen`, `exec*`, `tmpnam`, `mktemp`, `rand` or
  `assert`/`abort`/`exit` calls in `src/c` or `src/fpc`.  C compiles with
  `-Wall -Wextra -Wpedantic -Wshadow -Wstrict-prototypes
  -Wmissing-prototypes -Wold-style-definition` with zero warnings (release and
  debug).  Error paths use bounded messages (`snprintf`/fixed buffers).
- **Defensive "not implemented" fallbacks reviewed:**
  `dxt5 alpha endpoint adaptive selector not implemented` in
  `src/c/lolz_models.c` is unreachable for valid headers because `dmY >= 4`
  dispatches to `state0_adaptive` and `dmY <= 3` covers `state0_recB`;
  `raw%x rec%d cost not implemented` / `raw state ... not implemented` are
  likewise defensive (valid raw states are 5..8 with records 0/1);
  `rolz class 11 not implemented` is only reached for `rt != 0`, where the
  original `-rt1` decoder defect is intentionally rejected cleanly.  All DXT
  `dm*` probes and `-lm1/-lm4/-rt1` safe fixtures pass accordingly.
- **API/version constants:** `LOLY_ABI_VERSION` 1; capability bitmask 7
  correctly implemented; `loly_codec_version` static string (stale version
  noted above).
- **Bugs/TODO scan:** no `TODO`/`FIXME`/`XXX`/`HACK` markers in source.
  Historical `not implemented` mentions in `docs/re/*` and `docs/PROJECT.md`
  are wave logs/prototypes, not current claims (see stale-doc list below).
- **Stale comments / doc inconsistencies found (beyond version bump):**
  - `docs/CLI.md:348-349` example comments: "(codec stub currently reports
    not implemented)"; `docs/CLI.md:87` mentions stub selftest skip (generic
    fallback only).
  - `docs/encode-testing.md:61-65` says `build/loly a` still reports
    "encoder not implemented yet (exit 1, WP16 pending)" and describes
    20/20 FAIL as current status.
  - `src/c/README.md:20` says `loly_codec_version` ("0.1.0");
    `src/c/README.md:438` remaining-work item 5 says "Legacy compatibility
    CLI/CLS bridge (separate layer, not started)" although native compat is
    implemented and tested (277 checks).
  - `src/c/loly_dec.h` header comment says C owns "decoder and, later,
    encoder" and "temporary bootstrap implementation lives in
    loly_dec_stub.c" (file does not exist).
  - `src/fpc/loly_capi.pas:151` comment says exports are "currently
    src/c/loly_dec_stub.c".
  - `src/fpc/loly_commands.pas:1388` selftest fallback text says "skipped
    (bootstrap stub; no codec implemented yet)" (only reachable if
    capabilities == 0).
  - `docs/compat.md:39` lists the three `tools/compat/*.exe` wrappers, but
    they are untracked/ignored (see B4).
  - `docs/re/encode-fuzz-notes.md` (historical WP23 report) records
    `0.1.0` and "current encoder is single-worker"; `docs/PROJECT.md` wave
    log still has Wave 3/4 "C ABI stub"/"`loly a`/`bench` still not
    implemented" statements.  These are labelled/dated historical notes, so
    lower priority, but could confuse release readers.
  - `docs/BENCHMARKS.md` now refreshed for current main/Wave 11 (commit
    `f21eee2`), but its measured-build version field still says `loly 0.1.0`
    / codec `0.1.0` (true of the binary at snapshot `97cea8f5...`, HEAD
    `d3d19d85...`); update when bumping version or when rerunning.
  - `README.md:7` "(and, later, writable)" and `README.md:13-16` status
    ("0.1.0 decoder milestone", "In the released 0.1.0 compression is not
    implemented; on main ... in development"), progress table "Encoding |
    in progress", and remaining-work sentence are stale for the 0.2.0 encoder
    milestone.
  - `NEWS` has no 0.2.0 entry.
- **Test-count claims cross-check:** 112 decoder fixtures, 17 large, 26
  oracle quick, 20/20 DXT probes, 2589 mutation, 71/71 encoder corpus,
  0.1855/0.1854 ratios, 20/20 quick oracle ratio 0.7090, 133 CLI checks,
  277 compat checks all reproduced.  The 100-case differential fuzz claim and
  2,589/5,500 mutation history are historical WP14/WP23 reports; this audit
  re-ran a 10-case fuzz sample and the full 2,589 mutation set on current
  `build/loly`.  The 21 MiB repeat ratio claim (~1.064 MB L3 / 1.054 MB
  oracle) and the 35-case benchmark numbers were not independently re-run in
  this audit (benchmark campaign is WP31's deliverable; docs report matches
  the measured snapshot hash `97cea8f5...`).

## 6. Failures, timeouts and anomalies (not hidden)

- **No required test suite failed or timed out.**
- **Audit command quoting error (corrected):** first attempt at
  `--lmode=1 --threads 4` passed both flags as one `--encoder-opt` value
  (`--encoder-opt=--lmode=1 --threads 4`), so the harness generated
  `--lmode="1 --threads 4"`; `build/loly` correctly rejected it with exit 2
  (`ERROR: --lmode: a number from 0 to 1, not "1 --threads 4"`) and the
  harness reported 20/20 `encoder_exit` FAIL in 0.12 s.  Re-run correctly
  with separate `--encoder-opt=--lmode=1 --threads 4`: 20/20 PASS (0.7088)
  and 6/6 oracle PASS.  This was an audit invocation error, not a product
  failure.
- **Sanitizer mutation fuzz environment issue:** the first ASan/UBSan
  mutation run used the fuzzer's default `--mem-limit-mb 1024`
  (`RLIMIT_AS` 1 GiB), which is incompatible with ASan's shadow-address-space
  reservation; all 400 cases aborted with `rc=-6` (`SIGABRT`) before/at
  decoder startup.  A manual run of the same input without RLIMIT_AS exited
  cleanly with exit 1 (`truncated H stream`), and rerunning with
  `--mem-limit-mb 40000000` gave 300/300 clean (90 accepted, 210 clean
  rejected, 0 violations).  This is a test-tool limitation (ASan needs a huge
  virtual address limit), not a decoder defect.
- **Clean-clone compat test failure (finding B4):**
  `python3 -I tools/compat/test_compat.py` in a fresh clone exits 1 with
  `FileNotFoundError` on `tools/compat/lolz_x64.exe`.
- **Benchmark `--threads 0` failure (follow-up):**
  `python3 -I tools/bench/compare_lolz.py --corpus quick --no-oracle
  --threads 0 --filter zero_64 ...` exits 1 with 5 baseline variants
  `ENCODE FAILED` because `loly` rejects explicit `--threads=0`.
- **Oracle timing noise:** Wine calls are flock-serialized and WP31 was
  benchmarking concurrently, so some oracle timings were inflated (e.g.
  `fix_zero_64k` unpack ~28 s, `fix_mixed_64k` pack ~19 s); no call hit the
  60 s / 300 s timeouts and all returned correct results.

## 7. Blocking issues for tag/release 0.2.0

These are packaging/metadata/hygiene blockers; there are **no known
codec/CLI functional blockers**.

1. **B1 — Version is still 0.1.0.**
   - Evidence: `src/fpc/loly_defs.pas:16` `LOLY_VERSION = '0.1.0'`;
     `src/c/loly_dec.c:305` `return "0.1.0";`; `./build/loly --version`
     prints `loly 0.1.0` and `codec core: 0.1.0`;
     `tests/cli/cli_smoke.sh:138,143` assert `loly 0.1.0`.
   - Fix: bump both to `0.2.0` (or chosen release version), update
     `cli_smoke.sh` assertions, rebuild, confirm `--version`, codec core
     version and `selftest`; update `docs/BENCHMARKS.md` version label
     accordingly (or note snapshot version).
2. **B2 — Missing 0.2.0 NEWS section and stale README release status.**
   - Evidence: `NEWS` only contains `0.1.0`; `README.md:13-18` still calls
     `0.1.0` the current decoder milestone and says compression is not
     implemented in release / encoder in development; `README.md:25` says
     encoding "in progress"; `README.md:54-55` still lists "final
     benchmarks/audit and the encoder release" as remaining.
   - Fix: add `0.2.0` NEWS entry (see §9) and rewrite README status/progress
     for the encoder milestone; mention remaining Windows CLS transfer
     worker/DLL and encoder tuning gaps accurately.
3. **B3 — False "stub / not implemented / not started" claims in docs and
   comments.**
   - Evidence: `docs/CLI.md:348-349` ("codec stub currently reports not
     implemented"); `docs/encode-testing.md:61-65` ("build/loly a ... still
     reports encoder not implemented yet (exit 1, WP16 pending)");
     `src/c/README.md:20` (`loly_codec_version` "0.1.0") and
     `src/c/README.md:438` ("Legacy compatibility CLI/CLS bridge ... not
     started"); `src/c/loly_dec.h` (`loly_dec_stub.c` / "later, encoder");
     `src/fpc/loly_capi.pas:151` (`loly_dec_stub.c`);
     `src/fpc/loly_commands.pas:1388` stale fallback string;
     `docs/PROJECT.md` Wave 3/4 history statements.  Historical RE reports
     (`docs/re/encode-fuzz-notes.md`, `docs/re/refenc-*`) should be marked
     historical snapshots where they say "single-worker"/"0.1.0" if kept.
   - Fix: update current-facing docs/comments; keep historical reports
     clearly dated or add snapshot notes.
4. **B4 — Clean clone lacks documented `tools/compat/*.exe` wrappers and
   `tools/compat/test_compat.py` fails.**
   - Repro: `git clone /home/forum/git/loly /tmp/loly-clean && cd
     /tmp/loly-clean && python3 -I tools/compat/test_compat.py` →
     `FileNotFoundError: .../tools/compat/lolz_x64.exe` (rc 1; 0.11 s).
   - Cause: `.gitignore:12` `*.exe` ignores
     `tools/compat/lolz_x64.exe`, `cls-lolz_x64.exe`, `cls-lolz_x86.exe`
     (217–221-byte shell scripts, not reference binaries); they are untracked
     while `docs/compat.md:39` lists them as deliverables.
   - Fix: add `!tools/compat/lolz_x64.exe`, `!tools/compat/cls-lolz_x64.exe`,
     `!tools/compat/cls-lolz_x86.exe` (or rename wrappers) and commit them,
     or make `test_compat.py` generate/skip them and update docs.  Re-run
     clean-clone `tools/compat/test_compat.py` (expect 109 passed) and
     `compat_smoke.sh` (277/277).

## 8. Non-blocking follow-ups

1. **`--threads=0` contract:** decide whether `loly` should accept explicit
   `--threads=0` as auto (the C encoder already accepts `0..256`; CLI
   currently exits 2) or make `tools/bench/compare_lolz.py` omit the option
   for auto and fix its README/help.  Also clarify that the decoder (`x`/`t`)
   is single-threaded and ignores `--threads`, while the CLI table lists
   threads for `a, x, t, bench`; `bench` uses threads only for encoding.
2. **`info`/`list` fields:** document that `original_size` is always 0
   (format has no size field) and that header `dict_size`/`block_size` show
   effective stream values clamped to input size (e.g. a 64 KiB input at
   `--level=5` reports dict=16M/block=2M), not the requested preset maxima.
3. **CI coverage:** `.github/workflows/ci.yml` runs `make`, `make check`,
   debug selftest and decoder fixtures, but not `tests/cli/compat_smoke.sh`,
   Wine-free encoder quick (`tests/encode/run_encode_diff.sh --quick
   --no-oracle`), `tools/tables/verify.py`, or `tools/compat/test_compat.py`.
   Adding these (especially after B4) would catch release regressions.
4. **Benchmark docs version:** update `docs/BENCHMARKS.md` measured-build
   version string from 0.1.0 after B1 (and/or rerun/annotate the snapshot;
   the current docs now reflect Wave 11 / `--threads 4` / mtt1 measurements
   committed as `f21eee2`).
5. **Auxiliary script executable bits:** `tests/extra/*.py`, `tools/ref/*.py`
   and `tools/tables/*.py` have shebangs but mode `100644`; either make them
   executable for consistency or leave as `python3 -I`-only tools (docs all
   invoke via `python3 -I`).
6. **Sanitizer/fuzzer note:** `tests/extra/run_mutation_fuzz.py` defaults to
   `RLIMIT_AS=1 GiB`, incompatible with ASan builds; document that an ASan
   run needs a large `--mem-limit-mb` (or a sanitizer-specific flag).  A
   `make sanitize` target could standardize the ASan+UBSan build (this audit
   used a scratch FPC wrapper linking `libasan.so`/`libubsan.so`).
7. **Historical notes cleanup:** `docs/re/encode-fuzz-notes.md` and
   `docs/PROJECT.md` wave log still mention `0.1.0`, single-worker encoder
   and "not implemented"; mark them clearly as historical snapshots or
   refresh index text.  `docs/encode-testing.md` is not linked from the
   README; consider linking or retiring it after updating status.
8. **Out-of-scope follow-ups already known:** Windows CLS transfer
   worker/DLL implementation (Linux cleanly refuses `cls` transfer mode),
   encoder tuning gaps (finer detection/segmentation, ldmf planner gaps,
   special-model optimal parsing, parser/model tuning; see
   `src/c/README.md` "Remaining encoder work"), and optional
   `tools/compat/legacy_cli.py` prototype version drift.

## 9. Recommended 0.2.0 release notes points

- **0.2.0 (2026-12-21) — encoder milestone** (in `NEWS`, with `0.1.0`
  retained below).
- **Compressing encoder (`loly a`)** now shipped: independent C codec core
  with literals + LZ (greedy/lazy/receding-horizon optimal parser with exact
  price model and `auto` selection), `cm=0`/`cm=1`, rANS chunk-header and
  token encoding, raw `0x3f` fallback with model rollback, multi-chunk and
  multi-block `mtt0`/`mtt1` framing, per-chunk special-model detection
  (DXT1/3/5, raw 8/16/24/32, o1 position contexts), C ldmf encoder
  (`--ldmf=on/off`, min-len/memory/parser; forced off for `mtt1`), true
  multithreading (`--threads=N`, auto = min(CPUs,16,floor(len/2MiB)),
  deterministic), presets `--level=1..5` and documented option mapping.
- **CLI:** `loly a` now compressing alongside `x`, `t`, `info`, `list`,
  `bench`, `selftest`; atomic/safe writes, no-overwrite policy, `--max-output`,
  `--dry-run`, `--clean-temps`, signal cleanup exit codes, `--json`/`--stats`.
- **Legacy compatibility layer (native FPC):** `loly compat pack|unpack`,
  `CLS.ini`/`arc.ini`, `argv[0]` aliases for `lolz_x64.exe` /
  `cls-lolz_*.exe`, FreeArc-style invocations; CLS transfer mode recognized
  and cleanly rejected on Linux (Windows worker/DLL remains future work).
- **Verification highlights:** decoder 112/112 core + 17/17 large fixtures,
  26/26 quick oracle reproducibility, 2,589/2,589 malformed mutations with 0
  violations, 20/20 DXT feature probes, static tables PASS; encoder 71/71
  corpus (ratio 0.1855 with ldmf, 0.1854 without), 20/20 quick + 24/24 fuzz
  oracle decode checks, 167/167 fuzz/edge cases, threads 2/4 and lmode 1
  verified, levels 1..5; compat 277/277 checks; CLI 133/133 checks;
  ASan+UBSan scratch build clean on decoder, encoder and mutation samples.
- **Compatibility/known limitations:** loly still decodes all original
  streams byte-exact and original decoder accepts loly streams; loly rejects
  original defect modes cleanly (`-lm1..4`, `-rt1`) and decodes `-dt0`
  streams exactly where the original decoder crashes; Windows native build /
  CLS transfer worker-DLL not yet implemented; encoder still has documented
  tuning gaps (see `src/c/README.md`); benchmark numbers are for the 35-case
  synthetic corpus and their snapshot version/timing caveats.
- **Upgrade notes:** format unchanged (lolz v22c4b); new binary version and
  codec-core version 0.2.0; `loly compat` replaces legacy binaries on Linux.

## 10. Audit artifacts (scratch)

Key logs/reports under `/mnt/IA_LAB/agentes/loly/work/wp32/`:
`build_release.log`, `build_debug.log`, `make_check.log`, `compat_smoke.log`,
`decoder_diff.log`, `decoder_large.log`, `oracle_ref_quick.log`,
`fuzz_diff.log`, `mut_fuzz.log`, `mut_full.log`, `probe_dxt.log`,
`tables_verify.log`, `enc_quick_noon.log`, `enc_full_noon.log`,
`enc_quick_oracle.log`, `enc_quick_t2.log`, `enc_quick_t4.log`,
`enc_quick_lmode1_t4.log`, `enc_lmode1_t4_oracle.log`, `enc_t4_oracle.log`,
`enc_detect_off.log`, `enc_ldmf_off.log`, `enc_full_ldmfoff.log`,
`enc_quick_L1..L5.log`, `encode_fuzz.log`, `san_*.log`, `test_compat.log`,
`clean_test_compat.log`, `bench_t0.log`, and JSON reports alongside them.
Reference binaries were never executed except through the flock-serialized
`tools/oracle/oracle.sh` wrapper and were not modified.
