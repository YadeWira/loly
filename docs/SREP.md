# Optional dedup filters: embedded OSREP and external SREP (WP40)

Status: implementation in the `.llyc` container layer (container version 2,
added in 0.3.0; 0.4.0 adds OSREP v6 modes/params, progress/cancel hooks, the
SREP shared-library driver and filter progress/cancellation). Raw `.lly`, `.loly` and `.lolz` streams stay unchanged pure
lolz v22c4b; filters run only inside a `.llyc` container pipeline:

```
create (a):  original bytes -> forward filter -> loly v22c4b stream -> .llyc payload
extract (x): .llyc payload -> loly decode -> inverse filter -> size/SHA-256 check -> publish
test (t):    same as extract, to a discarding sink, no output (OSREP may use a temporary)
```

The container records one filter per container and per regular-file entry:
`none` (default), `osrep` or `srep`, plus canonical parameter and version
strings. Original file size and SHA-256 are stored in the manifest and always
refer to the bytes *after* the inverse filter (the real file). `list`, `info`
and all container JSON outputs show the filter metadata; `x`/`t` detect
containers by content magic and use the stored metadata. Old version 1
containers (implicit `none`) keep working; see [CONTAINER.md](CONTAINER.md)
for the binary format and bounds rules.

## CLI syntax

Filters apply only to `a` (creation), and only when explicitly selected; with
neither option the filter is `none`:

```
loly a [options] FILE|DIR...          # filter none (default)
loly a --osrep [options] FILE|DIR...  # embedded OSREP with defaults
loly a --osrep=PARAMS ...
loly a --osrep:PARAMS ...
loly a --srep [options] FILE|DIR...   # external SREP driver, default -m3
loly a --srep=PARAMS ...
loly a --srep:PARAMS ...
loly a --osrep=mode=m3 PARAMS ...     # embedded OSREP v6 (-m0..-m5/-mx)
loly a --srep-path=PATH ...           # optional SREP executable or shared library
loly x/t --srep-path=PATH CONTAINER...  # decode SREP-filtered container
```

- `--osrep` and `--srep` are mutually exclusive: selecting both (in any
  order) is a usage error, exit 2.
- Both the `=` and `:` value separators are accepted for `--osrep`/`--srep`
  parameters; the value is one argument (quote it if it contains spaces).
- Filter options on `x`, `t`, `info`, `list`, `bench` are usage errors
  (exit 2); `--srep-path` is accepted for `a`, `x` and `t` only. An empty
  value is a usage error.
- A filtered regular-file input becomes a **single-entry `.llyc` container**
  (`FILE.llyc`, entry name = input basename); an unfiltered regular file
  remains a raw `FILE.lly` v22c4b stream. A directory becomes `DIR.llyc` with
  every regular file entry filtered. Multiple inputs work as in WP37: each
  directory and each filtered regular file produces a container, each
  unfiltered regular file a raw `.lly`; with multiple inputs `-o` names a
  directory (or `--output-dir=DIR`).
- `-n/--dry-run`, `--json`, `--stats`, `-q`, `-f`, `--no-verify`,
  `--no-sync`, `--clean-temps`, `--output`/`--output-dir`, `--max-output`
  (on `x`/`t`), `--threads` and encoder options work with filtered
  containers. `--max-output` limits original bytes, not the intermediate
  filter output. Progress covers the filter pipeline too: `filter osrep
  read+hash NAME` while reading/hashing, `filter osrep NAME #k pass p/3` with
  per-pass byte/percentage/elapsed/rate/ETA for the three OSREP m6 passes
  (`pass p/1` for the single-pass v6 modes), and `unfilter osrep NAME #k`
  plus `unfilter osrep sha256` during `x`/`t`. Codec stages of a filtered
  container are tagged `[osrep]` (or `[srep]`) in every progress line/bar by
  default. The external SREP executable exposes no internal progress; a
  static `filter srep`/`unfilter srep` stage line is shown while it runs and
  refreshed (elapsed/status) about twice per second while waiting; an
  in-process SREP library call shows the static line until it returns.
