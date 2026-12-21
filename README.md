# loly

Open-source reverse-engineering reconstruction of **lolz** v22c4b, the closed-source
universal compressor by ProFrager (2016-2018), last published on 2018-12-30.

The original binaries are lost-in-time Windows executables and the creator apparently
abandoned the project (not confirmed with certainty). `loly` keeps lolz streams readable
**and writable** on current systems with an
independent implementation in **FreePascal + C**, using FreePascal as the safety-critical
layer and C for the speed-critical codec pieces.

License: MIT (see `LICENSE`). Reference binaries and SREP are **not** part of this
repository. Embedded OSREP is MIT (`contrib/osrep/LICENSE`).

Status: **0.3.0 (folders, filters, progress and codec tuning)**. The FreePascal CLI + C
codec core decompresses, tests and compresses lolz v22c4b streams (`loly x`, `t`, `a`,
`info`/`list`) and includes the native legacy compatibility layer (`loly compat`, argv0
aliases, `CLS.ini`/`arc.ini`). New in 0.3.0: live progress bars/details
(`--progress=auto|always|never`, `--no-progress`), folder/multi-file containers
(`.llyc`), optional dedup filters inside containers (embedded MIT OSREP 0.0.23 via
`--osrep[=PARAMS]`, optional external SREP via `--srep[=PARAMS]`/`--srep-path`), better
encoder ratio and faster decoder hot paths. Raw `.lly`/`.loly`/`.lolz` streams remain
unchanged pure v22c4b.

