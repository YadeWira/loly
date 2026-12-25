# loly platforms: Linux/Windows x64 and decoder-only x86/x64

`loly` follows the lolz binary philosophy: the x64 main binary contains the
modern CLI, the legacy compatibility CLI (`loly compat` / argv0 aliases) and
the full C codec core (decoder + encoder); decoder-only binaries only
decompress.  Explicit x64 decoder-only variants are also built from the same
sources so releases can ship them alongside the full main binary:

| target | command | output | capabilities |
|---|---|---|---|
| Linux x86_64 (host) | `make` / `make debug` | `build/loly` | decode + encode + inspect |
| Windows x64 (cross or native) | `make windows-x64` | `build/windows-x64/loly.exe` | decode + encode + inspect |
| Linux x86 (32-bit, decoder-only) | `make linux-x86` | `build/linux-x86/loly` (ELF32) | decode + inspect |
| Windows x86 (32-bit, decoder-only) | `make windows-x86` | `build/windows-x86/loly.exe` (PE32) | decode + inspect |
| Linux x64 decoder-only | `make linux-x64-decoder` | `build/linux-x64-decoder/loly` | decode + inspect |
| Windows x64 decoder-only | `make windows-x64-decoder` | `build/windows-x64-decoder/loly.exe` | decode + inspect |
| Linux x64 static full | `make static-linux-x64` | `build/static-linux-x64/loly` (static ELF64) | decode + encode + inspect |
| Linux x64 static decoder-only | `make static-linux-x64-decoder` | `build/static-linux-x64-decoder/loly` (static ELF64) | decode + inspect |
| Linux x86 static decoder-only | `make static-linux-x86` | `build/static-linux-x86/loly` (static ELF32) | decode + inspect |

All targets link the vendored MIT OSREP 0.1.3 units/objects under
`contrib/osrep/` in-process (full and decoder-only builds, so `.llyc` OSREP
v7/`-m6` and v6/`-m0..-m5` containers decode without an encoder or external
binary). Optional external SREP (executable or shared library
`libsrep.so`/`srep.dll`, loaded at run time via FPC `dynlibs`/Win32
`LoadLibrary`; no link-time dependency) is used only when a container filter
explicitly requests it.

The codec stream format and C ABI (`src/c/loly_dec.h`) are identical on all
platforms; cross-built streams are interchangeable with Linux and with the
original `lolz v22c4b` Windows binaries.  `make clean` removes every target
including `build/linux-x86`, `build/windows-x86`, `build/linux-x64-decoder`,
`build/windows-x64-decoder` and the static `build/static-linux-*` trees.

## Build requirements

Linux host build (unchanged):

- FreePascal **3.2.4** (the Makefile refuses other versions; install it with
  `tools/toolchain/setup_fpc.sh`, see `tools/toolchain/README.md`), `gcc` (C99),
  POSIX `make`/shell, no external libraries.
- `make`, `make debug`, `make check`, `make clean` keep their original
  semantics.
- Static Linux targets additionally need static libc/libgcc archives
  (`libc6-dev`; for `static-linux-x86`: `gcc-multilib`/`libc6-dev-i386` plus
  the i386 FPC toolchain) and GNU `ld`.  `make check_static` verifies the
  static x64 full/decoder binaries (`file`, `ldd`, `selftest`, `--osrep` smoke).
- `tools/release/check_repro.sh` (also `make check_repro`) needs Python-free
  POSIX tools (`make`, `sha256sum`, `cmp`, `tar`, `gzip`, `zip`); the default
  check builds Linux x64 and Windows x64, so it also needs the Win64
  toolchain.  `SOURCE_DATE_EPOCH` defaults to `1797811200`
  (`2026-12-21T00:00:00Z`) and can be overridden in the environment.

**macOS support is theoretical and untested.** No macOS binaries are published and
releases do not wait for the macOS CI job; do not rely on it working.

macOS host build (Homebrew; CI job `macos` in `.github/workflows/ci.yml`):

- `brew install gcc` plus the official FPC 3.2.4 package
  (`tools/toolchain/setup_fpc.sh`) on a macOS runner with Xcode command-line
  tools; `make FPC=/usr/local/bin/fpc` builds the host release binary and `./build/loly selftest` runs the
  same 101 self-checks.  The workflow uses `macos-latest` (an Apple Silicon
  runner at the time of writing; the official package has a native compiler
  for it).  The macOS job has not
  been executed in this Linux verification environment; only the host
  release/selftest is covered (no Windows/i386/static/repro jobs).  Unix code
  that uses Linux-only `renameat2` is guarded with `{$ifdef linux}` and falls
  back to `link()`+`unlink()` / `rename()` on other Unix targets (see
  `loly_sys.pas`).  Darwin builds request `_DARWIN_C_SOURCE`, use
  `sysctlbyname("hw.ncpu")` for CPU count, and store container mtime seconds
  with nanoseconds 0 because FPC's Darwin `Stat` record has no nanosecond
  field.  macOS builds pass `-dOSREP_NO_NATIVE` to use the equivalent
  pure-Pascal OSREP implementation (the bundled native objects target
  Linux/Windows x86/x86_64 and Linux arm64 only).

Windows x64 cross build on Linux:

- `fpc -Twin64` support, i.e. the Win64 RTL units installed under the FPC
  units directory (`x86_64-win64/...`).
- `x86_64-w64-mingw32-gcc` and the mingw-w64 import/static libraries
  (`libkernel32.a`, `libmsvcrt.a`, `libmingwex.a`, `libgcc.a`).  The Makefile
  locates their directories via `x86_64-w64-mingw32-gcc -print-file-name=...`;
  override `WIN_CC` / `WIN_FPC` if the toolchain has different names.
- GNU make and a POSIX shell (`printf`, `realpath`).

The same target name works on a Windows host that has FPC and a C compiler
with suitable overrides (`WIN_CC`, `WIN_FPC`, library search paths), but the
checked configuration is cross-compilation from Linux, verification under Wine and
runs in Windows VMs (see "Verification: 0.5.1").

```sh
make windows-x64                 # -> build/windows-x64/loly.exe
make clean                       # removes build/ (including build/windows-x64)
make                             # Linux release -> build/loly
make check                       # cli_smoke + container_smoke + srep_smoke + api_smoke (Linux)
```

The cross build uses completely separate objects, FPC units and output under
`build/windows-x64/`; it does not touch `build/release/`, `build/debug/` or
`build/loly`.  `make windows-x64` regenerates
`build/windows-x64/loly_win_objs.inc`, which lists the C objects (`{$L ...}`)
and the import/static libraries (`{$linklib mingwex}`, `msvcrt`, `kernel32`,
`gcc`) that `src/fpc/loly.lpr` includes on Windows.  The FPC link uses FPC's
internal linker.  C objects are compiled with the same strict warning set as
Linux (`-std=c99 -Wall -Wextra -Wpedantic -Wshadow -Wstrict-prototypes
-Wmissing-prototypes -Wold-style-definition`) plus:

- `-mcmodel=small`: GCC 14 mingw emits `.rdata$.refptr.<symbol>` COMDAT
  pointer slots for external data symbols in the default model; FPC's
  internal linker does not keep those sections, so small code/data model
  (the binary is well under 2 GiB) emits direct PC-relative references.
- `-D__USE_MINGW_ANSI_STDIO=0`: use the mingw `__ms_vsnprintf` C99-compatible
  wrapper backed by msvcrt instead of `__mingw_vsnprintf` (which pulls in a
  larger libmingwex dependency chain including `atexit`).
- `-fno-strict-aliasing` (same as Linux release).

The produced PE32+ executable imports only Windows system DLLs (`kernel32`,
`msvcrt`, `user32` from FPC RTL plus the C `kernel32`/`msvcrt`
import tables).  No mingw DLLs or external runtime are required.

Windows linking now passes `-k-static -k--no-insert-timestamp` explicitly:
the mingw import/static libraries (`libgcc.a`, `libmingwex.a`, `libmsvcrt.a`,
`libkernel32.a`) are linked statically, no winpthreads runtime is used
(`loly.lpr` includes `cthreads` only on Unix, and its C threads use Win32
APIs), and FPC's internal PE linker writes a zero COFF timestamp
(`Time/Date` displays as 1969-12-31/1970-01-01 depending on the viewer's local
timezone).  `make windows-x64` and `make windows-x64-decoder` import only
`kernel32.dll`, `msvcrt.dll` and `user32.dll`; verify with:

```sh
LC_ALL=C objdump -p build/windows-x64/loly.exe | grep -E 'Time/Date|DLL Name'
LC_ALL=C objdump -p build/windows-x64/loly.exe | \
  awk '/DLL Name:/ {print tolower($NF)}' | sort -u
# kernel32.dll, msvcrt.dll, user32.dll (no libgcc/winpthread DLLs)
```

The generated `build/windows-x64*/loly_win_objs.inc` now stores C object paths
relative to the repository root (`build/.../obj/*.o`) instead of absolute
`realpath()` paths, so the generated file itself is path-independent.

## Static Linux builds

`make static-linux-x64`, `make static-linux-x64-decoder` and
`make static-linux-x86` link the FPC RTL, the C codec objects and glibc/libgcc
fully statically into non-PIE ELF executables (separate build trees under
`build/static-linux-*`, so normal dynamic targets are unaffected):

```sh
make static-linux-x64                  # -> build/static-linux-x64/loly
make static-linux-x64-decoder          # -> build/static-linux-x64-decoder/loly
make static-linux-x86                  # -> build/static-linux-x86/loly (i386 toolchain)
make check_static                      # builds x64 static binaries + file/ldd/selftest + --osrep smoke
```

The embedded OSREP runs on one thread in the static binaries
(`-dOSREP_NO_THREADS`): FPC threads crash with a static glibc.  `--threads`
still applies to the codec, and the OSREP output is the same as with several
threads.

Implementation details:

- FPC links with `-Xt -k--no-pie -Xs` and GNU ld (via FPC's external linker on
  these targets).  glibc 2.34+ static startup expects
  `_dl_relocate_static_pie` (normally provided by `crt1.o`); FPC uses its own
  `si_c.o`, so each static build generates a two-line
  `build/static-linux-*/static_stub.c` -> `static_stub.o` defining that empty
  helper.  The i386 target also passes the 32-bit `crti.o`/`crtn.o` from
  `gcc -m32 -print-file-name=...` (`_init`/`_fini` are missing from FPC's
  generated i386 link script) and uses `-k-lgcc -k-lpthread`.
