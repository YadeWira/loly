# loly roadmap / future ideas

Status: ideas and work items **after** the 0.8.0 release. Nothing here is a compatibility
promise; item order/scope can change with Wira's priorities. Only lolz **v22c4b** is in
scope (older lolz versions are discarded; reading ytool `.ytp` containers is discarded /
not planned).

## Priority order (easiest first, hardest last)

1. **Verification follow-ups (small):** runtime verification against a real
   `libsrep.so`/`srep.dll`, filter benchmark on larger/real corpora, the automated test suites on
   real Windows (manual VM checks were done in 0.5.1 and 0.5.2), a macOS CI run of
   the 0.5.2 free-space query.
2. **Medium-hard (codec tuning):** reduce the L4/L5 CPU cost, L3 per-file
   regressions, extra literal models/exposed model-context knobs, special-model price-optimal selection, detector segmentation/
   width tuning, further ldmf/level presets; decoder memory/cache tuning and extra
   fuzz/sanitizer campaigns.
3. **Hard:** multithreaded decoder and
   SIMD/assembly hot paths beyond the 0.3.0 C fast paths; automated Windows 7/10/XP VM matrix
   and FreeArc/unarc integration tests.
4. **Hardest / last:** Windows CLS transfer worker (`named events/mappings`), optional
   32-bit `cls-lolz.dll` (`ClsMain`), and optional non-v22c4b extensions (separate
   container/layer or future format version).

## Completed in 0.8.0 (2026-12-24)

- Solid `.llyc` containers (`a --solid`, format version 4) and `x --include/--exclude`.
- Encoder ratio tuning for raw/image/audio data: model default, price-based choice inside
  special chunks, row-width detection.

## Completed in 0.7.0 (2026-12-23)

- ROLZ: `rt=1` decoder and the opt-in `loly a --rolz` encoder; fix for the hidden `dmY=4`
  DXT5 alpha model.

## Completed in 0.6.0 (2026-12-22)

- One progress bar per file, size/ratio/time on success lines, `total:` line, unknown
  original size for raw streams, option suggestions and error advice.
- FreePascal 3.2.4 required (`tools/toolchain/setup_fpc.sh`).
- Faster compression: automatic streams at levels 1-3 (8 MiB of input or more
  each), parallel candidate passes, shorter match chains at levels 1-2.

## Completed in 0.5.2 (2026-12-22)

- Without `--max-output`, `x` is limited by the destination's free space instead of
  256 MiB; `t` and stdout output are unlimited.
- Short options `-1`..`-5`, `-d`, `-b`, `-s`, `-m`, `-i`, `-x`, `-D`.
- Filtered container entries above 2 GiB decode on x64 (no range check failure).

## Completed in 0.5.1 (2026-12-22)

- Windows x86 decoder loads on XP; non-ASCII names on Windows (arguments,
  environment, redirected and console output).
- Verified on real Windows 10 and 7 (x64 full, x64 and x86 decoders) and XP (x86
  decoder); see `docs/PLATFORMS.md`.

## Completed in 0.5.0 (2026-12-22)

- Decoder fidelity fixes (16 MiB block start, DXT5 alpha cost, special-token and
  block-straddle ring writes, float chunk states) and matching encoder fixes;
  regression streams in `tests/regress/`. See `NEWS`.
- Class 0 tokens; segmented candidate with width hints at levels 4/5; default
  `--threads=1`.

## Completed in 0.4.0 (2026-12-21, WP41–WP48)

- **Container polish (WP41):** `--clean-temps` removes stale `.loly-tmp-<pid>-<seq>`
  staging directories as well as temp files (lstat/ownership/mtime/dead-PID safety; Windows
  attribute/reparse handling); repeatable `--include=GLOB`/`--exclude=GLOB` entry selection
  (case-sensitive full relative path, `*` crosses `/`, `?` one UTF-8 char, literal
  otherwise; excludes prune subtrees, includes keep ancestors/matching dirs; empty
  container valid; selection on an unfiltered raw file rejected exit 2).
- **Benchmarks (WP42):** refreshed 35-case current-main campaign in `docs/BENCHMARKS.md`
  (245/245 streams exact, 32/32 original decode exact, 49/49 acceptance; aggregate L3
  24.685%, L5 24.138%, L1 25.618%; decode ~2x faster than v0.2.0; encode timing caveat);
  new `docs/FILTERS-BENCH.md` + `tools/bench/bench_filters.py` (34 cases raw `.lly` vs
  OSREP/SREP `.llyc`; filters help repetitive/far-repeat/raw-like generated cases, add
  overhead on small/text/DXT/random; all roundtrips exact). Measured with the 0.3.0 codec,
  unchanged in 0.4.0.
