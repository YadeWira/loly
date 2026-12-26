#!/bin/sh
# Verify bit-for-bit reproducible loly builds and release packaging.
#
# Usage:
#   tools/release/check_repro.sh [--all] [--release] [--keep] [TARGET...]
#
# Default targets: linux-x64 windows-x64.  Each target is built twice from
# clean source copies in two different absolute paths with the same
# SOURCE_DATE_EPOCH (default 1797811200, or the environment value) and the
# resulting binary SHA-256 digests must match byte-for-byte.
#
# --all      also check decoder-only (x64/x86), x86 decoder-only and static
#            Linux x64/x86 targets
# --release  additionally package the six existing build/ artifacts twice with
#            tools/release/make_release.sh --no-build --dist DIR in two
#            different absolute paths and compare tar.gz/zip/SHA256SUMS
#            (requires all six normal targets built in build/ first)
# --keep     keep the temporary work directory instead of deleting it
set -eu
export LC_ALL=C
export TZ=UTC0

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)

EPOCH=${SOURCE_DATE_EPOCH:-1797811200}
case "$EPOCH" in
  ''|*[!0-9]*) echo "ERROR: SOURCE_DATE_EPOCH must be an unsigned integer" >&2; exit 2 ;;
esac
export SOURCE_DATE_EPOCH=$EPOCH

ALL=0
RELEASE=0
KEEP=0
TARGETS=
while [ $# -gt 0 ]; do
  case "$1" in
    --all) ALL=1 ;;
    --release) RELEASE=1 ;;
    --keep) KEEP=1 ;;
    -h|--help)
      sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    -*) echo "usage: $0 [--all] [--release] [--keep] [TARGET...]" >&2; exit 2 ;;
    *) TARGETS="$TARGETS $1" ;;
  esac
  shift
done

if [ "$ALL" -eq 1 ]; then
  TARGETS="$TARGETS linux-x64 windows-x64 linux-x64-decoder windows-x64-decoder \
linux-x86 windows-x86 static-linux-x64 static-linux-x64-decoder static-linux-x86 \
lib-shared-linux-x64 lib-shared-linux-x86 lib-shared-windows-x64 lib-shared-windows-x86"
fi
if [ -z "$TARGETS" ]; then
  TARGETS="linux-x64 windows-x64"
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/loly-repro.XXXXXX")
if [ "$KEEP" -eq 0 ]; then
  trap 'rm -rf "$WORK"' EXIT
else
  echo "work directory: $WORK"
fi
mkdir -p "$WORK/logs"

target_output() {
  case "$1" in
    linux-x64) echo build/loly ;;
    windows-x64) echo build/windows-x64/loly.exe ;;
    linux-x64-decoder) echo build/linux-x64-decoder/loly ;;
    windows-x64-decoder) echo build/windows-x64-decoder/loly.exe ;;
    linux-x86) echo build/linux-x86/loly ;;
    windows-x86) echo build/windows-x86/loly.exe ;;
    static-linux-x64) echo build/static-linux-x64/loly ;;
    static-linux-x64-decoder) echo build/static-linux-x64-decoder/loly ;;
    static-linux-x86) echo build/static-linux-x86/loly ;;
    lib-shared-linux-x64) echo build/shared-linux-x64/libloly.so ;;
    lib-shared-linux-x86) echo build/shared-linux-x86/libloly.so ;;
    lib-shared-windows-x64) echo build/shared-windows-x64/loly.dll ;;
    lib-shared-windows-x86) echo build/shared-windows-x86/loly.dll ;;
    *) return 1 ;;
  esac
}

target_goal() {
  case "$1" in
    linux-x64) echo release ;;
    *) echo "$1" ;;
  esac
}

copy_sources() {
  dst=$1
  mkdir -p "$dst"
  ( cd "$ROOT" && tar -cf - --exclude='src/fpc/*.ppu' --exclude='src/fpc/*.o' \
      --exclude='src/fpc/*.a' Makefile src contrib ) | ( cd "$dst" && tar -xf - )
}

build_one() {
  dir=$1
  target=$2
  goal=$(target_goal "$target")
  log="$WORK/logs/$(basename "$dir").log"
  if ! make -C "$dir" SOURCE_DATE_EPOCH="$EPOCH" "$goal" >"$log" 2>&1; then
    echo "FAIL $target: build failed in $dir" >&2
    tail -20 "$log" >&2
    return 1
  fi
}

