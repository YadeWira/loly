# loly

Open-source reverse-engineering reconstruction of **lolz** v22c4b, the closed-source
universal compressor by ProFrager (2016-2018), last published on 2018-12-30.

The original binaries are lost-in-time Windows executables and the author abandoned the
project. `loly` aims to keep lolz streams readable (and, later, writable) on current systems
with an independent implementation in **FreePascal + C**, using FreePascal as the
safety-critical layer and C for the speed-critical codec/assembly pieces.

License: MIT (see `LICENSE`). Reference binaries are **not** part of this repository.

Status: **0.1.0 (decoder milestone)**. The FreePascal CLI + C codec core can decompress
and test lolz v22c4b streams (`loly x`, `loly t`) and inspect their headers
(`loly info`/`list`). In the released 0.1.0, compression (`loly a`) is not implemented;
on `main`, `loly a` writes valid raw/store streams and the compressing encoder is in
development. See [NEWS](NEWS), the **[wiki](https://github.com/YadeWira/loly/wiki)**,
`docs/CLI.md`, `docs/PROJECT.md` and the reverse-engineering reports in `docs/re/`.

## Progress

| Part | Progress |
|---|---:|
| **Decoding (lolz v22c4b)** | **100 %** |
| Encoding (compression) | in progress |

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
framing, and **special-model detection in C** (DXT1/3/5, raw 8/16/24/32, o1 position
contexts with conservative per-chunk auto-selection). Verified: 71/71 encoder corpus
(8.51 MB -> 1.58 MB, **ratio 0.1854**), 20/20 quick cases decoded byte-exact by the
original oracle (ratio 0.7088), 112/112 decoder fixtures, 133 CLI checks; text category
-5.9 %, exe -2.4 % from the C optimal parser, zero regressions. A Python **ldmf encoder
prototype** (`tools/ref/lolz_refenc_ldmf.py`) is validated against both decoders (12/12
streams; no-match blobs byte-identical; 21 MiB repeat 1,054,104 B vs original 1,054,527 B).
Remaining: C port of `ldmf`, multithreading/`--threads`, legacy compatibility. Details:
[[Progress|wiki Progress]].

```sh
make                        # build/loly (FreePascal + C, no external libraries)
./build/loly x file.lolz    # decompress to file
./build/loly t file.lolz    # test / verify without writing
./build/loly info file.lolz # show the parsed 9-byte header and stream info
make check                  # CLI smoke tests
tests/run_diff.sh -- tests/decoders/loly.sh   # differential fixtures vs original oracle
```
