# Vendored OSREP 0.0.23 (embeddable `-m6` API)

This directory is a read-only vendor copy of **OSREP 0.0.23**, MIT licensed,
from `/home/forum/git/ytool/contrib/osrep` (upstream project
`/home/forum/git/omega-srep`, Copyright (c) 2026 Yade E. Bravo). See
`LICENSE` (MIT) and `VERSION`.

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

Local loly additions (post-0.3.0, MIT-compatible, kept small): `osrep_format.pas`
adds per-thread progress/cancel hook API (`OsrepSetHooks`/`OsrepClearHooks`/
`OsrepReportProgress`/`OsrepCheckCancel`, `OsrepErrorCancelled = 7`; nil hooks
by default, no effect on archives); `osrep_encoder.pas`/`osrep_decoder.pas`
call the hooks at safe points (256 KiB finder pieces, block boundaries, decode
chunks) for the CLI progress/cancellation; `osrep_m6.pas` maps code 7 to
`OSREP_M6_E_CANCELLED` ("cancelled"). Upstream behavior and stream bytes are
unchanged with hooks disabled.