- **OSREP/SREP (WP43 + unreleased 0.3.1):** embedded OSREP 0.0.23 keeps v7/`-m6` default
  and adds v6 modes `m0..m5`/`mx` plus `minlen`/`block`/`digest`/`stride`/`chain`/
  `threads`/`seed`/`dup`, strict validation, expected-size/max-output caps, decoder-only
  decode and progress/cancel hooks; optional SREP shared-library driver
  (`libsrep.so`/`.so.*`/`.dylib`/`srep.dll`, `srep_run`/`srep_version`), explicit path
  suffix selection and library-first auto-discovery; real SREP 3.95 Windows (Wine) and
  3.96 Linux verified, old-version warning and fake libraries verified, real `libsrep`
  unverified; filter progress/cancellation (`read+hash`, OSREP passes, `unfilter`,
  `sha256`, `[osrep]`/`[srep]` tags, prompt signal polling) integrated.
- **Container metadata v3 (WP44):** opt-in `--metadata=basic|full` (default `a` stays
  byte-identical v2); mtime+ns, rwx/sticky modes, POSIX uid/gid, hardlink groups,
  validated relative symlinks, `user.*` xattrs; Windows subset; `x --no-metadata`; strict
  parsing/caps/metadata SHA-256; verified extraction order, hardlink fallback, merge
  symlink refusal; `list`/`info`/JSON exposure; decoder-only extraction.
- **Split volumes (WP45):** `a --split=SIZE` (1 KiB..1 TiB, max 100000 parts) writes
  contiguous `.001`... parts for raw `.lly` and `.llyc` (no base file; concatenation
  byte-identical; staged atomic publish; no-clobber/`-f` stale higher-part cleanup);
  automatic `.001` part-set reading with gap/ambiguity/symlink rejection, multi-part
  container reader and streaming raw decode; decoder-only read support; stdin+split and
  v3/filters supported; `--split` with `-o -` exit 2; legacy compat does not read splits.
- **Streaming stdin/stdout and public library/API (WP46):** stdin `-` spooled to a
  registered temp for `a`/`x`/`t`/`info`/`list`/`bench` with explicit output rules;
  `-o -` raw stdout with stderr status/stats/progress and strict JSON/container/stdin
  rejection rules; Windows binary pipes; `a -o -` verifies before emitting, `x -o -`
  documents partial-prefix behavior; `src/c/loly.h`, `docs/API.md`, `make lib`/
  `lib-linux-x64-decoder`, static `libloly.a`, C/Pascal examples, `tests/api_smoke.sh`
  (19 checks), streaming `loly_decode_stream`/`loly_inspect_stream`.
- **Reproducible/static builds and CI (WP47):** `SOURCE_DATE_EPOCH` (default 1797811200),
  deterministic flags/FPC `-Xs`/zero PE timestamps, deterministic archives and fixed
  `SHA256SUMS` order; `static-linux-x64`, `static-linux-x64-decoder`, `static-linux-x86`,
  `make check_static`; `make check_repro` / `tools/release/check_repro.sh` (all 9 target
  pairs + release packaging); 5-job CI matrix (Linux x64, Windows x64, Linux/Windows x86
  decoder, repro-static, macOS best-effort); Windows binaries import only system DLLs.
- **Release docs (WP48):** 0.4.0 NEWS/README/roadmap/docs/wikis; verification counts on
  merged main: CLI 503, container 828 (Linux+Wine+decoder-only; ~800 Linux-only), srep
  521 (516 without decoder-only), api 19, compat 277, decoder 112/112, selftest 91;
  Wine 10 selftests 91/91 and v3/split roundtrips.

## Completed in 0.3.0 (2026-12-21, WP36–WP40)

- **Live progress bar/details** (`--progress=auto|always|never`, `--no-progress`):
  stderr-only TTY ASCII bar / redirected plain lines for `a`, `x`, `t`, `bench`; stage,
  pass, processed/total input, output bytes, elapsed, throughput, ETA, per-file index
  and overall; C/FPC progress ABI extended compatibly (version 2) with real encoder/
  decoder counters and worker aggregation.
- **Folders and `.llyc` container (v1/v2)**: `loly a DIR` -> `DIR.llyc`; `x`/`t`/
  `list`/`info` detect containers by content magic; relative UTF-8 paths and empty
  dirs; per-entry independent v22c4b streams; manifest sizes/SHA-256/manifest hash;
  safe path rules; symlink/special-file skipping with warnings; atomic staging
  extraction; merge/`-f`, dry-run, JSON/stats/max-output/threads; v1 compatibility.
- **Optional srep/OSREP dedup pipeline** inside `.llyc` only: per-container/per-entry
  filter metadata; compress dedup -> v22c4b, extract inverse + size/SHA-256 verify;
  raw `.lly`/`.loly`/`.lolz` unchanged. Embedded MIT OSREP 0.0.23 (`-m6`/v7, in-process,
  full + decoder-only builds) via `--osrep[=PARAMS]`; optional external SREP driver
  (`--srep[=PARAMS]`, `--srep-path`, discovery/allowlist/3.94+ warning/temp isolation/
  cancellation/cleanup; decode needs the driver).
