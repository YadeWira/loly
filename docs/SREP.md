# Optional dedup filters: embedded OSREP and external SREP (WP40)

Status: implementation in the `.llyc` container layer (container version 2,
0.3.0 release). Raw `.lly`, `.loly` and `.lolz` streams stay unchanged pure
lolz v22c4b; filters run only inside a `.llyc` container pipeline:

```
create (a):  original bytes -> forward filter -> loly v22c4b stream -> .llyc payload
extract (x): .llyc payload -> loly decode -> inverse filter -> size/SHA-256 check -> publish
test (t):    same as extract, to a discarding sink, writing nothing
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
loly a --srep-path=PATH ...           # optional SREP executable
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
  per-pass byte/percentage/elapsed/rate/ETA for the three OSREP passes, and
  `unfilter osrep NAME #k` plus `unfilter osrep sha256` during `x`/`t`.
  Codec stages of a filtered container are tagged `[osrep]` (or `[srep]`) in
  every progress line/bar by default. The external SREP driver exposes no
  internal progress; a static
  `filter srep`/`unfilter srep` stage line is shown while it runs.
- Usage examples:

```sh
loly a --osrep big.bin                 # -> big.bin.llyc (OSREP defaults)
loly a --osrep=minlen=64,align=1,block=64K,digest=on dir -o dir.llyc
loly a --srep --srep-path=/opt/srep/bin/srep64 dir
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

- Vendor source: **OSREP 0.0.23**, MIT license (`contrib/osrep/LICENSE`,
  `contrib/osrep/VERSION`). The units and freestanding C objects are copied
  from the embeddable `-m6` package in `/home/forum/git/ytool/contrib/osrep`
  (upstream `/home/forum/git/omega-srep`, MIT); see
  `contrib/osrep/README.md` for the file list and attribution. No SREP code
  is included.
- API used: `OsrepM6Encode` / `OsrepM6OrigSize` / `OsrepM6Decode` from
  `osrep_m6.pas` (memory-to-memory `.osr` **v7**, method `-m6`). It is
  in-process, calls no external binary, keeps decode self-contained, and has
  no global state. Native helper objects are linked by the FPC units
  (`osrep_lr`, `osrep_match`, `osrep_vhash_nh`, `osrep_crc_native` for Linux
  x86_64/x86/arm64 and Windows x64/x86 in the vendored package; the units pick
  the target object at compile time). The Makefile adds `-Fucontrib/osrep`
  for full, decoder-only, Linux and Windows targets.
- Defaults (matching OSREP `-m6` defaults: `-l512 --align=16`, blocks 8 MiB,
  no digest):

  | parameter | default | range | meaning |
  |---|---|---|---|
  | `minlen` (alias `l`) | 512 | 32..65536 | shortest match |
  | `align` (alias `a`) | 16 | 1..4096 | match lengths are multiples of this |
  | `block` (aliases `blocksize`, `b`) | 8M | 64K..256M | literal block size |
  | `digest` (alias `hash`) | `off` | `on`/`off` (`1`/`0`, true/false) | VHASH-128 per block (CRC-32C is always present) |

  `PARAMS` is a comma-separated `key=value` list. Canonical stored form is
  `minlen=512,align=16,block=8388608,digest=off` (keys/order normalized;
  `block` accepts binary size suffixes). Unknown keys, out-of-range values,
  empty values and empty lists are usage errors (exit 2).
- Version metadata stored in OSREP containers: `filter_version = OSREP 0.0.23`
  (derived from `osrep_format.OsrepProductVersion`) and
  `filter_params = <canonical params>`. OSREP decode uses the params to
  validate/limit the loly-decoded stream (`OsrepM6Bound(original_size, P)`)
  and checks the `.osr` header/footer original size against the manifest
  original size before allocating the original buffer; footer/CRC/VHASH
  checks are performed by OSREP itself.
- Memory: OSREP `-m6` is memory-to-memory. Filtering reads the original file
  into memory, encodes to an output buffer sized by `OsrepM6Bound`, and the
  resulting bytes go to loly; extraction decodes the loly stream to memory
  bounded by the same bound, then decodes OSREP in place into the original
  size. Single-threaded (`-m6` search runs on the calling thread); `--threads`
  still applies to the loly encode/decode stages.
- Decoder-only builds link the embedded OSREP units, so `t`/`x` of OSREP
  containers work without an encoder and without an external binary; `a` is
  still refused in decoder-only builds as before. `loly selftest` includes
  OSREP defaults/params/roundtrip checks (including empty input), and
  `tests/fixtures/containers/osrep_single.llyc` is a committed fixture for
  decoder-only verification.

## External SREP (proprietary, optional)

- No SREP source or binary is bundled in the loly repository. SREP
  ("All rights reserved", Bulat Ziganshin) is an optional external driver;
  decoding a SREP-filtered container also needs that driver. (`libsrep.so` /
  `srep.dll` integration is not implemented in this wave; only the external
  executable driver is supported.)
- Driver discovery, in order:
  1. `--srep-path=PATH` (relative paths are made absolute; a bare name is
     looked up in `PATH`; must exist and be executable);
  2. next to the `loly` executable: `srep64.exe`, `srep.exe`, `srep64`,
     `srep` on Windows; `srep64`, `srep`, `srep64.exe`, `srep.exe` on Unix;
  3. the same names in `PATH`.
  A missing driver gives a clean error (exit 1) with no output and no temp
  leftovers; an explicit path that does not exist is reported as
  `SREP driver not found or not executable: ...`.
- Version requirement/recommendation: **SREP 3.94 or newer is recommended**
  (the roadmap requires 3.94+ because 3.93a beta can emit archives that 3.94+
  cannot decode). On first use in a process the driver is probed with an empty
  input to a temporary directory; its stderr banner (`SREP <ver> ...`) is
  parsed. Versions older than 3.94 (e.g. `SREP 3.93a`) produce a warning on
  stderr (once per driver path per process), then proceed; an unknown version
  also warns. The discovered version string is stored as `filter_version`
  (e.g. `SREP 3.93a`). Probe failure is a clean error (exit 1).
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
- Process isolation: no shell is involved. Unix uses `fork` + `execv` with
  stdin/stdout on `/dev/null`, stderr captured to a temp file, and the child
  working directory set to the private temp dir; Windows uses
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

## Progress and cancellation (post-0.3.0 main)

- Container creation/extraction/verification reports `filter osrep read+hash`,
  the three OSREP encoder passes (`pass 1/3` filter, `pass 2/3` matches,
  `pass 3/3` blocks), `unfilter osrep` decode progress, and `unfilter osrep
  sha256` verification through the normal `--progress` UI (TTY ASCII bar or
  redirected plain lines, stderr only, `-q`/`--json` rules unchanged). Entry
  name/index is included in filtered-container runs.
- Ctrl+C/SIGINT/TERM/HUP is polled every 64 KiB while reading/hashing container
  files and at OSREP safe points (each 256 KiB long-range piece, block
  boundaries, 256 KiB decode chunks) via embedder hooks in the vendored OSREP
  units (`osrep_format` hook API, `OsrepM6Encode/Decode` return
  `OSREP_M6_E_CANCELLED`); cancellation exits 128+sig promptly, removes
  temporary/staging files and publishes nothing. SREP child processes are
  killed (SIGTERM then SIGKILL / `TerminateProcess`) as before.

## Compatibility and limits

- Version 2 containers always record filter metadata; version 1 containers
  (no filters) are still read/tested/extracted and report `filter: "none"`.
- Raw `.lly`/`.loly`/`.lolz` streams are byte-for-byte pure v22c4b; no filter
  is ever embedded in a raw stream, and `a` output for an unfiltered regular
  file is unchanged.
- One filter per container (no mixed filters in the same manifest); no v6
  OSREP streams (only embedded `-m6`/v7; the vendored `osrep_cli`/v6 path is
  not exposed by the CLI); no solid/multi-file dedup across entries yet
  (dedup is per-entry through the loly stream; each file is independent).
- Filter decoding is memory-based for filtered entries (original + filter
  output bounded as above); SREP is one external process per entry.
  Determinism: OSREP encoding is deterministic for the same input/params;
  with the same loly encoder options/threads the container output is
  deterministic (tested by `tests/cli/srep_smoke.sh`). SREP output
  determinism follows the SREP driver/version.
- Ratio sanity on the small committed fixtures (current 0.3.0 measurements;
  see [FILTERS-BENCH.md](FILTERS-BENCH.md) for all 28): OSREP adds its `.osr`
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
Summary (2026-12-21, loly 0.3.0, OSREP 0.0.23, SREP 3.96): filters shrank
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

- `tests/cli/srep_smoke.sh` runs in `make check` without external SREP:
  OSREP roundtrips (empty/text/binary/repetitive, params syntax/canonical/
  determinism, single file and directory, dry-run/overwrite/output-dir/
  multiple inputs, list/info/JSON filter metadata, malformed manifests/filter
  metadata/bounds, max-output, progress/stats), raw `.lly` unchanged, committed
  OSREP and v1 fixtures, missing/failing/cancelled fake SREP drivers and temp
  cleanup. If `LOLY_TEST_SREP=/path/to/srep` is set or `srep64`/`srep` is in
  `PATH`, it also runs real SREP encode/decode/directory roundtrips, custom
  params, warning/info checks and decode discovery.
- `tests/cli/container_smoke.sh` covers the container format (including v2 and
  backward-compatible v1 fixture/conversion) and `tests/decoders/loly.sh`
  checks raw v22c4b decoding stays unchanged.
