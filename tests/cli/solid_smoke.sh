#!/bin/bash
# Solid container (a --solid) and `x --include/--exclude` smoke tests.
# Usage: tests/cli/solid_smoke.sh [path-to-loly]
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BIN="${1:-$ROOT/build/loly}"
RESEAL="$SCRIPT_DIR/solid_reseal.py"
export LOLY="$BIN"

if [ ! -x "$BIN" ]; then
  echo "solid_smoke: $BIN not built; run make first" >&2
  exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/loly-solid.XXXXXX")" || exit 1
trap 'find "$WORK" -type d -exec chmod u+rwx {} + 2>/dev/null; rm -rf "$WORK"' EXIT

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); }
fail() {
  CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1))
  echo "FAIL: $1" >&2
  [ -s "$WORK/err" ] && echo "  stderr: $(head -c 400 "$WORK/err" | tr '\n' ' ')" >&2
}
run() { "$BIN" "$@" >"$WORK/out" 2>"$WORK/err"; RC=$?; }
rc() { if [ "$RC" -eq "$1" ]; then ok; else fail "$2: exit $RC, wanted $1"; fi; }
out_has() { if grep -Fq -- "$1" "$WORK/out"; then ok; else fail "$2: stdout lacks \"$1\""; fi; }
err_has() { if grep -Fq -- "$1" "$WORK/err"; then ok; else fail "$2: stderr lacks \"$1\""; fi; }
same_tree() { if diff -r "$1" "$2" >"$WORK/diff" 2>&1; then ok; else fail "$3: trees differ: $(head -3 "$WORK/diff")"; fi; }
listing() { (cd "$1" && find . -mindepth 1 | LC_ALL=C sort | tr '\n' ' '); }
tree_is() { local got; got="$(listing "$1")"; if [ "$got" = "$2" ]; then ok; else fail "$3: got [$got] wanted [$2]"; fi; }
absent() { if [ ! -e "$1" ] && [ ! -L "$1" ]; then ok; else fail "$2: should not exist: $1"; fi; }
no_temps() {
  local f; f="$(find "$WORK" -name '.loly-tmp-*' 2>/dev/null | head -n 1)"
  if [ -z "$f" ]; then ok; else fail "$1: left temporary $f"; fi
}

cd "$WORK" || exit 1
mkdir -p in/a/b in/empty in/c
# similar files in different directories, several extensions, empty files
for i in $(seq 1 400); do echo "line $i of the shared text, value $((i * i % 977))"; done > in/a/one.txt
cp in/a/one.txt in/a/b/two.txt
cp in/a/one.txt in/c/three.txt; echo tail >> in/c/three.txt
head -c 100000 /dev/urandom > in/a/random.bin
cp in/a/random.bin in/c/random-copy.bin
echo hi > in/x.md
: > in/zero
: > in/c/zero2
head -c 150000 /dev/urandom > in/big.dat      # larger than a 64K block

# --- create, list, test, extract ---------------------------------------------
run a in --solid -o s.llyc; rc 0 "create"
run t s.llyc; rc 0 "test"
run x s.llyc -o xout; rc 0 "extract"
same_tree in xout "extract"
run info s.llyc; rc 0 "info"
out_has "format: loly container (version 4)" "info version"
out_has "method: solid, 1 block(s)" "info blocks"
run list s.llyc; rc 0 "list"
out_has "solid (1 blocks)" "list header"
out_has "block 0  a/b/two.txt" "list entry"
run list --json s.llyc; rc 0 "list json"
out_has '"solid":true' "json solid"
if python3 -I -c 'import json,sys; [json.loads(l) for l in open(sys.argv[1])]' "$WORK/out"; then ok; else fail "list json invalid"; fi

# the same bytes again, and the same container from the same input
run a in --solid -o s-again.llyc; rc 0 "create again"
if cmp -s s.llyc s-again.llyc; then ok; else fail "solid output is not deterministic"; fi
# solid beats one stream per file when files are alike
run a in -o plain.llyc; rc 0 "create plain"
if [ "$(stat -c%s s.llyc)" -lt $(($(stat -c%s plain.llyc) - 50000)) ]; then ok; else fail "solid not smaller: $(stat -c%s s.llyc) vs $(stat -c%s plain.llyc)"; fi

# --- block sizes: several blocks, a file larger than the block ----------------
for size in 64K 128K 1M; do
  run a in --solid=$size -o b$size.llyc; rc 0 "create $size"
  run t b$size.llyc; rc 0 "test $size"
  run x b$size.llyc -o out$size; rc 0 "extract $size"
  same_tree in out$size "extract $size"
done
run info b64K.llyc; out_has "method: solid, 4 block(s)" "64K block count"