- Usage examples:

```sh
loly a --osrep big.bin                 # -> big.bin.llyc (OSREP m6 defaults)
loly a --osrep=mode=m3,minlen=8,block=64K,digest=on dir -o dir.llyc
loly a --osrep=mode=m1,dup=on data.bin # v6 dedup method, DUPR meta
loly a --srep --srep-path=/opt/srep/bin/srep64 dir
loly a --srep --srep-path=/opt/srep/libsrep.so data.bin -o data.llyc
loly a --srep="-m3 -l64 -c64" --srep-path=./srep data.bin -o data.llyc
loly t --srep-path=./srep data.llyc
loly x --srep-path=./srep -o out data.llyc
loly list data.llyc      # header and entries show [srep] / filter metadata
loly info --json data.llyc
```

There is no automatic fallback from an explicit filter to `none`: if the
selected filter cannot run (e.g. SREP driver missing/failing), the file is
reported as an error (exit 1) and no output is created.

## Embedded OSREP (MIT)

- Vendor source: **OSREP 0.1.3**, MIT license (`contrib/osrep/LICENSE`,
  `contrib/osrep/VERSION`). The units and freestanding C objects are copied
  from the `osrep-unit-0.1.3.tar.gz` asset of the upstream release
  (`YadeWira/omega-srep`, tag `v0.1.3`), with small loly additions; see
  `contrib/osrep/README.md` for the file list and attribution. No SREP code
  is included.
- API used:
  - mode `m6`: `OsrepM6Encode` / `OsrepM6OrigSize` / `OsrepM6Decode` from
    `osrep_m6.pas` (memory-to-memory `.osr` **v7**, method `-m6`);
  - modes `m0..m5`: `EncodeToStream` from `osrep_encoder.pas`, `TArchiveReader`
    from `osrep_decoder.pas` and `BuildDedup` from `osrep_dedup.pas` over
    in-memory `TStream`/`TBytes` (`.osr` **v6**), with the same vendored
    units/objects. No external binary, no global state, no temp files.
  Native helper objects are linked by the FPC units (`osrep_lr`,
  `osrep_match`, `osrep_vhash_nh`, `osrep_crc_native`, `osrep_cdc` for Linux
  x86_64/x86/arm64 and Windows x64/x86 in the vendored package; the units
  pick the target object at compile time). The Makefile adds
  `-Fucontrib/osrep` for full, decoder-only, Linux and Windows targets.
- Mode selection: `mode=m6` is the default (v7 / `-m6`). Old containers
  without a `mode=` key also mean `m6`. The v6 methods are `mode=m0`..`m5`
  (suffix spellings `m0f`..`m5o` and alias `mx` = `m5` are accepted and
  canonicalized to `m0`..`m5`):

  | mode | format | meaning |
  |---|---|---|
  | `m6` | v7 | default long-range method (whole-input match table) |
  | `m0` | v6 | stored v6 stream (no LZ, no dedup); with `dup=on`, dedup+store |
  | `m1` | v6 | fixed-window content-defined dedup (8 KiB average) + store |
  | `m2` | v6 | order-1 content-defined dedup (~64 KiB average) + store |
  | `m3` | v6 | greedy hash-chain match finder |
  | `m4` | v6 | m3 + one-byte lazy matching |
  | `m5` (`mx`) | v6 | m4 + deeper chain (twice `chain`, capped at 256) |

