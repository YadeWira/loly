#!/bin/sh
# Load and use each shared library (docs/API.md).
# Usage: tests/shared/shared_smoke.sh TARGET...
#   TARGET: linux-x64 linux-x86 windows-x64 windows-x86
# The libraries must be built (make lib-shared-TARGET).  Windows targets need
# Wine.
set -eu
export LC_ALL=C

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
CC=${CC:-gcc}
X86_CC=${X86_CC:-gcc}
WIN_CC=${WIN_CC:-x86_64-w64-mingw32-gcc}
X86_WIN_CC=${X86_WIN_CC:-i686-w64-mingw32-gcc}
WARN='-std=c99 -O2 -Wall -Wextra -Wpedantic -Wshadow -Wstrict-prototypes -Werror'
DEF=$ROOT/src/c/loly.def
SRC=$ROOT/tests/shared/shared_test.c

WORK=$(mktemp -d "${TMPDIR:-/tmp}/loly-shared.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# The expected data of the stream comes with the decoder test fixtures.
STREAM=$ROOT/tests/fixtures/packed/core_content_mixed_64k.lolz
ORIGINAL=$ROOT/tests/fixtures/inputs/mixed_64k.bin

# The public header and the export list must name the same functions.
sed -n 's/^ *\(loly_[a-z_]*\) *$/\1/p' "$DEF" | sort > "$WORK/def"
grep -v '^typedef' "$ROOT/src/c/loly_dec.h" |
  grep -o '^[a-z][A-Za-z0-9_ *]*\bloly_[a-z_]*(' |
  grep -o 'loly_[a-z_]*($' | tr -d '(' | sort > "$WORK/header"
diff "$WORK/header" "$WORK/def" || fail "loly.def differs from loly_dec.h"

for t in "$@"; do
  dir=$ROOT/build/shared-$t
  case $t in
    linux-x64) lib=$dir/libloly.so; kind=full ;;
    linux-x86) lib=$dir/libloly.so; kind=decoder ;;
    windows-x64) lib=$dir/loly.dll; kind=full ;;
    windows-x86) lib=$dir/loly.dll; kind=decoder ;;
    *) fail "unknown target $t" ;;
  esac
  [ -f "$lib" ] || fail "$lib is not built"
  if grep -q 'LOLY_ENC_[A-Z]' "$lib"; then
    fail "$lib has LOLY_ENC_* environment hooks"
  fi
  case $t in
    linux-*)
      nm -D --defined-only "$lib" | awk '$2 != "A" {sub(/@.*/, "", $3); print $3}' |
        sort > "$WORK/exports"
      m=; [ "$t" = linux-x86 ] && { m=-m32; cc=$X86_CC; } || cc=$CC
      # shellcheck disable=SC2086
      $cc $m $WARN -I"$ROOT/src/c" "$SRC" -ldl -o "$WORK/test-$t"
      "$WORK/test-$t" "$lib" "$STREAM" "$ORIGINAL" $kind "$WORK/$t.lolz" ;;
    windows-*)
      pre=x86_64; cc=$WIN_CC
      [ "$t" = windows-x86 ] && { pre=i686; cc=$X86_WIN_CC; }
      "$pre-w64-mingw32-objdump" -p "$lib" > "$WORK/dump"
      awk '/\[Ordinal\/Name Pointer\] Table/ {on=1; next} on && NF == 0 {exit}
           on && /\[/ {print $NF}' "$WORK/dump" | sort > "$WORK/exports"
      awk '/DLL Name:/ {print tolower($NF)}' "$WORK/dump" | sort -u |
        grep -v -x -e kernel32.dll -e msvcrt.dll && fail "$lib: extra DLL imports"
      # shellcheck disable=SC2086
      $cc $WARN -D__USE_MINGW_ANSI_STDIO=0 -I"$ROOT/src/c" "$SRC" \
        -static-libgcc -o "$WORK/test-$t.exe"
      command -v wine >/dev/null 2>&1 || fail "wine not found"
      WINEDLLOVERRIDES=${WINEDLLOVERRIDES:-'explorer.exe,winex11.drv=d'} \
      WINEDEBUG=${WINEDEBUG:--all} \
        wine "$WORK/test-$t.exe" "$lib" "$STREAM" "$ORIGINAL" $kind \
        "$WORK/$t.lolz" ;;
  esac
  diff "$WORK/def" "$WORK/exports" || fail "$lib: wrong exports"
done

# The same input gives the same bytes from every full library.
if [ -f "$WORK/linux-x64.lolz" ] && [ -f "$WORK/windows-x64.lolz" ]; then
  cmp "$WORK/linux-x64.lolz" "$WORK/windows-x64.lolz" ||
    fail "libloly.so and loly.dll wrote different streams"
fi
echo "shared_smoke: $* passed"
