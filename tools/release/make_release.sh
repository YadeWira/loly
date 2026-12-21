#!/bin/sh
# Build and stage loly release artifacts in dist/.
#
# Usage: tools/release/make_release.sh [VERSION] [--no-build]
#
# Produces (dist/):
#   loly-<ver>-linux-x86_64                      full Linux x64 binary
#   loly-<ver>-windows-x86_64.exe                full Windows x64 binary
#   loly-<ver>-linux-x86_64-decoder              Linux x64 decoder-only binary
#   loly-<ver>-windows-x86_64-decoder.exe        Windows x64 decoder-only binary
#   loly-<ver>-linux-x86-decoder                 Linux x86 (32-bit) decoder-only binary
#   loly-<ver>-windows-x86-decoder.exe           Windows x86 (32-bit) decoder-only binary
#   loly-<ver>-linux.tar.gz                      Linux binaries + docs
#   loly-<ver>-windows.zip                       Windows binaries + docs
#   SHA256SUMS                                   checksums of every artifact above
#
# The version defaults to LOLY_VERSION in src/fpc/loly_defs.pas.  The script
# builds all six targets unless --no-build is passed; cross/i386 toolchains
# must be installed (see docs/PLATFORMS.md and tools/toolchain/README.md).
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"

VERSION=
DO_BUILD=1
for arg in "$@"; do
  case "$arg" in
    --no-build) DO_BUILD=0 ;;
    -*) echo "usage: $0 [VERSION] [--no-build]" >&2; exit 2 ;;
    *)
      if [ -n "$VERSION" ]; then
        echo "usage: $0 [VERSION] [--no-build]" >&2; exit 2
      fi
      VERSION=$arg ;;
  esac
done

if [ -z "$VERSION" ]; then
  VERSION=$(sed -n "s/^[[:space:]]*LOLY_VERSION[[:space:]]*=[[:space:]]*'\([^']*\)'.*/\1/p" \
    src/fpc/loly_defs.pas | head -1)
fi
[ -n "$VERSION" ] || { echo "ERROR: could not determine version" >&2; exit 1; }

if [ "$DO_BUILD" -eq 1 ]; then
  make clean
  make
  make windows-x64
  make linux-x64-decoder
  make windows-x64-decoder
  make linux-x86
  make windows-x86
fi

# Expected source binaries -> release asset names (without .exe where applicable).
LINUX_FULL="build/loly"
WIN_FULL="build/windows-x64/loly.exe"
LINUX_X64_DEC="build/linux-x64-decoder/loly"
WIN_X64_DEC="build/windows-x64-decoder/loly.exe"
LINUX_X86_DEC="build/linux-x86/loly"
WIN_X86_DEC="build/windows-x86/loly.exe"

for f in "$LINUX_FULL" "$WIN_FULL" "$LINUX_X64_DEC" "$WIN_X64_DEC" \
         "$LINUX_X86_DEC" "$WIN_X86_DEC"; do
  [ -f "$f" ] || { echo "ERROR: missing build artifact: $f" >&2; exit 1; }
done

DIST="$ROOT/dist"
rm -rf "$DIST"
mkdir -p "$DIST/stage/linux/loly-$VERSION" "$DIST/stage/windows/loly-$VERSION"

# Plain, directly downloadable binaries.
cp "$LINUX_FULL"    "$DIST/loly-$VERSION-linux-x86_64"
cp "$WIN_FULL"      "$DIST/loly-$VERSION-windows-x86_64.exe"
cp "$LINUX_X64_DEC" "$DIST/loly-$VERSION-linux-x86_64-decoder"
cp "$WIN_X64_DEC"   "$DIST/loly-$VERSION-windows-x86_64-decoder.exe"
cp "$LINUX_X86_DEC" "$DIST/loly-$VERSION-linux-x86-decoder"
cp "$WIN_X86_DEC"   "$DIST/loly-$VERSION-windows-x86-decoder.exe"
chmod 755 "$DIST"/loly-*-linux-*

# Stage archives with docs.
for plat in linux windows; do
  stage="$DIST/stage/$plat/loly-$VERSION"
  cp README.md NEWS LICENSE "$stage/"
  mkdir -p "$stage/docs" "$stage/licenses"
  cp docs/CLI.md docs/CONTAINER.md docs/SREP.md docs/PLATFORMS.md "$stage/docs/"
  cp contrib/osrep/LICENSE "$stage/licenses/OSREP-LICENSE"
  cp contrib/osrep/README.md "$stage/licenses/OSREP-README.md"
done
stage_l="$DIST/stage/linux/loly-$VERSION"
stage_w="$DIST/stage/windows/loly-$VERSION"
cp "$DIST/loly-$VERSION-linux-x86_64"                 "$stage_l/"
cp "$DIST/loly-$VERSION-linux-x86_64-decoder"         "$stage_l/"
cp "$DIST/loly-$VERSION-linux-x86-decoder"            "$stage_l/"
cp "$DIST/loly-$VERSION-windows-x86_64.exe"           "$stage_w/"
cp "$DIST/loly-$VERSION-windows-x86_64-decoder.exe"   "$stage_w/"
cp "$DIST/loly-$VERSION-windows-x86-decoder.exe"      "$stage_w/"

MTIME="2026-12-21 00:00:00 UTC"
tar --sort=name --mtime="$MTIME" --owner=0 --group=0 --numeric-owner \
  -C "$DIST/stage/linux" -czf "$DIST/loly-$VERSION-linux.tar.gz" "loly-$VERSION"
( cd "$DIST/stage/windows" && \
  find "loly-$VERSION" -exec touch -t 202612210000 {} + && \
  zip -X -q -r "$DIST/loly-$VERSION-windows.zip" "loly-$VERSION" )

( cd "$DIST" && sha256sum \
    "loly-$VERSION-linux-x86_64" \
    "loly-$VERSION-windows-x86_64.exe" \
    "loly-$VERSION-linux-x86_64-decoder" \
    "loly-$VERSION-windows-x86_64-decoder.exe" \
    "loly-$VERSION-linux-x86-decoder" \
    "loly-$VERSION-windows-x86-decoder.exe" \
    "loly-$VERSION-linux.tar.gz" \
    "loly-$VERSION-windows.zip" > SHA256SUMS )

rm -rf "$DIST/stage"

echo "Release artifacts in $DIST:"
ls -l "$DIST"
