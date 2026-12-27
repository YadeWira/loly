# loly

**Open-source reconstruction of lolz v22c4b**, the closed-source universal compressor by
ProFrager (Krinkels.org, 2016–2018; last public build 2018-12-30), written in
**FreePascal + C** under the MIT license.

The original Windows binaries still exist, but their author apparently abandoned the
project (not confirmed with certainty). `loly` keeps lolz streams **readable and
writable** on current systems with its own code, and adds a modern CLI,
a safe legacy-compatibility layer, folders/containers, split volumes, streams, filters and
a public C/Pascal library.

> **Unofficial project.** loly is not affiliated with or endorsed by ProFrager. It was built
> by reverse engineering lolz v22c4b, for interoperability, and some of its format constants
> were taken from the original programs. No original binaries are distributed. The MIT license
> covers only the contributors' own work. Rights holders: please open an issue. See
> [`NOTICE`](NOTICE).

📖 **[Documentation is in the wiki](https://github.com/YadeWira/loly/wiki)** — status,
format notes, benchmarks, compatibility and roadmap.

> **Status: 0.10.1 — work in progress, not finished or guaranteed stable.**
> Raw `.lly`/`.loly`/`.lolz` v22c4b streams stay unchanged; loly writes `.lly` by default
> (`.loly` alias) and still reads original `.lolz` streams. Use at your own risk;
> keep backups and test on copies.

## Important: upgrading from 0.1.0 - 0.4.0

- **Older versions could not decode many original lolz streams**, despite the earlier
  "100 %" claim: inputs over 16 MiB with a dictionary above 16 MiB (the original's default
  `-d64m`), DXT5 content under the default `-dm34`, some raw24/DXT5 tail bytes and `-dtf1`
  float chunks. 0.5.0 fixes these.
- **Older loly encoders could write streams that the original decoder rejects or decodes
  wrongly** (dictionary above 16 MiB on a stream longer than 16 MiB, ldmf pieces over
  32 KiB, a raw chunk over an ldmf source, `--lmode=1` with block larger than dictionary).
  **Verify those files and recompress from the originals.**
- In rare cases a stream made by older loly from data larger than the dictionary decodes
  differently (or is rejected) in 0.5.0. Raw streams carry no checksum. If you no longer
  have the original, extract with the version that made the file.
- The default is now **`--threads=1`**, and levels 4/5 use much more CPU than 0.4.0.

0.5.1 changed only Windows behaviour (the x86 decoder loads on XP, non-ASCII file names
work). 0.5.2 changes the default extraction limit: without `--max-output`, `x` is limited
by the free space of the destination instead of 256 MiB (`t` and stdout are unlimited),
and adds short options. 0.6.0 redraws progress as one bar per file, adds sizes, ratio and
time to the success line, needs FreePascal 3.2.4 to build, and compresses faster. 0.7.0
decodes ROLZ streams (`rt=1`) and adds the opt-in `loly a --rolz`, which makes text and logs
smaller at the cost of speed; loly 0.6.0 and older cannot read those streams, the original
unpacker can. 0.8.0 adds solid containers (`a --solid`), `x --include/--exclude`, and
compresses images, PCM audio, music and executables smaller (same stream format, so output
differs from 0.7.0 but older loly and the original unpacker read it). 0.8.1 extracts
one-file containers as a file and stops `x -f` from replacing a file with a folder. 0.8.2 makes `t`, `x`
and `a --verify` of --osrep/--srep containers many times faster on large files, encodes
OSREP on several threads (OSREP 0.1.3) and names the filter on the progress line. 0.8.3 decodes
multi-stream files on several threads, so `x` and `t` are several times faster on large files. 0.9.0 shows a new progress block and a
summary with sizes, time per stage, speed and peak memory (`--no-color` turns colors off). 0.9.1
fixes folder archiving that could leave files out without saying so: if you archived folders
with 0.9.0 or earlier, check those archives with `list`. 0.10.0
uses much less memory, above all when extracting or testing `--osrep` containers (which now go
through a temporary file and need free disk space), ships shared libraries and updates OSREP to
1.3.1.

> **0.6.0: with very repetitive data the output of levels 1-3 can be several times
> larger** than before, because `loly a` now uses several streams for inputs of 16 MiB or
> more (one per 8 MiB of input). `--threads=1` restores the single-stream ratio.

Details: [`NEWS`](NEWS).

## Download

Prebuilt binaries are on the [Releases](https://github.com/YadeWira/loly/releases/tag/v0.10.1)
page (same sources for all targets):

| Platform | Full (encode + decode) | Decoder only (decode + inspect) |
|---|---|---|
| Linux x86_64 | `loly-0.10.1-linux-x86_64` | `loly-0.10.1-linux-x86_64-decoder` |
| Windows x86_64 | `loly-0.10.1-windows-x86_64.exe` | `loly-0.10.1-windows-x86_64-decoder.exe` |
| Linux x86 (32-bit) | — | `loly-0.10.1-linux-x86-decoder` |
| Windows x86 (32-bit) | — | `loly-0.10.1-windows-x86-decoder.exe` |

Also on the release: `loly-0.10.1-linux.tar.gz`, `loly-0.10.1-windows.zip` (binaries + docs +
OSREP license; since 0.10.0 also the shared libraries and C headers: `libloly.so` and
`loly.dll`, x86_64 with the full codec and x86 decoder-only) and `SHA256SUMS`. The Windows x86 decoder runs on Windows XP since 0.5.1
(0.5.0 and earlier do not load there). Decoder-only builds also extract `.llyc` containers
(v1/v2/v3, and v4 solid since 0.8.0), read split volumes and decode embedded OSREP v7/v6; they cleanly refuse
encoding. On Linux, `chmod +x` the binary if needed. Static Linux builds are available
from source (`make static-linux-x64`, `make static-linux-x64-decoder`,
`make static-linux-x86`).

## Use

```sh
loly a data.bin                    # raw v22c4b stream -> data.bin.lly (auto threads; -th 1 = one CPU)
loly a --rolz server.log           # smaller on text/logs, slower (off by default)
loly x data.bin.lly                # decompress; also strips .loly/.lolz
loly t archive.lolz                # verify without writing
loly info archive.lolz             # stream header/parameters
loly a folder                      # folder tree -> folder.llyc v2 container
loly a --metadata=full folder      # v3 container: mtimes/modes/owner/hardlinks/symlinks/xattrs
loly x -o restored folder.llyc     # extract (verified paths/sizes/SHA-256)
loly a --include='*.log' --exclude='tmp/*' folder   # container entry selection
loly a --solid folder              # files share a stream: much smaller for similar files
loly x --include='*.log' folder.llyc   # extract part of a container
loly a --split=100M big.bin        # split raw stream -> big.bin.lly.001, .002, ...
loly x big.bin.lly.001 -o big.bin  # auto-read contiguous parts from .001
loly a --osrep data.bin            # single-entry .llyc with embedded OSREP 1.3.1 (v7/-m6)
loly a --osrep=mode=m3,minlen=8,block=64K,digest=on folder  # OSREP v6 mode
loly a --srep='-m3 -l64' --srep-path=./srep64 folder        # SREP executable
loly a --srep --srep-path=/opt/srep/libsrep.so folder       # SREP shared library
cat input.bin | loly a --level=1 - -o - > stream.lly        # stdin/stdout pipes
loly x - -o - < stream.lly > output.bin
```

- **Folders / `.llyc` containers (0.3.0, v3 metadata and split in 0.4.0):** relative UTF-8
  paths, empty directories, per-entry independent v22c4b streams, manifest
  sizes/SHA-256/manifest hash, safe-path validation, symlink/special-file skip warnings,
  atomic staging extraction, merge/`-f`, dry-run, JSON/stats/max-output/threads.
  `--metadata=basic|full` writes opt-in **v3** containers (mtime+ns, rwx/sticky bits,
  POSIX uid/gid, hardlinks, validated relative symlinks, `user.*` xattrs; Windows
  subset); `x --no-metadata`/`--metadata=none` suppresses applying metadata.
  `--clean-temps` removes stale `.loly-tmp-<pid>-<seq>` files and staging directories.
  See [`docs/CONTAINER.md`](docs/CONTAINER.md).
- **Split volumes (0.4.0):** `a --split=SIZE` (1 KiB..1 TiB, max 100000 parts) writes
  contiguous `BASE.001`, `.002`, ... parts for raw `.lly` and `.llyc` output (no base
  file; concatenation byte-identical to unsplit output, still valid v22c4b/container).
  `x`/`t`/`info`/`list` auto-read part sets from `.001` (gaps/ambiguous names/symlinks
  rejected; decoder-only builds read split input too).
- **Streaming stdin/stdout (0.4.0):** `-` is stdin (spooled to a registered temp) for
  `a`/`x`/`t`/`info`/`list`/`bench`; `-o -` writes raw stream bytes to stdout for `a`/`x`
  with status/stats/progress on stderr (`--json` with `-o -` is exit 2; `x -o -` may leave
  a partial decoded prefix on late errors; `a -o -` verifies before emitting). Container
  output/extraction to stdout and filters/includes/metadata with stdin `a` are rejected
  (exit 2); container input from stdin works via spool for `t`/`info`/`list`/`x - -o DIR`.
- **Solid containers (0.8.0):** `a --solid[=SIZE]` compresses files together in
  blocks (default 64 MiB). Much smaller for many similar files (a set of five source
  snapshots: 2.15 MiB per file, 0.27 MiB solid), little gain for unrelated data; off by
  default; needs loly newer than 0.7.0 to read. See
  [`docs/CONTAINER.md`](docs/CONTAINER.md#version-4-solid).
- **Dedup filters inside containers only:** embedded MIT **OSREP 1.3.1** (`--osrep[=PARAMS]`,
  v7/`-m6` default plus v6 `m0..m5`/`mx`, in-process, full and decoder-only builds) and
  optional external **SREP** executable or shared library (`libsrep.so`/`srep.dll`,
  `srep_run`/`srep_version`) via `--srep[=PARAMS]`, `--srep-path` (driver not bundled,
  3.94+ recommended). Raw streams never contain filters. See [`docs/SREP.md`](docs/SREP.md).
- **Live progress and cancellation (0.3.0, extended in 0.4.0):** `--progress=auto|always|never`
  / `--no-progress` (`a`, `x`, `t`, `bench`), on stderr, never mixed into `--json` stdout.
  On a terminal, a block with the name, a bar, sizes, speed and time left, then a summary
  (sizes, time per stage, speed, peak memory, what was verified); `--no-color`/`NO_COLOR`,
  and ASCII where the console needs it (unreleased). Redirected output is unchanged;
  `--progress=always` prints plain lines. Ctrl+C/SIGINT/TERM/HUP is polled during the
  codec, read/hash and OSREP safe points and exits 128+sig promptly with clean temp
  removal.
- **Public library/API (0.4.0):** `src/c/loly.h`, [`docs/API.md`](docs/API.md); static
  `libloly.so`/`loly.dll` via `make lib-shared` (x64 full, x86 decoder-only);
  `libloly.a` via `make lib`/`lib-linux-x64` (full) or `make lib-linux-x64-decoder`
  (decoder-only), C/Pascal demos via `make examples`, ABI version 2, plus sequential
  `loly_decode_stream`/`loly_inspect_stream` for split/streamed raw input. CLI containers
  and filters are a CLI layer, not part of the C API; raw streams have no checksum.
- **Reproducible/static builds (0.4.0):** `SOURCE_DATE_EPOCH` (default `1797811200`),
  deterministic C/FPC flags, zero PE timestamps, deterministic archives/`SHA256SUMS`;
  `make static-linux-x64`, `static-linux-x64-decoder`, `static-linux-x86`,
  `make check_static`; `make check_repro` / `tools/release/check_repro.sh` (all 9 target
  pairs + `--release` packaging).
- **Legacy compatibility:** `loly compat pack|unpack ...` and `argv[0]` aliases
  (`lolz_x64.exe`, `cls-lolz_x64.exe`, `cls-lolz_x86.exe`) accept the original option
  grammar, `CLS.ini` and `arc.ini`/FreeArc command forms (legacy commands do not read
  split sets). See [`docs/compat.md`](docs/compat.md).
- **Formats and safety:** content-based detection (extension only affects default output
  naming, except writing raw `.lly` vs container `.llyc`); no overwrite without `-f`;
  atomic writes; extraction limited by free disk space or
  `--max-output`; clean errors on malformed input; original decoder
  crash/hang bugs are deliberately not reproduced.

Short forms: `-1`..`-5` (level), `-d`, `-b`, `-s`, `-m`, `-i`, `-x`, `-D`
(values are separate arguments: `-d 64M`).

Full CLI reference and examples: [`docs/CLI.md`](docs/CLI.md).

## Build

```sh
make                               # Linux x64 full -> build/loly
make debug                         # debug build with FPC range/overflow/stack checks
make check                         # CLI + container + srep + API smoke suites + regressions
make lib                           # static C library -> build/lib-linux-x64/libloly.a
make examples                      # C/Pascal API demos
make windows-x64                   # Windows x64 full -> build/windows-x64/loly.exe
make linux-x86 windows-x86 linux-x64-decoder windows-x64-decoder  # decoder-only
make static-linux-x64 static-linux-x64-decoder static-linux-x86   # static Linux builds
make check-win-console              # Windows x64 console text under wine
make check_static                  # static build verification
make check_repro                   # reproducible-build check (two paths)
tools/release/make_release.sh      # stage six binaries, archives, SHA256SUMS in dist/
tests/run_diff.sh -- tests/decoders/loly.sh   # 112 decoder fixtures vs oracle outputs
```

Requirements: FPC 3.2.4 (`tools/toolchain/setup_fpc.sh` installs it from the official
downloads, without touching a system FPC), GCC (C99), GNU make; no external dynamic libraries — OSREP
1.3.1 (MIT) is vendored under `contrib/osrep/`. Windows cross builds also need mingw-w64;
x86 decoder-only builds need 32-bit GCC support. Details: [`docs/PLATFORMS.md`](docs/PLATFORMS.md).

## Status and verification

| Part | State |
|---|---|
| Decoder (lolz v22c4b) | 0.5.0: 50/50 original-packer streams that the original unpacks (100 KB - 70 MB) byte-exact on three builds, plus 7 `-dt0` streams exact to the input. Tested, not proven complete (earlier releases had undetected gaps, see above) |
| Encoder (lolz v22c4b) | Not byte-identical to lolz; levels 1-5, detection/DXT/raw/o1 models, ldmf, `mtt0`/`mtt1`; 0.5.0: 130/130 encode jobs unpacked byte-exact by the original; on 134 corpus files L5 is +0.19 % and L1 +6.71 % in size against the original at `-mt1 -d16m` |
| Decoder speed (0.3.0) | Hot paths rANS/LZ/ring/output, guarded SSE2 + scalar fallback; byte-identical, ~2.3×–4.4× faster large-stream decode in host measurements (~2× faster than v0.2.0 in the refreshed 35-case campaign) |
| Containers / filters / streams | `.llyc` v1/v2/v3 and solid v4 (0.8.0), split volumes, stdin/stdout pipes, embedded OSREP v7/v6, SREP executable + shared-library driver, public C/Pascal API (unchanged in 0.5.0) |
| Builds (0.5.0) | No compiler warnings and selftest **91/91** on 7 builds (Windows ones under Wine); reproducible-build check passed for all 9 targets; Windows and Linux encoder output identical in 54/54 compared jobs |
| Windows (0.5.1) | Real VMs: x64 full, x64 and x86 decoders on Windows 10 and 7, x86 decoder on XP (selftest **91/91**, decoding of Linux-made streams/containers/split volumes matched, non-ASCII names) |
| Extraction limit (0.5.2) | `make check` on Linux; default extraction above 256 MiB on real Windows 10, 7 (x64 full, x64 and x86 decoders) and XP (x86 decoder); full-disk refusal on Windows 10 and 7, not tested on XP; macOS not compiled locally |
| Speed and threads (0.6.0) | Levels 1-3 use one stream per 8 MiB of input by default; sizes, times and memory in `docs/BENCHMARKS.md`. Final tree: `make check` and compat 277 on Linux, new streams decoded byte-exact by the original unpacker, x64 encoder byte-identical to Linux on real Windows 10 and 7, x86 decoder on XP |
| ROLZ (0.7.0) | `rt=1` decoder and the opt-in `loly a --rolz` encoder option; `--rolz` streams decoded byte-exact by the original unpacker in tests; measured sizes and times in `docs/CLI.md` |
| Benchmarks | [`docs/BENCHMARKS.md`](docs/BENCHMARKS.md): 0.5.0 size and CPU-ratio measurements; older campaigns kept as history. `docs/FILTERS-BENCH.md` was measured with the 0.3.0 codec |

Known 0.7.0 limits: with automatic threads (the levels 1-3 default) inputs of 16 MiB or
more are split into independent streams, which costs ratio, much of it on very repetitive
data (up to 8 times larger output in our tests; `--threads=1` avoids it); levels 1-3 output then depends on the CPU count; more
memory is used to compress and to decompress such files.

Unreleased: `x`, `t` and the verification of `a` decode the streams of multi-stream
files on several threads (`--threads=1` as before).

Unreleased: `a` no longer holds inputs of 256 MiB or more in memory (not yet with `--osrep`,
`--srep` or `--solid`); it needs temporary disk space for that. Same output. There is also a
new decoder core, which decodes `--lmode=1` blocks on several threads and uses more memory on
multithreaded files. See `NEWS`.

Known 0.5.2 limits (still apply): the Windows console may show
`?` for characters its code page or font lacks; the automated test suites run on Linux and
Wine, the real-Windows checks were separate manual runs; real
`libsrep.so`/`srep.dll` API not runtime-verified (test-only fake libraries loaded; real
SREP executable verified); in-process library SREP call cannot be interrupted mid-call;
**macOS support is theoretical and untested**: no macOS binaries are published, nothing is run on a real Mac by us, and releases do not wait for the macOS CI job; older lolz versions (`v21a7`, `v22b8o`, …)
and `.ytp` containers are out of scope.

## Documentation

| Document | Contents |
|---|---|
| [Wiki](https://github.com/YadeWira/loly/wiki) | Progress, format, using loly, container/filters, testing, benchmarks, compatibility, roadmap |
| [`docs/CLI.md`](docs/CLI.md) | Modern CLI specification: commands, switches, streams, split, outputs, JSON, exit codes |
| [`docs/CONTAINER.md`](docs/CONTAINER.md) | `.llyc` v1-v4 format, solid mode, metadata, split volumes, safety rules, limits |
| [`docs/SREP.md`](docs/SREP.md) | OSREP embedded (v7/v6) / SREP executable+library dedup pipeline |
| [`docs/API.md`](docs/API.md) | Public C/Pascal library API, streaming inspector/decoder, examples, limits |
| [`docs/PLATFORMS.md`](docs/PLATFORMS.md) | Build targets, static/repro builds, CI matrix, Wine and Windows VM verification, limits |
| [`docs/BENCHMARKS.md`](docs/BENCHMARKS.md) | 0.5.0 measurements, historical campaigns and methodology |
| [`docs/FILTERS-BENCH.md`](docs/FILTERS-BENCH.md) | Raw `.lly` vs OSREP/SREP `.llyc` 34-case filter benchmark |
| [`docs/compat.md`](docs/compat.md) | Legacy CLI, `CLS.ini`/FreeArc mapping, CLS protocol status |
| [`docs/ROADMAP.md`](docs/ROADMAP.md) | Completed items and future work |
| [`docs/PROJECT.md`](docs/PROJECT.md) | Project context, decisions and policy |
| [`docs/FORMAT.md`](docs/FORMAT.md) | Stream format notes |
| [`NEWS`](NEWS) | Release history |

## License and third party

- `loly`: **MIT** for the contributors' own work — see [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE).
  The MIT license grants nothing over lolz itself or material taken from its binaries.
- Embedded OSREP 1.3.1: **MIT**, vendored in [`contrib/osrep/`](contrib/osrep/) with its
  own `LICENSE`, `VERSION` and attribution.
- Original lolz binaries and SREP are the property of their authors and are **not**
  redistributed. Reference binaries are used only as an oracle during development.