- C objects use `-fno-pie` plus the usual release/deterministic flags
  (`-ffile-prefix-map`, `-fdebug-prefix-map`, `-fno-ident`).
- `static-linux-x86` is decoder-only by design (same as `linux-x86`); the x64
  static targets are full and decoder-only respectively.
- Verification: `file` reports `statically linked`, `ldd` reports
  `not a dynamic executable` (exit non-zero), `readelf -l` has no `INTERP`
  program header and `readelf -d` reports no dynamic section; the binaries
  run `selftest` (91/91 checks), static x64 full roundtrips a 1 MiB random
  input with `--threads=4` byte-identically, and static x86 decodes a packed
  fixture byte-exactly.
- Caveats: static glibc emits the known linker warning from FPC `cthreads`
  (`Using 'dlopen' in statically linked applications requires at runtime the
  shared libraries from the glibc version used for linking`).  Pthreads work
  because they are built into static libc; optional **shared-library** SREP
  (`libsrep.so` via `dlopen`) is not guaranteed in a static binary and
  inherits glibc's static-`dlopen`/NSS limitations.  The external SREP
  executable path (`fork`/`exec` of `srep`) is unaffected; `loly` itself does
  no network/DNS/user-database lookups, so NSS modules are not involved.
  Static binaries still depend on the kernel/glibc ABI they were built
  against (built here on Debian 13 glibc 2.41).  The I386 static target needs
  32-bit static libc (`libc6-dev-i386`/`gcc-multilib`).

## Reproducible builds (`SOURCE_DATE_EPOCH`)

The Makefile exports `SOURCE_DATE_EPOCH ?= 1797811200`
(`2026-12-21T00:00:00Z`) and applies deterministic flags to every release
C/FPC build:

- C: `-ffile-prefix-map=$(CURDIR)=. -fdebug-prefix-map=$(CURDIR)=. -fno-ident`
  in addition to the existing strict/release flags (mapping normalizes source
  paths in debug info and `__FILE__`).
- FPC: explicit `-Xs` on all release/static targets (so stripping does not
  depend on a host `/etc/fpc.cfg`), `-k-static -k--no-insert-timestamp` on
  Windows (PE timestamp 0), and relative C-object paths in
  `loly_win_objs.inc`.
- Release packaging (`tools/release/make_release.sh`): `umask 022`,
  `LC_ALL=C`, `TZ=UTC0`, staged directories/files normalized to `755`/`644`
  (binaries `755`), every staged entry `touch -d "@$SOURCE_DATE_EPOCH"`;
  Linux archive built as a sorted GNU tar stream (`--sort=name --format=gnu
  --mtime=@$SOURCE_DATE_EPOCH --owner=0 --group=0 --numeric-owner`) piped
  through `gzip -9 -n`; Windows archive built from an `LC_ALL=C sort`ed file
  list with `zip -X -q -D -@`; `SHA256SUMS` uses the fixed explicit artifact
  list under `LC_ALL=C`.  `SOURCE_DATE_EPOCH` must be an unsigned integer;
  ZIP timestamps use the DOS epoch range (1980-2107, so keep the epoch in
  that range), tar/gzip accept the full range and gzip headers always carry
  MTIME 0 with no filename.
- `tools/release/check_repro.sh [--all] [--release] [--keep] [TARGET...]`
  (also `make check_repro`) builds each selected target twice from clean
  source copies in two different absolute paths (`build-a/...` and
  `build-b-with-a-longer-path/...`), with the same `SOURCE_DATE_EPOCH`, and
  requires identical bytes/SHA-256.  Default targets are `linux-x64` and
  `windows-x64`; `--all` adds decoder-only x64/x86, x86 decoder-only and the
  static Linux x64/x86 targets.  `--release` also runs
  `make_release.sh --no-build --dist DIR` in two different absolute paths
  (requiring the six normal `build/` artifacts) and compares the tar.gz, zip
  and `SHA256SUMS`.
- Verification commands:

```sh
make check_repro
tools/release/check_repro.sh --release linux-x64
SOURCE_DATE_EPOCH=1704067200 tools/release/make_release.sh --no-build --dist /tmp/out
```

  WP47 results (same host toolchain: FPC 3.2.2, gcc 14.2.0, mingw-w64 12.0,
  GNU ld/binutils; see the WP47 verification section for hashes): default
  `make check_repro` **PASS** for `linux-x64` and `windows-x64`; `--release`
  **PASS** for `loly-0.0.0-repro-linux.tar.gz`, `loly-0.0.0-repro-windows.zip`
  and `SHA256SUMS`; custom `SOURCE_DATE_EPOCH=1704067200` produced 2024-01-01
  zip timestamps and 2023-12-31 19:00 local tar display (2024-01-01 UTC) with
  gzip header MTIME 0.

Limitations: bit-for-bit identity is verified for the same OS/toolchain
versions (different gcc/FPC/mingw-w64/binutils versions or distro-patched FPC RTL
objects can change code/headers, e.g. GCC version strings or linker layouts);
the binaries themselves currently embed no timestamp (no `__DATE__`/`__TIME__`
in sources) so they do not vary with `SOURCE_DATE_EPOCH`, while archive
metadata does.  Static targets are covered by `--all`; cross-distribution
signature/attestation is out of scope.  `dist/SHA256SUMS` lists SHA-256 for
every directly downloadable binary and both archives (fixed order); verify
with `(cd dist && sha256sum -c SHA256SUMS)`.  No signing key or signature is
required now; optional future provenance could use unsigned GitHub artifact
attestations or detached signatures without changing build inputs.

## CI matrix (`.github/workflows/ci.yml`)

No repository secrets are required; actions are pinned to `actions/checkout@v4`
as before; only public apt/Homebrew packages are installed.

| job | runner | coverage |
|---|---|---|
| `linux-x64` | `ubuntu-latest` | `setup_fpc.sh` (FPC 3.2.4), release `make`, `make check`, `compat_smoke` (277), debug+selftest, decoder differential fixtures (112/112), x64 decoder-only selftest, static x64 + `check_static` |
| `windows-x64` | `ubuntu-latest` | apt `mingw-w64` + `setup_fpc.sh` (FPC 3.2.4), optional Wine step (`continue-on-error`); builds `windows-x64` + `windows-x64-decoder`; checks `Time/Date` and DLL import whitelist via `objdump -p`; Wine selftest if `wine` is available |
| `linux-windows-x86-decoder` | `ubuntu-latest` | adds i386 arch, `gcc-multilib libc6-dev-i386 libc6:i386 mingw-w64`, optional Wine (`wine wine32:i386`, `continue-on-error`); `tools/toolchain/setup_fpc.sh`; builds `linux-x86`, `windows-x86`, `static-linux-x86`; Linux x86 selftest + static `file`/`ldd` + `loly32.sh` differential fixtures; imports check + Wine selftest for `windows-x86/loly.exe` if Wine is available |
| `repro-static` | `ubuntu-latest` | apt `mingw-w64` + `setup_fpc.sh`; `make check_repro` (two-path Linux+Win64 build comparison) and `make check_static` |
| `macos` | `macos-latest` | `brew install gcc` + `setup_fpc.sh` (official FPC 3.2.4 package); host `make` (uses Homebrew GCC if present) + `./build/loly selftest`; note Apple Silicon runner assumption and local Linux-untested status above |

The workflow keeps the existing Linux job's steps and adds the broader
platform/reproducibility jobs; it has been syntax-checked with PyYAML locally
(no `actionlint` installed on the verification host).

## Decoder-only build mode (`LOLY_DECODER_ONLY`)

The decoder-only targets (`linux-x86`, `windows-x86`, `linux-x64-decoder`,
`windows-x64-decoder`) build the same FPC CLI/safety layer and C decoder with
two compile-time defines, in separate build directories:

- **C (`-DLOLY_DECODER_ONLY`)**: only the decoder modules are compiled —
  `loly_dec.c`, `lolz_common.c`, `lolz_framing.c`, `lolz_lz.c`,
  `lolz_models.c`, `lolz_ldmf.c`, `lolz_rans.c`, `lolz_tables.c` — plus the
  tiny stub `src/c/loly_dec_only.c`.  The encoder modules (`loly_enc.c`,
  `lolz_enc_*.c`) and all thread workers are omitted; no pthread/winpthreads
  runtime is needed (on Win32 the resulting binary imports only the normal
  Windows system DLLs).  The full build excludes `loly_dec_only.c` and keeps
  compiling every other `src/c/*.c` automatically.
  - `loly_codec_capabilities()` returns `LOLY_CAP_DECODE | LOLY_CAP_INSPECT`
    (`5`, no `LOLY_CAP_ENCODE`); the full build still returns `7`.
  - `loly_encode()` is the stub in `loly_dec_only.c`: it zeroes `stats` when
    the struct is valid and returns `LOLY_ERR_NOT_IMPLEMENTED` (`4`) with the
    message `encoder is not available in this decoder-only build`.
- **FPC (`-dLOLY_DECODER_ONLY`)**: commands and behavior:
  - `x`, `t`, `info`, `list`, `selftest`, `--help`/`-h`, `--version`/`-V`
    work normally (including `.llyc` v1/v2/v3 container verification and
    extraction with the documented metadata subset, and `x --no-metadata`);
    full-build output is byte-identical when the define is absent.
    Split-volume reading (`x`/`t`/`info`/`list` on contiguous `.001`, `.002`,
    ... raw or `.llyc` v2/v3 part sets) is also available in decoder-only
    builds: the sequential streaming decoder
    (`loly_decode_stream`/`loly_inspect_stream` in `loly_dec.c`) and the
    FreePascal `loly_parts` reader compile into every decoder-only target
    (creation `a --split` remains unavailable with the encoder).
  - `a` and `bench` are refused before any input/output work:
    `ERROR: command "a" requires the encoder, which is not included in this
    decoder-only build` (or `"bench"`), exit code `1` (same mapping as
    `LOLY_ERR_NOT_IMPLEMENTED`).  Argument parsing/validation is otherwise
    unchanged (unknown options and out-of-range values still exit `2`;
    `a --help` still prints help and exits `0`).  With `--json`, the refusal
    is the stderr `ERROR:` line only — no JSON object or summary is emitted
    because no file processing starts.
  - `compat pack` (including the no-argument banner invocation, explicit
    `loly compat pack ...`, and `argv[0]` aliases that select pack mode such
    as `lolz_x64.exe`) is refused with
    `ERROR: compat pack (compression) is not available in this decoder-only
    build`, exit code `1`.  `compat --help` and `compat --version` still work
    (and mention the decoder-only build).  `compat unpack`, CLS.ini parsing,
    and `cls-lolz_x86.exe` / `cls-lolz_x64.exe` aliases work normally.
  - `--help` adds a
    `build: decoder-only (capabilities: decode, inspect; a/bench and compat
    pack unavailable)` line; `--version` prints
    `capabilities: decode inspect`, appends `(decoder-only)` to the build
    line and adds `features: decoder-only (decode + inspect; no encoder)`.
    `selftest` reports `codec capabilities: 5` and runs all 91 checks
    (including OSREP/container checks; 40 safety checks predate 0.3.0).  Compat `--version`/`--help` add the decoder-only notes.