# --- options ------------------------------------------------------------------
for opt in --no-verify "-1" "-th 2" "--lmode=1" "--rolz" "--osrep" "--osrep=mode=m3" \
           "--metadata=basic" "--metadata=full"; do
  name="$(echo "$opt" | tr -c 'a-z0-9' '_')"
  run a in --solid=128K $opt -o o$name.llyc; rc 0 "create $opt"
  run t o$name.llyc; rc 0 "test $opt"
  run x o$name.llyc -o o$name; rc 0 "extract $opt"
  same_tree in o$name "extract $opt"
done
run a in --solid -n -o dry.llyc; rc 0 "dry-run create"; absent dry.llyc "dry-run create"
run x s.llyc -n -o dryx; rc 0 "dry-run extract"; absent dryx "dry-run extract"
run a in/a/one.txt --solid --osrep -o single.llyc; rc 0 "filtered single file"
run x single.llyc -o single; rc 0 "extract single"
if cmp -s in/a/one.txt single/one.txt; then ok; else fail "single content"; fi
mkdir emptyin && run a emptyin --solid -o e.llyc; rc 0 "empty dir"
run x e.llyc -o eout; rc 0 "extract empty"
mkdir zeros && : > zeros/a && : > zeros/b
run a zeros --solid -o z.llyc; rc 0 "only empty files"
run x z.llyc -o zout; rc 0 "extract only empty files"
same_tree zeros zout "only empty files"

# --- split volumes and stdin --------------------------------------------------
run a in --solid=128K --split=40K -o sp.llyc; rc 0 "split"
run t sp.llyc.001; rc 0 "split test"
run x sp.llyc.001 -o spout; rc 0 "split extract"
same_tree in spout "split extract"
"$BIN" x - -o pipeout < s.llyc >"$WORK/out" 2>"$WORK/err"; RC=$?; rc 0 "stdin extract"
same_tree in pipeout "stdin extract"

# --- metadata: modes, mtimes, hardlinks, symlinks ------------------------------
cp -a in meta
chmod 0600 meta/x.md
touch -d '2001-02-03 04:05:06 UTC' meta/a/one.txt
ln meta/a/one.txt meta/c/link.txt
ln meta/a/one.txt meta/zlink.txt
ln -s ../a/one.txt meta/c/sym
run a meta --solid=64K --metadata=full -o m.llyc; rc 0 "metadata create"
run x m.llyc -o mout; rc 0 "metadata extract"
same_tree meta mout "metadata extract"
if [ "$(stat -c '%a' mout/x.md)" = 600 ]; then ok; else fail "mode lost"; fi
if [ "$(stat -c '%Y' mout/a/one.txt)" = "$(stat -c '%Y' meta/a/one.txt)" ]; then ok; else fail "mtime lost"; fi
if [ "$(stat -c '%i' mout/a/one.txt)" = "$(stat -c '%i' mout/c/link.txt)" ]; then ok; else fail "hardlink lost"; fi
if [ "$(readlink mout/c/sym)" = ../a/one.txt ]; then ok; else fail "symlink lost"; fi

# --- selective extraction (solid and not) --------------------------------------
run a meta --metadata=full -o mplain.llyc; rc 0 "plain for selection"
for c in m.llyc mplain.llyc; do
  run x $c -o sel-$c -i 'a/*'; rc 0 "$c include dir"
  tree_is sel-$c "./a ./a/b ./a/b/two.txt ./a/one.txt ./a/random.bin " "$c include dir"
  if cmp -s meta/a/b/two.txt sel-$c/a/b/two.txt; then ok; else fail "$c selected content"; fi
  # a hardlink without its base becomes the file
  run x $c -o link-$c -i c/link.txt -i zlink.txt; rc 0 "$c links only"
  tree_is link-$c "./c ./c/link.txt ./zlink.txt " "$c links only"
  if cmp -s meta/a/one.txt link-$c/c/link.txt &&
     [ "$(stat -c '%i' link-$c/c/link.txt)" = "$(stat -c '%i' link-$c/zlink.txt)" ]; then
    ok; else fail "$c promoted hardlink"; fi
  run x $c -o ex-$c -x a -x c -x empty; rc 0 "$c exclude dirs"
  tree_is ex-$c "./big.dat ./x.md ./zero ./zlink.txt " "$c exclude dirs"
  run x $c -o dry-$c -n -i x.md; rc 0 "$c selected dry run"; absent dry-$c "$c selected dry run"
  run x $c -o max-$c -i big.dat --max-output=1K; rc 1 "$c selection over --max-output"
  absent max-$c "$c over limit"
  run x $c -o max2-$c -i x.md --max-output=1K; rc 0 "$c selection under --max-output"
  run x $c -o none-$c -i nothing; rc 0 "$c nothing selected"
  err_has "no entry matches" "$c nothing selected warns"
