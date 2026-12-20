# loly

Open-source reverse-engineering reconstruction of **lolz** v22c4b, the closed-source
universal compressor by ProFrager (2016-2018), last published on 2018-12-30.

The original binaries are lost-in-time Windows executables and the author abandoned the
project. `loly` aims to keep lolz streams readable (and, later, writable) on current systems
with an independent implementation in **FreePascal + C**, using FreePascal as the
safety-critical layer and C for the speed-critical codec/assembly pieces.

License: MIT (see `LICENSE`). Reference binaries are **not** part of this repository.

Status: **bootstrap / reverse engineering**. See `docs/PROJECT.md` for context, artifacts,
work packages and agent coordination rules.
