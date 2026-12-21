#!/usr/bin/env bash
# setup_i386.sh -- reproducible local i386 FreePascal toolchain for loly.
#
# Installs (only under the local toolchain tree; no sudo, no system files,
# nothing committed to the repository):
#   1. Debian i386 fp-compiler-3.2.2 + fp-units-rtl-3.2.2 (ppc386 + i386-linux RTL)
#   2. i386-win32 RTL units built from /usr/share/fpcsrc/3.2.2/rtl
#
# The resulting directory is used by the Makefile's linux-x86/windows-x86
# decoder-only targets (override LOLY_I386_TOOLCHAIN if installed elsewhere).
#
# Requirements on the host (see tools/toolchain/README.md):
#   - bash, curl (only if packages need downloading), dpkg-deb, sha256sum,
#     make, fpcmake (host fpc package), i686-w64-mingw32-gcc
#   - /usr/share/fpcsrc/3.2.2/rtl (host fpc-source package)
#   - i386 runtime libraries for running ppc386 (libc6:i386)
#   - optionally wine + wine32:i386 for the VERIFY_WINE=1 smoke test
#
# Usage:
#   ./setup_i386.sh                  # setup + Linux smoke test (Wine if VERIFY_WINE=1)
#   FORCE_REBUILD_WIN32=1 ./setup_i386.sh
#   TOOLCHAIN_DIR=/some/path ./setup_i386.sh
#   LOLY_I386_TOOLCHAIN=/some/path ./setup_i386.sh
#
set -euo pipefail

DEFAULT_TC_ROOT="${LOLY_I386_TOOLCHAIN:-/mnt/IA_LAB/agentes/loly/toolchain/i386}"
TC_ROOT="${TOOLCHAIN_DIR:-$DEFAULT_TC_ROOT}"
DL_DIR="${DL_DIR:-/tmp/fpc-i386-dl}"
FPC_SRC_RTL="${FPC_SRC_RTL:-/usr/share/fpcsrc/3.2.2/rtl}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/loly-fpc-i386.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

need_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "ERROR: required command not found: $1" >&2
    exit 1
  fi
}

need_cmd sha256sum
need_cmd dpkg-deb
need_cmd make
need_cmd fpcmake
need_cmd i686-w64-mingw32-gcc

PPC="$TC_ROOT/usr/lib/i386-linux-gnu/fpc/3.2.2/ppc386"
RTL_LINUX="$TC_ROOT/usr/lib/i386-linux-gnu/fpc/3.2.2/units/i386-linux/rtl"
RTL_WIN32="$TC_ROOT/units/i386-win32"

PACKAGES=(
  "fp-compiler-3.2.2_3.2.2+dfsg-46_i386.deb|fd0838b3a4614435c3073e12cb3d3002328bf311350369c4ebb2509eaa0a8609|https://deb.debian.org/debian/pool/main/f/fpc/fp-compiler-3.2.2_3.2.2+dfsg-46_i386.deb"
  "fp-units-rtl-3.2.2_3.2.2+dfsg-46_i386.deb|4a8ccd81bb423ed1695eeba912a509f94e00c588edd89fe516b4493ea6f8882e|https://deb.debian.org/debian/pool/main/f/fpc/fp-units-rtl-3.2.2_3.2.2+dfsg-46_i386.deb"
)

echo "== [1/4] extract Debian i386 FPC packages into $TC_ROOT =="
mkdir -p "$TC_ROOT" "$DL_DIR"
for entry in "${PACKAGES[@]}"; do
  IFS='|' read -r name sha url <<< "$entry"
  if [[ ! -f "$DL_DIR/$name" ]]; then
    need_cmd curl
    echo "downloading $name"
    curl -fL --retry 3 --output "$DL_DIR/$name" "$url"
  fi
  echo "$sha  $DL_DIR/$name" | sha256sum -c -
  dpkg-deb -x "$DL_DIR/$name" "$TC_ROOT"
done

if [[ ! -x "$PPC" ]]; then
  echo "ERROR: ppc386 not found/executable at $PPC" >&2
  exit 1
fi
if [[ ! -f "$RTL_LINUX/system.ppu" ]]; then
  echo "ERROR: i386-linux RTL units missing at $RTL_LINUX" >&2
  exit 1
fi
echo "ppc386: $("$PPC" -iV)"

