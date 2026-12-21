# loly roadmap / future ideas

Status: ideas and work items **after** the 0.3.0 release. Nothing here is a compatibility
promise; item order/scope can change with Wira's priorities. Only lolz **v22c4b** is in
scope (older lolz versions are discarded).

## Priority order (Wira, 2026-12-21: easiest first, hardest last)

1. **Quick / low-risk:** container polish (`--clean-temps` stale staging cleanup,
   filters/excludes), refresh the 35-case benchmark tables for 0.3.0, small docs/CI
   hygiene. (Filter read/hash/pass/decode/sha256 progress and prompt OSREP cancellation
   landed on main after 0.3.0.)
2. **Medium:** container metadata policy (timestamps/modes/symlinks), split volumes
   (`name.lly.001`, …), stdin/stdout streaming, documented public library/API; OSREP v6/CLI
   modes and more params, `libsrep` driver, filter benchmarks vs ldmf, real Windows SREP
   test; reproducible/static builds and broader CI/platform coverage.
3. **Medium-hard (codec tuning):** encoder class 0/extra literal models/exposed
   model-context knobs, special-model price-optimal selection, detector segmentation/
   width tuning, further ldmf/level presets; decoder memory/cache tuning and extra
   fuzz/sanitizer campaigns.
4. **Hard:** optional container solid/whole-container mode; multithreaded decoder and
   SIMD/assembly hot paths beyond the 0.3.0 C fast paths; real Windows 7/10/x86 VM matrix
   and FreeArc/unarc integration tests.
5. **Hardest / last:** Windows CLS transfer worker (`named events/mappings`),
   optional 32-bit `cls-lolz.dll` (`ClsMain`), and optional non-v22c4b extensions
   (separate container/layer or future format version). Reading ytool `.ytp` containers
   is discarded / not planned.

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

## After 0.3.0

### CLI / container features

- **Container polish**: optional whole-container/solid dedup mode (currently per-entry
  independent streams only); timestamps/modes/ownership/hardlink/xattrs and symlink
  policy if wanted; filters/excludes; per-entry progress and incremental filter-step
  progress; `--clean-temps` coverage for stale staging directories; mixed-filter
  entries if useful.
- **Split streams (volumes)**: `loly a --split=SIZE` writing `name.lly.001`, `.002`, …
  and `x`/`t` auto-reading contiguous parts; concatenated parts are still one valid
  v22c4b stream (original decoder can read the concatenation). No codec/format change;
  atomic per-part writes and clean gaps/errors.
- **Streaming stdin/stdout** and pipes for the modern CLI.
- **Public library/API** beyond the C ABI: documented C/Pascal library package, examples;
  later optional codec plugins/integration (FreeArc-ex / zpaq-std / 7-Zip) if wanted.
- **Dedup pipeline refinements**: expose OSREP v6/CLI modes and more `-m6` parameters;
  `libsrep.so`/`srep.dll` library driver (in addition to external SREP executable);
  real Windows SREP driver runtime testing; benchmark ratio/speed vs `ldmf` on larger
  corpora; optional seed/threads. Reading ytool `.ytp` containers is discarded / not
  planned.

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
- More fuzz/sanitizer campaigns (decoder + encoder, container/filter parsers) and
  long-run robustness testing.

### Windows / compatibility

- **CLS transfer mode on Windows**: Win32 worker executable implementing the CLS v0.10
  named-events/mappings protocol for `unarc.exe`/Inno Setup, optional 32-bit
  `cls-lolz.dll` exporting `ClsMain`; tested on Windows 7/10/x86 VMs. Currently the
  native compat layer detects and cleanly rejects this mode.
- Windows file-mode polish: ACL/owner preservation if needed, long-path handling,
  Windows VM test matrix, x86/x64 alias packaging.
- Broader FreeArc/unarc integration tests with real Windows tooling.

### Release engineering

- Reproducible/static builds for all targets; platform CI matrix (Linux/Windows, x64/x86);
  checksums and signature/attestation options.
- Package-manager/homebrew/apt-style manifests if useful.

### Optional extensions (non-v22c4b-compatible by design)

If ever wanted, keep them in a **separate container/layer or future format version** so
raw v22c4b stream compatibility stays intact:
- integrity/authentication (checksums/signatures; v22c4b itself has no CRC),
- metadata container (file names, modes, timestamps) — overlaps with the container
  above,
- format extensions for newer models/features beyond v22c4b.

## Explicitly out of scope

- Reconstructing older lolz versions (`v21a7`, `v22b8o`, `v19j`, etc.): discarded; only
  v22c4b is targeted (streams from other versions are cleanly rejected).
- Reproducing original decoder crash/hang bugs; exact byte-identical encoder output
  (the encoder aims for valid, compatible, good-ratio streams and fixes/improvements are
  welcome).
- Reading ytool `.ytp` containers (separate precompressor container; discarded / not
  planned).
