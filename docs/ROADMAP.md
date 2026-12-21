# loly roadmap / future ideas

Status: ideas and work items **after** the 0.2.0 encoder milestone. Nothing here is a
compatibility promise; item order/scope can change with Wira's priorities. Only lolz
**v22c4b** is in scope (older lolz versions are discarded).

## Completed in 0.2.0 (Wave 12)

- Cross-platform binaries following the lolz philosophy: x64 main binary (encode +
  decode) for Linux and Windows; x86 and x64 decoder-only binaries for Linux and Windows.
- Release staging (`tools/release/make_release.sh`): six binaries, Linux/Windows
  archives with docs, `SHA256SUMS`; extension default `.lly` (`.loly` alias, `.lolz`
  input supported); verification under Wine (and CI updated).

## Planned for 0.3.0 (requested by Wira, 2026-12-21)

- **Live progress bar and operation details** for compression (`a`) and decompression
  (`x`), and optionally `t`/`bench`: wire the existing C codec progress callback
  (`input_bytes`, `output_bytes`, `total_output`, `stage` =
  input/header/decode/encode/verify/output/done) into the FPC CLI instead of using it
  only for cancellation. Show live percentage when the total is known, bytes read/written,
  current stage, elapsed time, throughput and ETA where meaningful, with per-file and
  overall progress for multi-file runs. Define CLI UX: `--progress=auto|always|never`
  (or `--no-progress`), automatic enable only on an interactive TTY, plain/ASCII
  fallback for non-TTY/redirected output and Windows, `-q` suppresses, and `--json`
  stdout must never be polluted (progress goes to stderr only). Keep existing final
  per-file lines, summary and `--stats`; add tests for formatting, stage transitions and
  update cadence, and keep callback overhead low.

## After 0.2.0

### CLI / container features

- **Folder / directory support (requested by Wira, 2026-12-21)**: let `loly a` compress
  a directory tree and `loly x`/`t`/`list` extract, verify and list it, recreating the
  folder structure and file names. This is the main user-facing scenario for the
  multi-file container below: paths in a manifest, per-file streams first (parallel,
  random access, per-file verification), optional solid mode; define safe path handling
  (no absolute paths/`..`/symlink escapes), empty directories, filters/excludes,
  overwrite/merge/`-f` rules, duplicate/case-only name collisions on Windows, and
  progress/stats per entry. Single-file raw `.lly`/`.lolz` behavior stays unchanged.
- **Split streams (volumes)**: `loly a --split=SIZE` writing
  `name.lly.001`, `.002`, … and `x`/`t` auto-reading contiguous parts; concatenated
  parts are still one valid v22c4b stream (original decoder can read the concatenation).
  No codec/format change; atomic per-part writes and clean gaps/errors.
- **Multi-file container**: a separate loly container format (distinct magic/signature,
  not a raw v22c4b stream; extension to be decided — `.lly`/`.loly`/`.lolz` names are
  reserved here for raw streams) with magic/version, manifest (normalized names, sizes,
  BLAKE3/SHA-256, method), safe extraction (path traversal/symlink/limits/overwrite
  rules). This is the natural basis for the **folder/directory support** above. Start
  with per-entry independent streams (parallel, random access, per-entry verification);
  optional `--solid` mode later for better ratio across similar files. Original lolz
  reads only the raw streams, not the container.
- **Streaming stdin/stdout** and pipes for the modern CLI.
- **Public library/API** beyond the C ABI: documented C/Pascal library package, examples;
  later optional codec plugins/integration (FreeArc-ex / zpaq-std / 7-Zip) if wanted.
- **Optional srep/OSREP dedup pipeline (design agreed with Wira, 2026-12-21; WP40 after
  the container)**: an opt-in pipeline/container layer (own magic and metadata, not a raw
  v22c4b stream) recording filter `none`/`osrep`/`srep`, method, parameters and version.
  Compression runs dedup -> lolz v22c4b; decompression runs lolz decode -> inverse dedup
  -> original; `t` verifies the full pipeline, `info`/`list` show the active filter,
  writes stay atomic/temp-clean/cancellable and deterministic with the same params/seed.
  Raw `.lly`/`.loly`/`.lolz` streams remain unchanged pure v22c4b (no filter inside).
  - **OSREP** (MIT, omega-srep): embed in-process via its Pascal/C units (`osrep_cli.pas`,
    `osrep_m6.pas`, `libosrep`/`osrep_run`; formats v6/v7, `-m6` default), no external
    binary, self-contained decode.
  - **SREP** ("All rights reserved", sources not redistributable): optional external
    driver (`srep64`/`srep.exe` next to loly or in `PATH`, configurable path) or
    `libsrep.so`/`srep.dll` (3.97+), require 3.94+ (3.93a can emit undecodable archives),
    clear error/fallback when absent; decoding needs the SREP driver/library too.
  - Start per-entry in the folder container; optional whole-tree solid mode later;
    benchmark ratio/speed against loly `ldmf`. Reading ytool `.ytp` containers is a
    separate scope (ytool container + precompressor codecs), not included here.

### Encoder optimizations (beyond 0.2.0)

- Class 0 (rep length-1) and class 11 (rolz) tokens; extra literal models; expose
  model-context knobs (`-bc/-bm/-bll/-blr/-blo`).
- Price-optimal token selection inside special-model (DXT/raw) chunks; finer detector
  segmentation and automatic width-hint estimation.
- ldmf: select copy-B/run descriptor commands where smaller; better grid finder tuning.
- More level tuning/benchmark-driven presets; ratio/speed improvements within v22c4b.

### Decoder / codec performance

- Multithreaded decoder (currently single-threaded) and SIMD/assembly hot-path
  acceleration; cache/memory tuning for very large dictionaries and thread counts.
- More fuzz/sanitizer campaigns (decoder + encoder) and long-run robustness testing.

### Windows / compatibility

- **CLS transfer mode on Windows**: Win32 worker executable implementing the CLS v0.10
  named-events/mappings protocol for `unarc.exe`/Inno Setup, optional 32-bit
  `cls-lolz.dll` exporting `ClsMain`; tested on Windows 7/10/x86 VMs. Currently the
  native compat layer detects and cleanly rejects this mode on Linux.
- Windows file-mode polish: ACL/owner preservation if needed, long-path handling,
  Windows VM test matrix, x86/x64 alias packaging.
- Broader FreeArc/unarc integration tests with real Windows tooling.

### Release engineering

- Reproducible/static builds for all targets; platform CI matrix (Linux/Windows, x64/x86);
  checksums and signature/attestation options; zips/tarballs with README/NEWS/LICENSE.
- Package-manager/homebrew/apt-style manifests if useful.

### Optional extensions (non-v22c4b-compatible by design)

If ever wanted, keep them in a **separate container/layer or future format version** so
raw v22c4b stream compatibility stays intact:
- integrity/authentication (checksums/signatures; v22c4b itself has no CRC),
- metadata container (file names, modes, timestamps) — overlaps with the multi-file
  container above,
- format extensions for newer models/features beyond v22c4b.

## Explicitly out of scope

- Reconstructing older lolz versions (`v21a7`, `v22b8o`, `v19j`, etc.): discarded; only
  v22c4b is targeted (streams from other versions are cleanly rejected).
- Reproducing original decoder crash/hang bugs; exact byte-identical encoder output
  (the encoder aims for valid, compatible, good-ratio streams and fixes/improvements are
  welcome).