echo "== [2/4] build i386-win32 RTL units =="
if [[ ! -f "$RTL_WIN32/system.ppu" || "${FORCE_REBUILD_WIN32:-0}" == "1" ]]; then
  if [[ ! -d "$FPC_SRC_RTL" ]]; then
    echo "ERROR: FPC RTL source not found at $FPC_SRC_RTL (install fpc-source)" >&2
    exit 1
  fi
  cp -a "$FPC_SRC_RTL" "$WORK_DIR/rtl"
  # Debian's fpc-source omits rtl/i386/makefile.cpu (needed by win32/Makefile).
  # Generate the dependency list from the files actually present in rtl/i386.
  {
    printf 'CPUINCNAMES='
    (cd "$WORK_DIR/rtl/i386" && ls -1 *.inc | tr '\n' ' ')
    printf '\n'
  } > "$WORK_DIR/rtl/i386/makefile.cpu"
  (cd "$WORK_DIR/rtl" && fpcmake -Twin32 -w >/dev/null)
  (cd "$WORK_DIR/rtl/win32" && fpcmake -Twin32 -w >/dev/null)
  echo "building win32 RTL (uses ppc386 -Twin32, ~10 s)..."
  make -C "$WORK_DIR/rtl/win32" \
    PP="$PPC" OS_TARGET=win32 CPU_TARGET=i386 \
    BINUTILSPREFIX=i686-w64-mingw32- \
    >"$WORK_DIR/rtl-build.log" 2>&1 || {
      echo "ERROR: win32 RTL build failed; tail of log:" >&2
      tail -40 "$WORK_DIR/rtl-build.log" >&2
      exit 1
    }
  mkdir -p "$TC_ROOT/units"
  rm -rf "$RTL_WIN32"
  cp -a "$WORK_DIR/rtl/units/i386-win32" "$RTL_WIN32"
else
  echo "win32 RTL already present at $RTL_WIN32 (set FORCE_REBUILD_WIN32=1 to rebuild)"
fi
echo "win32 RTL units: $(find "$RTL_WIN32" -name '*.ppu' | wc -l) ppu files"

echo "== [3/4] smoke test: Linux i386 FPC hello =="
cat > "$WORK_DIR/hello_linux.pas" <<'PAS'
program hello_linux;
{$mode objfpc}{$H+}
begin
  writeln('hello ', {$I %FPCTARGET%}, '/', {$I %FPCTARGETOS%}, ' ptr=', sizeof(pointer));
end.
PAS
mkdir -p "$WORK_DIR/u" "$WORK_DIR/out"
"$PPC" -n -Tlinux -Pi386 \
  -Fu"$RTL_LINUX" -FU"$WORK_DIR/u" -FE"$WORK_DIR/out" \
  -o"$WORK_DIR/out/hello_linux" "$WORK_DIR/hello_linux.pas" >/dev/null
file "$WORK_DIR/out/hello_linux"
linux_out="$("$WORK_DIR/out/hello_linux")"
echo "run: $linux_out"
[[ "$linux_out" == *"hello i386/Linux ptr=4"* ]]

echo "== [4/4] smoke test: Windows i386 FPC hello (PE32) =="
cat > "$WORK_DIR/hello_win.pas" <<'PAS'
program hello_win;
{$mode objfpc}{$H+}
uses SysUtils, Windows;
begin
  writeln('hello ', {$I %FPCTARGET%}, '/', {$I %FPCTARGETOS%}, ' ptr=', sizeof(pointer));
end.
PAS
"$PPC" -n -Twin32 -Pi386 \
  -Fu"$RTL_WIN32" -FU"$WORK_DIR/u" -FE"$WORK_DIR/out" \
  -o"$WORK_DIR/out/hello_win.exe" "$WORK_DIR/hello_win.pas" >/dev/null
file "$WORK_DIR/out/hello_win.exe"
if [[ "${VERIFY_WINE:-0}" == "1" ]] && command -v wine >/dev/null 2>&1; then
  mkdir -p "$WORK_DIR/wineprefix"
  wine_out="$(WINEPREFIX="$WORK_DIR/wineprefix" WINEDEBUG=-all timeout 120 wine "$WORK_DIR/out/hello_win.exe")"
  echo "wine run: $wine_out"
  [[ "$wine_out" == *"hello i386/Win32 ptr=4"* ]]
else
  echo "(Wine execution skipped; set VERIFY_WINE=1 to run it)"
fi
echo "DONE. toolchain ready at $TC_ROOT"
