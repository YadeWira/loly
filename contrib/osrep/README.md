# Vendored OSREP 0.1.3 (embeddable `-m6` API)

This directory is a vendor copy of **OSREP 0.1.3**, MIT licensed, from the
`osrep-unit-0.1.3.tar.gz` asset of
<https://github.com/YadeWira/omega-srep/releases/tag/v0.1.3>
(Copyright (c) 2026 Yade E. Bravo). See `LICENSE` (MIT) and `VERSION`. The
units are the archive's `src/pascal/`, the objects its `obj/*-<target>.o`
files, kept flat here; `src/c/` and `obj/<target>/` are not copied.

To update: replace those files, then merge loly's additions below back in (a
three-way merge with the old release's unit archive as the base).

Included files:

- Pascal units: `osrep_m6.pas` (embeddable memory-to-memory `.osr` v7 / `-m6`
  API used by loly), `osrep_format.pas`, `osrep_encoder.pas`,
  `osrep_decoder.pas`, `osrep_crc.pas`, `osrep_vhash.pas`, `osrep_aes.pas`,
  and the upstream CLI/auxiliary units (`osrep_cli.pas`, `osrep_dedup.pas`,
  `osrep_tempfile.pas`).
- Freestanding native helper objects for linux-x86_64, linux-x86,
  linux-arm64, win64 and win32: `osrep_lr-*.o`, `osrep_match-*.o`,
  `osrep_cdc-*.o`, `osrep_vhash_nh-*.o`, `osrep_crc_native-*.o` (selected at
  compile time by the units' `{$L}` directives; no libc calls).

loly links `osrep_m6.pas` from `src/fpc/loly_filter.pas` with
`-Fucontrib/osrep`; with `-dOSREP_NO_NATIVE` the same Pascal units are pure
Pascal and need no object. No SREP source or binary is part of this vendor
copy. See `docs/SREP.md` for the loly filter design and CLI syntax.

Local loly additions (MIT-compatible, kept small, no effect on archives):

- `osrep_format.pas`: per-thread progress/cancel hooks (`OsrepSetHooks`/
  `OsrepClearHooks`/`OsrepReportProgress`/`OsrepCheckCancel`,
  `OsrepErrorCancelled = 7`; nil by default); `osrep_encoder.pas` and
  `osrep_decoder.pas` call them at safe points (256 KiB finder pieces, block
  boundaries, decode chunks), always on the calling thread; `osrep_m6.pas`
  maps code 7 to `OSREP_M6_E_CANCELLED`.
- `osrep_decoder.pas`: `TArchiveReader.ReadBack` (off by default). With it,
  `DecodeToStream`'s output must be readable and seekable, and `MemLimit` is
  the most earlier output kept in RAM for match sources instead of a refusal:
  v7 keeps no pages when it would need more, the v6 streaming path trims its
  window, and both read those sources back from the output.
- Windows XP: `osrep_tempfile.pas` (linked by the decoder) and `osrep_cli.pas`
  call `SysUtils.GetTickCount64`; `unit Windows`'s is a Vista+ import.

Threads: `TOsrepM6Params.Threads` needs `cthreads` first in the main program's
uses clause on Unix (`loly.lpr` has it); see `docs/SREP.md` for how loly's
`--threads` maps to it.