- **x64 decoder-only variants**: `linux-x64-decoder` uses the host `fpc`/`gcc`
  and `windows-x64-decoder` reuses the Win64 cross toolchain and flags; both
  add the two decoder-only defines and get their own
  `build/linux-x64-decoder/` and `build/windows-x64-decoder/` trees.  They
  need no i386 toolchain.

## Split volumes (0.4.0 wave 2, WP45)

- **Where**: `a --split=SIZE` and automatic contiguous `.001`, `.002`, ...
  part reading for `x`/`t`/`info`/`list` are implemented in the shared FPC
  layer (`loly_parts.pas`, `loly_commands.pas`, `loly_sys.pas`) and the C
  codec (`loly_dec.c` streaming reader; C ABI additive functions
  `loly_decode_stream`/`loly_inspect_stream`, existing ABI structs unchanged).
  Raw streams are decoded without materialising the whole split stream in
  memory; container reads seek across part boundaries with the multi-part
  reader. No codec/format change.
- **Decoder-only**: every decoder-only target (`linux-x64-decoder`,
  `windows-x64-decoder`, `linux-x86`, `windows-x86`) builds the same split
  reader and streaming decode/inspect entry points and can read split raw
  streams and split `.llyc` v2/v3 containers (OSREP-filtered ones too, with
  v3 metadata restored on extraction); creation
  `a --split` is refused as part of the encoder-only `a` command. `--split`
  is parsed/validated in every build (usage error on non-`a` commands).
- **Streaming integration**: stdin `-` spooling and `-o -` stdout for
  `a`/`x`/`t`/`info`/`list`/`bench` (Win32 binary `ReadFile`/`WriteFile`
  handles on Windows) work in every build; stdin input `-` is supported with
  `a --split=SIZE` when the output is a regular base (`-o PATH` or
  `--output-dir=DIR`, spooled then split). `--split` with `-o -`/stdout is
  rejected as a usage error (exit 2), container output to stdout is rejected
  (exit 2), and split raw input to `x -o -` decodes sequentially across parts
  through the streaming decoder. Stdin remains a single spooled file (split
  part sets are auto-detected only for named `.001` paths).
- **Verified in this worktree**: Linux x64 full (`make clean && make`,
  `make check`: cli_smoke **503** checks incl. streaming+split interaction,
  container_smoke **493** checks, srep_smoke **516** checks (up to 521 with
  timing-dependent cancellation-progress checks), api_smoke 19); decoder diff
  112/112; compat 277; Linux x64 decoder-only split raw + container roundtrip
  and selftest (91/91, including WP46 stdin naming and WP44 metadata checks); Windows x64
  `make windows-x64` + Wine selftest/split/stdin/stdout check; Windows x64 decoder-only, Linux x86 and
  Windows x86 builds compile; 48 malformed/edge fixtures split into 7-byte
  parts match single-file decode exit/messages.
## i386 (32-bit) toolchain for `linux-x86` and `windows-x86`

The 32-bit targets use `ppc386` and the i386 RTL units of the same FPC 3.2.4
toolchain as every other target (`tools/toolchain/setup_fpc.sh`; layout,
prerequisites and pitfalls in `tools/toolchain/README.md`).  The Makefile
derives `X86_FPC`, `X86_LINUX_RTL` and `X86_WIN32_RTL` from
`LOLY_FPC_TOOLCHAIN`; they, `X86_CC` and `X86_WIN_CC` can also be overridden
directly.

```sh
tools/toolchain/setup_fpc.sh
make linux-x86 windows-x86
```

Compiler and link flags used by the Makefile:

- **Linux i386**: C with `gcc -m32 ... -DLOLY_DECODER_ONLY` (repository
  warning set, `-O3 -g -fno-strict-aliasing -fstack-protector-strong
  -D_FORTIFY_SOURCE=2`); FPC with
  `ppc386 -n -Tlinux -Pi386 -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa -Xs
  -dLOLY_DECODER_ONLY -Fu<RTL_LINUX>` and `-k<obj>` for each C object.  The
  link needs the 32-bit libgcc directory
  (`-Fl$(dirname $(gcc -m32 -print-libgcc-file-name)) -k-lgcc`) for 64-bit
  helper routines and `-k-lpthread` for FPC's `cthreads` unit; the resulting
  ELF32 executable dynamically links only `libc.so.6` (i386), and is stripped
  (`-Xs`).
- **Windows i386**: C with `i686-w64-mingw32-gcc ... -DLOLY_DECODER_ONLY
  -fno-strict-aliasing -D__USE_MINGW_ANSI_STDIO=0` (`-mcmodel=small` is
  x86-64-only and is not passed); FPC with
  `ppc386 -n -Twin32 -Pi386 -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa -Xs
  -dLOLY_DECODER_ONLY -Fu<RTL_WIN32>`.  `build/windows-x86/loly_win_objs.inc`
  is regenerated like the Win64 one, with `mingwex`, `msvcrt`, `kernel32` and
  `gcc` static/import libraries and the decoder C objects (`{$L ...}`).
  `-Xs` is required because FPC 3.2.x's internal PE linker otherwise crashes
  with an `EAccessViolation` while writing COFF symbols for the i386 C
  objects; the output is a stripped PE32 i386 console executable importing
  only `kernel32.dll`, `msvcrt.dll` plus the FPC RTL's
  `user32.dll` — no mingw or winpthreads DLL.  `ppc386` must be invoked with
  `-n` (ignore the host x86_64 `/etc/fpc.cfg`) and an explicit `-Fu` RTL path.
- **Portability of the FPC layer on Win32**: `loly_sys.pas` and
  `loly_compat.pas` already select their `{$ifdef WINDOWS}` paths for both
  Win64 and Win32 (wide Win32 file APIs, CRT descriptors via
  `_open_osfhandle`, `SetConsoleCtrlHandler`, `PATH` semicolon/`.exe`
  resolution, etc.; no `BaseUnix` on Windows).  The C/FPC ABI struct sizes
  and offsets were checked on both i386 targets and match the mingw C
  compiler (`TlolyError` 264, `TlolyInput` 32, `TlolySink` 16,
  `TlolyProgress` 56 (ABI 2: original 32-byte prefix plus appended
  `total_input`, `processed_input`, `pass`, `pass_count`), `TlolyCodecStats` 48, `TlolyDecOptions` 48,
  `TlolyStreamInfo` 312, `TlolyEncOptions` 116 on Linux / 120 on Win32).
- **Differential test wrapper**: `tests/decoders/loly32.sh` invokes
  `build/linux-x86/loly x -q -f -o "$2" "$1"` for
  `tests/run_diff.sh -- tests/decoders/loly32.sh`.

## FPC Windows OS layer (`src/fpc/loly_sys.pas`)

`loly_sys` keeps the same interface on Unix and Windows; `loly_commands` and
`loly_compat` use only its portable helpers (`ReadFd`, `CloseFd`,
`CurrentPid`, `EntryIsRegularFollowing`, `TryMkdirNew`, `RemoveFileQuiet`,
`RemoveDirQuiet`) plus `loly_sys` path/atomic operations.  FreePascal range,
overflow, stack and I/O checks (`-Cr -Co -Ct -Ci -Sa`) stay enabled on Win64
and on the Win32 decoder-only build.

- **Clocks**: `MonoUs` uses `QueryPerformanceCounter` /
  `QueryPerformanceFrequency` (monotonic, microsecond result) and falls back
  to `GetTickCount64 * 1000`.  (Linux uses `gettimeofday`.)
- **TTY detection**: `StdErrIsTTY` uses `isatty(2)` on POSIX and
  `GetConsoleMode(GetStdHandle(STD_ERROR_HANDLE), ...)` on Windows; the
  progress display uses it to choose between `--progress=auto` enabling, the
  ASCII bar on a console, or plain periodic lines when redirected.
- **Checked input**: `OpenInputFile` validates the name (non-empty, no NUL),
  rejects directories via `GetFileAttributesW`, opens with
  `CreateFileW(GENERIC_READ, FILE_SHARE_READ|WRITE|DELETE, OPEN_EXISTING)`,
  verifies `GetFileType = FILE_TYPE_DISK`, not a directory, non-negative
  64-bit size from `GetFileInformationByHandle`, then converts the Win32
  handle to a CRT descriptor with `_open_osfhandle(... _O_RDONLY|_O_BINARY)`
  and `_setmode(_O_BINARY)`.  The C core (`_read` on Windows) and the FPC
  compare sink (`ReadFd` -> `_read`) share that binary CRT descriptor.
- **Atomic output**: `AtomicBegin` creates `.loly-tmp-<pid>-<seq>` with
  `CreateFileW(CREATE_NEW)` opened with read/write/delete sharing (so encoder
  round-trip verification can open the temp for reading while the writer
  handle is alive); `AtomicWrite` loops `WriteFile`; `AtomicCommit` calls
  `FlushFileBuffers` unless `--no-sync`, closes the handle, then publishes:
  - without `-f`: `MoveFileExW(tmp, dest, MOVEFILE_WRITE_THROUGH)` (no
    `MOVEFILE_REPLACE_EXISTING`), so an existing destination fails with
    `ERROR_FILE_EXISTS`/`ERROR_ALREADY_EXISTS` -> the clean
    `output already exists (use -f to replace)` error;
  - with `-f`: `MoveFileExW(tmp, dest, MOVEFILE_REPLACE_EXISTING |
    MOVEFILE_WRITE_THROUGH)`.
  Any failure closes and deletes the temporary; the temp is unregistered only
  after successful publish.  `--no-sync` skips both `FlushFileBuffers` and
  `MOVEFILE_WRITE_THROUGH`.  Windows has no portable directory fsync;
  `SyncDirectoryOf` is a no-op (file data flush + write-through rename cover
  durability as far as Win32 exposes it).
