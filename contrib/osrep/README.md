# Vendored OSREP 1.3.1 (embeddable API)

This directory is a vendor copy of **OSREP 1.3.1**, MIT licensed, from the
`osrep-unit-1.3.1.tar.gz` asset of
<https://github.com/YadeWira/omega-srep/releases/tag/osrep-v1.3.1>
(Copyright (c) 2026 Yade E. Bravo). See `LICENSE` (MIT) and `VERSION`. The
units are the archive's `src/pascal/`, the objects its `obj/*-<target>.o`
files, kept flat here; `src/c/` and `obj/<target>/` are not copied.

**No file is modified.** To update, replace the files.

Included files:

- Pascal units: `osrep_m6.pas` (`.osr` v7 / `-m6`, and `-m7`) and
  `osrep_v6.pas` (`-m0` to `-m5`), the two APIs loly uses, with
  `osrep_format.pas`, `osrep_encoder.pas`, `osrep_decoder.pas`,
  `osrep_near.pas`, `osrep_dedup.pas`, `osrep_tempfile.pas`, `osrep_crc.pas`,
  `osrep_vhash.pas`, `osrep_aes.pas`, and the upstream command line unit
  `osrep_cli.pas` (not linked by loly).
- Freestanding native helper objects for linux-x86_64, linux-x86,
  linux-arm64, win64 and win32: `osrep_lr-*.o`, `osrep_match-*.o`,
  `osrep_cdc-*.o`, `osrep_vhash_nh-*.o`, `osrep_crc_native-*.o` (selected at
  compile time by the units' `{$L}` directives; no libc calls).

loly links the units from `src/fpc/loly_filter.pas` with `-Fucontrib/osrep`;
with `-dOSREP_NO_NATIVE` the same units are pure Pascal and need no object. No
SREP source or binary is part of this vendor copy. See `docs/SREP.md` for the
loly filter design and CLI syntax.

Threads: the `Threads` parameter needs `cthreads` first in the main program's
uses clause on Unix (`loly.lpr` has it); see `docs/SREP.md` for how loly's
`--threads` maps to it.