done
run x --max-output=1K s.llyc -o mx; rc 1 "solid --max-output"; absent mx "solid --max-output"
run t --max-output=1K s.llyc; rc 1 "solid t --max-output"
# -f merges a selection into an existing tree
mkdir merged && echo keep > merged/keep
run x s.llyc -f -o merged -i x.md; rc 0 "merge selection"
tree_is merged "./keep ./x.md " "merge selection"

# --- usage errors ---------------------------------------------------------------
run a in/x.md --solid; rc 2 "solid on a raw file"
run a in --solid=1K -o u.llyc; rc 2 "block too small"
run a in --solid=2G -o u.llyc; rc 2 "block too large"
run a in --solid=junk -o u.llyc; rc 2 "block not a size"
run x s.llyc --solid -o u; rc 2 "solid on x"
run a in --solid -o -; rc 2 "solid to stdout"
"$BIN" a - --solid -o u.llyc </dev/null >"$WORK/out" 2>"$WORK/err"; RC=$?; rc 2 "solid from stdin"
absent u.llyc "usage errors"
run a in/a/one.txt -o raw.lly; rc 0 "raw"
run x raw.lly -i '*' -o rawx; rc 1 "selection on a raw stream"; absent rawx "selection on raw"
no_temps "after normal runs"

# --- hostile manifests -----------------------------------------------------------
# $1 label, then solid_reseal.py arguments; base is a multi-block container
hostile() {
  local label="$1"; shift
  python3 -I "$RESEAL" b64K.llyc "bad.llyc" "$@" || { fail "reseal $label"; return; }
  run t bad.llyc; rc 1 "t $label"; err_has "malformed container" "t $label"
  run x bad.llyc -o bad-out; rc 1 "x $label"; absent bad-out "x $label"
  run list bad.llyc; rc 1 "list $label"
}
hostile "block count" set 96 4 0xffffffff
hostile "too few blocks" set 96 4 1
hostile "reserved" set 100 4 1
hostile "block offset" block 0 off 33
hostile "block stored" block 0 stored 0
hostile "block stored huge" block 0 stored 0xffffffffffffffff
hostile "block raw zero" block 0 raw 0
hostile "block raw huge" block 0 raw 0x7fffffffffffffff
hostile "entry block" entry 0 block 4096
hostile "entry block huge" entry 0 block 0xffffffffffffffff
hostile "entry offset" entry 0 off 0xfffffffffffffff0
hostile "entry overlap" entry 1 off 0
hostile "entry size" entry 0 size 0xffffffffffffffff
hostile "entry method" entry 0 method 1
hostile "metadata policy" set 80 4 7
hostile "manifest prefix magic" prefix 0 4 0x41414141
hostile "manifest prefix reserved" prefix 4 4 1
hostile "manifest size short" prefix 8 8 200
hostile "manifest size long" prefix 8 8 100000
hostile "manifest size huge" prefix 8 8 0xffffffffffffffff
no_temps "hostile manifests"

# the manifest of many small files is compressed
mkdir many && for i in $(seq 1 500); do echo "item $i" > many/entry-with-a-long-name-$i.txt; done
run a many --solid -o many.llyc; rc 0 "many files"
if [ "$(stat -c%s many.llyc)" -lt $((500 * 60)) ]; then ok; else fail "manifest not compressed: $(stat -c%s many.llyc)"; fi
run x many.llyc -o manyx; rc 0 "extract many"; same_tree many manyx "extract many"

# a damaged block fails t and x, and publishes nothing
python3 -I - <<'PY'
b = bytearray(open('b64K.llyc', 'rb').read())
b[32 + 2000] ^= 0x55
open('damaged.llyc', 'wb').write(b)
PY
run t damaged.llyc; rc 1 "t damaged block"; err_has "ERROR:" "t damaged block"
run x damaged.llyc -o dmg; rc 1 "x damaged block"; absent dmg "x damaged block"
no_temps "damaged block"

# random mutants: a clean result (0 or 1) every time, never a crash or a leftover
python3 -I "$RESEAL" b64K.llyc fuzz fuzz 1 200 || fail "fuzz generation"
BADFUZZ=0
for f in fuzz/*.llyc; do
  timeout 60 "$BIN" x "$f" -o fz --max-output=16M >/dev/null 2>"$WORK/err"; r=$?
  if [ $r -gt 1 ]; then BADFUZZ=1; fail "fuzz $f: exit $r"; break; fi
  rm -rf "$WORK/fz"
done
[ $BADFUZZ -eq 0 ] && ok
no_temps "fuzz"

if [ "$FAILS" -ne 0 ]; then
  echo "solid_smoke: $FAILS of $CHECKS checks failed" >&2
  exit 1
fi
echo "solid_smoke: $CHECKS checks passed"
exit 0