- **Stale temp cleanup (`--clean-temps`)**: enumerates `.loly-tmp-*` with
  `FindFirstFileW`/`FindNextFileW`, accepts only names matching
  `.loly-tmp-<digits>-<digits>` that are regular files or real directories
  (staging directories left by extraction), rejects reparse points
  (symlinks/junctions) and device entries, requires mtime older than one hour
  and not in the future, skips the current pid, and checks liveness with
  `OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION)` + `GetExitCodeProcess`
  (`STILL_ACTIVE`); `ERROR_ACCESS_DENIED` is treated as alive. Regular stale
  files are deleted with `DeleteFileW`; stale staging directories are removed
  recursively with the shared `RemoveTreeQuiet` (nested reparse points are
  unlinked, never followed; contents of a matching stale directory are removed
  with it).  Windows has no effective-uid check: any matching stale file or
  staging directory the user may delete in that directory is removed (also
  listed as a limitation below).  Unix applies the same name/mtime/pid rules
  plus `lstat`-based no-symlink and effective-uid ownership checks.
- **Signals / stop**: `InstallSignalHandlers` installs a
  `SetConsoleCtrlHandler` routine: `CTRL_C_EVENT` maps to signal 2 (exit
  130), `CTRL_BREAK_EVENT`, `CTRL_CLOSE_EVENT`, `CTRL_LOGOFF_EVENT` and
  `CTRL_SHUTDOWN_EVENT` map to signal 15 (exit 143).  The handler sets the
  stop flag and returns TRUE so the normal cleanup path runs (the progress
  callback cancels the codec, temporaries are deleted, then `Halt(128+sig)`).
  There is no SIGHUP equivalent; hard termination (`TerminateProcess`, kill,
  console-close timeout) cannot run cleanup and may leave a stale temp for
  `--clean-temps`.
- **Text, arguments and environment** (0.5.1): every `string` in the program is
  UTF-8.  Arguments come from `GetCommandLineW`, split with the quoting rules of
  the FPC 3.2.2 startup code, and environment variables are read through the wide
  API.
