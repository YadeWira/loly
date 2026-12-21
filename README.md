# loly

Open-source reverse-engineering reconstruction of **lolz** v22c4b, the closed-source
universal compressor by ProFrager (2016-2018), last published on 2018-12-30.

The original binaries are lost-in-time Windows executables and the creator apparently
abandoned the project (not confirmed with certainty). `loly` keeps lolz streams readable
**and writable** on current systems with an
independent implementation in **FreePascal + C**, using FreePascal as the safety-critical
layer and C for the speed-critical codec pieces.

License: MIT (see `LICENSE`). Reference binaries are **not** part of this repository.

Status: **0.2.0 (decoder + encoder milestone)**. The FreePascal CLI + C codec core can
decompress, test and **compress** lolz v22c4b streams (`loly x`, `t`, `a`, `info`/`list`)
and includes the native legacy compatibility layer (`loly compat`, argv0 aliases,
`CLS.ini`/`arc.ini`). Linux x86_64 and Windows x64 builds are available from the same
sources (see `docs/PLATFORMS.md`; x86 decoder binaries come later). See [NEWS](NEWS), the
**[wiki](https://github.com/YadeWira/loly/wiki)**, `docs/CLI.md`, `docs/PROJECT.md`,
`docs/BENCHMARKS.md`, `docs/PLATFORMS.md` and the reverse-engineering reports in `docs/re/`.

## Progress

| Part | Progress |
|---|---:|
| **Decoding (lolz v22c4b)** | **100 %** |
| Encoding (lolz v22c4b core) | **100 %** (0.2.0) |
| Cross-platform builds | Linux x86_64, Windows x64 (`make windows-x64`); x86 decoder later |

Decoding breakdown (all 100 %): settings header + `mtt0`/`mtt1` framing · adaptive rANS
entropy layer · LZ core (literals, 16 match classes, `cm=0`/`cm=1`) · detection/special
models (DXT1/3/5, raw 8/16/24/32, o1/position contexts) · `ldmf` · decode/inspect CLI.
Verified byte-exact against the original decoder: 112/112 core fixtures, 17/17 large
fixtures, 100/100 differential fuzz cases, 20/20 DXT probes, and 2,589 malformed mutations
with 0 violations (ASan/UBSan clean). Known non-reproduced original defects (`-lm1..4`,
`-rt1`) are rejected cleanly; `-dt0` streams decode exact though the original crashes.

Encoding status: `loly a` now compresses on `main` with a real C codec core: type-0 chunks,
literals + LZ (greedy/lazy/optimal DP with exact price model, `auto` selection, presets
`--level 1..5`, `--parser-paths/--oh/--os/--fba/--fbb`), `cm=0`/`cm=1`, rANS chunk-header
encoding, raw `0x3F` fallback with model rollback, multi-block/multi-chunk, `mtt0`/`mtt1`
framing, **special-model detection in C** (DXT1/3/5, raw 8/16/24/32, o1 position contexts
with conservative per-chunk auto-selection), a **C ldmf encoder** (blobs plus active
long-distance spans; `--ldmf=on/off/min-len/memory/parser`; `mtt1` forces it off) and
**true multithreading** (`--threads=N`: `mtt0` per-thread streams with round-major records
and independent model/ring/ldmf/H state, `mtt1` parallel independent blocks; auto =
min(CPUs,16,len/2MiB); deterministic). Verified: 71/71 encoder corpus (8.51 MB -> 1.58 MB,
**ratio 0.1855** with ldmf on; 0.1854 off), 20/20 quick cases decoded byte-exact by the
original oracle (ratio 0.7090; `--threads 4` quick 0.7183), 112/112 decoder fixtures,
133 CLI checks. On a 21 MiB repeat: 1.064 MB at L3 vs 1.054 MB oracle (L1 detect-off
1.054.104 B, 423 B below oracle). The 35-case benchmark suite (`tools/bench/`,
[docs/BENCHMARKS.md](docs/BENCHMARKS.md)) measures L3/L5 ratios 24.69/24.14 % and documents
ratio/speed vs the original. The **native FPC legacy compatibility layer**
(`src/fpc/loly_compat.pas`: `loly compat pack/unpack`, argv0 aliases for
`lolz_x64.exe`/`cls-lolz_x64.exe`, `CLS.ini`/`arc.ini`, direct ABI calls) passes
`tests/cli/compat_smoke.sh` 277/277 checks; Python prototype + CLS protocol mock remain as
reference. Remaining after 0.2.0: Windows CLS transfer worker/DLL, minor encoder tuning
gaps (older lolz versions are out of scope: only v22c4b is targeted). Future ideas are
listed in [docs/ROADMAP.md](docs/ROADMAP.md). Details: [[Progress|wiki Progress]].

```sh
make                        # build/loly (FreePascal + C, no external libraries)
make windows-x64            # build/windows-x64/loly.exe (FPC -Twin64 + mingw-w64 gcc)
./build/loly x file.lolz    # decompress to file
./build/loly t file.lolz    # test / verify without writing
./build/loly info file.lolz # show the parsed 9-byte header and stream info
make check                  # CLI smoke tests
tests/run_diff.sh -- tests/decoders/loly.sh   # differential fixtures vs original oracle
```

Windows x64 build requirements, OS-layer details and Wine verification results are in
`docs/PLATFORMS.md`.
