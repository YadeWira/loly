# Local i386 toolchain for the 32-bit decoder builds

`loly`'s main build uses the host compilers.  The x86 (32-bit) decoder-only
targets (`make linux-x86`, `make windows-x86`) cross-build from x86_64 Linux
with a **local, self-contained i386 FreePascal/C toolchain** under

```
/mnt/IA_LAB/agentes/loly/toolchain/i386   (default, override with LOLY_I386_TOOLCHAIN)
```

No toolchain binaries are committed to this repository.  `setup_i386.sh`
reproduces the tree from scratch without `sudo` or system package changes.
It takes about 13 seconds (including a fresh Wine prefix test) and creates
about 75 MB.

## Prerequisites (Debian/Ubuntu host)

- `bash`, `curl` (only when a pinned `.deb` is not already in `$DL_DIR`),
  `dpkg-deb`, `sha256sum`, `make`
- `fpc` (host, for `fpcmake`) and `fpc-source` (`/usr/share/fpcsrc/3.2.2/rtl`)
- `i686-w64-mingw32-gcc` (mingw-w64 i686 cross compiler) for the C objects
  and the Win32 link libraries
- `gcc` with 32-bit support (`gcc -m32`, i.e. `gcc-multilib`/`libc6-dev-i386`)
- `libc6:i386` (and `libc6-dev-i386`) so the 32-bit `ppc386` binary runs on
  the host
- optional: `wine` + `wine32:i386` for the `VERIFY_WINE=1` smoke test and for
  running the produced `build/windows-x86/loly.exe` (an owned prefix
  directory must exist before invoking Wine; see "Pitfalls")

## Reproduction

```sh
tools/toolchain/setup_i386.sh
# optional: VERIFY_WINE=1 tools/toolchain/setup_i386.sh
# optional: TOOLCHAIN_DIR=/some/path or LOLY_I386_TOOLCHAIN=/some/path
# optional: FORCE_REBUILD_WIN32=1 (rebuild the i386-win32 RTL units)
# optional: DL_DIR=/some/cache (reuse already downloaded .debs)
```

What it does:

1. Downloads two pinned Debian i386 packages into `$DL_DIR` (default
   `/tmp/fpc-i386-dl`), verifies their SHA-256, and extracts them with
   `dpkg-deb -x` into the toolchain root:
   - `fp-compiler-3.2.2_3.2.2+dfsg-46_i386.deb`
     (`fd0838b3a4614435c3073e12cb3d3002328bf311350369c4ebb2509eaa0a8609`)
   - `fp-units-rtl-3.2.2_3.2.2+dfsg-46_i386.deb`
     (`4a8ccd81bb423ed1695eeba912a509f94e00c588edd89fe516b4493ea6f8882e`)
2. Builds the `i386-win32` FPC RTL units locally from the host
   `fpc-source` tree (`/usr/share/fpcsrc/3.2.2/rtl`) using the extracted
   `ppc386` and `fpcmake` (Debian's `fp-units-win-rtl` only ships
   `x86_64-win64`).  Debian's source tree omits `rtl/i386/makefile.cpu`;
   the script regenerates it from the `.inc` files present.
3. Smoke-tests a Linux i386 FPC console program (runs natively).
4. Smoke-tests a Windows i386 PE32 FPC program (`ppc386 -Twin32`), optionally
   under Wine with `VERIFY_WINE=1`.

Resulting layout:

```
$TC/usr/lib/i386-linux-gnu/fpc/3.2.2/ppc386
$TC/usr/lib/i386-linux-gnu/fpc/3.2.2/units/i386-linux/rtl/
$TC/units/i386-win32/
```

The `i386-linux-gnu-fpc-3.2.2` wrapper from the Debian package does not
work standalone here (it looks for `ppc386` in `PATH`); always use the
absolute `ppc386` path.  `ppc386` itself is an ELF32 binary linked against
`libc.so.6` (i386), hence the `libc6:i386` requirement.

## Integration with the Makefile

The Makefile defaults to `/mnt/IA_LAB/agentes/loly/toolchain/i386`; override
any component if the tree lives elsewhere:

```sh
LOLY_I386_TOOLCHAIN=/path/to/i386 make linux-x86 windows-x86
LOLY_I386_TOOLCHAIN=/path/to/i386 make static-linux-x86   # fully static i386 decoder-only
# or override individual tools:
X86_FPC=... X86_LINUX_RTL=... X86_WIN32_RTL=... X86_CC=... X86_WIN_CC=... make ...
```

The Makefile derives `X86_LIBGCCDIR` with
`gcc -m32 -print-libgcc-file-name` (32-bit helper routines such as
`__udivdi3`/`__umoddi3` are required when linking gcc `-m32` objects into
FPC's internal-linker executable) and `WINX_LIBDIR`/`WINX_GCCLIBDIR` with
`i686-w64-mingw32-gcc -print-file-name=libkernel32.a` / `libgcc.a`.

The C decoder modules are compiled with `gcc -m32` (Linux) or
`i686-w64-mingw32-gcc` (Windows) and linked with FPC's internal linker; on
Windows no mingw DLLs or winpthreads runtime are needed because decoder-only
builds omit the encoder threading modules.  See `docs/PLATFORMS.md` for the
complete target list, flags and verification.

## Pitfalls

1. Pass `-n` to `ppc386`; otherwise it reads the host (`x86_64`) `/etc/fpc.cfg`.
2. Pass explicit `-Fu` (`units/i386-linux/rtl` or `units/i386-win32`); the
   compiled-in search path `/usr/lib/fpc/3.2.2/...` is absent.
3. Ignore the Debian `i386-linux-gnu-fpc-3.2.2` wrapper; invoke `ppc386`.
4. Build `i386-win32` RTL with `fpcmake` and
   `make PP="<ppc386>" OS_TARGET=win32 CPU_TARGET=i386
   BINUTILSPREFIX=i686-w64-mingw32-`; benign `-Xr is ignored` and
   `not thread-safe` warnings appear.
5. Linking gcc `-m32` objects with FPC needs the 32-bit libgcc directory
   (`-Fl<dir> -k-lgcc`), otherwise undefined `__udivdi3/__umoddi3/...`.
6. On mingw, avoid `-lpthread` in decoder-only builds (no winpthreads DLL
   dependency); the full Windows encoder build uses the existing tools.
7. Wine refuses a `WINEPREFIX` path whose parent directory it considers
   unowned or that does not exist: create the directory first, e.g.
   `mkdir -p /tmp/loly-wine && WINEPREFIX=/tmp/loly-wine WINEDEBUG=-all wine build/windows-x86/loly.exe ...`.
8. Do not add the toolchain tree or downloaded `.deb` files to the repo;
   `.gitignore` covers `build/` but not arbitrary toolchain locations.
