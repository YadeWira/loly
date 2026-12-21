# loly

**Open-source reconstruction of lolz v22c4b**, the closed-source universal compressor by
ProFrager (Krinkels.org, 2016–2018; last public build 2018-12-30), written in
**FreePascal + C** under the MIT license.

The original Windows binaries still exist, but their author apparently abandoned the
project (not confirmed with certainty). `loly` keeps lolz streams **readable and
writable** on current systems with an independent implementation, and adds a modern CLI,
a safe legacy-compatibility layer, folders/containers and other tools.

📖 **[Documentation is in the wiki](https://github.com/YadeWira/loly/wiki)** — status,
format notes, benchmarks, compatibility and roadmap.

> **Status: 0.3.0 — work in progress, not finished or guaranteed stable.**
> Raw `.lly`/`.loly`/`.lolz` v22c4b streams stay unchanged; loly writes `.lly` by default
> (`.loly` alias) and still reads original `.lolz` streams. Use at your own risk;
> keep backups and test on copies.

## Download

Prebuilt binaries are on the [Releases](https://github.com/YadeWira/loly/releases/tag/v0.3.0)
page (same sources for all targets):

| Platform | Full (encode + decode) | Decoder only (decode + inspect) |
|---|---|---|
| Linux x86_64 | `loly-0.3.0-linux-x86_64` | `loly-0.3.0-linux-x86_64-decoder` |
| Windows x86_64 | `loly-0.3.0-windows-x86_64.exe` | `loly-0.3.0-windows-x86_64-decoder.exe` |
| Linux x86 (32-bit) | — | `loly-0.3.0-linux-x86-decoder` |
| Windows x86 (32-bit) | — | `loly-0.3.0-windows-x86-decoder.exe` |

Also on the release: `loly-0.3.0-linux.tar.gz`, `loly-0.3.0-windows.zip` (binaries + docs +
OSREP license) and `SHA256SUMS`. Decoder-only builds also extract `.llyc` containers,
including embedded OSREP; they cleanly refuse encoding. On Linux, `chmod +x` the binary
if needed.

## Use

```sh
loly a data.bin                    # raw v22c4b stream -> data.bin.lly
loly x data.bin.lly                # decompress; also strips .loly/.lolz
loly t archive.lolz                # verify without writing
loly info archive.lolz             # stream header/parameters
loly a folder                      # folder tree -> folder.llyc container
loly x -o restored folder.llyc     # extract (verified paths/sizes/SHA-256)
loly list folder.llyc              # container entries + filter metadata
loly a --osrep data.bin            # single-entry .llyc with embedded OSREP 0.0.23
loly a --srep='-m3 -l64' --srep-path=./srep64 folder
loly a --progress=always -o out.lly dir
```

- **Folders / `.llyc` containers (0.3.0):** relative UTF-8 paths, empty directories,
  per-entry independent v22c4b streams, manifest sizes/SHA-256/manifest hash, safe-path
  validation, symlink/special-file skip warnings, atomic staging extraction, merge/`-f`,
  dry-run, JSON/stats/max-output/threads. See [`docs/CONTAINER.md`](docs/CONTAINER.md).
- **Dedup filters inside containers only:** embedded MIT **OSREP 0.0.23** (`--osrep[=PARAMS]`,
  v7/`-m6`, in-process, full and decoder-only builds) and optional external **SREP**
  (`--srep[=PARAMS]`, `--srep-path`; driver not bundled, 3.94+ recommended). Raw streams
  never contain filters. See [`docs/SREP.md`](docs/SREP.md).
- **Live progress (0.3.0, extended on main):** `--progress=auto|always|never` /
  `--no-progress`; TTY ASCII bar or plain periodic lines on redirected stderr (`a`, `x`,
  `t`, `bench`), never mixed into `--json` stdout. Filtered containers add
  `filter osrep read+hash`, OSREP `pass 1/3..3/3`, `unfilter osrep` and `unfilter osrep
  sha256` stages (codec stages are tagged `[osrep]`/`[srep]` by default); Ctrl+C is
  polled during read/hash and at OSREP safe points and exits 128+sig promptly with clean
  temp removal.
- **Legacy compatibility:** `loly compat pack|unpack ...` and `argv[0]` aliases
  (`lolz_x64.exe`, `cls-lolz_x64.exe`, `cls-lolz_x86.exe`) accept the original option
  grammar, `CLS.ini` and `arc.ini`/FreeArc command forms. See [`docs/compat.md`](docs/compat.md).
- **Formats and safety:** content-based detection (extension only affects default output
  naming, except writing raw `.lly` vs container `.llyc`); no overwrite without `-f`;
  atomic writes; `--max-output`; clean errors on malformed input; original decoder
  crash/hang bugs are deliberately not reproduced.

Full CLI reference and examples: [`docs/CLI.md`](docs/CLI.md).

## Build

```sh
make                               # Linux x64 full -> build/loly
make debug                         # debug build with FPC range/overflow/stack checks
make check                         # CLI + container + srep smoke suites
make windows-x64                   # Windows x64 full -> build/windows-x64/loly.exe
make linux-x86 windows-x86 linux-x64-decoder windows-x64-decoder  # decoder-only
tools/release/make_release.sh      # stage six binaries, archives, SHA256SUMS in dist/
tests/run_diff.sh -- tests/decoders/loly.sh   # 112 decoder fixtures vs oracle outputs
```

Requirements: FPC 3.2.2, GCC (C99), GNU make; no external dynamic libraries — OSREP
0.0.23 (MIT) is vendored under `contrib/osrep/`. Windows x64 cross builds need FPC Win64
units + mingw-w64; x86 decoder-only builds need the local i386 toolchain helper
(`tools/toolchain/setup_i386.sh`). Details: [`docs/PLATFORMS.md`](docs/PLATFORMS.md).

## Status and verification

| Part | State |
|---|---|
| Decoder (lolz v22c4b) | **100 %** — 112/112 core fixtures, 17/17 large, 100/100 differential fuzz, 20/20 DXT probes, 2,589 mutations 0 violations; ASan/UBSan clean |
| Encoder (lolz v22c4b) | **Valid streams**, not byte-identical to lolz; greedy/lazy/optimal parsing, levels 1–5, detection/DXT/raw/o1 models, ldmf, `mtt0`/`mtt1` multithreading; 0.3.0 corpus ratio **0.18524** (quick oracle 0.70851), 0 regressions |
| Decoder speed (0.3.0) | Hot paths rANS/LZ/ring/output, guarded SSE2 + scalar fallback; byte-identical, ~2.3×–4.4× faster large-stream decode in host measurements |
| Folders / container / filters | `.llyc` v2 (v1 readable), folder support, embedded OSREP + external SREP; **206** CLI + **279** container + **296** srep checks (337 with local SREP 3.93a), selftest 67 |
| Compatibility / platforms | Native compat **277/277**; six targets build; Windows verified under Wine 10 (selftests 67/67, container/OSREP roundtrips); CI green |

Known 0.3.0 limits: containers are per-entry (no solid mode/timestamps/modes/symlinks/split
volumes yet); OSREP exposes only `-m6`/v7; SREP is external-executable only (no
`libsrep.so`/`.dll`, no real Windows SREP runtime test yet; external SREP has no internal
progress; decoder is still single-threaded; older lolz versions (`v21a7`, `v22b8o`, …)
are out of scope.

## Documentation

| Document | Contents |
|---|---|
| [Wiki](https://github.com/YadeWira/loly/wiki) | Progress, format, using loly, container/filters, testing, benchmarks, compatibility, roadmap |
| [`docs/CLI.md`](docs/CLI.md) | Modern CLI specification: commands, switches, outputs, JSON, exit codes |
| [`docs/CONTAINER.md`](docs/CONTAINER.md) | `.llyc` v1/v2 format, safety rules, limits |
| [`docs/SREP.md`](docs/SREP.md) | OSREP embedded / SREP external dedup pipeline |
| [`docs/PLATFORMS.md`](docs/PLATFORMS.md) | Build targets, toolchains, Wine verification, limits |
| [`docs/compat.md`](docs/compat.md) | Legacy CLI, `CLS.ini`/FreeArc mapping, CLS protocol status |
| [`docs/BENCHMARKS.md`](docs/BENCHMARKS.md) | Benchmark methodology and v0.2.0 tables |
| [`docs/ROADMAP.md`](docs/ROADMAP.md) | Future work after 0.3.0 |
| [`docs/re/`](docs/re/) | Reverse-engineering reports and format notes |
| [`NEWS`](NEWS) | Release history |

## License and third party

- `loly` code and docs: **MIT** — see [`LICENSE`](LICENSE).
- Embedded OSREP 0.0.23: **MIT**, vendored in [`contrib/osrep/`](contrib/osrep/) with its
  own `LICENSE`, `VERSION` and attribution.
- Original lolz binaries and SREP are the property of their authors and are **not**
  redistributed. Reference binaries are used only as an oracle during development.
