#!/bin/sh
# Build and stage loly release artifacts in dist/.
#
# Usage: tools/release/make_release.sh [VERSION] [--no-build] [--dist DIR]
#
# Produces (dist/ by default; override with --dist DIR):
#   loly-<ver>-linux-x86_64                      full Linux x64 binary
#   loly-<ver>-windows-x86_64.exe                full Windows x64 binary
#   loly-<ver>-linux-x86_64-decoder              Linux x64 decoder-only binary
#   loly-<ver>-windows-x86_64-decoder.exe        Windows x64 decoder-only binary
#   loly-<ver>-linux-x86-decoder                 Linux x86 (32-bit) decoder-only binary
#   loly-<ver>-windows-x86-decoder.exe           Windows x86 (32-bit) decoder-only binary
#   loly-<ver>-linux.tar.gz                      Linux binaries + libraries + docs
#   loly-<ver>-windows.zip                       Windows binaries + libraries + docs
# The archives hold the shared libraries in lib/x86_64 (full codec) and
# lib/x86 (decoder-only), with their checksums in lib/SHA256SUMS, and the C
# headers in include/.
#   SHA256SUMS                                   checksums of every artifact above
#
# The version defaults to LOLY_VERSION in src/fpc/loly_defs.pas.  The script
# builds all six targets unless --no-build is passed; cross/i386 toolchains
# must be installed (see docs/PLATFORMS.md and tools/toolchain/README.md).
# Archives/checksums are deterministic: SOURCE_DATE_EPOCH (default 1797811200
# = 2026-12-21T00:00:00Z) sets tar/gzip/zip timestamps, owners are 0:0,
# permissions are normalized, file lists are sorted and gzip headers omit
# timestamps/names.
set -eu
umask 022
export LC_ALL=C
export TZ=UTC0

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"

VERSION=
DO_BUILD=1
DIST=$ROOT/dist
while [ $# -gt 0 ]; do
  case "$1" in
    --no-build) DO_BUILD=0 ;;
    --dist)
      shift
      [ $# -gt 0 ] || { echo "usage: $0 [VERSION] [--no-build] [--dist DIR]" >&2; exit 2; }
      DIST=$1 ;;
    --dist=*) DIST=${1#--dist=} ;;
    -*) echo "usage: $0 [VERSION] [--no-build] [--dist DIR]" >&2; exit 2 ;;
    *)
      if [ -n "$VERSION" ]; then
        echo "usage: $0 [VERSION] [--no-build] [--dist DIR]" >&2; exit 2
      fi
      VERSION=$1 ;;
  esac
  shift
done

case "$DIST" in
  "") echo "ERROR: empty --dist" >&2; exit 2 ;;
  /*) ;;
  *) DIST=$PWD/$DIST ;;
esac
[ "$DIST" != "/" ] || { echo "ERROR: refusing --dist /" >&2; exit 2; }

EPOCH=${SOURCE_DATE_EPOCH:-1797811200}
case "$EPOCH" in
  ''|*[!0-9]*) echo "ERROR: SOURCE_DATE_EPOCH must be an unsigned integer" >&2; exit 2 ;;
esac
export SOURCE_DATE_EPOCH=$EPOCH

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
  make lib-shared
fi

# Expected source binaries -> release asset names (without .exe where applicable).
LINUX_FULL="build/loly"
WIN_FULL="build/windows-x64/loly.exe"
LINUX_X64_DEC="build/linux-x64-decoder/loly"
WIN_X64_DEC="build/windows-x64-decoder/loly.exe"
LINUX_X86_DEC="build/linux-x86/loly"
WIN_X86_DEC="build/windows-x86/loly.exe"

for f in "$LINUX_FULL" "$WIN_FULL" "$LINUX_X64_DEC" "$WIN_X64_DEC" \
         "$LINUX_X86_DEC" "$WIN_X86_DEC" \
         build/shared-linux-x64/libloly.so build/shared-linux-x86/libloly.so \
         build/shared-windows-x64/loly.dll build/shared-windows-x86/loly.dll; do
  [ -f "$f" ] || { echo "ERROR: missing build artifact: $f" >&2; exit 1; }
done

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
  cp README.md NEWS LICENSE NOTICE "$stage/"
  mkdir -p "$stage/docs" "$stage/licenses"
  cp docs/CLI.md docs/CONTAINER.md docs/SREP.md docs/API.md docs/PLATFORMS.md "$stage/docs/"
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

# Shared libraries and headers.
for stage in "$stage_l" "$stage_w"; do
  mkdir -p "$stage/include" "$stage/lib/x86_64" "$stage/lib/x86"
  cp src/c/loly.h src/c/loly_dec.h "$stage/include/"
done
cp tools/release/MINGW-W64-RUNTIME.txt "$stage_w/licenses/"
for arch in x86_64:x64 x86:x86; do
  dir=$stage_l/lib/${arch%:*}
  cp "build/shared-linux-${arch#*:}/libloly.so" "$dir/"
  ln -s libloly.so "$dir/libloly.so.2"
  src=build/shared-windows-${arch#*:}
  cp "$src/loly.dll" "$src/libloly.dll.a" "$src/loly.def" "$stage_w/lib/${arch%:*}/"
done
( cd "$stage_l/lib" && sha256sum x86_64/libloly.so x86/libloly.so > SHA256SUMS )
( cd "$stage_w/lib" && sha256sum x86_64/loly.dll x86_64/libloly.dll.a \
    x86/loly.dll x86/libloly.dll.a > SHA256SUMS )

# Normalize timestamps and permissions across both staged trees.
find "$DIST/stage" -type d -exec chmod 755 {} +
find "$DIST/stage" -type f -exec chmod 644 {} +
find "$DIST/stage" -type f -name 'loly-*' -exec chmod 755 {} +
find "$DIST/stage" -exec touch -h -d "@$EPOCH" {} +

# Sorted GNU tar stream + gzip -n (no gzip timestamp/name header).
tar --sort=name --format=gnu --mtime="@$EPOCH" --owner=0 --group=0 \
  --numeric-owner -C "$DIST/stage/linux" -cf - "loly-$VERSION" | \
  gzip -9 -n > "$DIST/loly-$VERSION-linux.tar.gz"

# Sorted file list, -D omits directory entries, -X strips extra attributes.
( cd "$DIST/stage/windows" && \
  find "loly-$VERSION" -type f -print | LC_ALL=C sort | \
  zip -X -q -D -@ "$DIST/loly-$VERSION-windows.zip" )

( cd "$DIST" && LC_ALL=C sha256sum \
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