- Parameters (`--osrep=PARAMS`, comma-separated `key=value`):
  - m6 (defaults match OSREP `-m6`: `-l512 --align=16`, blocks 8 MiB, no
    digest; canonical form unchanged from 0.3.0):

    | parameter | default | range | meaning |
    |---|---|---|---|
    | `minlen` (alias `l`) | 512 | 32..65536 | shortest match |
    | `align` (alias `a`) | 16 | 1..4096 | match lengths are multiples of this |
    | `block` (aliases `blocksize`, `b`) | 8M | 64K..256M | literal block size |
    | `digest` (alias `hash`) | `off` | `on`/`off` (`1`/`0`, true/false) | VHASH-128 per block (CRC-32C is always present) |

  - v6 (`mode=m0..m5`), defaults matching OSREP `-m0`..`-m5`:

    | parameter | default | range | meaning |
    |---|---|---|---|
    | `minlen` (alias `l`) | 4 | 4..65536 | minimum match (stored/dedup m0..m2 ignore it) |
    | `block` (aliases `blocksize`, `b`) | 8M | 4K..256M | literal block size |
    | `digest` (alias `hash`) | `on` | `on`/`off` | VHASH-128 per block |
    | `stride` | 1 | 1..4294967295 | hash insertion stride (`-c`) |
    | `chain` | 16 | 1..4294967295 | hash chain depth (`-a`) |
    | `threads` | 0 | 0..64 | encoder worker threads; `0` follows loly's `--threads` (see below), otherwise this value wins |
    | `seed` | 0 | unsigned decimal QWord | deterministic VHASH seed (`--seed=N`) |
    | `dup` | off (on for m1/m2) | `on`/`off` | `-dup` pre-pass before encoding; m1/m2 always dedup (`dup=off` rejected, dedup is implicit) |

  - Canonical stored form: m6 stays
    `minlen=512,align=16,block=8388608,digest=off` (keys/order normalized,
    no `mode=` key); v6 stores
    `mode=mX,minlen=...,block=...,digest=...,stride=...,chain=...,threads=...,seed=...,dup=...`.
    `block` accepts binary size suffixes. `mode=`/`method=` may appear in any
    order; conflicting modes, unknown keys, out-of-range/empty values, empty
    lists, m6-only `align` with m0..m5, v6-only keys with m6 and `dup=off`
    for m1/m2 are usage errors (exit 2).
- Version metadata stored in OSREP containers: `filter_version = OSREP 0.1.3`
  (derived from `osrep_format.OsrepProductVersion`) and
  `filter_params = <canonical params>` for both v7 and v6. Decode selects the
  stream decoder from the stored metadata: `mode` absent or `m6` uses
  `OsrepM6OrigSize`/`OsrepM6Decode` on the v7 stream (identical to the 0.3.0
  path; v6 streams are rejected as not v7); `mode=m0..m5` uses
  `TArchiveReader` on the v6 stream (a v7 stream is rejected because the
  metadata selects a v6 mode). The `.osr` header/footer original size is
  checked against the manifest original size before allocating the original
  buffer (`TArchiveReader.MaxOutput` is also set to the expected original
  size); footer/table/block CRC, per-block digest and dup meta checks are
  performed by OSREP itself.
- Memory and bounds, creating (`a`): the OSREP encoder is memory-to-memory:
  the original file is read into memory and encoded to an in-memory buffer (m6
  sized by `OsrepM6Bound`; v6 bounded by `OsrepV6Bound` using the stored
  block/minlen/digest parameters), and the resulting bytes go to loly.
- Memory and bounds, extracting and testing (`x`, `t`, the check after `a`):
  OSREP is undone file to file. The loly stream is decoded to a temporary file,
  capped by the same bound, and OSREP reads it and writes the output file while
  its SHA-256 is computed. At most about 256 MiB (96 MiB in 32-bit builds) of
  earlier output is kept in RAM for match sources; matches that reach further
  back are read again from the file being written.
- Temporaries (`.loly-tmp-<pid>-<n>`) are made in the output folder and removed
  when the file is done, on errors and on Ctrl+C. `x` needs free space for the
  OSREP stream besides the output; a `--solid` block whose matches reach too far
  back also needs space for the block itself. `t` and `-n` have no output
  folder: they use `TMPDIR` (else `/var/tmp`; `TEMP` on Windows), and nothing
  at all for entries under the RAM budget whose matches fit in it. v6 (`-m0`
  to `-m5`/`-mx`) entries larger than the budget, and all v6 `--solid` blocks,
  go through the temporary file in `t`.
