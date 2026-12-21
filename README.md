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
literals + greedy hash-chain LZ (classes 1, 2, 3, 4..10, 12..15), `cm=0`/`cm=1`, rANS
chunk-header encoding, raw `0x3F` fallback with model rollback, multi-block/multi-chunk and
`mtt0`/`mtt1` framing. Verified: 71/71 encoder corpus (8.51 MB -> 1.83 MB, **ratio 0.2152**),
20/20 quick cases decoded byte-exact by the original oracle, 133 CLI checks, 112/112
decoder fixtures. The Python special-model encoder prototype
(`tools/ref/lolz_refenc_models.py`) adds detection types 1..7 and 12..15 (DXT1/3/5, raw
8/16/24/32, o1) with 109/109 refdec and 33/33 original-oracle streams, matching or beating
the original on synthetic raw/DXT data. In progress: C port of the special models and
automatic detection, optimal parser/prices, `ldmf` encoding and multithreading. Details:
[[Progress|wiki Progress]].

```sh
make                        # build/loly (FreePascal + C, no external libraries)
./build/loly x file.lolz    # decompress to file
./build/loly t file.lolz    # test / verify without writing
./build/loly info file.lolz # show the parsed 9-byte header and stream info
make check                  # CLI smoke tests
tests/run_diff.sh -- tests/decoders/loly.sh   # differential fixtures vs original oracle
```