Linux and Windows binaries follow the lolz philosophy: an x64 main binary with encode +
decode, plus x86 and x64 decoder-only binaries (all built from the same sources; see
`docs/PLATFORMS.md` and the GitHub release). loly writes newly compressed files with the
default **`.lly`** extension (`.loly` is accepted as an alias); original **`.lolz`**
streams remain accepted for extraction, testing and inspection. Dedup filters live only
in `.llyc` containers; raw streams are never filtered. The raw stream is still v22c4b
and is checked against the original decoder as best-effort; that compatibility is not
promised forever, while reading original `.lolz` streams is permanent. See [NEWS](NEWS),
the **[wiki](https://github.com/YadeWira/loly/wiki)**, `docs/CLI.md`,
`docs/CONTAINER.md`, `docs/SREP.md`, `docs/PROJECT.md`, `docs/BENCHMARKS.md`,
`docs/PLATFORMS.md` and the reverse-engineering reports in `docs/re/`.

## Progress

| Part | Progress |
|---|---:|
| **Decoding (lolz v22c4b)** | **100 %** (single-threaded; hot paths optimized in 0.3.0) |
| Encoding (lolz v22c4b core) | **100 %** (0.3.0 ratio/ldmf improvements) |
| Cross-platform builds | **100 %**: Linux/Windows x64 full (decode+encode); Linux/Windows x86 + x64 decoder-only |
| CLI extras (0.3.0) | live progress, `.llyc` folders/containers, OSREP embedded + optional SREP driver |

Decoding breakdown (all 100 %): settings header + `mtt0`/`mtt1` framing · adaptive rANS
entropy layer · LZ core (literals, 16 match classes, `cm=0`/`cm=1`) · detection/special
models (DXT1/3/5, raw 8/16/24/32, o1/position contexts) · `ldmf` · decode/inspect CLI.
Verified byte-exact against the original decoder: 112/112 core fixtures, 17/17 large
fixtures, 100/100 differential fuzz cases, 20/20 DXT probes, and 2,589 malformed mutations
with 0 violations (ASan/UBSan clean). Known non-reproduced original defects (`-lm1..4`,
`-rt1`) are rejected cleanly; `-dt0` streams decode exact though the original crashes.
0.3.0 decoder optimizations (rANS/LZ/ring/output hot paths, guarded SSE2 + scalar
fallback) keep output byte-identical with ~2.3x–4.4x faster large-stream decode in the
reported host measurements; decode is still single-threaded.

Encoding status: `loly a` compresses with a real C codec core: type-0 chunks, literals +
LZ (greedy/lazy/optimal DP with exact price model, `auto` selection, `--level 1..5`
presets, `--parser-paths/--oh/--os/--fba/--fbb`), `cm=0`/`cm=1`, rANS chunk-header
encoding, raw `0x3F` fallback with model rollback, multi-block/multi-chunk, `mtt0`/`mtt1`
framing, **special-model detection in C** (DXT1/3/5, raw 8/16/24/32, o1 position contexts
with conservative per-chunk auto-selection), a **C ldmf encoder** (blobs plus active
long-distance spans; `--ldmf=on/off/min-len/memory/parser`; `mtt1` forces it off) and
**true multithreading** (`--threads=N`: `mtt0` per-thread streams with round-major records
and independent model/ring/ldmf/H state, `mtt1` parallel independent blocks; auto =
min(CPUs,16,len/2MiB); deterministic). 0.3.0 adds an AUTO-parser model-context candidate
(kept only when strictly smaller), ldmf bit/blob omission without long spans, copy-B/run
descriptor selection and a content-defined/backward-extension ldmf finder. Verified:
71/71 full corpus (ratio **0.18524**, down from 0.18547; 0.1854 ldmf off),
20/20 quick cases with the original oracle (ratio **0.70851**, down from 0.70898),
167/167 encoder fuzz, 245/245 benchmark streams, 49/49 original-decoder acceptance.
The **native FPC legacy compatibility layer** passes `tests/cli/compat_smoke.sh`
277/277 checks; Python prototype + CLS protocol mock remain as reference. Decoder-only
builds refresh OSREP/container decoding without an encoder. CLI smoke is 206 checks,
container smoke 279, srep smoke 285 (326 with local SREP 3.93a), selftest 67.
Remaining work is tracked in [docs/ROADMAP.md](docs/ROADMAP.md) (solid container mode,
timestamps/modes/symlinks, split volumes, streaming/API, multithreaded decode/SIMD,
Windows CLS transfer worker, libsrep/SREP library, OSREP v6/CLI modes, older lolz
versions are out of scope: only v22c4b is targeted). Details:
[[Progress|wiki Progress]].

```sh
make                        # build/loly (FreePascal + C; vendored MIT OSREP, no external libs)
make windows-x64            # build/windows-x64/loly.exe (FPC -Twin64 + mingw-w64 gcc)
make linux-x86 windows-x86 linux-x64-decoder windows-x64-decoder  # decoder-only
./build/loly a file         # compress -> file.lly
./build/loly x file.lly     # decompress; also strips .loly and .lolz
./build/loly a folder       # folder tree -> folder.llyc container
./build/loly a --osrep data.bin   # single-entry .llyc with embedded OSREP filter
./build/loly a --srep --srep-path=/path/to/srep64 folder
./build/loly --progress=always a file  # live progress on stderr
./build/loly t file.lolz    # test / verify original stream, write nothing
./build/loly info file.lolz # show the parsed 9-byte header and stream info
make check                  # CLI + container + srep smoke tests
tests/run_diff.sh -- tests/decoders/loly.sh   # differential fixtures vs original oracle
tools/release/make_release.sh                 # stage release binaries/archives in dist/
```

Prebuilt binaries for v0.3.0 are attached to the GitHub release:
`loly-0.3.0-linux-x86_64`, `loly-0.3.0-windows-x86_64.exe`,
`loly-0.3.0-linux-x86_64-decoder`, `loly-0.3.0-windows-x86_64-decoder.exe`,
`loly-0.3.0-linux-x86-decoder`, `loly-0.3.0-windows-x86-decoder.exe`,
plus `loly-0.3.0-linux.tar.gz`, `loly-0.3.0-windows.zip` and `SHA256SUMS`.
The archives include `README.md`, `NEWS`, `LICENSE`, `docs/CLI.md`,
`docs/CONTAINER.md`, `docs/SREP.md` and `docs/PLATFORMS.md`.
Windows x64 build requirements, OS-layer details and Wine verification results are in
`docs/PLATFORMS.md`.