- **Encoder ratio improvements**: AUTO-parser model-context candidate (kept only if
  strictly smaller), ldmf bit/blob omitted with no long-distance spans, ldmf copy-B/run
  descriptor selection, content-defined grid + backward-extension finder. Quick 20/20
  ratio 0.70851; full 71/71 ratio 0.18524 (from 0.18547); no regressions.
- **Decoder hot-path optimizations**: fast rANS/LZ/ring/output paths, guarded SSE2
  thresholds with scalar fallback, bulk copies/fills, length/distance tables; reported
  large-stream decode ~2.3x–4.4x faster, byte-identical, ASan/UBSan clean.
- **Tests/release**: CLI smoke 206, container smoke 279, srep smoke 285 (326 with local
  SREP 3.93a), compat 277, decoder 112/112, selftest 67; six targets built and Wine
  selftests/roundtrips verified. Archive staging includes `docs/CONTAINER.md`,
  `docs/SREP.md` and OSREP license/attribution.

## Completed in 0.2.0 (Wave 12)

- Cross-platform binaries: x64 main binary (encode + decode) for Linux and Windows;
  x86 and x64 decoder-only binaries for Linux and Windows.
- Release staging (`tools/release/make_release.sh`): six binaries, Linux/Windows
  archives with docs, `SHA256SUMS`; extension default `.lly` (`.loly` alias, `.lolz`
  input supported); Wine verification and CI.

## After 0.8.0

### Verification follow-ups

- Runtime-test the real SREP shared-library driver (`libsrep.so` / `srep.dll`) against
  upstream libraries; note that an in-process library call cannot be interrupted mid-call.
- Benchmark filters on larger/real corpora (current `FILTERS-BENCH.md` is synthetic and
  small-corpus) and re-run codec/filter benchmarks on a quiet host.
- Run the automated test suites on real Windows (0.5.1 was checked there by
  manual runs) and the macOS CI job for real.

### CLI / container features

- Solid containers (`a --solid`, done in 0.8.0): possible follow-ups are encoding
  several blocks at once, one stream with parallel candidate passes at levels 1-3
  for blocks of 16 MiB and more (needs an encoder option), and `t`/`list` selection;
  mixed-filter entries if useful.
- Metadata extensions beyond v3 (ACLs, special files, absolute/escaping symlink policy,
  Windows ACL/owner preservation) if wanted.
- Size/age/content-based entry selection beyond path globs; package-manager manifests
  for distribution if useful.

### Encoder optimizations

- Class 0 (rep length-1) tokens and other token/model additions supported by v22c4b;
  extra literal models; expose model-context knobs (`-bc/-bm/-bll/-blr/-blo`) or tuning
  profiles (the 0.3.0 internal candidate is automatic and conservative).
- Price-optimal token selection inside special-model (DXT/raw) chunks; finer detector
  segmentation and automatic width-hint estimation.
- Further ldmf tuning, more level presets and benchmark-driven ratio/speed work.

### Decoder / codec performance

- Multithreaded decoding (currently single-threaded) and SIMD/assembly hot-path
  acceleration beyond the 0.3.0 C fast paths; cache/memory tuning for very large
  dictionaries and thread counts.
- More fuzz/sanitizer campaigns (decoder + encoder, container/filter/metadata/split
  parsers) and long-run robustness testing.

### Windows / compatibility

- **CLS transfer mode on Windows**: Win32 worker executable implementing the CLS v0.10
  named-events/mappings protocol for `unarc.exe`/Inno Setup, optional 32-bit
  `cls-lolz.dll` exporting `ClsMain`; tested on Windows 7/10/XP VMs. Currently the
  native compat layer detects and cleanly rejects this mode.
- Windows file-mode polish: ACL/owner preservation if needed, long-path handling,
  x86/x64 alias packaging, automated Windows VM test matrix.
- Broader FreeArc/unarc integration tests with real Windows tooling.

### Optional extensions (non-v22c4b-compatible by design)

If ever wanted, keep them in a **separate container/layer or future format version** so
raw v22c4b stream compatibility stays intact:
- integrity/authentication (checksums/signatures; v22c4b itself has no CRC),
- format extensions for newer models/features beyond v22c4b,
- signing/attestation options for release artifacts if needed.

## Explicitly out of scope

- Reconstructing older lolz versions (`v21a7`, `v22b8o`, `v19j`, etc.): discarded; only
  v22c4b is targeted (streams from other versions are cleanly rejected).
- Reproducing original decoder crash/hang bugs; exact byte-identical encoder output
  (the encoder aims for valid, compatible, good-ratio streams and fixes/improvements are
  welcome).
- Reading ytool `.ytp` containers (separate precompressor container; discarded / not
  planned).
