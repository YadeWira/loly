# FreePascal 3.2.4 toolchain

loly is built with FreePascal **3.2.4**; the Makefile refuses other versions.
`setup_fpc.sh` installs it from the official downloads, pinned by SHA-256, and
does not touch a system FPC.

```sh
tools/toolchain/setup_fpc.sh                               # default prefix
LOLY_FPC_TOOLCHAIN=/some/path tools/toolchain/setup_fpc.sh # elsewhere
```

The default prefix is `~/.local/share/loly/fpc-3.2.4`.  With another prefix,
export `LOLY_FPC_TOOLCHAIN` for `make` too (or symlink the default path to it).
The path must not contain spaces, and the tree is not relocatable: run the
script again instead of moving it.  When the prefix has no compiler the
Makefile uses `fpc` from `PATH`, which must then be 3.2.4 and have the RTL
units of the targets being built.

## Pinned downloads

From <https://downloads.freepascal.org/fpc/dist/3.2.4/> (SourceForge
`projects/freepascal` as fallback):

| file | SHA-256 |
|---|---|
| `x86_64-linux/fpc-3.2.4.x86_64-linux.tar` | `7f46704ed33f53e087a3ed8dcbfeb62281059b6c17fdee385cbd39b0dc8fae3e` |
| `i386-linux/fpc-3.2.4.i386-linux.tar` | `6634e3673b4f256d2f63fe2790d6eb6438ef90b576cb8f75daec16e973932862` |
| `source/fpc-3.2.4.source.tar.gz` | `dc6c8ad4b89780dbf9b00e281e73f21396cc4070fdc9ba609342e3ba49d04d41` |
| `i386-macosx/fpc-3.2.4.intelarm64-macosx.dmg` | `e71fa1d8cd9894299793dac0e15510ae000441501930b57458fdbddb5ff86e05` |

The project publishes no checksum or signature files next to these downloads.
The hashes were computed on 2026-12-22 from the official server; the MD5 of
the x86_64-linux, source and macOS files and the SHA-256 of the i386-linux file
matched what SourceForge lists for them.

## Linux x86_64 host

Needs `bash`, `curl`, `tar`, `make`, `gcc`.  For the Windows RTL units also
`x86_64-w64-mingw32-gcc` / `i686-w64-mingw32-gcc`; without them that RTL is
skipped (set `REQUIRE_TARGETS="win64 win32"` to make it an error).  `DL_DIR`
keeps and reuses the downloads; `VERIFY_WINE=1` also runs the Windows smoke
programs.

The result:

```
$TC/bin/fpc                      wrapper: ppcx64 -n @$TC/etc/fpc.cfg
$TC/etc/fpc.cfg                  unit paths, libgcc directory
$TC/lib/fpc/3.2.4/ppcx64         official (x86_64-linux and win64 targets)
$TC/lib/fpc/3.2.4/ppc386         official, static ELF32 (linux and win32 i386)
$TC/lib/fpc/3.2.4/units/{x86_64-linux,i386-linux}/      official
$TC/lib/fpc/3.2.4/units/{x86_64-win64,i386-win32}/      built from source
```

The compiler itself needs no 32-bit libraries.  Building the 32-bit targets
still needs `gcc -m32` (`gcc-multilib`, `libc6-dev-i386`) for the C objects,
and running the dynamic `linux-x86` binary needs `libc6:i386`.

## macOS host

The script installs the official `.pkg` system-wide (`sudo installer`), so it
requires `CI=true` or `LOLY_ALLOW_SYSTEM_INSTALL=1`.  Build with
`make FPC=/usr/local/bin/fpc`.

## Pitfalls

- `ppc386` and `ppcx64` are called with `-n`, so no host `/etc/fpc.cfg`
  applies.
- FPC 3.2.4's internal PE linker still crashes while writing COFF symbols for
  the i386 C objects; `windows-x86` keeps `-Xs`.
- Wine wants an existing, user-owned parent directory for `WINEPREFIX`.