- **Paths and encoding**: `string` arguments are converted to UTF-16 with
  `MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, ...)` and fall back to
  the system ANSI code page (`CP_ACP`) when the bytes are not valid UTF-8
  (matching FPC ANSI `ParamStr` bytes).  `/` is normalized to `\` for Win32
  APIs.  Paths returned by the OS (module path, find results, full paths) are
  encoded back as UTF-8, matching FPC's `DefaultFileSystemCodePage = UTF8` on
  Windows.  ASCII paths are identical in both conventions.  Limits: embedded
  NUL is rejected; non-UTF-8 names are interpreted as ANSI; no automatic
  `\\?\` long-path prefix and standard Win32 path length limits apply.
- **Path identity and types**: `PathKey` uses `GetFullPathNameW` + ASCII
  lowercase; `SameFilePath` compares path keys and, if different, file
  identity by volume serial number and 64-bit file index from
  `GetFileInformationByHandle`.  `EntryExists`/`EntryIsDirectory` use
  `GetFileAttributesW`; `EntryIsRegularNoFollow` excludes directories,
  reparse points and devices; `EntryIsSymlinkNoFollow` recognizes
  `IO_REPARSE_TAG_SYMLINK` and mount-point reparse tags via
  `FindFirstFileW` (dangling symlinks are a best-effort case on Win32).
  With `-f`, replacing an existing read-only destination may be refused by
  `MoveFileExW` (Unix `rename` only needs directory permission); file
  attributes/ACLs are not copied onto the new output.
- **argv0 and compatibility**: `RawArgv0` uses `System.argv[0]` when present
  (Win32 and Win64 FPC provide it; checked under Wine) and `ParamStr(0)` otherwise.
  Copying/renaming `loly.exe` to `lolz_x64.exe`, `cls-lolz_x64.exe` etc. (or
  using symlinks) selects the legacy grammar; `CLS.ini` discovery uses the
  alias's directory (Windows `PATH` separator `;` and `.exe` suffix are
  handled in `ResolveExePath`).  The CLS named Win32 events/mappings transfer
  mode is still recognized and cleanly rejected in file-mode-only builds
  (same as Linux; see `docs/compat.md` §4); a native Windows CLS transfer
  worker/DLL remains future work.
- **Console output**: `loly.lpr` sets `SetTextLineEnding(Output/StdErr,
  #10)` on Windows so redirected help/JSON/info/list output is byte-identical
  to Linux (LF).  Decoded/encoded bytes on disk are always binary-exact.
  Redirected output is raw UTF-8; console output goes through `WriteConsoleW`.
  The console code page or font may still show some characters as `?`.

### Windows container metadata (v3)

`loly a --metadata=basic` / `--metadata=full` and v3 extraction are compiled
into the Windows x64/x86 full and decoder-only targets using the same FPC
safety layer (`loly_sys` Windows branch; no BaseUnix):

- **mtime**: read from `GetFileInformationByHandle` (`ftLastWriteTime`,
  100ns FILETIME units) and applied with `SetFileTime` on a
  `FILE_WRITE_ATTRIBUTES` handle opened with `FILE_FLAG_BACKUP_SEMANTICS` so
  directories work; stored nanosecond values are truncated to 100ns
  precision on Windows (`nsec div 100`), timestamps before 1970 are not
  represented and are skipped with a best-effort warning on restore.
- **mode**: Windows has no POSIX rwx bits. Creation maps `FILE_ATTRIBUTE_
  READONLY` to `0444`/`0555` (read-only file/dir) and otherwise to
  `0666`/`0777`; restoration applies/clears the read-only attribute only
  (`SetFileAttributesW`, preserving other attributes). Executable bits and
  sticky/setgid/setuid semantics are not available on NTFS; a Linux-created
  mode is stored/validated in the manifest and only its write-bit read-only
  intent is applied on Windows.
- **owner / xattr**: POSIX numeric uid/gid and `user.*` xattrs are not
  stored by the Windows writer (`metadata_features` omits those bits) and
  are ignored best-effort on extraction of a Unix-created container
  (`lchown`/`setxattr` are no-ops/false on Windows). Malformed owner/xattr
  metadata in a foreign container is still rejected structurally during
  parsing.
- **hardlinks**: NTFS identity is read from `BY_HANDLE_FILE_INFORMATION`
  (volume serial + 64-bit file index, link count >= 2, both not zero) and
  entries are created with `CreateHardLinkW`; if linking fails (e.g.
  non-NTFS filesystem) extraction falls back to the documented verified
  content copy. `full` on Windows records `mtime`, `mode` and `hardlink`
  features.
- **symlinks**: Windows creation still treats reparse points as symlinks and
  skips them with a warning (`full` omits the symlink feature on Windows).
  Extracting a Unix-created `full` container skips its symlink entries with
  a `WARNING:` and does not attempt `CreateSymbolicLinkW` (which needs
  privileges); validated targets are never followed. Hardlink/symlink
  inode identity or merge-target checks for symlinks are Unix-only in
  practice because no symlink entry is created on Windows.
- **staging/publish**: same atomic directory rename/merge paths as Unix;
  directory read-only attributes/modes are applied after children, staging
  cleanup clears read-only attributes where possible before `RemoveTreeQuiet`.

#### Wine 10 notes

The v3 `basic` roundtrip is verified under Wine 10 (`WINEPREFIX` isolated;
`loly.exe a --metadata=basic`, Linux `list`/`t`/`x`, and Windows `x` of a
Linux-created v3 container): content and 100ns-aligned mtimes roundtrip.
Wine/Z:-drive caveats: host Unix symlinks may appear to the Windows build as
ordinary files or hardlinks (so Wine stores them as such instead of skipping
them); `mode` restoration on the host shows Wine/NTFS semantics rather than
the Linux POSIX bits; POSIX owner ids and xattrs are not restored; Windows
symlink/reparse-point creation is not attempted. Real Windows NTFS
symlink/ACL behavior is not covered by Wine.

## C codec core portability (`src/c/`)

Codec algorithms and tables are unchanged.  Portability changes are limited
to OS glue:

- `src/c/lolz_port.h` (new, header-only `static inline`): mutex, thread
  create/join, CPU count and monotonic microseconds.
  - POSIX: `pthread_mutex_*`, `pthread_create/join`, `sysconf(_SC_NPROCESSORS_ONLN)`,
    `clock_gettime(CLOCK_MONOTONIC)`.
  - Win64: `CRITICAL_SECTION`/`InitializeCriticalSectionAndSpinCount`,
    `_beginthreadex` + a small trampoline (CRT-safe per-thread state) and
    `WaitForSingleObject`/`CloseHandle`, `GetSystemInfo`,
    `QueryPerformanceCounter/Frequency`.
- `lolz_enc_stream.c`: `mtt0` per-thread streams and `mtt1` work-stealing
  workers use `lolz_mutex` / `lolz_thread`; the shared progress/cancel mutex,
  worker error propagation and deterministic joins keep the Linux semantics
  unchanged.  `lolz_num_cpus()` replaces `sysconf`.
- `loly_dec.c` / `loly_enc.c`: monotonic timing uses `lolz_mono_us()`.
  `loly_dec.c` also implements `loly_decode_stream` / `loly_inspect_stream`,
  a sequential reader callback path used for split volumes; it is portable C
  (calls the FPC callback which reads parts with CRT descriptors) and is
  compiled in full and decoder-only builds. Container split reading and the
  split staged writer in `src/fpc/loly_parts.pas`/`loly_commands.pas` use the
  same `ReadFd`/`SeekFd`/`OpenInputFile` and `Atomic*`/`PublishFile` OS layer
  on Unix and Windows (UTF-16 paths, no symlinks/reparse points followed for
  parts, stale split parts removed only as regular no-follow files on force).
- `lolz_common.c`: `LOLY_IN_FD` input reads use `read()` on POSIX and
  `_read()` (`<io.h>`) on Win32, clamping the request to `0x7fffffff`; the
  FPC layer supplies binary CRT descriptors.  `LOLY_IN_PATH` still uses
  `fopen()` (ANSI code page on Windows; the CLI always uses
  `LOLY_IN_FD`).  `LOLY_IN_BUFFER`, `LOLY_IN_FILE`, sink callbacks, progress
  and cancellation are portable C.
- Decoder-only builds (`-DLOLY_DECODER_ONLY`) compile only the decoder C
  modules plus `loly_dec_only.c`; the encoder threading modules are omitted,
  so Win32 decoder-only executables need no winpthreads runtime and only call
  `lolz_mono_us()` (`clock_gettime` on POSIX / `QueryPerformanceCounter` on
  Windows).  Full builds and their thread/mutex implementation are unchanged.

## Verification: 0.6.0 (2026-12-22, speed, threads and output)

Final 0.6.0 tree:

- **Linux**: `make check` (CLI 618, container 832, srep 516, API 19, regress),
  compat 277, `check_static` and `check_repro --all` (9 targets) passed; all
  builds without compiler warnings; selftest 101 checks on each.
- **Original unpacker** (under Wine): decoded byte-exact every new stream tried
  (46 streams), including multi-stream and `--lmode=1` ones.
- **Sanitizers**: ThreadSanitizer and ASan/UBSan runs of the C encoder with
  parallel passes and several streams, cancellation at many points,
  `--lmode=1` and injected thread-creation failures reported nothing.
- **Windows** builds pass `selftest` under Wine and import only `kernel32`,
  `msvcrt` and `user32`.
- **Windows 10 and 7** (8 CPUs): the x64 encoder's output was byte-identical to
  Linux in 7 cases (levels 1, 2, 3 and 5; two automatic streams;
  `--threads=4`; `--lmode=1`); x64, x64 decoder-only and x86 decoder-only
  decoded the Linux streams; in a console window the bar redrew on one line
  with the time left.
- **XP** (x86 decoder): selftest 101 and decoding of the same streams.

Checked earlier on the same day, before the speed changes, and not repeated on
the final binaries: progress on a pseudo-terminal at 40, 80 and 200 columns,
Ctrl+C mid-progress, redirected progress; `--json` lines and exit codes against
the 0.5.2 binary; on Windows 10, decoding of a container with a non-ASCII name,
error texts and Ctrl+C in a console window (CJK characters show as boxes with
the default font); on XP the bar in a cp437 console.  In particular, Ctrl+C
while several encoder threads run was tried on Linux but not on real Windows
with the final binaries.

## Verification: 0.5.2 (2026-12-22, Linux and real Windows VMs)

SHA-256 in C (added after the extraction-limit verification): `selftest` now has
92 checks. It passed on Linux x64, x64 debug, Linux i386, the static builds, the
three Windows builds under Wine and the x86 decoder on real Windows XP; digests
match `sha256sum` and containers are byte-identical to those of 0.5.1. The SHA-NI
path (Linux x86-64) was exercised only under `qemu-x86_64 -cpu max`.

Run on the 0.5.2 changes before the version number was bumped.

- **Linux**: `make check` (CLI 574, container 832, srep 521 with the two real SREP
  roundtrips skipped, API 19, regress), `check_static` and compat 277 passed.  A
  4.8 GB container extracted byte-identical with the x64 build and the x86 decoder.
  A 2.2 GB filtered entry extracted on x64; x86 refused it cleanly.  Forged sizes and
  full or 1 MiB tmpfs destinations were refused without partial or temporary files.
  The full-disk tests need user namespaces and are skipped where unavailable.
- **Windows 10 and 7** (x64 full, x64 decoder-only, x86 decoder-only): extraction above
  256 MiB without options, `t`, the explicit cap, a UNC destination, a full virtual
  disk and a forged huge size behaved.  NTFS and FAT32 virtual disks as drive letter
  and mounted folder were checked on Windows 10 only.
- **XP** (x86 decoder): a 300 MB raw stream and container extracted without options;
  `t`, `-n`, the explicit cap and a forged 50 GB refusal behaved.  A full disk was not
  tested.  All 158 imports of the x86 binary exist in the XP DLLs (new:
  `GetDiskFreeSpaceExW`).
- **macOS**: not compiled locally; it uses the FreePascal runtime's `DiskFree`.
- After the version bump, on Linux: `make check` (same counts) and compat 277
  passed.

## Verification: 0.5.1 (2026-12-22, real Windows VMs and Wine 10)

Windows VM runs used the 0.5.1 changes before the version number was bumped.

- **Windows 10 and 7**: x64 full, x64 decoder-only and x86 decoder-only; **XP**:
  x86 decoder-only.  `selftest` **91/91**.
- Linux-made streams, plain and OSREP containers and split volumes: decoded bytes
  and extracted trees (names and content) matched Linux.  stdin/stdout, including
  a non-ASCII TEMP directory.
- Redirected info, list and `--json` output with non-ASCII names was
  byte-identical to Linux, apart from expected errors and the lower capability
  count of decoder-only builds.
- x64 encoder output matched Linux: streams (default, L4, L5), a 17 MiB file and
  containers with and without OSREP created from non-ASCII paths.  Compat pack and
  unpack passed.
- Argument quoting: a random command-line comparison against `ParamStr`
  (3000 lines) gave 0 mismatches for x64 and x86 on Windows 10 and 7 and for x86
  on XP.
- **XP**: the imports of the x86 decoder exist in XP's `kernel32`, `msvcrt`,
  `user32` and `oleaut32`; `--progress=always` prints progress.  The 0.5.0 x86
  decoder does not load there.
- **Console**: Windows 10 showed Japanese text correctly; XP and 7 with the cp437
  console showed characters outside that code page as `?`.
- After the version bump, on Linux/Wine: all nine targets built, `selftest` 91/91
  on the six release binaries, `make check` (CLI 535, container 828, srep 521 with
  the two real SREP roundtrips skipped, API 19, regress), compat 277,
  `check_static` and `tools/release/check_repro.sh --all` (9/9) passed.

## Verification: 0.5.0 (2026-12-22, Wine 10)

- Release, static Linux x64, Linux x86, Windows x64/x86 (full and decoder-only
  variants as built by the Makefile targets) compiled without warnings and passed
  selftest (91/91 on seven builds).
- `tools/release/check_repro.sh --all`: PASS for all 9 targets.
- Original-packer streams decoded byte-exact by the Linux x64, linux-x86 and
  windows-x64 decoder builds; Windows and Linux encoder output identical (54/54).
- `tests/regress/run.sh` passes on Linux (also with the original unpacker) and the
  full Windows x64 build; on a decoder-only build it stops at its encode step.
- Not covered: native Windows VMs.

## Verification: 0.4.0 (2026-12-21, merged main)

Environment: host x86_64 Linux (Debian 13), FPC 3.2.2, GCC 14.2, mingw-w64 12.0,
GNU ld/binutils, local i386 toolchain, Wine 10 (`WINEDEBUG=-all`) for the Windows
binaries; macOS CI not executed locally.

- **Targets built**: all six normal targets (`linux-x64` full, `windows-x64` full,
  `linux-x64-decoder`, `windows-x64-decoder`, `linux-x86`, `windows-x86`) and the
  three static Linux targets (`static-linux-x64` full, `static-linux-x64-decoder`,
  `static-linux-x86`); decoder-only targets include split-volume reading, v3 metadata
  extraction and embedded OSREP v7/v6 decode, and refuse encoding (`a`/`bench`/compat
  pack).
- **Linux test suites (merged main)**: CLI smoke **503**, container smoke **828**
  (Linux + Wine + decoder-only; ~800 without the Windows/Wine container checks),
  srep smoke **521** (516 without the decoder-only binary; real external SREP
  skipped in the merge suite), api smoke **19**, compat
  **277**, decoder differential **112/112**, selftest **91**. Container smoke includes
  v1/v2/v3 metadata, entry-selection globs, split volumes (raw + container + decoder-
  only), stdin/stdout streams and malformed/symlink/hardlink safety cases.
- **Windows under Wine 10**: `windows-x64/loly.exe`, `windows-x64-decoder/loly.exe`
  and `windows-x86/loly.exe` pass `selftest` **91/91** each; v3 `basic`/`full` and
  split-container roundtrips verified (Linux/Windows interop as documented in the WP44
  and WP45 sections); Windows x64/x86 binaries import only system DLLs
  (`kernel32`, `msvcrt`, `oleaut32`, `user32`); PE timestamps are zero. Real Windows
  VM (7/10/x86) runs remain unperformed; verification is under Wine 10 on Linux.
- **Static/reproducible builds**: `make check_static` and `make check_repro` /
  `tools/release/check_repro.sh --all --release` PASS across all **9 target pairs**
  and release packaging artifacts on the host toolchain (`SOURCE_DATE_EPOCH` default
  `1797811200`); static binaries are non-PIE ELF executables; see the WP47 section
  below for hashes and caveats (static glibc `dlopen`/NSS warning; optional
  `libsrep.so` loading not guaranteed in static binaries).
- **CI (`.github/workflows/ci.yml`)**: 5 jobs — `linux-x64`, `windows-x64`,
  `linux-windows-x86-decoder`, `repro-static`, `macos`. The workflow was syntax-
  checked locally; GitHub runner execution (notably the macOS Homebrew FPC job) is
  best-effort and unverified locally.
- **OSREP/SREP verification**: real external SREP executable roundtrips verified
  separately in WP43 — Windows `srep.exe` SREP 3.95 under Wine 10 with
  `windows-x64/loly.exe` and Linux SREP 3.96 (`srep64`, **541 checks**); SREP 3.93a
  warns and passes. Test-only fake `libfakesrep.so`/`libfakesrep.dll` verified shared-
  library loading/params/error cleanup; real upstream `libsrep.so`/`srep.dll` runtime
  remains unverified, and an in-process library call cannot be interrupted mid-call.
  Embedded OSREP v6 modes/params and v7 default verified in WP43; decoder-only builds
  decode both.
- **Benchmarks (measured with 0.3.0 codec, unchanged in 0.4.0)**: 35-case campaign
  (245/245 exact, 32/32 original decode, 49/49 acceptance) and 34-case filter
  benchmark; see `docs/BENCHMARKS.md` and `docs/FILTERS-BENCH.md`.

## Verification: WP47 builds, static, reproducibility, CI (2026-12-21, pre-release worktree)

Environment: isolated worktree `/tmp/loly-wp47` (branch `wp47-builds-ci`,
base `e52ba0f`), host x86_64 Linux (Debian 13), FPC 3.2.2
(`3.2.2+dfsg-46`), GCC 14.2.0-19, mingw-w64 12.0, GNU ld/binutils, Wine 10
(`WINEPREFIX=/tmp/loly-wp47-wine`, `WINEDEBUG=-all`) and the local i386
toolchain at `/mnt/IA_LAB/agentes/loly/toolchain/i386`.

- **Clean builds**: `make clean && make` (Linux x64 release),
  `make debug` + selftest, `make windows-x64`, `make windows-x64-decoder`,
  `make linux-x64-decoder`, `make linux-x86`, `make windows-x86`,
  `make static-linux-x64`, `make static-linux-x64-decoder` and
  `make static-linux-x86` all succeeded with no C warnings (FPC emitted its
  usual informational inline notes; static links emit glibc's known
  `dlopen` warning from `cthreads`).  `make check_static` passed.
- **Tests** (Linux release build): `make check` -> `cli_smoke` **216 checks**,
  `container_smoke` **396 checks**, `srep_smoke` **505 checks** (external
  SREP executable and shared-library tests skipped without env);
  `tests/cli/compat_smoke.sh` -> **277 checks**; `tests/run_diff.sh --
  tests/decoders/loly.sh` -> **112/112 passed, 0 failed**; all selftests
  report **80 checks passed, 0 failed** (`build/loly`, static full,
  static x64 decoder, static x86 decoder).
- **Windows under Wine 10**: `build/windows-x64/loly.exe` (capabilities 7),
  `build/windows-x64-decoder/loly.exe` (5) and `build/windows-x86/loly.exe`
  (5) all report `selftest: 80 checks passed, 0 failed`.  PE inspection
  (`LC_ALL=C objdump -p`) shows `Time/Date` zero (epoch) and imports only
  `kernel32.dll`, `msvcrt.dll`, `oleaut32.dll`, `user32.dll` (no
  libgcc/winpthread/mingw runtime DLLs) for all three.
- **Static Linux binaries**: `file` reports `statically linked` for
  `build/static-linux-x64/loly`, `build/static-linux-x64-decoder/loly` and
  `build/static-linux-x86/loly`; `ldd` reports non-dynamic (`not a dynamic
  executable`, exit 1), `readelf -l` has no `INTERP` header and `readelf -d`
  has no dynamic section.  Static x64 full roundtripped 1 MiB random data
  with `--threads=4` byte-identically; static x86 decoded fixture
  `core_content_dds_dxt1_8320.lolz` byte-exactly.
- **Reproducibility**: `make check_repro` (`tools/release/check_repro.sh`)
  built `linux-x64` and `windows-x64` twice in different absolute paths and
  matched (`PASS linux-x64 195fb533...`, `PASS windows-x64 141aa0cd...`).
  `tools/release/check_repro.sh --release linux-x64` matched
  `loly-0.0.0-repro-linux.tar.gz`, `loly-0.0.0-repro-windows.zip` and
  `SHA256SUMS` across two packaging paths (`PASS` lines in the run log;
  default `SOURCE_DATE_EPOCH=1797811200`).  A packaging smoke run with
  `SOURCE_DATE_EPOCH=1704067200` produced zip timestamps `2024-01-01 00:00`
  and tar entries at that epoch (local display `2023-12-31 19:00`, UTC
  `2024-01-01 00:00`), while gzip header bytes remained
  `1f 8b 08 00 00 00 00 00 02 03` (MTIME 0, no name).
  `tools/release/check_repro.sh --all` passed all 9 target pairs with the
  digests in the table below (`linux-x64`, `windows-x64`,
  `linux-x64-decoder`, `windows-x64-decoder`, `linux-x86`, `windows-x86`,
  `static-linux-x64`, `static-linux-x64-decoder`, `static-linux-x86`).
- **Release smoke (scratch only)**: `tools/release/make_release.sh
  --no-build --dist /tmp/loly-wp47-release-smoke` (pre-release version string
  0.3.0 in that worktree; the 0.4.0 release uses the same staging script with
  the version bumped at release time) produced all six binaries, both archives
  and `SHA256SUMS`; `sha256sum -c SHA256SUMS` passed for all 8 entries;
  `/tmp/loly-wp47/dist` was untouched (no release assets created in the
  repository).  `--no-build` with `--dist` works from
  two different absolute paths.
- **CI workflow syntax**: `.github/workflows/ci.yml` parsed successfully with
  PyYAML (`jobs`: `linux-x64`, `windows-x64`, `linux-windows-x86-decoder`,
  `repro-static`, `macos`).  `actionlint` was not installed locally; GitHub
  runner execution (notably the macOS Homebrew FPC/architecture job) was not
  performed in this environment.

| artifact | bytes | sha256 |
|---|---:|---|
| `build/loly` (Linux x64 full) | 1,737,952 | `195fb5337afaf43a34b0119ea034a104af74e6318f871f31556fb40a513a8c01` |
| `build/windows-x64/loly.exe` (Win64 full) | 1,155,584 | `141aa0cd5ef17dc92fb9bbf75595ca11a6c246013774d80284fda218dc7730dd` |
| `build/linux-x64-decoder/loly` | 1,545,408 | `1ab26843c83c259680056b936ccab4a5e5755d239de03351f93517dd24042efe` |
| `build/windows-x64-decoder/loly.exe` | 965,120 | `6b61e01552f86f050ae0a0c9da31ed22e4674b5f4185dec78a56fc36d0181f53` |
| `build/linux-x86/loly` | 1,494,312 | `55344f1172ecafbdac44ac7e7760536e5c92bad68386f893da95534422841ba9` |
| `build/windows-x86/loly.exe` | 836,608 | `08ec6095cce7bc60561e59374cda94036007ca925e4db6f6d2dc84b17318d15c` |
| `build/static-linux-x64/loly` | 2,510,264 | `7d3d80f5909023aa9f7048ed0986c95fb8acdf302d0256a205c64705554bfcc8` |
| `build/static-linux-x64-decoder/loly` | 2,211,224 | `3cdabbceb286b4a03b0ec3dc6e10fb855cd0f38c3b10c4b0c0797e512df7ffde` |
| `build/static-linux-x86/loly` | 2,157,456 | `a807e429600b4c6d8ec55052b0e908c673b61e3d09d33ce45a64df745cd1cb8e` |

## Verification: 0.3.0 (2026-12-21, Wine 10; historical)

Environment: host x86_64 Linux (Debian 13), local i386 toolchain for x86 targets,
Wine 10 (`WINEDEBUG=-all`) for the Windows binaries, vendored OSREP 0.0.23 under
`contrib/osrep/` linked into every target (no external dynamic library at link
time; the optional SREP shared-library driver is loaded at run time).

- **Clean builds / Linux tests**: `make clean && make` (zero C warnings; FPC only
  informational inline notes); `make debug` + `./build/loly selftest` -> **67 checks
  passed, 0 failed**; `make check` -> `cli_smoke` **206 checks**, `container_smoke`
  **279 checks**, `srep_smoke` **285 checks** (real external SREP 3.93a run with
  `LOLY_TEST_SREP=/home/forum/git/srep/bin/srep` -> **326 checks**, including warning
  and directory roundtrips); `tests/cli/compat_smoke.sh` -> **277 checks**;
  `tests/run_diff.sh -- tests/decoders/loly.sh` -> **112/112 passed, 0 failed**;
  encoder quick `--no-oracle` -> **20/20 PASS**, ratio **0.70851** (1,178,345 B).
- **Linux decoder-only** (`make linux-x64-decoder`, `make linux-x86`): `--version`
  reports 0.3.0 and capabilities 5 (decode + inspect); `selftest` -> **67/67** each;
  on main after 0.3.0 the OSREP hooks add progress/cancellation checks (`srep_smoke`
  296 checks, 337 with local SREP; selftest still 67);
  embedded OSREP decode and v1/v2 container fixtures work without encoder; earlier
  0.2.0 decoder-only 112-fixture runs remain valid (decoder output code unchanged
  except optimized hot paths; 0.3.0 main full build passes 112/112).
- **Windows x64/x86 builds/cross checks**: `make windows-x64`, `make windows-x64-decoder`,
  `make windows-x86` all built cleanly. Under Wine 10: `--version` reports 0.3.0;
  `selftest` -> **67/67** for `windows-x64/loly.exe` (capabilities 7), and for both
  `windows-x64-decoder/loly.exe` and `windows-x86/loly.exe` (capabilities 5).
  Windows x64 container roundtrip under Wine (`a`/`list`/`t`/`x` on a tree with
  `sub/empty/`, files, spaces/UTF-8) verified with `diff -r` exact; Windows x64
  embedded-OSREP single-entry container roundtrip (`a --osrep`/`list`/`t`/`x`)
  verified byte-identical under Wine. Real Windows SREP executable runtime roundtrip
  was not available in the 0.3.0 pass (driver discovery/missing error/cleanup tested;
  Unix real SREP run above); it is verified in WP43 below with `srep.exe` (SREP 3.95)
  under Wine 10.
- **Encoder/decoder tuning verification**: WP38 harness results (on the isolated
  worktree, merged without conflict): full 71/71 `--no-oracle` ratio **0.18524** from
  1,578,779 -> 1,576,802 B, quick 20/20 0.70851, all cases improved/equal, oracle
  spot checks exact; WP39 fast paths: 112/112 fixtures, ASan/UBSan clean, scalar
  `-mno-sse2` and SSE2 outputs identical, large-stream decode ~2.3x–4.4x faster with
  identical output hashes.
- **0.3.0 artifacts** (sizes and SHA-256; reproducible from this tree):

| artifact | bytes | sha256 |
|---|---:|---|
| `build/loly` (Linux x64 full) | 1,688,288 | `c09e3577c3e4d4b1f8aec538f942763a7a331a1cf6e74b1e5b0f3b058104e5b0` |
| `build/windows-x64/loly.exe` (Win64 full) | 1,090,560 | `eb6bea53c3f2b284f563f532995d233c3bffe3a851d22be9fb561954a11264df` |
| `build/linux-x86/loly` (Linux x86 decoder-only) | 1,454,680 | `3ac20a0d2b7cd6366a290ce958dcda277081dc1993db9f5fad06fb205a0c42d0` |
| `build/windows-x86/loly.exe` (Win32 decoder-only) | 784,384 | `f1dd77f92d9c91716971e4d26e63996729b9b9172567af458c9c5bac2dc870ce` |
| `build/linux-x64-decoder/loly` (Linux x64 decoder-only) | 1,495,744 | `91bf02c60e2c94fb95021bb21e003b018aa3a68f6bccb118bc764ff17bc35c80` |
| `build/windows-x64-decoder/loly.exe` (Win64 decoder-only) | 900,096 | `47efc62c5124f2f7557b861c7b888099c425c503259c814a5a613714f3114e5d` |

Binaries grew versus 0.2.0 because embedded OSREP 0.0.23, container/SHA-256/filter
code and progress UI are linked into every target (decoder-only builds include OSREP
decode so filtered containers can be extracted without an encoder).

## Verification: WP43 refinements (2026-12-21, Wine 10; 0.4.0 wave, pre-release)

Environment: host x86_64 Linux (Debian 13), Wine 10 (`WINEDEBUG=-all`,
isolated `WINEPREFIX=/tmp/loly-wp43-wine`), local i386 toolchain; vendored
OSREP 0.0.23 plus its v6 encoder/decoder/dedup units under `contrib/osrep/`.

- **OSREP v6 modes and parameters**: `--osrep=mode=m6` produces the same
  container as the default (m6 canonical params unchanged); modes `m0..m5`
  and `mx` (alias of m5) roundtrip (`a`/`list`/`info`/`t`/`x`, JSON filter
  metadata, empty input); v6 `stride`/`chain`/`threads`/`seed`/`dup` parse,
  canonicalize, reject invalid values/combinations and are deterministic for
  the same params; v6 metadata with a v7 stream and m6 metadata with a v6
  stream are rejected; decoder-only `build/linux-x64-decoder/loly` decodes
  v6 and v7 containers without an encoder; existing v7 fixture and old
  containers still pass. Progress hooks/cancellation were added to the
  vendored v6 encoder/decoder block loops.
- **SREP shared-library driver**: `dynlibs`-based loader for
  `libsrep.so`/`srep.dll` exporting `srep_run`/`srep_version`; explicit path
  selects library by `.so`/`.so.*`/`.dylib`/`.dll` suffix, auto-discovery
  prefers libraries next to loly then executables, then `PATH`; handles are
  null-device in/out + temp stderr file; errors, version normalization and
  temp cleanup share the executable path. Verified with a test-only fake
  `libfakesrep.so` built in `/tmp` (not committed): explicit path and
  next-to-loly discovery roundtrips, argv ordering (`srep`, params/`-d -v0`,
  `in.dat`, `out.dat`), fd handles, version normalization, bad/missing
  library and failure-exit cleanup; a test-only fake `libfakesrep.dll`
  likewise verified the Windows DLL branch (handles, version, failure exit)
  under Wine 10. Real `libsrep.so`/`srep.dll` was not available here;
  `LOLY_TEST_SREP_LIB` optional tests add 16 checks (516
  without external SREP, 557 with both). Real upstream library API behavior
  (e.g. UTF-8 path handling in old Windows libraries) remains unverified.
- **Real SREP runtime**: Linux SREP 3.96 (`/home/forum/git/ytool/srep64`)
  passes `LOLY_TEST_SREP=... tests/cli/srep_smoke.sh` -> **541 checks passed**
  with no version warning; Linux SREP 3.93a
  (`/home/forum/git/srep/bin/srep`) warns as expected and also passes **541**;
  Windows `srep.exe` reports **SREP 3.95** and under Wine 10
  `build/windows-x64/loly.exe a --srep --srep-path=<srep.exe>`, `info`, `t`
  and `x` roundtrip both text and larger binary input byte-identically
  (`filter_version: SREP 3.95`).
- **Builds/tests**: `make clean && make`; `make check` ->
  `cli_smoke` **206**, `container_smoke` **279**, `srep_smoke` **500**
  (541 with real SREP 3.96; +5 when `build/linux-x64-decoder/loly` exists); `make windows-x64` builds cleanly;
  `make linux-x64-decoder`, `make windows-x64-decoder`, `make linux-x86`,
  `make windows-x86` build cleanly. `build/loly selftest` and
  `build/linux-x64-decoder/loly selftest` -> **67 checks passed, 0 failed**.

## Verification: WP44 container metadata (2026-12-21, Wine 10; 0.4.0 wave, pre-release)

Environment: host x86_64 Linux (Debian 13), local i386 toolchain,
isolated `WINEPREFIX` under `/tmp`, Wine 10 (`WINEDEBUG=-all`).

- **Builds**: `make clean && make`; `make linux-x64-decoder`, `make linux-x86`,
  `make windows-x64`, `make windows-x64-decoder`, `make windows-x86` all built
  cleanly (zero C warnings). `selftest` -> **88 checks passed, 0 failed** on
  all six targets (Linux x64 full/decoder/i386 and Windows x64 full/decoder/
  i386 under Wine); the 8 new checks cover symlink-target lexical validation,
  metadata policy names and xattr blob parsing.
- **Linux tests**: `make check` -> `cli_smoke` **216**, `container_smoke`
  **660** with Windows x64/Wine built (632 without the Windows binary, Wine
  v3 checks skipped), `srep_smoke` **505** with the decoder-only build
  present (500 without; external SREP not set); `tests/cli/compat_smoke.sh`
  -> **277 checks**; `tests/run_diff.sh -- tests/decoders/loly.sh` ->
  **112/112 passed, 0 failed**.
- **v2 byte compatibility**: default `a`, `a --osrep`, `a --include/--exclude`
  and `a --metadata=none` containers generated from the same tree were
  byte-identical to the base `e52ba0f` binary; v1/v2 fixture/read tests pass
  unchanged.
- **v3 coverage**: `tests/cli/container_smoke.sh` roundtrips `basic` mtime
  nanoseconds + rwx/sticky modes (files, empty dirs, read-only dirs,
  executable bits), `full` hardlinks (same inode/link count, per-path
  size/SHA-256 verification), safe relative symlinks, unsafe/absolute symlink
  skipping (source) and rejection (crafted containers), user.* xattrs
  (conditional on filesystem support), uid/gid metadata, `--no-metadata` /
  `--metadata=none` extraction suppression, `-f` merge metadata/conflicts,
  merge symlink-target traversal refusal, byte-identical default v2,
  malformed/truncated v3 metadata and symlink/hardlink path-traversal
  rejection, decoder-only Linux x64 extraction, and Windows x64/Wine basic
  roundtrip plus Linux full container `t` and Windows decoder-only extraction.
- **Platform subset**: Linux full records all six metadata categories; Windows
  full records mtime (100ns), read-only mode and NTFS hardlink identity, and
  skips symlinks/owner/xattrs as documented above. Wine/Z: drive exposes host
  symlinks as regular/hardlink files and POSIX mode restoration shows Wine/
  NTFS semantics rather than full Linux permissions; real Windows NTFS
  symlink/reparse/ACL behavior remains untested under Wine.

## Verification: 0.2.0 full builds (2026-12-21, Wine 10; historical)

Wine prefix used: `WINEPREFIX=/tmp/loly-wine-wp33` (isolated), `WINEDEBUG=-all`.
The original-oracle checks used `tools/oracle/oracle.sh` with the same
`LOLY_WINE_PREFIX` (its `flock` serialization).  No real Windows VM was used
for this pass; Wine 10 on Linux was the Windows runtime under test.

- Linux: `make clean && make` (zero warnings); `make check` -> **137 checks
  passed**; `tests/run_diff.sh -- tests/decoders/loly.sh` -> **112/112**;
  `make debug` builds cleanly.
- Wine basic: `loly.exe --version`, `--help` exit 0; `--help` byte-identical
  to Linux; `loly.exe selftest` -> **42 checks passed, 0 failed** (covers
  atomic begin/write/commit/no-clobber/force/abort, temp naming, JSON, sizes
  in the Windows OS layer).
- Wine decoder differential:
  `tests/run_diff.sh -- <wine wrapper for loly.exe x -q -f -o>` ->
  **112/112 passed, 0 failed** (all core fixtures byte-exact, malformed/edge
  cases clean).
- Wine CLI comparisons on 4 fixtures (`info`, `list`, `info --json`,
  `list --json`, `t -q`): stdout/stderr/exit status byte-identical to Linux.
- Wine encoder matrix (22 streams, all verified byte-exact by **Linux
  `loly x`**, the Python reference decoder of that time (no longer in the tree) and **original
  `cls-lolz_x64.exe` via `tools/oracle/oracle.sh unpack`** -> 22/22 each):
  default auto on text/random/DXT1/DDS-DXT1/raw16/raw32/mixed/empty multi-input;
  `--threads=2` and `--threads=4` (`mtt0`, `mt=2/4` in header);
  `--lmode=1 --block-size=2M --threads=2/4` (`mtt1`, 3 MiB -> 2 blocks);
  `--ldmf=on` and `--ldmf=off`; `--detect=off` on DXT/raw; `--no-verify
  --no-sync`.
- Wine CLI safety/compat checks (29 checks, all passed): `a -n`/`x -n`
  dry-run (JSON `dry_run:true`, no output/temps), no-clobber refusal
  (sentinel intact, temps cleaned), `-f` force replacement, `--max-output=10`
  refusal without publishing/temps, `--clean-temps` removes an old dead-pid
  temp and keeps a fresh one, `compat pack`/`unpack` (including overwrite
  semantics), argv0 alias copies and symlinks for `lolz_x64.exe` /
  `cls-lolz_x64.exe`, compat no-arg banner, clean CLS transfer refusal.

## Verification: 0.2.0 decoder-only and 32-bit builds (2026-12-21, Wine 10; historical)

Environment: host x86_64 Linux (Debian 13), local i386 toolchain at
`/mnt/IA_LAB/agentes/loly/toolchain/i386`, Wine 10 with user-owned prefixes
`/tmp/loly-wine-wp35` (Win32 decode), `/tmp/loly-wine-wp35-x64` (Win64
decode) and `/tmp/loly-wine-wp35-alias` (Win32 CLI/alias checks), with
`WINEDEBUG=-all`.  No physical Windows VM was used for this pass; Wine 10 on
Linux was the Windows runtime under test.

- **Full build regression** (unchanged targets): `make clean && make`
  succeeded; `make check` -> **137 checks passed**;
  `tests/cli/compat_smoke.sh` -> **277 checks passed**; `tests/run_diff.sh --
  tests/decoders/loly.sh` -> **112/112 passed, 0 failed**; `make debug`
  built cleanly; `make windows-x64` built `build/windows-x64/loly.exe`
  (824,832 B).  Full-build `--help`/`--version` contain no decoder-only text
  and still report `capabilities: decode encode inspect`.
- **Linux x86 decoder-only (`make linux-x86`)**: `build/linux-x86/loly`
  (1,162,824 B) is `ELF 32-bit LSB executable, Intel i386, stripped`; `ldd`
  shows only `libc.so.6` (i386).  `--version` reports
  `capabilities: decode inspect`, `i386-Linux release (decoder-only)` and the
  decoder-only features line; `--help` includes the decoder-only build line;
  `selftest` -> **42 checks passed, 0 failed**, codec capabilities **5**
  (decode + inspect).  `tests/run_diff.sh -- tests/decoders/loly32.sh` ->
  **112/112 passed, 0 failed** (2.4 s; all exact/safe/fail expectations,
  including malformed inputs clean with no output).  `t`, `info`, `list`,
  `info --json` and `compat unpack` verified; `a` (including `-n`), `bench`,
  `compat pack` and a `lolz_x64.exe` symlink alias refuse with exit **1**
  and the documented `decoder-only` message; `cls-lolz_x86.exe` symlink alias
  decodes byte-exact.
- **Windows x86 decoder-only (`make windows-x86`)**:
  `build/windows-x86/loly.exe` (543,232 B) is a stripped PE32 i386 console
  executable; imports are only `kernel32.dll`, `msvcrt.dll`, `oleaut32.dll`,
  `user32.dll` (no mingw/winpthreads DLLs).  Under Wine32: `--version` and
  `--help` exit 0 (`--help` byte-identical to the Linux x86 build), `selftest`
  -> **42/42**, capabilities **5**.  Differential harness over Wine:
  **112/112 passed, 0 failed** (264.4 s, about 2.3-2.4 s per fixture;
  byte-exact outputs and clean malformed failures).  `compat unpack` decoded
  a fixture byte-exact; copied `cls-lolz_x86.exe` and `cls-lolz_x64.exe`
  aliases decoded byte-exact; `a`, `bench`, `compat pack` and a copied
  `lolz_x64.exe` alias refuse with exit **1**; `t`, `info`, `list`,
  `info --json` exit 0; malformed input exits 1 without publishing output.
- **x64 decoder-only**:
  - `make linux-x64-decoder` -> `build/linux-x64-decoder/loly` (1,201,744 B,
    ELF64 x86-64 stripped): `--version` capabilities decode/inspect;
    `tests/run_diff.sh` -> **112/112 passed, 0 failed** (2.0 s).
  - `make windows-x64-decoder` -> `build/windows-x64-decoder/loly.exe`
    (650,752 B, PE32+ x64): under Wine64 `--version`, `selftest` (**42/42**)
    and a sample fixture decode byte-exact; full differential harness ->
    **112/112 passed, 0 failed** (286.0 s).
- **C ABI stub check**: a host C harness linked against the decoder-only C
  modules plus `loly_dec_only.c` (`-DLOLY_DECODER_ONLY`) observed
  `loly_codec_capabilities() == 5` (`decode=1`, `encode=0`, `inspect=4`) and
  `loly_encode(...) == 4` (`LOLY_ERR_NOT_IMPLEMENTED`) with message
  `encoder is not available in this decoder-only build` and zeroed stats.
  Linux x86 binary symbols contain only the stub `loly_encode` (no
  `lolz_enc_*` / encoder worker symbols).
- **Toolchain script**: `tools/toolchain/setup_i386.sh` was rerun with a
  scratch `TOOLCHAIN_DIR` and `VERIFY_WINE=1`: both pinned `.deb` SHA-256
  checks matched, 89 `i386-win32` RTL `.ppu` units were built, and both
  Linux i386 and Windows i386 hello smoke tests ran successfully (the Win32
  hello under Wine).
- **Post-extension regression (`.lly` default, `.loly` alias)**: Linux full build
  `make check` 137/137, `compat_smoke.sh` 277/277, decoder fixtures 112/112; Linux x86
  decoder-only 112/112; Linux x64 decoder-only 112/112; all three Windows binaries under
  Wine 10 passed `--version` and `selftest` (42/42). The Windows 112/112 runs above were
  recorded on the same decoder/output code before the extension helper change.
- **0.2.0 artifacts (historical)** (sizes and SHA-256; reproducible from that tree):

| artifact | bytes | sha256 |
|---|---:|---|
| `build/loly` (Linux x64 full) | 1,373,808 | `daaf0c80f5e16e7f960e1f41e4d5ee9a6b2d0bb800b69a9b600750edebe48ce1` |
| `build/windows-x64/loly.exe` (Win64 full) | 824,832 | `9b04df0012f1009dd541ab707100f593ab90220f878c83b4c0e37c9d1d21a7ac` |
| `build/linux-x86/loly` (Linux x86 decoder-only) | 1,162,824 | `cd3ee2893eadbb5ef9eb60cf4f65ec5e1dfc9a90ff9f4469e8a152ff3c9ef878` |
| `build/windows-x86/loly.exe` (Win32 decoder-only) | 543,744 | `65271df70b582af8ed86a271237b40d08754120dc4ceb61387651192df679c08` |
| `build/linux-x64-decoder/loly` (Linux x64 decoder-only) | 1,201,744 | `eb33f5a714a52f74f3de3d3a1548438eb34e1d7c98ffb19b4f632ddc45a70d28` |
| `build/windows-x64-decoder/loly.exe` (Win64 decoder-only) | 650,752 | `3b7b0eda7d5fcdca5bbfe219d3ead2565b29056778592284226cb2e5fdd40c89` |

## Windows limitations / open items

- Stop handling is console-event based (Ctrl-C/Ctrl-Break/close/logoff/
  shutdown); there is no SIGHUP, and forced termination leaves stale temps for
  `--clean-temps` (like `SIGKILL` on Linux).  Console events under Wine are
  not equivalent to a real Windows console; no end-to-end Ctrl-C test was run
  under Wine (the flag/cleanup path is shared with normal errors).
- Directory fsync is a no-op; durability relies on `FlushFileBuffers` +
  `MOVEFILE_WRITE_THROUGH` (or `--no-sync` skips them).
- Replacing a read-only destination with `-f` may require write permission
  (`MoveFileExW`), unlike Unix `rename`; file modes/ACLs/owner are not
  carried onto the new output; symlink/reparse handling is best-effort.
- `--clean-temps` has no uid/owner check on Windows (for regular temp files
  and stale `.loly-tmp-<pid>-<seq>` staging directories alike) and can only
  use PID liveness (PID reuse is theoretically possible, though the one-hour
  age and name pattern limit it). Reparse points/junctions are rejected at the
  staging-directory entry and unlinked rather than followed inside its tree.
- C `LOLY_IN_PATH` input opens with ANSI `fopen()` on Windows; the CLI uses
  `LOLY_IN_FD` with the UTF-8/ANSI-wide path policy above.
- Non-UTF-8 path bytes use the system ANSI code page; UTF-8 names round-trip
  through UTF-16, but console display of non-ASCII names depends on the
  console code page and font.
- The SREP shared-library driver passes temporary file paths to `srep.dll` as
  UTF-8 `char*`.  From code reading (not tested), a DLL that opens them with the
  ANSI APIs would fail if TEMP contains non-ASCII characters; external SREP
  executables are started with the wide API.
- Compat CLS transfer mode (named Win32 events/file mappings) is still
  rejected cleanly; the Windows CLS transfer worker/DLL is future work.
- The automated test suites run on Linux and Wine; real Windows 10/7/XP were
  checked with separate manual runs (see "Verification: 0.5.1").

## Decoder-only / 32-bit limitations and open items

- The x86 (32-bit) binaries are **decoder-only by design**: encoding is not
  linked, `loly_codec_capabilities()` omits `LOLY_CAP_ENCODE`, and the C
  `loly_encode` entry point returns `LOLY_ERR_NOT_IMPLEMENTED`.  Modern
  `a`/`bench` and compat `pack` are refused with exit 1 and the messages
  documented above.  The modern help text still lists the encoder commands
  and encoder options remain accepted by parsing before the refusal; with
  `--json` the refusal is only the stderr `ERROR:` line (no JSON object or
  summary is emitted because no file processing begins).  Compat pack
  `--print-json`/`--print-command` are also refused in decoder-only builds.
- 32-bit processes have a limited address space (roughly 3 GiB on Linux
  i386, up to ~4 GiB on Win32 depending on the system).  Decoding loads the
  input stream and buffers dictionary/model/output state in memory, so very
  large streams, dictionaries or `--max-output` values may fail cleanly with
  an out-of-memory error on 32-bit builds.  The 112 core fixtures and the
  quick tests were verified; the 17 transient large fixtures were not run on
  the x86 binaries.
- The Linux i386 binary still links FPC's `cthreads` unit (hence the
  `-k-lpthread` link flag) even though the decoder-only C core uses no
  threads; `ldd` shows only `libc.so.6` (i386), and no encoder pthread
  workers are present.  The Win32 decoder-only binary has no winpthreads
  dependency (only system DLLs).
- The FPC 3.2.2 internal PE linker crashes while writing COFF symbol tables
  for the i386 C objects; `windows-x86` works around it with `-Xs` (strip),
  so the Win32 decoder-only executable has no debug/symbol table (same
  stripped external-PDB appearance as the Win64 build).  External GNU ld was
  not used because FPC's generated link command for win32 needs extra PE
  options.
- Windows binaries were checked in real Windows VMs for 0.5.1 (see
  "Verification: 0.5.1"); the full fixture sets above were run under Wine only.
- The toolchain is not committed: `tools/toolchain/setup_fpc.sh` downloads the
  pinned official FPC 3.2.4 files (see `tools/toolchain/README.md`).
- `loly`'s C stub message and the CLI refusal strings are English like the
  rest of the CLI; `selftest` reports capabilities as the numeric bitmask
  (`5`) while `--version` prints the names (`decode inspect`).