- Threads (`a` only; OSREP decoding always uses one thread). `--threads` also
  sets the OSREP encoder's threads, m6 and v6:

    | command line | OSREP encoder threads |
    |---|---|
    | no `-th`, or `-th 0` | one per CPU, up to 8 (at every level, also with `--solid`) |
    | `-th 1` | the calling thread only |
    | `-th N` | N, at most 64 (small inputs use fewer) |
    | v6 `threads=M`, M > 0 | M, whatever `-th` says |

  The `.osr` stream is the same for any thread count, so unlike the codec's own
  streams it does not cost ratio; that is why levels 4-5 and `--solid` use
  threads here too. The stored `filter_params` are not changed by `-th`. The
  filter runs before the codec, so the two do not add up their threads. Each
  extra m6 thread costs memory: about 7 MB measured by the OSREP author;
  `OsrepM6EncMem`'s worst case for the same settings is about 22-25 MB per
  thread. loly has no memory-limit option for filters.
- Decoder-only builds link the embedded OSREP encoder/decoder/dedup units, so
  `t`/`x` of both v7 and v6 OSREP containers work without an encoder and
  without an external binary; `a` is still refused in decoder-only builds as
  before. `loly selftest` keeps its OSREP defaults/params/roundtrip checks
  (including empty input), `tests/cli/srep_smoke.sh` roundtrips every v6 mode
  and parameter set, and `tests/fixtures/containers/osrep_single.llyc` is a
  committed v7 fixture for decoder-only verification.

## External SREP (proprietary, optional)

- No SREP source or binary is bundled in the loly repository. SREP
  ("All rights reserved", Bulat Ziganshin) is an optional external driver,
  available as an executable (`srep64`/`srep`/`srep.exe`) or a shared library
  (`libsrep.so` / `srep.dll` exporting the `srep_run`/`srep_version` C ABI);
  decoding a SREP-filtered container also needs that driver. The library is
  loaded at run time (`dynlibs`, no link-time dependency) and nothing
  proprietary is shipped.
- Driver discovery, in order:
  1. `--srep-path=PATH`: relative paths are made absolute; a bare name is
     looked up in `PATH`. A path whose basename ends in `.so`/`.so.*`/`.dylib`
     (Unix) or `.dll` (Windows) is used as a shared library (must be a regular
     file); any other explicit path must be an executable. Missing paths give
     `SREP driver not found or not executable: ...`.
  2. next to the `loly` executable: shared libraries first, then executables:
     Unix `libsrep.so`, `libsrep64.so`, `libsrep32.so`, then `srep64`, `srep`,
     `srep64.exe`, `srep.exe`; Windows `srep.dll`, `srep64.dll`, `srep-x86.dll`,
     then `srep64.exe`, `srep.exe`, `srep64`, `srep`;
  3. the same library names then executable names in `PATH`.
  A missing driver gives a clean error (exit 1) with no output and no temp
  leftovers. A bad/unloadable library gives `cannot load SREP library ...`; a
  library without both `srep_run` and `srep_version` gives
  `SREP library ... does not export srep_run/srep_version` (exit 1).