FAILED=0
for target in $TARGETS; do
  rel=$(target_output "$target") || {
    echo "ERROR: unknown target: $target" >&2
    exit 2
  }
  dir_a="$WORK/build-a/$target"
  dir_b="$WORK/build-b-with-a-longer-path/$target"
  rm -rf "$dir_a" "$dir_b"
  copy_sources "$dir_a"
  copy_sources "$dir_b"
  if ! build_one "$dir_a" "$target"; then
    FAILED=1
    continue
  fi
  if ! build_one "$dir_b" "$target"; then
    FAILED=1
    continue
  fi
  f_a="$dir_a/$rel"
  f_b="$dir_b/$rel"
  if [ ! -f "$f_a" ] || [ ! -f "$f_b" ]; then
    echo "FAIL $target: expected output $rel missing" >&2
    FAILED=1
    continue
  fi
  sha_a=$(sha256sum "$f_a" | awk '{print $1}')
  sha_b=$(sha256sum "$f_b" | awk '{print $1}')
  if [ "$sha_a" = "$sha_b" ] && cmp -s "$f_a" "$f_b"; then
    printf 'PASS %-28s %s\n' "$target" "$sha_a"
  else
    printf 'FAIL %-28s %s != %s\n' "$target" "$sha_a" "$sha_b"
    FAILED=1
  fi
done

if [ "$RELEASE" -eq 1 ]; then
  version=0.0.0-repro
  rel_artifacts="build/loly build/windows-x64/loly.exe \
build/linux-x64-decoder/loly build/windows-x64-decoder/loly.exe \
build/linux-x86/loly build/windows-x86/loly.exe \
build/shared-linux-x64/libloly.so build/shared-linux-x86/libloly.so"
  for a in x64 x86; do
    for f in loly.dll libloly.dll.a loly.def; do
      rel_artifacts="$rel_artifacts build/shared-windows-$a/$f"
    done
  done
  for artifact in $rel_artifacts; do
    if [ ! -f "$ROOT/$artifact" ]; then
      echo "ERROR: --release requires built artifact $ROOT/$artifact" >&2
      exit 1
    fi
  done

  copy_release_tree() {
    dst=$1
    mkdir -p "$dst"
    for f in Makefile README.md NEWS LICENSE NOTICE docs/CLI.md docs/CONTAINER.md \
             docs/SREP.md docs/API.md docs/PLATFORMS.md contrib/osrep/LICENSE \
             contrib/osrep/README.md tools/release/make_release.sh \
             tools/release/MINGW-W64-RUNTIME.txt src/c/loly.h src/c/loly_dec.h \
             $rel_artifacts; do
      mkdir -p "$dst/$(dirname "$f")"
      cp "$ROOT/$f" "$dst/$f"
    done
  }

  rel_a="$WORK/release-a"
  rel_b="$WORK/release-b-with-a-longer-path"
  copy_release_tree "$rel_a"
  copy_release_tree "$rel_b"
  for d in "$rel_a" "$rel_b"; do
    if ! sh "$d/tools/release/make_release.sh" "$version" --no-build \
        --dist "$d/out" >"$WORK/logs/$(basename "$d").log" 2>&1; then
      echo "FAIL release: make_release.sh failed in $d" >&2
      tail -20 "$WORK/logs/$(basename "$d").log" >&2
      FAILED=1
    fi
  done
  if [ -d "$rel_a/out" ] && [ -d "$rel_b/out" ]; then
    for f in "loly-$version-linux.tar.gz" "loly-$version-windows.zip" "SHA256SUMS"; do
      f_a="$rel_a/out/$f"
      f_b="$rel_b/out/$f"
      if [ -f "$f_a" ] && [ -f "$f_b" ]; then
        sha_a=$(sha256sum "$f_a" | awk '{print $1}')
        sha_b=$(sha256sum "$f_b" | awk '{print $1}')
        if [ "$sha_a" = "$sha_b" ] && cmp -s "$f_a" "$f_b"; then
          printf 'PASS %-28s %s\n' "release/$f" "$sha_a"
        else
          printf 'FAIL %-28s %s != %s\n' "release/$f" "$sha_a" "$sha_b"
          FAILED=1
        fi
      else
        echo "FAIL release: missing $f in one or both output dirs" >&2
        FAILED=1
      fi
    done
  fi
fi

if [ "$FAILED" -ne 0 ]; then
  echo "reproducibility check FAILED" >&2
  exit 1
fi
echo "reproducibility check passed (SOURCE_DATE_EPOCH=$EPOCH)"
