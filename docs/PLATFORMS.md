# loly platforms: Linux x86_64 and Windows x64

`loly` builds one native binary per OS/architecture.  The main binary contains
the modern CLI, the legacy compatibility CLI (`loly compat` / argv0 aliases) and
the full C codec core (decoder + encoder):

| target | command | output |
|---|---|---|
| Linux x86_64 (host) | `make` / `make debug` | `build/loly` |
| Windows x64 (cross or native toolchain) | `make windows-x64` | `build/windows-x64/loly.exe` |

The x86 (32-bit) decoder binaries are separate deliverables for later.  The
codec stream format and C ABI (`src/c/loly_dec.h`) are identical on both
platforms; cross-built streams are interchangeable with Linux and with the
original `lolz v22c4b` Windows binaries.

## Build requirements

Linux host build (unchanged):

- `fpc` 3.2.2 tested, `gcc` (C99), POSIX `make`/shell, no external libraries.
- `make`, `make debug`, `make check`, `make clean` keep their original
  semantics.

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
checked configuration is cross-compilation from Linux plus Wine verification.

```sh
make windows-x64                 # -> build/windows-x64/loly.exe
make clean                       # removes build/ (including build/windows-x64)
make                             # Linux release -> build/loly
make check                       # tests/cli/cli_smoke.sh (Linux)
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
`msvcrt`, `oleaut32`, `user32` from FPC RTL plus the C `kernel32`/`msvcrt`
import tables).  No mingw DLLs or external runtime are required.

## FPC Windows OS layer (`src/fpc/loly_sys.pas`)

`loly_sys` keeps the same interface on Unix and Windows; `loly_commands` and
`loly_compat` use only its portable helpers (`ReadFd`, `CloseFd`,
`CurrentPid`, `EntryIsRegularFollowing`, `TryMkdirNew`, `RemoveFileQuiet`,
`RemoveDirQuiet`) plus `loly_sys` path/atomic operations.  FreePascal range,
overflow, stack and I/O checks (`-Cr -Co -Ct -Ci -Sa`) stay enabled on Win64.

- **Clocks**: `MonoUs` uses `QueryPerformanceCounter` /
  `QueryPerformanceFrequency` (monotonic, microsecond result) and falls back
  to `GetTickCount64 * 1000`.  (Linux uses `gettimeofday`.)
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
  `.loly-tmp-<digits>-<digits>`, rejects directories, reparse points
  (symlinks/junctions) and device entries, requires mtime older than one hour
  and not in the future, skips the current pid, and checks liveness with
  `OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION)` + `GetExitCodeProcess`
  (`STILL_ACTIVE`); `ERROR_ACCESS_DENIED` is treated as alive.  Windows has no
  effective-uid check: any matching stale file the user may delete in that
  directory is removed.
- **Signals / stop**: `InstallSignalHandlers` installs a
  `SetConsoleCtrlHandler` routine: `CTRL_C_EVENT` maps to signal 2 (exit
  130), `CTRL_BREAK_EVENT`, `CTRL_CLOSE_EVENT`, `CTRL_LOGOFF_EVENT` and
  `CTRL_SHUTDOWN_EVENT` map to signal 15 (exit 143).  The handler sets the
  stop flag and returns TRUE so the normal cleanup path runs (the progress
  callback cancels the codec, temporaries are deleted, then `Halt(128+sig)`).
  There is no SIGHUP equivalent; hard termination (`TerminateProcess`, kill,
  console-close timeout) cannot run cleanup and may leave a stale temp for
  `--clean-temps`.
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
  (Win64 FPC provides it; checked under Wine) and `ParamStr(0)` otherwise.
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
  Console code pages may still affect display of non-ASCII names; the byte
  stream itself is UTF-8.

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
- `lolz_common.c`: `LOLY_IN_FD` input reads use `read()` on POSIX and
  `_read()` (`<io.h>`) on Win32, clamping the request to `0x7fffffff`; the
  FPC layer supplies binary CRT descriptors.  `LOLY_IN_PATH` still uses
  `fopen()` (ANSI code page on Windows; the CLI always uses
  `LOLY_IN_FD`).  `LOLY_IN_BUFFER`, `LOLY_IN_FILE`, sink callbacks, progress
  and cancellation are portable C.

## Verification (2026-12-21, Wine 10)

Wine prefix used: `WINEPREFIX=/tmp/loly-wine-wp33` (isolated), `WINEDEBUG=-all`.
The original-oracle checks used `tools/oracle/oracle.sh` with the same
`LOLY_WINE_PREFIX` (its `flock` serialization).  No real Windows VM was used
for this pass; Wine 10 on Linux was the Windows runtime under test.

- Linux: `make clean && make` (zero warnings); `make check` -> **133 checks
  passed**; `tests/run_diff.sh -- tests/decoders/loly.sh` -> **112/112**;
  `make debug` builds cleanly.
- Wine basic: `loly.exe --version`, `--help` exit 0; `--help` byte-identical
  to Linux; `loly.exe selftest` -> **40 checks passed, 0 failed** (covers
  atomic begin/write/commit/no-clobber/force/abort, temp naming, JSON, sizes
  in the Windows OS layer).
- Wine decoder differential:
  `tests/run_diff.sh -- <wine wrapper for loly.exe x -q -f -o>` ->
  **112/112 passed, 0 failed** (all core fixtures byte-exact, malformed/edge
  cases clean).
- Wine CLI comparisons on 4 fixtures (`info`, `list`, `info --json`,
  `list --json`, `t -q`): stdout/stderr/exit status byte-identical to Linux.
- Wine encoder matrix (22 streams, all verified byte-exact by **Linux
  `loly x`**, **`python3 -I tools/ref/lolz_refdec.py`** and **original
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
- `--clean-temps` has no uid/owner check on Windows and can only use PID
  liveness (PID reuse is theoretically possible, though the one-hour age and
  name pattern limit it).
- C `LOLY_IN_PATH` input opens with ANSI `fopen()` on Windows; the CLI uses
  `LOLY_IN_FD` with the UTF-8/ANSI-wide path policy above.
- Non-UTF-8 path bytes use the system ANSI code page; UTF-8 names round-trip
  through UTF-16, but console display of non-ASCII names depends on the
  console code page.
- Compat CLS transfer mode (named Win32 events/file mappings) is still
  rejected cleanly; the Windows CLS transfer worker/DLL is future work.
- Verification was done under Wine 10 on Linux, not in a physical Windows VM;
  Windows 10/7 VMs remain available for a later pass if needed.