- Shared library driver: uses `srep_run(argc, argv, in_handle, out_handle,
  err_handle) -> int` and `srep_version() -> const char*` (cdecl; the same ABI
  ytool's `SrepLibDLL.pas` uses). `argv[0]` is `srep`, arguments are UTF-8;
  encode passes the validated switches + `in.dat` + `out.dat`, decode passes
  `-d -v0 in.dat out.dat` exactly like the executable. Handles are real
  descriptors/HANDLEs (never `-1`): in/out go to the null device, stderr to
  the private temp file; the library owns/closes the handles it is passed.
  `srep_version()` provides the driver version (normalized to `SREP <token>`,
  stored as `filter_version`, e.g. `SREP 3.94`); warnings apply below 3.94 or
  unknown. The call runs in-process: it cannot be interrupted mid-call, so
  cancellation is checked before/after `srep_run`; an in-flight library call
  still finishes, then loly cleans temporaries and exits 128+sig (the
  executable driver is killed SIGTERM then SIGKILL / `TerminateProcess`).
  Process isolation, temp directory cleanup and size caps are otherwise the
  same as the executable driver.
- Executable driver: on first use in a process it is probed with an empty
  input to a temporary directory; its stderr banner (`SREP <ver> ...`) is
  parsed. Versions older than 3.94 (e.g. `SREP 3.93a`) produce a warning on
  stderr (once per driver path per process), then proceed; an unknown version
  also warns. The discovered version string is stored as `filter_version`
  (e.g. `SREP 3.93a`, `SREP 3.96`). Probe failure is a clean error (exit 1).
  Verified locally: SREP 3.96 Linux (`/home/forum/git/ytool/srep64`) passes
  the full roundtrip suite without a warning; SREP 3.93a Linux warns and
  passes; Windows `srep.exe` is SREP 3.95 and roundtrips (a/info/t/x) under
  Wine 10 with `build/windows-x64/loly.exe`. Test-only fake libraries
  (`libfakesrep.so` on Unix and `libfakesrep.dll` built under Wine, compiled
  in `/tmp`, not committed) were used to verify dynamic loading,
  argument/fd/handle passing, version parsing, error exit codes and next-to-
  loly library discovery; a real `libsrep.so`/`srep.dll` was not available
  here (library behavior against a real libsrep remains unverified).
- Parameters: default `-m3`; `--srep=PARAMS` is whitespace-separated SREP
  compression switches. Only an allowlist is accepted: `-m0..-m5`/`-mx`
  (optionally suffixed `f`/`o`), `-l*`, `-c*`, `-a*`, `-b*`, `-t*`, `-s*`,
  `-v*`, `-f`, `-hash=...`, `-hash-`, `-nomd5`, `-mem*`, `-mmap`, `-nommap`,
  `-ia-/+`, `-slp*`. Tokens without a leading `-` or non-switch paths and
  dangerous options (`-d`, `-delete`, `-index=`, `-temp=`, `-vmfile=`) are
  rejected as usage errors (exit 2). Canonical stored form is the switches
  joined by single spaces (e.g. `-m3 -l64 -c64`). Decoding always invokes the
  driver as `<srep> -d -v0 <in> <out>` (the archive is self-describing; stored
  encode params are metadata/validated, not passed to decode).
- Process isolation (executable): no shell is involved. Unix uses `fork` +
  `execv` with stdin/stdout on `/dev/null`, stderr captured to a temp file,
  and the child working directory set to the private temp dir; Windows uses
  `CreateProcessW` with quoted UTF-8-converted arguments, `CREATE_NO_WINDOW`,
  `NUL` stdio and stderr capture. Each transform creates a private
  `.loly-srep-<pid>-<seq>` temp directory under `TMPDIR` (Unix) or
  `TEMP`/`TMP` (Windows), writes `in.dat`, runs the driver to `out.dat`, reads
  the result with a size cap, and removes the directory in a `finally`/cleanup
  path. The directory is registered with signal cleanup; `SIGINT`/`SIGTERM`/
  `SIGHUP` during a child run kills the child (SIGTERM then SIGKILL on Unix;
  `TerminateProcess` on Windows), cleans temporaries and exits 128+signal
  (e.g. 143 for SIGTERM). A hard `SIGKILL` can leave `.loly-srep-*` (manual
  cleanup), like staging dirs.
- Size caps: forward output and loly-decoded filter data are bounded by
  `original_size + max(1 MiB, original_size / 8)`; the decoded inverse output
  must be exactly the manifest original size, then its SHA-256 must match.
  Failures (non-zero exit, invalid params, size/hash mismatch) are clean file
  errors; temp files are removed and the container/extracted output is not
  published. Driver stderr is captured and the last ~512 characters are
  included in the error message.

## Progress and cancellation (0.3.1 work integrated in 0.4.0)

- Container creation/extraction/verification reports `filter osrep read+hash`,
  the three OSREP encoder passes (`pass 1/3` filter, `pass 2/3` matches,
  `pass 3/3` blocks), `unfilter osrep` decode progress, and `unfilter osrep
  sha256` verification through the normal `--progress` UI (TTY ASCII bar or
  redirected plain lines, stderr only, `-q`/`--json` rules unchanged). Entry
  name/index is included in filtered-container runs.
- The hooks run on the calling thread only; OSREP's worker threads never call
  them, and they are stopped before a cancelled encode returns.
- Ctrl+C/SIGINT/TERM/HUP is polled every 64 KiB while reading/hashing container
  files and at OSREP safe points (each 256 KiB long-range piece, block
  boundaries, 256 KiB decode chunks, and each v6 block/dedup boundary) via
  embedder hooks in the vendored OSREP units (`osrep_format` hook API;
  OSREP encode/decode return `OSREP_M6_E_CANCELLED` / raise the cancelled
  error); cancellation exits 128+sig promptly, removes temporary/staging
  files and publishes nothing. SREP child processes are killed (SIGTERM then
  SIGKILL / `TerminateProcess`) as before; an in-process library call cannot
  be interrupted mid-call (the flag is checked before/after it returns).

## Compatibility and limits

- Version 2 containers always record filter metadata; version 1 containers
  (no filters) are still read/tested/extracted and report `filter: "none"`.
- Raw `.lly`/`.loly`/`.lolz` streams are byte-for-byte pure v22c4b; no filter
  is ever embedded in a raw stream, and `a` output for an unfiltered regular
  file is unchanged.
- One filter per container (no mixed filters in the same manifest); no
  `osrep_cli` CLI-scripting surface (the v6 encoder/decoder units are called
  directly over memory streams). Dedup is per entry (each file independent),
  except in solid containers (`a --solid`), where the filter runs once over each
  block and also finds repeats between its files.
- Filter decoding is memory-based for filtered entries (original + filter
  output bounded as above); SREP is one external process per entry (executable
  driver) or one in-process `srep_run` call per entry (library driver).
  Determinism: OSREP encoding is deterministic for the same input/params
  (including stored v6 params; m6 stays byte-identical for default params);
  with the same loly encoder options/threads the container output is
  deterministic (tested by `tests/cli/srep_smoke.sh`). SREP output
  determinism follows the SREP driver/version.
- Ratio sanity on the small committed fixtures (measured with the 0.3.0
  codec, unchanged in 0.4.0; see [FILTERS-BENCH.md](FILTERS-BENCH.md) for all
  34 cases / 28 fixtures): OSREP adds its `.osr`
  stream overhead plus container metadata, so on already highly-compressible
  data the filtered container can be larger than an unfiltered `.lly` (e.g.
  `text_16k.bin` fixture: raw L3 4,775 B vs OSREP default 5,189 B / SREP
  `-m3` 5,126 B; `zero_64k.bin`: 77 B vs 484 B / 448 B; `random_16k.bin`:
  16,414 B vs 16,908 B / 16,832 B; `onebyte_16k.bin`: 47 B vs 497 B /
  454 B).  Every one of the 28 fixtures was larger filtered than raw L3;
  loly's own `ldmf` already captures the long-range repeats in these
  samples, and OSREP/SREP are optional preprocessors mainly for data where
  their whole-input match index helps more (e.g. large repetitive/tiled
  cases where the measured containers were 56-68% smaller).

## Benchmark

`tools/bench/bench_filters.py` and
[FILTERS-BENCH.md](FILTERS-BENCH.md) measure raw `.lly` vs OSREP/SREP `.llyc`
containers on the 28 committed fixture inputs plus 6 deterministic generated
large cases (48 MiB far repeats, 16 MiB near repeats, 2 MiB text, 8 MiB DXT1-
like, 8 MiB raw32-like, 8 MiB random; 95,056,261 input bytes total, 7.33 min).
Summary (2026-12-21, measured with loly 0.3.0 codec — unchanged in 0.4.0 — OSREP 0.0.23, SREP 3.96): filters shrank
`gen_near_rep_16m` by ~67% (5,499 B raw L3 -> 1,782-1,859 B), tiled
`gen_raw_8m` by ~54-61% (2,745 B -> 1,079-1,266 B), and `gen_rep_far_48m`
(far repeats) by ~4.5-5.3% (277,611 B -> 262,764-265,221 B, raw L1 275,530 B),
and encode was faster on the near/tiled repetitive cases because less data
reached loly.  On all 28 fixtures (raw L3 136,515 B vs 155,108-157,766 B filtered),
DXT-like (3,607 B -> 5,329-5,872 B), text (485,925 B -> 486,357-487,438 B)
and random (8,388,644 B -> 8,389,069-8,393,249 B) filters only added
container/filter overhead.  Filtered decode was 0.6-1.5 s for 8-16 MiB
repetitive cases and 3.4-7.7 s for 48 MiB (vs 29-105 ms raw decode; SREP also
spawns an external process per transform, ~50-70 ms on fixtures).  Default
OSREP (`minlen=512,align=16,block=8M,digest=off`) was slightly better than
`minlen=64,align=1,block=64K` on 48 MiB long repeats, while `digest=on` only
added bytes; default SREP `-m3` was faster than `-m3 -l64` overall and
`-l64` only helped 48 MiB far repeats by 0.17%.  All 238 case x variant
combinations round-tripped byte-exact with `loly x` and passed `loly t`;
full tables, commands and caveats (single-run, load 6-28, synthetic corpus)
are in [FILTERS-BENCH.md](FILTERS-BENCH.md).

## Tests

- `tests/cli/srep_smoke.sh` runs in `make check` without external SREP
  (**500 checks**; **521** on merged 0.4.0 main when the decoder-only binary
  and library tests are present, **516** without the decoder-only binary, with
  real external SREP skipped): OSREP roundtrips (empty/text/binary/repetitive, m6 params
  syntax/canonical/determinism, every v6 mode `m0..m5`/`mx`, `mode=m6` =
  default, v6 extra params `stride`/`chain`/`threads`/`seed`/`dup`, params
  syntax/canonical/order/aliases, v6 stream vs metadata mode mismatch
  rejection, single file and directory, dry-run/overwrite/output-dir/multiple
  inputs, list/info/JSON filter metadata, malformed manifests/filter
  metadata/bounds, max-output, progress/stats), raw `.lly` unchanged, committed
  OSREP and v1 fixtures, bogus/missing library paths, missing/failing/
  cancelled fake SREP drivers and temp cleanup. If
  `LOLY_TEST_SREP=/path/to/srep` is set or `srep64`/`srep` is in `PATH`, it
  also runs real SREP encode/decode/directory roundtrips, custom params,
  warning/info checks and decode discovery (**541 checks** with SREP 3.96
  Linux; SREP 3.93a warns and also gives 541). If
  `LOLY_TEST_SREP_LIB=/path/libsrep.so` is set, it also tests the library
  driver (roundtrips, params, auto-discovery next to loly) — **+16 checks**
  (516 alone, 557 with both; +5 when `build/linux-x64-decoder/loly` exists
  for the decoder-only v6/v7 decode checks).
- `tests/cli/container_smoke.sh` covers the container format (including v2 and
  backward-compatible v1 fixture/conversion) and `tests/decoders/loly.sh`
  checks raw v22c4b decoding stays unchanged.
