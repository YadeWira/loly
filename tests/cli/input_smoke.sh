#!/bin/bash
# What cannot be archived is an error naming the path, never a silent skip;
# a full or closed standard output is an error, not a crash (0.9.1).
# Usage: tests/cli/input_smoke.sh [path-to-loly]
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BIN="${1:-$ROOT/build/loly}"
if [ "${BIN#/}" = "$BIN" ]; then
  BIN="$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")"
fi
[ -x "$BIN" ] || { echo "input_smoke: $BIN not built; run make first" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/loly-input.XXXXXX")" || exit 1
trap 'chmod -R u+rwx "$WORK"; rm -rf "$WORK"' EXIT
cd "$WORK" || exit 1

CHECKS=0
FAILS=0
RC=0

# check DESCRIPTION COMMAND...: the command must succeed
check() {
  local what="$1"; shift
  CHECKS=$((CHECKS + 1))
  if ! "$@"; then
    FAILS=$((FAILS + 1))
    echo "FAIL: $what (rc=$RC, stderr: $(head -c 300 err | tr '\n' ' '))" >&2
  fi
}
run() { "$BIN" "$@" >out 2>err; RC=$?; }
rc_is() { [ "$RC" -eq "$1" ]; }
err_has() { grep -qF -- "$1" err; }

# refused DESCRIPTION TEXT ARGS...: exit 1, TEXT in stderr, no output file
refused() {
  local what="$1" text="$2"; shift 2
  rm -f a.llyc
  run a "$@" -o a.llyc
  check "$what: exit" rc_is 1
  check "$what: message" err_has "$text"
  check "$what: nothing published" test ! -e a.llyc
}

# --- backslash in names -----------------------------------------------------
mkdir -p 'bs/a\b'
echo 1 > 'bs/a\b/f'
echo 3 > bs/y
refused "backslash directory" 'a\b' bs
refused "backslash directory, --include" 'a\b' bs --include='*f'
rm -r 'bs/a\b'
echo 2 > 'bs/x\y'
refused "backslash file" 'x\y' bs
run a bs --exclude='x\y' -o ok.llyc -f
check "excluded backslash name: exit" rc_is 0
echo raw > 'p\q'
run a 'p\q' -f
check "raw backslash file: exit" rc_is 0
check "raw backslash file: name kept" test -f 'p\q.lly'
run x 'p\q.lly' -o 'r\s'
check "raw backslash file: extract" cmp -s 'p\q' 'r\s'

# --- unreadable subdirectories ------------------------------------------------
if [ "$(id -u)" -ne 0 ]; then
  for mode in 444 600 000; do
    mkdir -p "p$mode/s/t"
    echo hi > "p$mode/s/f"
    chmod "$mode" "p$mode/s"
    refused "mode $mode directory" "p$mode/s" "p$mode"
    refused "mode $mode directory, --solid" "p$mode/s" "p$mode" --solid
    refused "mode $mode directory, --split" "p$mode/s" "p$mode" --split=1M
    check "mode $mode directory: no part" test ! -e a.llyc.001
    run a "p$mode" --exclude=s -o ok.llyc -f
    check "mode $mode directory, excluded: exit" rc_is 0
    chmod 755 "p$mode/s"
  done
  if command -v setfattr >/dev/null && mkdir xa && echo v > xa/f &&
     setfattr -n user.k -v v xa/f 2>/dev/null; then
    chmod 000 xa/f
    refused "unreadable file with xattrs" 'f' xa --metadata=full
    chmod 644 xa/f
  fi
fi

# --- paths longer than PATH_MAX ----------------------------------------------
python3 -I - <<'PY'
import os
os.mkdir("long")
os.chdir("long")
for i in range(45):
    os.mkdir("d" * 100)
    os.chdir("d" * 100)
open("leaf", "w").write("x")
PY
refused "path over PATH_MAX" 'cannot archive "long/ddd' long
python3 -I -c 'import shutil; shutil.rmtree("long")'

# --- size 0 reported for a file with content --------------------------------
if [ -r /proc/sys/fs/inotify/max_user_watches ]; then
  refused "size 0 with content" 'file changed while reading' /proc/sys/fs/inotify
  refused "size 0 with content, --solid" 'file changed while reading' \
    /proc/sys/fs/inotify --solid
fi
mkdir empty && : >empty/a && : >empty/b
run a empty --solid -o empty.llyc
check "empty files, --solid: exit" rc_is 0
run t empty.llyc
check "empty files, --solid: test" rc_is 0

# --- full or closed standard output -------------------------------------------
mkdir ls
for i in 1 2 3; do echo "$i" > "ls/$i"; done
run a ls -o ls.llyc -f
check "list fixture" rc_is 0
for args in "list ls.llyc" "list --json ls.llyc" "info ls.llyc" "t ls.llyc" \
            "--help" "--version"; do
  # shellcheck disable=SC2086
  { "$BIN" $args >/dev/full; RC=$?; } 2>err
  check "$args >/dev/full: exit" rc_is 1
  check "$args >/dev/full: message" err_has 'cannot write to standard output'
  # shellcheck disable=SC2086
  { "$BIN" $args >&-; RC=$?; } 2>err
  check "$args, stdout closed: exit" rc_is 1
  check "$args, stdout closed: message" err_has 'cannot write to standard output'
done
"$BIN" a ls -o closed.llyc >&- 2>err
RC=$?
check "a, stdout closed: exit" rc_is 1
run t closed.llyc
check "a, stdout closed: archive intact" rc_is 0
: >err
"$BIN" list nothing 2>/dev/full >/dev/null
RC=$?
check "stderr full: exit" rc_is 1

echo "input_smoke: $((CHECKS - FAILS))/$CHECKS checks passed"
[ "$FAILS" -eq 0 ]
