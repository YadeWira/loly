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
(`loly info`/`list`); compression (`loly a`) and `loly bench` are not implemented yet.
See [NEWS](NEWS), `docs/CLI.md`, `docs/PROJECT.md` and the reverse-engineering reports in
`docs/re/`.

```sh
make                        # build/loly (FreePascal + C, no external libraries)
./build/loly x file.lolz    # decompress to file
./build/loly t file.lolz    # test / verify without writing
./build/loly info file.lolz # show the parsed 9-byte header and stream info
make check                  # CLI smoke tests
tests/run_diff.sh -- tests/decoders/loly.sh   # differential fixtures vs original oracle
```
