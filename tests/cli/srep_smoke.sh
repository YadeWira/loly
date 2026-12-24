#!/bin/bash
# Optional dedup filter pipeline smoke tests: embedded OSREP (MIT) and
# external SREP driver (optional; exercised only when a binary is available).
# Usage: tests/cli/srep_smoke.sh [path-to-loly]
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BIN="${1:-$ROOT/build/loly}"
if [ "${BIN#/}" = "$BIN" ]; then
  BIN="$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")"
fi

if [ ! -x "$BIN" ]; then
  echo "srep_smoke: $BIN not built; run make first" >&2
  exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/loly-wp40-srep.XXXXXX")" || exit 1
trap 'rm -rf "$WORK"' EXIT
TMPD="$WORK/srep-tmp"
mkdir -p "$TMPD"

OUT="$WORK/stdout"
ERR="$WORK/stderr"
RC=0
CHECKS=0
FAILS=0

fail_msg() {
  echo "FAIL: $1" >&2
  if [ -s "$ERR" ]; then
    echo "  stderr: $(head -c 400 "$ERR" | tr '\n' ' ')" >&2
  fi
  if [ -s "$OUT" ]; then
    echo "  stdout: $(head -c 400 "$OUT" | tr '\n' ' ')" >&2
  fi
}

ok() { CHECKS=$((CHECKS + 1)); }
fail() { fail_msg "$1"; FAILS=$((FAILS + 1)); }

run() {
  TMPDIR="$TMPD" "$BIN" "$@" >"$OUT" 2>"$ERR"
  RC=$?
}

in_dir() {
  local d="$1"; shift
  ( cd "$d" && TMPDIR="$TMPD" "$BIN" "$@" ) >"$OUT" 2>"$ERR"
  RC=$?
}

expect_rc() {
  local want="$1" label="$2"
  if [ "$RC" -eq "$want" ]; then ok; else fail "$label: exit $RC, wanted $want"; fi
}
expect_stdout_has() {
  local needle="$1" label="$2"
  if grep -Fq -- "$needle" "$OUT"; then ok; else fail "$label: stdout lacks \"$needle\""; fi
}
expect_stdout_lacks() {
  local needle="$1" label="$2"
  if grep -Fq -- "$needle" "$OUT"; then fail "$label: stdout has \"$needle\""; else ok; fi
}
expect_stderr_has() {
  local needle="$1" label="$2"
  if grep -Fq -- "$needle" "$ERR"; then ok; else fail "$label: stderr lacks \"$needle\""; fi
}
expect_stderr_lacks() {
  local needle="$1" label="$2"
  if grep -Fq -- "$needle" "$ERR"; then fail "$label: stderr has \"$needle\""; else ok; fi
}
expect_stdout_empty() {
  local label="$1"
  if [ ! -s "$OUT" ]; then ok; else fail "$label: stdout should be empty"; fi
}
expect_exists() {
  local path="$1" label="$2"
  if [ -e "$path" ] || [ -L "$path" ]; then ok; else fail "$label: missing $path"; fi
}
expect_absent() {
  local path="$1" label="$2"
  if [ ! -e "$path" ] && [ ! -L "$path" ]; then ok; else fail "$label: should not exist: $path"; fi
}
expect_dir() {
  local path="$1" label="$2"
  if [ -d "$path" ] && [ ! -L "$path" ]; then ok; else fail "$label: not a directory: $path"; fi
}
expect_cmp() {
  local a="$1" b="$2" label="$3"
  if cmp -s "$a" "$b"; then ok; else fail "$label: differ: $a vs $b"; fi
}
expect_no_temps() {
  local label="$1"
  local found
  found="$(find "$WORK" -maxdepth 3 \( -name '.loly-tmp-*' -o -name '.loly-srep-*' \) -print 2>/dev/null | head -n 1)"
  if [ -z "$found" ]; then ok; else fail "$label: left temporary $found"; fi
}
json_check() {
  local file="$1" label="$2"
  if python3 -I -c 'import json,sys
p=sys.argv[1]
n=0
for line in open(p, encoding="utf-8"):
    line=line.strip()
    if line:
        json.loads(line); n+=1
sys.exit(0 if n else 1)' "$file" 2>/dev/null; then
    ok
  else
    fail "$label: invalid JSON output"
  fi
}
expect_container_magic() {
  local path="$1" label="$2"
  local m
  m="$(head -c 8 "$path" 2>/dev/null | od -An -tx1 | tr -d ' \n')"
  if [ "$m" = "4c4f4c5943544e1a" ]; then ok; else fail "$label: container magic is $m"; fi
}
expect_raw_magic() {
  local path="$1" label="$2"
  local m
  m="$(head -c 8 "$path" 2>/dev/null | od -An -tx1 | tr -d ' \n')"
  if [ "$m" = "444828601f200000" ]; then ok; else fail "$label: raw magic is $m"; fi
}

# --- fixtures -------------------------------------------------------------
RUN="$WORK/run"
mkdir -p "$RUN/tree/nested/deep" "$RUN/tree/empty-dir" "$RUN/tree/another empty dir"

python3 -I - "$RUN" <<'PY'
import os, random, sys
run = sys.argv[1]
rng = random.Random(1234)
block = bytes(rng.randrange(256) for _ in range(32768))
rep = block * 4 + (b'The quick brown fox jumps over the lazy dog.\n' * 1500)
open(os.path.join(run, 'rep.bin'), 'wb').write(rep)
binary = bytes(rng.randrange(256) for _ in range(32768))
open(os.path.join(run, 'binary.bin'), 'wb').write(binary)
open(os.path.join(run, 'empty.bin'), 'wb').write(b'')
open(os.path.join(run, 'text.txt'), 'wb').write(b'hello hello hello\n')
open(os.path.join(run, 'raw.txt'), 'wb').write(b'raw unfiltered content\n')
PY

printf 'hello\n' > "$RUN/tree/hello.txt"
printf 'spaced file\n' > "$RUN/tree/nested/name with spaces.txt"
printf 'unicode-ish\n' > "$RUN/tree/nested/deep/café-ü 日本.txt"
: > "$RUN/tree/empty.bin"
cp "$RUN/rep.bin" "$RUN/tree/nested/rep.bin"
cp "$RUN/binary.bin" "$RUN/tree/binary.dat"
ln -s hello.txt "$RUN/tree/link-to-hello"
EXPECTED_TOTAL=$(find "$RUN/tree" -type f -printf '%s\n' | awk '{s+=$1} END {print s+0}')
HELLO_SHA=$(sha256sum "$RUN/text.txt" | cut -d' ' -f1)

# --- OSREP single-file container roundtrip --------------------------------
in_dir "$RUN" a --osrep text.txt
expect_rc 0 "osrep a text default"
expect_exists "$RUN/text.txt.llyc" "osrep output is .llyc"
expect_absent "$RUN/text.txt.lly" "osrep output not .lly"
expect_stdout_has "text.txt -> text.txt.llyc: OK" "osrep output line"
expect_stdout_has "(container: 1 entries)" "osrep container entry count"
expect_container_magic "$RUN/text.txt.llyc" "osrep container magic"
expect_no_temps "osrep a text"

run list "$RUN/text.txt.llyc"
expect_rc 0 "osrep list"
expect_stdout_has "loly container, 1 entries (1 files, 0 directories), filter osrep" "osrep list header"
expect_stdout_has "f  18 B  stored " "osrep list entry size"
expect_stdout_has "text.txt  [osrep]" "osrep list entry filter"

run info "$RUN/text.txt.llyc"
expect_rc 0 "osrep info"
expect_stdout_has "format: loly container (version 2)" "osrep info version"
expect_stdout_has "filter: osrep" "osrep info filter"
expect_stdout_has "filter_params: minlen=512,align=16,block=8388608,digest=off" "osrep info default params"
expect_stdout_has "filter_version: OSREP 0.1.3" "osrep info version metadata"

run list --json "$RUN/text.txt.llyc"
expect_rc 0 "osrep list json"
json_check "$OUT" "osrep list json"
expect_stdout_has '"container_version":2' "osrep list json version"
expect_stdout_has '"filter":"osrep"' "osrep list json filter"
expect_stdout_has '"filter_version":"OSREP 0.1.3"' "osrep list json filter version"
expect_stdout_has '"filter_params":"minlen=512,align=16,block=8388608,digest=off"' "osrep list json filter params"
expect_stdout_has '"sha256":"'"$HELLO_SHA"'"' "osrep list json sha"
expect_stdout_has '"filter":"osrep","filter_params":"minlen=512' "osrep list json entry filter"
expect_stdout_has '"summary":' "osrep list json summary"

run info --json "$RUN/text.txt.llyc"
expect_rc 0 "osrep info json"
json_check "$OUT" "osrep info json"
expect_stdout_has '"container":true' "osrep info json container"
expect_stdout_has '"filter":"osrep"' "osrep info json filter"

run t "$RUN/text.txt.llyc"
expect_rc 0 "osrep t"
expect_stdout_has "text.txt.llyc: OK  18 B decoded  (container: 1 entries)" "osrep t line"

run t --json --stats "$RUN/text.txt.llyc"
expect_rc 0 "osrep t json stats"
json_check "$OUT" "osrep t json"
expect_stdout_has '"out_bytes":18' "osrep t json out"
expect_stdout_has '"filter":"osrep"' "osrep t json filter"
expect_stdout_has '"stats":{"codec_ms":' "osrep t json stats object"

run x -o "$WORK/out-text" "$RUN/text.txt.llyc"
expect_rc 0 "osrep x"
expect_cmp "$RUN/text.txt" "$WORK/out-text/text.txt" "osrep x content"
expect_no_temps "osrep x"
run x -n --json -o "$WORK/out-dry" "$RUN/text.txt.llyc"
expect_rc 0 "osrep x dry-run"
json_check "$OUT" "osrep x dry-run json"
expect_stdout_has '"dry_run":true' "osrep x dry-run flag"
expect_absent "$WORK/out-dry" "osrep x dry-run dest absent"
expect_no_temps "osrep x dry-run"
run x -o "$WORK/out-text" "$RUN/text.txt.llyc"
expect_rc 1 "osrep x existing refused"
expect_stderr_has "output already exists" "osrep x existing message"
run x -q -f -o "$WORK/out-text" "$RUN/text.txt.llyc"
expect_rc 0 "osrep x force quiet"
expect_stdout_empty "osrep x quiet"
expect_cmp "$RUN/text.txt" "$WORK/out-text/text.txt" "osrep x force content"

mkdir -p "$WORK/extractarea"
cp "$RUN/text.txt.llyc" "$WORK/extractarea/text.txt.llyc"
in_dir "$WORK/extractarea" x -q text.txt.llyc
expect_rc 0 "osrep x default name"
expect_cmp "$RUN/text.txt" "$WORK/extractarea/text.txt" "osrep x default content is a file"
expect_no_temps "osrep x default"

# --- OSREP empty / binary / repetitive / params / determinism -------------
for f in empty.bin binary.bin rep.bin; do
  in_dir "$RUN" a -q --osrep --threads=1 "$f" -o "$f.llyc"
  expect_rc 0 "osrep a $f"
  expect_container_magic "$RUN/$f.llyc" "osrep magic $f"
  run t "$RUN/$f.llyc"
  expect_rc 0 "osrep t $f"
  run x -q -o "$WORK/out-$f" "$RUN/$f.llyc"
  expect_rc 0 "osrep x $f"
  expect_cmp "$RUN/$f" "$WORK/out-$f/$f" "osrep roundtrip $f"
done
REP_SIZE=$(stat -c%s "$RUN/rep.bin")
REP_LLYC=$(stat -c%s "$RUN/rep.bin.llyc")
if [ "$REP_LLYC" -lt "$REP_SIZE" ]; then ok; else fail "osrep rep container not smaller than input ($REP_LLYC >= $REP_SIZE)"; fi

in_dir "$RUN" a -q --osrep=minlen=64,align=1,block=64K,digest=on --threads=1 rep.bin -o params1.llyc
expect_rc 0 "osrep params ="
in_dir "$RUN" a -q --osrep:l=64,a=1,b=64K,hash=on --threads=1 rep.bin -o params2.llyc
expect_rc 0 "osrep params :"
in_dir "$RUN" a -q --osrep=digest=on,minlen=64,align=1,block=64K --threads=1 rep.bin -o params3.llyc
expect_rc 0 "osrep params order"
expect_cmp "$RUN/params1.llyc" "$RUN/params2.llyc" "osrep params alias deterministic"
expect_cmp "$RUN/params1.llyc" "$RUN/params3.llyc" "osrep params order deterministic"
run info "$RUN/params1.llyc"
expect_stdout_has "filter_params: minlen=64,align=1,block=65536,digest=on" "osrep params canonical"
run t "$RUN/params1.llyc"
expect_rc 0 "osrep params t"
run x -q -o "$WORK/out-params" "$RUN/params1.llyc"
expect_rc 0 "osrep params x"
expect_cmp "$RUN/rep.bin" "$WORK/out-params/rep.bin" "osrep params content"
in_dir "$RUN" a -q --osrep --threads=1 rep.bin -o det1.llyc
in_dir "$RUN" a -q --osrep --threads=1 rep.bin -o det2.llyc
expect_cmp "$RUN/det1.llyc" "$RUN/det2.llyc" "osrep deterministic container"

# A filtered stream of several MiB (nothing to dedup): verify and extraction
# collect it in memory over many writes.
seq 1 700000 > "$RUN/big.txt"
in_dir "$RUN" a -q --level=1 --osrep big.txt -o big.llyc
expect_rc 0 "osrep big a"
run t "$RUN/big.llyc"
expect_rc 0 "osrep big t"
run x -q -o "$WORK/out-big" "$RUN/big.llyc"
expect_rc 0 "osrep big x"
expect_cmp "$RUN/big.txt" "$WORK/out-big/big.txt" "osrep big content"

# --- OSREP v6 modes (-m0..-m5/-mx), m6 mode key and v6 parameters ---------
in_dir "$RUN" a -q --osrep=mode=m6 --threads=1 rep.bin -o mode6.llyc
expect_rc 0 "osrep mode=m6 a"
expect_cmp "$RUN/det1.llyc" "$RUN/mode6.llyc" "osrep mode=m6 equals default"
run info "$RUN/mode6.llyc"
expect_rc 0 "osrep mode=m6 info"
expect_stdout_has "filter_params: minlen=512,align=16,block=8388608,digest=off" "osrep mode=m6 canonical params"

for m in m0 m1 m2 m3 m4 m5 mx; do
  in_dir "$RUN" a -q --osrep=mode=$m --threads=1 rep.bin -o "v6-$m.llyc"
  expect_rc 0 "osrep v6 a $m"
  expect_container_magic "$RUN/v6-$m.llyc" "osrep v6 magic $m"
  run list "$RUN/v6-$m.llyc"
  expect_rc 0 "osrep v6 list $m"
  expect_stdout_has "filter osrep" "osrep v6 list header $m"
  expect_stdout_has "rep.bin  [osrep]" "osrep v6 list entry $m"
  run info "$RUN/v6-$m.llyc"
  expect_rc 0 "osrep v6 info $m"
  expect_stdout_has "filter_version: OSREP 0.1.3" "osrep v6 version $m"
  canonical_m="$m"
  if [ "$m" = "mx" ]; then canonical_m="m5"; fi
  expect_stdout_has "filter_params: mode=$canonical_m,minlen=4,block=8388608,digest=on,stride=1,chain=16,threads=0,seed=0,dup=" "osrep v6 canonical params $m"
  run list --json "$RUN/v6-$m.llyc"
  expect_rc 0 "osrep v6 list json $m"
  json_check "$OUT" "osrep v6 list json $m"
  expect_stdout_has '"filter":"osrep"' "osrep v6 json filter $m"
  expect_stdout_has "\"filter_params\":\"mode=$canonical_m," "osrep v6 json params $m"
  run t "$RUN/v6-$m.llyc"
  expect_rc 0 "osrep v6 t $m"
  expect_stdout_has "v6-$m.llyc: OK" "osrep v6 t line $m"
  run x -q -o "$WORK/out-v6-$m" "$RUN/v6-$m.llyc"
  expect_rc 0 "osrep v6 x $m"
  expect_cmp "$RUN/rep.bin" "$WORK/out-v6-$m/rep.bin" "osrep v6 content $m"
done
expect_cmp "$RUN/v6-m5.llyc" "$RUN/v6-mx.llyc" "osrep mx alias equals m5"
run info "$RUN/v6-m0.llyc"
expect_stdout_has "filter_params: mode=m0,minlen=4,block=8388608,digest=on,stride=1,chain=16,threads=0,seed=0,dup=off" "osrep v6 m0 canonical"
run info "$RUN/v6-m1.llyc"
expect_stdout_has "filter_params: mode=m1,minlen=4,block=8388608,digest=on,stride=1,chain=16,threads=0,seed=0,dup=on" "osrep v6 m1 canonical"
run info "$RUN/v6-m2.llyc"
expect_stdout_has "filter_params: mode=m2,minlen=4,block=8388608,digest=on,stride=1,chain=16,threads=0,seed=0,dup=on" "osrep v6 m2 canonical"

for m in m0 m1 m6; do
  in_dir "$RUN" a -q --osrep=mode=$m "$RUN/empty.bin" -o "empty-$m.llyc"
  expect_rc 0 "osrep empty v6 a $m"
  run t "$RUN/empty-$m.llyc"
  expect_rc 0 "osrep empty v6 t $m"
  run x -q -o "$WORK/out-empty-$m" "$RUN/empty-$m.llyc"
  expect_rc 0 "osrep empty v6 x $m"
  expect_cmp "$RUN/empty.bin" "$WORK/out-empty-$m/empty.bin" "osrep empty v6 content $m"
done

in_dir "$RUN" a -q --osrep=mode=m3,minlen=8,block=64K,digest=on,stride=2,chain=8,threads=1,seed=7 --threads=1 rep.bin -o v6p1.llyc
expect_rc 0 "osrep v6 params a"
in_dir "$RUN" a -q --osrep=mode=m3,l=8,b=64K,hash=on,stride=2,chain=8,threads=1,seed=7 --threads=1 rep.bin -o v6p2.llyc
expect_rc 0 "osrep v6 params aliases"
in_dir "$RUN" a -q --osrep=threads=1,seed=7,chain=8,stride=2,digest=on,block=64K,minlen=8,mode=m3 --threads=1 rep.bin -o v6p3.llyc
expect_rc 0 "osrep v6 params order"
expect_cmp "$RUN/v6p1.llyc" "$RUN/v6p2.llyc" "osrep v6 params aliases deterministic"
expect_cmp "$RUN/v6p1.llyc" "$RUN/v6p3.llyc" "osrep v6 params order deterministic"
run info "$RUN/v6p1.llyc"
expect_stdout_has "filter_params: mode=m3,minlen=8,block=65536,digest=on,stride=2,chain=8,threads=1,seed=7,dup=off" "osrep v6 params canonical"
run t "$RUN/v6p1.llyc"
expect_rc 0 "osrep v6 params t"
run x -q -o "$WORK/out-v6p1" "$RUN/v6p1.llyc"
expect_rc 0 "osrep v6 params x"
expect_cmp "$RUN/rep.bin" "$WORK/out-v6p1/rep.bin" "osrep v6 params content"

in_dir "$RUN" a -q --osrep=mode=m3,dup=on,digest=off --threads=1 rep.bin -o v6dup.llyc
expect_rc 0 "osrep v6 dup a"
run info "$RUN/v6dup.llyc"
expect_stdout_has "filter_params: mode=m3,minlen=4,block=8388608,digest=off,stride=1,chain=16,threads=0,seed=0,dup=on" "osrep v6 dup canonical"
run t "$RUN/v6dup.llyc"
expect_rc 0 "osrep v6 dup t"
run x -q -o "$WORK/out-v6dup" "$RUN/v6dup.llyc"
expect_rc 0 "osrep v6 dup x"
expect_cmp "$RUN/rep.bin" "$WORK/out-v6dup/rep.bin" "osrep v6 dup content"

# progress on a v6-mode container: single-pass hook
run a --osrep=mode=m3 --progress=always --threads=1 -o "$WORK/prog-v6.llyc" "$RUN/rep.bin"
expect_rc 0 "osrep v6 progress a"
expect_stderr_has "Compressing rep.bin 100%" "osrep v6 progress compress"
expect_stderr_has "Verifying rep.bin 100%" "osrep v6 progress verify"
run t --progress=always "$RUN/v6-m3.llyc"
expect_rc 0 "osrep v6 progress t"
expect_stderr_has "Testing v6-m3.llyc 100%" "osrep v6 progress test"
expect_no_temps "osrep v6"

# Optional decoder-only build (if built): v7 fixture and v6 container decode
# without any encoder or external binary.
DECBIN="${LOLY_TEST_DECODER_BIN:-$ROOT/build/linux-x64-decoder/loly}"
if [ -x "$DECBIN" ]; then
  "$DECBIN" t "$RUN/v6-m3.llyc" >"$OUT" 2>"$ERR"; RC=$?
  expect_rc 0 "osrep v6 decoder-only t"
  expect_stdout_has "v6-m3.llyc: OK" "osrep v6 decoder-only t line"
  "$DECBIN" x -q -o "$WORK/out-dec-v6" "$RUN/v6-m3.llyc" >"$OUT" 2>"$ERR"; RC=$?
  expect_rc 0 "osrep v6 decoder-only x"
  expect_cmp "$RUN/rep.bin" "$WORK/out-dec-v6/rep.bin" "osrep v6 decoder-only content"
  "$DECBIN" t "$ROOT/tests/fixtures/containers/osrep_single.llyc" >"$OUT" 2>"$ERR"; RC=$?
  expect_rc 0 "osrep v7 decoder-only fixture t"
fi

# --- OSREP directory tree, dry-run, overwrite, output-dir, multi ----------
in_dir "$RUN" a --osrep tree
expect_rc 0 "osrep a tree"
expect_exists "$RUN/tree.llyc" "osrep tree output"
expect_stderr_has 'skipping symlink "link-to-hello"' "osrep tree symlink warning"
expect_stdout_has "1 warning(s)" "osrep tree warning count"
expect_no_temps "osrep a tree"
run list --json "$RUN/tree.llyc"
expect_rc 0 "osrep tree list json"
json_check "$OUT" "osrep tree json"
expect_stdout_has '"filter":"osrep"' "osrep tree json filter"
expect_stdout_has '"entry_count":10' "osrep tree entry count"
expect_stdout_has '"file_count":6' "osrep tree file count"
expect_stdout_has '"dir_count":4' "osrep tree dir count"
run info "$RUN/tree.llyc"
expect_stdout_has "entries: 10 (6 files, 4 directories)" "osrep tree info entries"
expect_stdout_has "original_size: $EXPECTED_TOTAL B" "osrep tree original size"
run t --stats "$RUN/tree.llyc"
expect_rc 0 "osrep tree t"
expect_stdout_has "tree.llyc: OK  $EXPECTED_TOTAL B decoded" "osrep tree t output"
expect_stdout_has "stats: codec " "osrep tree stats"
run t --json --stats "$RUN/tree.llyc"
expect_rc 0 "osrep tree t json"
json_check "$OUT" "osrep tree t json"
expect_stdout_has '"out_bytes":'"$EXPECTED_TOTAL" "osrep tree t json out"
expect_stdout_has '"filter":"osrep"' "osrep tree t json filter"
run x -o "$WORK/out-tree" "$RUN/tree.llyc"
expect_rc 0 "osrep tree x"
expect_cmp "$RUN/tree/hello.txt" "$WORK/out-tree/hello.txt" "osrep tree hello"
expect_cmp "$RUN/tree/nested/name with spaces.txt" "$WORK/out-tree/nested/name with spaces.txt" "osrep tree spaced"
expect_cmp "$RUN/tree/nested/deep/café-ü 日本.txt" "$WORK/out-tree/nested/deep/café-ü 日本.txt" "osrep tree unicode"
expect_cmp "$RUN/tree/nested/rep.bin" "$WORK/out-tree/nested/rep.bin" "osrep tree nested rep"
expect_cmp "$RUN/tree/binary.dat" "$WORK/out-tree/binary.dat" "osrep tree binary"
expect_cmp "$RUN/tree/empty.bin" "$WORK/out-tree/empty.bin" "osrep tree empty file"
expect_dir "$WORK/out-tree/empty-dir" "osrep tree empty dir"
expect_dir "$WORK/out-tree/another empty dir" "osrep tree space dir"
expect_absent "$WORK/out-tree/link-to-hello" "osrep tree no symlink"
expect_no_temps "osrep tree x"

in_dir "$RUN" a -n --json --osrep -o dry.llyc tree
expect_rc 0 "osrep a tree dry-run"
json_check "$OUT" "osrep tree dry-run json"
expect_stdout_has '"dry_run":true' "osrep tree dry-run flag"
expect_stdout_has '"container":true' "osrep tree dry-run container"
expect_stdout_has '"filter":"osrep"' "osrep tree dry-run filter"
expect_stdout_has '"filter_version":"OSREP 0.1.3"' "osrep tree dry-run filter version"
expect_absent "$RUN/dry.llyc" "osrep tree dry-run no output"
expect_no_temps "osrep tree dry-run"
in_dir "$RUN" a --osrep tree
expect_rc 1 "osrep a tree overwrite refused"
expect_stderr_has "output already exists" "osrep tree overwrite message"
in_dir "$RUN" a -q -f --osrep tree
expect_rc 0 "osrep a tree force"
expect_stdout_empty "osrep tree quiet force"
run t "$RUN/tree.llyc"
expect_rc 0 "osrep tree t after force"
run t --max-output=10 "$RUN/tree.llyc"
expect_rc 1 "osrep tree max-output low"
expect_stderr_has "--max-output exceeded" "osrep tree max-output message"
run t --max-output="$EXPECTED_TOTAL" "$RUN/tree.llyc"
expect_rc 0 "osrep tree max-output exact"
run x --max-output=10 -o "$WORK/out-maxlow" "$RUN/tree.llyc"
expect_rc 1 "osrep tree x max-output low"
expect_absent "$WORK/out-maxlow" "osrep tree x max-output no dest"

mkdir -p "$WORK/outbase1" "$WORK/outbase2"
run a -q --osrep --output-dir="$WORK/outbase1" "$RUN/text.txt"
expect_rc 0 "osrep output-dir file"
expect_exists "$WORK/outbase1/text.txt.llyc" "osrep output-dir file output"
run a -q --osrep --output-dir="$WORK/outbase2" "$RUN/tree"
expect_rc 0 "osrep output-dir dir"
expect_exists "$WORK/outbase2/tree.llyc" "osrep output-dir dir output"
run t "$WORK/outbase2/tree.llyc"
expect_rc 0 "osrep output-dir tree t"

mkdir -p "$WORK/multiout"
in_dir "$RUN" a -q --osrep -o "$WORK/multiout" tree raw.txt
expect_rc 0 "osrep multi inputs"
expect_exists "$WORK/multiout/tree.llyc" "osrep multi tree"
expect_exists "$WORK/multiout/raw.txt.llyc" "osrep multi filtered raw is .llyc"
expect_absent "$WORK/multiout/raw.txt.lly" "osrep multi raw not .lly"
run list "$WORK/multiout/raw.txt.llyc"
expect_rc 0 "osrep multi raw list"
expect_stdout_has "1 entries (1 files, 0 directories), filter osrep" "osrep multi raw container"
expect_stdout_has "raw.txt  [osrep]" "osrep multi raw entry name"
run t "$WORK/multiout/raw.txt.llyc"
expect_rc 0 "osrep multi raw t"
run x -q -o "$WORK/out-multi-raw" "$WORK/multiout/raw.txt.llyc"
expect_rc 0 "osrep multi raw x"
expect_cmp "$RUN/raw.txt" "$WORK/out-multi-raw/raw.txt" "osrep multi raw content"
in_dir "$RUN" a -q --osrep -o single-exact.llyc raw.txt
expect_rc 0 "osrep single -o"
expect_exists "$RUN/single-exact.llyc" "osrep single -o output"
expect_absent "$RUN/raw.txt.llyc" "osrep single -o default not created"

# --- progress / stats on filtered containers ------------------------------
run a --osrep --progress=always -o "$WORK/prog.llyc" "$RUN/text.txt"
expect_rc 0 "osrep progress a"
expect_stderr_has "Compressing text.txt 100%" "osrep progress a line"
expect_stderr_has "Verifying text.txt 100%" "osrep progress a verify"
expect_stderr_lacks "osrep" "osrep progress a hides internal phases"
run t --progress=always "$RUN/tree.llyc"
expect_rc 0 "osrep progress t"
expect_stderr_has "Testing tree.llyc 100%" "osrep progress line"
expect_stderr_lacks "osrep" "osrep progress t hides internal phases"
if LC_ALL=C grep -q $'\r' "$ERR" || LC_ALL=C grep -q $'\033' "$ERR"; then
  fail "osrep progress: CR/ANSI on redirected stderr"
else ok; fi

# Cancellation during the --osrep pre-filter read+SHA-256 phase: must exit
# 130 promptly (SIGINT), leave no output and no temp files.
python3 -I - "$WORK/cancel-big.bin" <<'PY'
import sys
with open(sys.argv[1], 'wb') as f:
    block = b'0123456789ABCDEF' * 4096
    for _ in range(128):
        f.write(block)
PY
rm -f "$WORK/cancel-big.llyc" "$WORK/cancel-big.err"
TMPDIR="$TMPD" "$BIN" a --osrep --progress=always -o "$WORK/cancel-big.llyc" "$WORK/cancel-big.bin" >/dev/null 2>"$WORK/cancel-big.err" &
OPID=$!
SAW=0
for i in $(seq 1 200); do
  if [ -s "$WORK/cancel-big.err" ] && grep -Fq "Compressing cancel-big.bin" "$WORK/cancel-big.err"; then
    SAW=1; break
  fi
  if ! kill -0 "$OPID" 2>/dev/null; then break; fi
  sleep 0.02
done
if [ "$SAW" -eq 1 ] && kill -0 "$OPID" 2>/dev/null; then
  kill -INT "$OPID" 2>/dev/null
  wait "$OPID"; CRC=$?
  if [ "$CRC" -eq 130 ]; then ok; else fail "osrep cancel read/hash exit $CRC, wanted 130"; fi
  if grep -Fq "interrupted" "$WORK/cancel-big.err"; then ok; else fail "osrep cancel read/hash stderr lacks interrupted"; fi
  expect_absent "$WORK/cancel-big.llyc" "osrep cancel read/hash no output"
  expect_no_temps "osrep cancel read/hash"
else
  kill -INT "$OPID" 2>/dev/null
  wait "$OPID" 2>/dev/null
  fail "osrep cancel progress line never appeared"
fi

# --- raw .lly streams remain unchanged pure v22c4b -------------------------
in_dir "$RUN" a raw.txt
expect_rc 0 "raw a unfiltered"
expect_exists "$RUN/raw.txt.lly" "raw output .lly"
expect_absent "$RUN/raw.txt.llyc" "raw output not container"
expect_raw_magic "$RUN/raw.txt.lly" "raw magic unchanged"
run t "$RUN/raw.txt.lly"
expect_rc 0 "raw t"
run x -q -o "$WORK/out-raw-unfiltered.txt" "$RUN/raw.txt.lly"
expect_rc 0 "raw x"
expect_cmp "$RUN/raw.txt" "$WORK/out-raw-unfiltered.txt" "raw x content"
in_dir "$RUN" a -q --osrep raw.txt -o raw-filtered.llyc
expect_rc 0 "raw filtered a"
expect_container_magic "$RUN/raw-filtered.llyc" "raw filtered container magic"
run x -q -o "$WORK/out-raw-filtered" "$RUN/raw-filtered.llyc"
expect_rc 0 "raw filtered x"
expect_cmp "$RUN/raw.txt" "$WORK/out-raw-filtered/raw.txt" "raw filtered content"

# --- committed fixtures ----------------------------------------------------
OSREPFIX="$ROOT/tests/fixtures/containers/osrep_single.llyc"
if [ -f "$OSREPFIX" ]; then
  run list "$OSREPFIX"
  expect_rc 0 "osrep fixture list"
  expect_stdout_has "filter osrep" "osrep fixture filter"
  run info "$OSREPFIX"
  expect_stdout_has "filter_version: OSREP 0.0.23" "osrep fixture version"
  run t "$OSREPFIX"
  expect_rc 0 "osrep fixture t"
  expect_stdout_has "osrep_single.llyc: OK  16384 B decoded" "osrep fixture t size"
  run x -q -o "$WORK/out-osrep-fix" "$OSREPFIX"
  expect_rc 0 "osrep fixture x"
  expect_cmp "$ROOT/tests/fixtures/inputs/text_16k.bin" "$WORK/out-osrep-fix/text_16k.bin" "osrep fixture content"
else
  fail "missing osrep fixture $OSREPFIX"
fi
V1FIX="$ROOT/tests/fixtures/containers/v1_single.llyc"
if [ -f "$V1FIX" ]; then
  run t "$V1FIX"
  expect_rc 0 "v1 fixture t with filter build"
  run x -q -o "$WORK/out-v1" "$V1FIX"
  expect_rc 0 "v1 fixture x with filter build"
  expect_cmp "$ROOT/tests/fixtures/inputs/zero_1.bin" "$WORK/out-v1/zero_1.bin" "v1 fixture content"
else
  fail "missing v1 fixture $V1FIX"
fi

# --- usage errors exit 2 ---------------------------------------------------
check_usage() {
  local label="$1"; shift
  run "$@"
  expect_rc 2 "$label"
}
check_usage "both filters" a --osrep --srep "$RUN/text.txt"
expect_stderr_has "mutually exclusive" "both filters message"
check_usage "both filters reversed" a --srep --osrep "$RUN/text.txt"
expect_stderr_has "mutually exclusive" "both filters reversed message"
check_usage "bad minlen" a --osrep=minlen=5 -o "$WORK/bad1.llyc" "$RUN/text.txt"
expect_stderr_has "minlen" "bad minlen message"
check_usage "bad align" a --osrep=align=0 -o "$WORK/bad2.llyc" "$RUN/text.txt"
check_usage "bad block" a --osrep=block=1K -o "$WORK/bad3.llyc" "$RUN/text.txt"
check_usage "bad param key" a --osrep=foo=1 -o "$WORK/bad4.llyc" "$RUN/text.txt"
check_usage "empty osrep params" a --osrep= -o "$WORK/bad5.llyc" "$RUN/text.txt"
check_usage "empty srep params" a --srep= -o "$WORK/bad6.llyc" "$RUN/text.txt"
check_usage "srep delete rejected" a --srep=-delete -o "$WORK/bad7.llyc" "$RUN/text.txt"
check_usage "srep temp rejected" a --srep=-temp=/tmp/x -o "$WORK/bad8.llyc" "$RUN/text.txt"
check_usage "srep path token rejected" a --srep=/bin/sh -o "$WORK/bad9.llyc" "$RUN/text.txt"
check_usage "srep -d rejected" a --srep=-d -o "$WORK/bad10.llyc" "$RUN/text.txt"
check_usage "filter on x" x --osrep "$RUN/tree.llyc"
check_usage "filter on t" t --srep "$RUN/tree.llyc"
check_usage "srep-path on info" info --srep-path=/x "$RUN/tree.llyc"
check_usage "empty srep-path" a --srep-path= -o "$WORK/bad11.llyc" "$RUN/text.txt"
for n in 1 2 3 4 5 6 7 8 9 10 11; do expect_absent "$WORK/bad$n.llyc" "usage error no output bad$n"; done

# v6/mode parameter validation (usage errors exit 2)
check_usage "bad mode" a --osrep=mode=m9 -o "$WORK/bad-mode.llyc" "$RUN/text.txt"
expect_stderr_has "mode must be" "bad mode message"
check_usage "conflicting mode" a --osrep=mode=m3,mode=m4 -o "$WORK/bad-mode2.llyc" "$RUN/text.txt"
expect_stderr_has "conflicting mode" "conflicting mode message"
check_usage "v6 align rejected" a --osrep=mode=m3,align=4 -o "$WORK/bad-v6align.llyc" "$RUN/text.txt"
expect_stderr_has "align is only supported for mode=m6" "v6 align message"
check_usage "m6 stride rejected" a --osrep=stride=2 -o "$WORK/bad-m6stride.llyc" "$RUN/text.txt"
expect_stderr_has "stride is only supported" "m6 stride message"
check_usage "m6 dup rejected" a --osrep=dup=on -o "$WORK/bad-m6dup.llyc" "$RUN/text.txt"
expect_stderr_has "dup is only supported" "m6 dup message"
check_usage "v6 minlen range" a --osrep=mode=m3,minlen=3 -o "$WORK/bad-v6min.llyc" "$RUN/text.txt"
expect_stderr_has "minlen" "v6 minlen message"
check_usage "v6 block range" a --osrep=mode=m3,block=2K -o "$WORK/bad-v6block.llyc" "$RUN/text.txt"
expect_stderr_has "block" "v6 block message"
check_usage "v6 stride zero" a --osrep=mode=m3,stride=0 -o "$WORK/bad-stride.llyc" "$RUN/text.txt"
expect_stderr_has "stride" "v6 stride message"
check_usage "v6 chain zero" a --osrep=mode=m3,chain=0 -o "$WORK/bad-chain.llyc" "$RUN/text.txt"
expect_stderr_has "chain" "v6 chain message"
check_usage "v6 threads range" a --osrep=mode=m3,threads=65 -o "$WORK/bad-threads.llyc" "$RUN/text.txt"
expect_stderr_has "threads" "v6 threads message"
check_usage "v6 seed bad" a --osrep=mode=m3,seed=-1 -o "$WORK/bad-seed.llyc" "$RUN/text.txt"
expect_stderr_has "seed" "v6 seed message"
check_usage "v6 dup off m1" a --osrep=mode=m1,dup=off -o "$WORK/bad-dup.llyc" "$RUN/text.txt"
expect_stderr_has "dup=off" "v6 m1 dup off message"
for f in bad-mode bad-mode2 bad-v6align bad-m6stride bad-m6dup bad-v6min bad-v6block bad-stride bad-chain bad-threads bad-seed bad-dup; do
  expect_absent "$WORK/$f.llyc" "usage error no output $f"
done

# --- malformed filtered containers ---------------------------------------
in_dir "$RUN" a -q --osrep -o base-filtered.llyc text.txt
expect_rc 0 "base filtered container"
cat > "$WORK/mutate_v2.py" <<'PY'
import hashlib, struct, sys

base, out, mode, arg = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
b = bytearray(open(base, 'rb').read())
assert b[:8] == b'LOLYCTN\x1a' and struct.unpack_from('<I', b, 8)[0] == 2
t = len(b) - 80
mo, ms, ts, ec = struct.unpack_from('<QQQQ', b, t+8)
man = bytearray(b[mo:mo+ms])
assert struct.unpack_from('<I', man, 0)[0] == 2
n = struct.unpack_from('<I', man, 4)[0]
fid, plen, vlen, res2 = struct.unpack_from('<IIII', man, 64)
pos = 80
gparams = bytearray(man[pos:pos+plen]); pos += plen
gver = bytearray(man[pos:pos+vlen]); pos += vlen
entries = []
for _ in range(n):
    fixed = bytearray(man[pos:pos+84]); pos += 84
    nlen = struct.unpack_from('<I', fixed, 4)[0]
    epl, evl = struct.unpack_from('<II', fixed, 76)
    name = bytes(man[pos:pos+nlen]); pos += nlen
    ep = bytearray(man[pos:pos+epl]); pos += epl
    ev = bytearray(man[pos:pos+evl]); pos += evl
    entries.append([fixed, name, ep, ev])
assert pos == len(man)

if mode == 'filterid':
    fid = int(arg)
elif mode == 'entryfilter':
    idx, val = arg.split(',')
    struct.pack_into('<I', entries[int(idx)][0], 72, int(val))
elif mode == 'params':
    newp = arg.encode('utf-8'); gparams = newp
    for e in entries:
        if struct.unpack_from('<I', e[0], 0)[0] == 0:
            e[2] = newp
            struct.pack_into('<I', e[0], 76, len(newp))
elif mode == 'entryparams':
    idx, newp = arg.split(',', 1)
    e = entries[int(idx)]
    if e[2] != newp.encode('utf-8') and gparams.decode() == newp:
        newp = newp + 'x'
    e[2] = newp.encode('utf-8')
    struct.pack_into('<I', e[0], 76, len(e[2]))
elif mode == 'version':
    newv = arg.encode('utf-8'); gver = newv
    for e in entries:
        if struct.unpack_from('<I', e[0], 0)[0] == 0:
            e[3] = newv
            struct.pack_into('<I', e[0], 80, len(newv))
elif mode == 'hash':
    idx = int(arg)
    entries[idx][0][40] ^= 0xFF
elif mode == 'payload':
    b[32] ^= 0xFF
elif mode == 'no_meta':
    fid = 1; gparams = bytearray(b''); gver = bytearray(b'')
    for e in entries:
        if struct.unpack_from('<I', e[0], 0)[0] == 0:
            struct.pack_into('<I', e[0], 72, 1)
            struct.pack_into('<I', e[0], 76, 0)
            struct.pack_into('<I', e[0], 80, 0)
            e[2] = b''; e[3] = b''
elif mode == 'setfilter':
    a, p, v = arg.split('|', 2)
    fid = int(a); gparams = bytearray(p.encode('utf-8')); gver = bytearray(v.encode('utf-8'))
    for e in entries:
        if struct.unpack_from('<I', e[0], 0)[0] == 0:
            struct.pack_into('<I', e[0], 72, fid)
            struct.pack_into('<I', e[0], 76, len(gparams))
            struct.pack_into('<I', e[0], 80, len(gver))
            e[2] = bytearray(gparams); e[3] = bytearray(gver)
elif mode == 'trailermagic':
    b[t + 7] = ord('1')
else:
    raise SystemExit('unknown mode ' + mode)

newman = bytearray(man[:64])
newman += struct.pack('<IIII', fid, len(gparams), len(gver), 0)
newman += gparams + gver
for fixed, name, ep, ev in entries:
    newman += fixed + name + ep + ev
newsha = hashlib.sha256(newman).digest()
total = mo + len(newman) + 80
# keep any payload byte edits; payload is b[32:mo]
trailer = bytearray(b'LLYCEOF2') if mode != 'trailermagic' else bytearray(b'LLYCEOF1')
trailer += struct.pack('<QQQQ', mo, len(newman), total, n)
trailer += newsha + struct.pack('<Q', 0)
open(out, 'wb').write(bytes(b[:mo]) + bytes(newman) + bytes(trailer))
PY

expect_bad_container() {
  local label="$1" file="$2" needle="$3"
  run list "$file"
  expect_rc 1 "list bad $label"
  expect_stderr_has "$needle" "list bad $label message"
  run t "$file"
  expect_rc 1 "t bad $label"
  expect_stderr_has "$needle" "t bad $label message"
  run x -o "$WORK/out-bad-$label" "$file"
  expect_rc 1 "x bad $label"
  expect_stderr_has "$needle" "x bad $label message"
  expect_absent "$WORK/out-bad-$label" "x bad $label no dest"
}

python3 -I "$WORK/mutate_v2.py" "$RUN/base-filtered.llyc" "$WORK/bad-filterid.llyc" filterid 9 || fail "mutate filterid"
expect_bad_container filterid "$WORK/bad-filterid.llyc" "unsupported filter 9"
python3 -I "$WORK/mutate_v2.py" "$RUN/base-filtered.llyc" "$WORK/bad-entryfilter.llyc" entryfilter '0,0' || fail "mutate entryfilter"
expect_bad_container entryfilter "$WORK/bad-entryfilter.llyc" "entry filter mismatch"
python3 -I "$WORK/mutate_v2.py" "$RUN/base-filtered.llyc" "$WORK/bad-entryparams.llyc" entryparams '0,minlen=64' || fail "mutate entryparams"
expect_bad_container entryparams "$WORK/bad-entryparams.llyc" "entry filter metadata mismatch"
python3 -I "$WORK/mutate_v2.py" "$RUN/base-filtered.llyc" "$WORK/bad-nometa.llyc" no_meta x || fail "mutate no_meta"
expect_bad_container nometa "$WORK/bad-nometa.llyc" "missing filter metadata"
python3 -I "$WORK/mutate_v2.py" "$RUN/base-filtered.llyc" "$WORK/bad-params.llyc" params 'minlen=5' || fail "mutate params"
run t "$WORK/bad-params.llyc"
expect_rc 1 "t bad params"
expect_stderr_has "invalid OSREP parameters" "t bad params message"
run x -o "$WORK/out-bad-params" "$WORK/bad-params.llyc"
expect_rc 1 "x bad params"
expect_stderr_has "invalid OSREP parameters" "x bad params message"
expect_absent "$WORK/out-bad-params" "x bad params no dest"
python3 -I "$WORK/mutate_v2.py" "$RUN/base-filtered.llyc" "$WORK/bad-hash.llyc" hash 0 || fail "mutate hash"
run t "$WORK/bad-hash.llyc"
expect_rc 1 "t bad hash"
expect_stderr_has "SHA-256 checksum mismatch" "t bad hash message"
run x -o "$WORK/out-bad-hash" "$WORK/bad-hash.llyc"
expect_rc 1 "x bad hash"
expect_stderr_has "SHA-256 checksum mismatch" "x bad hash message"
expect_absent "$WORK/out-bad-hash" "x bad hash no dest"
python3 -I "$WORK/mutate_v2.py" "$RUN/base-filtered.llyc" "$WORK/bad-payload.llyc" payload x || fail "mutate payload"
run t "$WORK/bad-payload.llyc"
expect_rc 1 "t bad payload"
run x -o "$WORK/out-bad-payload" "$WORK/bad-payload.llyc"
expect_rc 1 "x bad payload"
expect_absent "$WORK/out-bad-payload" "x bad payload no dest"
python3 -I "$WORK/mutate_v2.py" "$RUN/base-filtered.llyc" "$WORK/bad-trailer.llyc" trailermagic x || fail "mutate trailer"
run t "$WORK/bad-trailer.llyc"
expect_rc 1 "t bad trailer magic"
expect_stderr_has "bad trailer magic" "t bad trailer magic message"
head -c 100 "$RUN/base-filtered.llyc" > "$WORK/bad-trunc.llyc"
run t "$WORK/bad-trunc.llyc"
expect_rc 1 "t truncated filtered"
expect_stderr_has "truncated container" "t truncated filtered message"

# OSREP metadata mode vs actual stream version must match (v7 metadata with
# a v6 stream and v6 metadata with a v7 stream are both rejected).
python3 -I "$WORK/mutate_v2.py" "$RUN/base-filtered.llyc" "$WORK/bad-v7asv6.llyc" params 'mode=m3,minlen=4,block=8388608,digest=on,stride=1,chain=16,threads=0,seed=0,dup=off' || fail "mutate v7 as v6"
run t "$WORK/bad-v7asv6.llyc"
expect_rc 1 "t v7 stream with v6 metadata"
expect_stderr_has "v7" "t v7 stream with v6 metadata message"
run x -o "$WORK/out-bad-v7asv6" "$WORK/bad-v7asv6.llyc"
expect_rc 1 "x v7 stream with v6 metadata"
expect_absent "$WORK/out-bad-v7asv6" "x v7 stream with v6 metadata no dest"
python3 -I "$WORK/mutate_v2.py" "$RUN/v6-m3.llyc" "$WORK/bad-v6asm6.llyc" params 'minlen=512,align=16,block=8388608,digest=off' || fail "mutate v6 as m6"
run t "$WORK/bad-v6asm6.llyc"
expect_rc 1 "t v6 stream with m6 metadata"
expect_stderr_has "OSREP" "t v6 stream with m6 metadata message"
run x -o "$WORK/out-bad-v6asm6" "$WORK/bad-v6asm6.llyc"
expect_rc 1 "x v6 stream with m6 metadata"
expect_absent "$WORK/out-bad-v6asm6" "x v6 stream with m6 metadata no dest"

# Crafted SREP-filter container: list/info work, decode needs the driver.
python3 -I "$WORK/mutate_v2.py" "$RUN/base-filtered.llyc" "$WORK/fake-srep-filter.llyc" setfilter '2|-m3|SREP 3.93a' || fail "mutate srep filter"
run list "$WORK/fake-srep-filter.llyc"
expect_rc 0 "list crafted srep filter"
expect_stdout_has "filter srep" "list crafted srep filter header"
expect_stdout_has "[srep]" "list crafted srep entry"
run info "$WORK/fake-srep-filter.llyc"
expect_stdout_has "filter_params: -m3" "info crafted srep params"
expect_stdout_has "filter_version: SREP 3.93a" "info crafted srep version"
run t --srep-path=/nonexistent/srep "$WORK/fake-srep-filter.llyc"
expect_rc 1 "t crafted srep missing driver"
expect_stderr_has "SREP driver not found" "t crafted srep missing message"
run x --srep-path=/nonexistent/srep -o "$WORK/out-crafted-srep" "$WORK/fake-srep-filter.llyc"
expect_rc 1 "x crafted srep missing driver"
expect_stderr_has "SREP driver not found" "x crafted srep missing message"
expect_absent "$WORK/out-crafted-srep" "x crafted srep no dest"
expect_no_temps "malformed filtered containers"

# --- SREP missing/failing driver, cleanup ---------------------------------
run a --srep --srep-path=/nonexistent/srep "$RUN/text.txt" -o "$WORK/miss.llyc"
expect_rc 1 "srep missing explicit path"
expect_stderr_has "SREP driver not found" "srep missing explicit message"
expect_absent "$WORK/miss.llyc" "srep missing explicit no output"
PATH=/nonexistent TMPDIR="$TMPD" "$BIN" a --srep "$RUN/text.txt" -o "$WORK/miss2.llyc" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 1 "srep missing default discovery"
expect_stderr_has "SREP driver not found" "srep missing default message"
expect_absent "$WORK/miss2.llyc" "srep missing default no output"
expect_no_temps "srep missing"

FAKEBIN="$WORK/fakebin"
mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/srep" <<EOF
#!/bin/sh
case "\$1" in
  *probe-in.bin) echo "SREP 3.94 fake" >&2; : > "\$2"; exit 0 ;;
esac
echo "fake encode failure" >&2
exit 5
EOF
chmod +x "$FAKEBIN/srep"
run a --srep --srep-path="$FAKEBIN/srep" "$RUN/text.txt" -o "$WORK/fakefail.llyc"
expect_rc 1 "fake srep encode failure"
expect_stderr_has "SREP driver failed (exit 5)" "fake srep failure message"
expect_stderr_has "fake encode failure" "fake srep stderr captured"
expect_absent "$WORK/fakefail.llyc" "fake srep failure no output"
expect_no_temps "fake srep failure"

cat > "$FAKEBIN/srep-probefail" <<'EOF'
#!/bin/sh
echo "probe refused" >&2
exit 3
EOF
chmod +x "$FAKEBIN/srep-probefail"
run a --srep --srep-path="$FAKEBIN/srep-probefail" "$RUN/text.txt" -o "$WORK/probefail.llyc"
expect_rc 1 "fake srep probe failure"
expect_stderr_has "SREP driver probe failed" "fake srep probe message"
expect_absent "$WORK/probefail.llyc" "fake srep probe no output"
expect_no_temps "fake srep probe failure"

cat > "$FAKEBIN/srep64" <<EOF
#!/bin/sh
case "\$1" in
  *probe-in.bin) echo "SREP 3.94 fake" >&2; : > "\$2"; exit 0 ;;
esac
echo "fake path encode failure" >&2
exit 6
EOF
chmod +x "$FAKEBIN/srep64"
PATH="$FAKEBIN:/usr/bin:/bin" TMPDIR="$TMPD" "$BIN" a --srep "$RUN/text.txt" -o "$WORK/pathfail.llyc" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 1 "fake srep PATH discovery"
expect_stderr_has "SREP driver failed (exit 6)" "fake srep PATH discovered message"
expect_stderr_lacks "not found" "fake srep PATH not missing"
expect_absent "$WORK/pathfail.llyc" "fake srep PATH no output"
expect_no_temps "fake srep PATH"

cat > "$FAKEBIN/slow-srep" <<EOF
#!/bin/sh
case "\$1" in
  *probe-in.bin) echo "SREP 3.94 fake" >&2; : > "\$2"; : > "$WORK/probe.marker"; exit 0 ;;
esac
exec sleep 20
EOF
chmod +x "$FAKEBIN/slow-srep"
rm -f "$WORK/probe.marker" "$WORK/cancel.llyc" "$WORK/cancel.out" "$WORK/cancel.err"
TMPDIR="$TMPD" "$BIN" a --srep --srep-path="$FAKEBIN/slow-srep" "$RUN/text.txt" -o "$WORK/cancel.llyc" >"$WORK/cancel.out" 2>"$WORK/cancel.err" &
CPID=$!
for i in $(seq 1 100); do
  [ -f "$WORK/probe.marker" ] && break
  sleep 0.05
done
if [ -f "$WORK/probe.marker" ]; then
  sleep 0.2
  kill -TERM "$CPID" 2>/dev/null
  wait "$CPID"; CRC=$?
  if [ "$CRC" -eq 143 ]; then ok; else fail "srep cancellation exit $CRC, wanted 143"; fi
  if grep -Fq "interrupted" "$WORK/cancel.err"; then ok; else fail "srep cancellation stderr lacks interrupted"; fi
  expect_absent "$WORK/cancel.llyc" "srep cancellation no output"
  expect_no_temps "srep cancellation"
else
  kill -TERM "$CPID" 2>/dev/null
  wait "$CPID" 2>/dev/null
  fail "srep cancellation probe marker never appeared"
fi

# --- SREP shared library driver (optional fake/real libsrep) ---------------
# Bogus .so/.dll path: clean load error, no output, no temps.
echo 'not a shared library' > "$WORK/bogus.so"
run a --srep --srep-path="$WORK/bogus.so" "$RUN/text.txt" -o "$WORK/boguslib.llyc"
expect_rc 1 "srep bogus library path"
expect_stderr_has "SREP" "srep bogus library message"
expect_absent "$WORK/boguslib.llyc" "srep bogus library no output"
expect_no_temps "srep bogus library"
run a --srep --srep-path=/nonexistent/libsrep.so "$RUN/text.txt" -o "$WORK/misslib.llyc"
expect_rc 1 "srep missing library path"
expect_stderr_has "SREP driver not found" "srep missing library message"
expect_absent "$WORK/misslib.llyc" "srep missing library no output"

# --- split OSREP container: multiple parts, concat and decode --------------
SPS="$WORK/srep-split"
mkdir "$SPS"
run a -q --osrep --split=1K -o "$SPS/bin.llyc" "$RUN/binary.bin"
expect_rc 0 "split osrep single a"
expect_exists "$SPS/bin.llyc.001" "split osrep single 001"
expect_exists "$SPS/bin.llyc.010" "split osrep single 010"
expect_absent "$SPS/bin.llyc" "split osrep single no base"
SONP=$(find "$SPS" -maxdepth 1 -name 'bin.llyc.[0-9]*' -type f | wc -l | tr -d ' ')
if [ "$SONP" -ge 10 ]; then ok; else fail "split osrep single parts $SONP"; fi
run a -q --osrep -o "$SPS/bin.unsplit.llyc" "$RUN/binary.bin"
expect_rc 0 "split osrep single unsplit"
: > "$SPS/joined.llyc"
for f in $(find "$SPS" -maxdepth 1 -name 'bin.llyc.[0-9]*' -type f -printf '%f\n' | sort); do
  cat "$SPS/$f" >> "$SPS/joined.llyc"
done
if cmp -s "$SPS/joined.llyc" "$SPS/bin.unsplit.llyc"; then ok; else fail "split osrep concat differs"; fi
run t "$SPS/bin.llyc.001"
expect_rc 0 "split osrep t"
expect_stdout_has "(input: $SONP parts)" "split osrep t parts"
run list --json "$SPS/bin.llyc.001"
expect_rc 0 "split osrep list json"
json_check "$OUT" "split osrep list json"
expect_stdout_has '"filter":"osrep"' "split osrep list filter"
expect_stdout_has '"parts":'"$SONP" "split osrep list parts"
run x -q -o "$SPS/out" "$SPS/bin.llyc.001"
expect_rc 0 "split osrep x"
expect_cmp "$RUN/binary.bin" "$SPS/out/binary.bin" "split osrep x content"
expect_no_temps "$SPS" "split osrep cleanup"

SREP_LIB="${LOLY_TEST_SREP_LIB:-}"
if [ -n "$SREP_LIB" ] && [ -f "$SREP_LIB" ]; then
  echo "srep_smoke: using SREP library $SREP_LIB"
  run a --srep --srep-path="$SREP_LIB" "$RUN/text.txt" -o "$WORK/lib-text.llyc"
  expect_rc 0 "srep lib a text"
  expect_container_magic "$WORK/lib-text.llyc" "srep lib container magic"
  run list "$WORK/lib-text.llyc"
  expect_rc 0 "srep lib list"
  expect_stdout_has "filter srep" "srep lib list filter"
  run info "$WORK/lib-text.llyc"
  expect_rc 0 "srep lib info"
  expect_stdout_has "filter_params: -m3" "srep lib info params"
  expect_stdout_has "filter_version: SREP " "srep lib info version"
  run t --srep-path="$SREP_LIB" "$WORK/lib-text.llyc"
  expect_rc 0 "srep lib t"
  run x -q --srep-path="$SREP_LIB" -o "$WORK/out-lib-text" "$WORK/lib-text.llyc"
  expect_rc 0 "srep lib x"
  expect_cmp "$RUN/text.txt" "$WORK/out-lib-text/text.txt" "srep lib x content"
  run a --srep --srep-path="$SREP_LIB" --split=1K -o "$WORK/lib-split.llyc" "$RUN/binary.bin"
  expect_rc 0 "srep lib split a"
  expect_exists "$WORK/lib-split.llyc.001" "srep lib split 001"
  expect_exists "$WORK/lib-split.llyc.010" "srep lib split 010"
  run t --srep-path="$SREP_LIB" "$WORK/lib-split.llyc.001"
  expect_rc 0 "srep lib split t"
  run x -q --srep-path="$SREP_LIB" -o "$WORK/out-lib-split" "$WORK/lib-split.llyc.001"
  expect_rc 0 "srep lib split x"
  expect_cmp "$RUN/binary.bin" "$WORK/out-lib-split/binary.bin" "srep lib split content"
  expect_no_temps "srep lib split"
  run a --srep --srep-path="$SREP_LIB" --srep="-m3 -l64 -c64" "$RUN/rep.bin" -o "$WORK/lib-custom.llyc"
  expect_rc 0 "srep lib custom a"
  run x -q --srep-path="$SREP_LIB" -o "$WORK/out-lib-custom" "$WORK/lib-custom.llyc"
  expect_rc 0 "srep lib custom x"
  expect_cmp "$RUN/rep.bin" "$WORK/out-lib-custom/rep.bin" "srep lib custom content"
  # library auto-discovery: libsrep.so next to loly is preferred over PATH
  mkdir -p "$WORK/loly-lib"
  cp "$BIN" "$WORK/loly-lib/loly"
  ln -s "$SREP_LIB" "$WORK/loly-lib/libsrep.so"
  PATH=/usr/bin:/bin TMPDIR="$TMPD" "$WORK/loly-lib/loly" a --srep -q "$RUN/text.txt" -o "$WORK/autolib.llyc" >"$OUT" 2>"$ERR"
  RC=$?
  expect_rc 0 "srep lib discovery next to loly"
  PATH=/usr/bin:/bin TMPDIR="$TMPD" "$WORK/loly-lib/loly" t "$WORK/autolib.llyc" >"$OUT" 2>"$ERR"
  RC=$?
  expect_rc 0 "srep lib discovery decode"
  expect_no_temps "srep lib roundtrip"
else
  echo "srep_smoke: SREP shared-library roundtrip skipped (set LOLY_TEST_SREP_LIB=/path/libsrep.so)" >&2
fi

# --- optional real SREP roundtrip ----------------------------------------
SREP_BIN="${LOLY_TEST_SREP:-}"
if [ -z "$SREP_BIN" ]; then
  for c in srep64 srep; do
    p="$(command -v "$c" 2>/dev/null || true)"
    if [ -n "$p" ] && [ -x "$p" ]; then SREP_BIN="$p"; break; fi
  done
fi
if [ -n "$SREP_BIN" ] && [ -x "$SREP_BIN" ]; then
  echo "srep_smoke: using SREP driver $SREP_BIN"
  run a --srep --srep-path="$SREP_BIN" "$RUN/text.txt" -o "$WORK/srep-text.llyc"
  expect_rc 0 "srep a text"
  expect_container_magic "$WORK/srep-text.llyc" "srep container magic"
  run list "$WORK/srep-text.llyc"
  expect_rc 0 "srep list"
  expect_stdout_has "filter srep" "srep list filter"
  expect_stdout_has "text.txt  [srep]" "srep list entry tag"
  run info "$WORK/srep-text.llyc"
  expect_rc 0 "srep info"
  expect_stdout_has "filter: srep" "srep info filter"
  expect_stdout_has "filter_params: -m3" "srep info default params"
  expect_stdout_has "filter_version: SREP " "srep info version metadata"
  run list --json "$WORK/srep-text.llyc"
  expect_rc 0 "srep list json"
  json_check "$OUT" "srep list json"
  expect_stdout_has '"filter":"srep"' "srep list json filter"
  expect_stdout_has '"filter_version":"SREP ' "srep list json version"
  run t --srep-path="$SREP_BIN" "$WORK/srep-text.llyc"
  expect_rc 0 "srep t"
  expect_stdout_has "srep-text.llyc: OK  18 B decoded" "srep t line"
  run x --srep-path="$SREP_BIN" -o "$WORK/out-srep-text" "$WORK/srep-text.llyc"
  expect_rc 0 "srep x"
  expect_cmp "$RUN/text.txt" "$WORK/out-srep-text/text.txt" "srep x content"
  expect_no_temps "srep real roundtrip"
  run x -n --json --srep-path="$SREP_BIN" -o "$WORK/out-srep-dry" "$WORK/srep-text.llyc"
  expect_rc 0 "srep x dry-run"
  json_check "$OUT" "srep x dry-run json"
  expect_absent "$WORK/out-srep-dry" "srep x dry-run dest absent"

  run a --srep --srep-path="$SREP_BIN" "$RUN/empty.bin" -o "$WORK/srep-empty.llyc"
  expect_rc 0 "srep a empty"
  run t --srep-path="$SREP_BIN" "$WORK/srep-empty.llyc"
  expect_rc 0 "srep t empty"
  run x --srep-path="$SREP_BIN" -o "$WORK/out-srep-empty" "$WORK/srep-empty.llyc"
  expect_rc 0 "srep x empty"
  expect_cmp "$RUN/empty.bin" "$WORK/out-srep-empty/empty.bin" "srep empty content"

  run a --srep --srep-path="$SREP_BIN" "--srep=-m3 -l64 -c64" -o "$WORK/srep-custom.llyc" "$RUN/rep.bin"
  expect_rc 0 "srep custom params a"
  run info "$WORK/srep-custom.llyc"
  expect_stdout_has "filter_params: -m3 -l64 -c64" "srep custom params info"
  run t --srep-path="$SREP_BIN" "$WORK/srep-custom.llyc"
  expect_rc 0 "srep custom t"
  run x --srep-path="$SREP_BIN" -o "$WORK/out-srep-custom" "$WORK/srep-custom.llyc"
  expect_rc 0 "srep custom x"
  expect_cmp "$RUN/rep.bin" "$WORK/out-srep-custom/rep.bin" "srep custom content"

  run a --srep --srep-path="$SREP_BIN" --split=1K -o "$WORK/srep-split.llyc" "$RUN/binary.bin"
  expect_rc 0 "srep split a"
  expect_exists "$WORK/srep-split.llyc.001" "srep split 001"
  expect_exists "$WORK/srep-split.llyc.010" "srep split 010"
  run t --srep-path="$SREP_BIN" "$WORK/srep-split.llyc.001"
  expect_rc 0 "srep split t"
  run x -q --srep-path="$SREP_BIN" -o "$WORK/out-srep-split" "$WORK/srep-split.llyc.001"
  expect_rc 0 "srep split x"
  expect_cmp "$RUN/binary.bin" "$WORK/out-srep-split/binary.bin" "srep split content"
  expect_no_temps "srep split"

  run a --srep --srep-path="$SREP_BIN" -o "$WORK/srep-dir.llyc" "$RUN/tree"
  expect_rc 0 "srep directory a"
  run t --srep-path="$SREP_BIN" "$WORK/srep-dir.llyc"
  expect_rc 0 "srep directory t"
  run x --srep-path="$SREP_BIN" -o "$WORK/out-srep-dir" "$WORK/srep-dir.llyc"
  expect_rc 0 "srep directory x"
  expect_cmp "$RUN/tree/nested/rep.bin" "$WORK/out-srep-dir/nested/rep.bin" "srep directory rep"
  expect_cmp "$RUN/tree/hello.txt" "$WORK/out-srep-dir/hello.txt" "srep directory hello"
  expect_no_temps "srep directory"

  run t --srep-path=/nonexistent/srep "$WORK/srep-text.llyc"
  expect_rc 1 "srep decode missing driver"
  expect_stderr_has "SREP driver not found" "srep decode missing message"
  run x --srep-path=/nonexistent/srep -o "$WORK/out-srep-missing" "$WORK/srep-text.llyc"
  expect_rc 1 "srep x decode missing driver"
  expect_absent "$WORK/out-srep-missing" "srep x missing no dest"

  base="$(basename "$SREP_BIN")"
  if [ "$base" = "srep" ] || [ "$base" = "srep64" ]; then
    dir="$(cd "$(dirname "$SREP_BIN")" && pwd)"
    PATH="$dir:/usr/bin:/bin" TMPDIR="$TMPD" "$BIN" t "$WORK/srep-text.llyc" >"$OUT" 2>"$ERR"
    RC=$?
    expect_rc 0 "srep decode PATH discovery"
  fi
else
  echo "srep_smoke: real SREP roundtrip skipped (set LOLY_TEST_SREP=/path/to/srep)" >&2
fi

expect_no_temps "final"

if [ "$FAILS" -ne 0 ]; then
  echo "srep_smoke: $FAILS of $CHECKS checks failed" >&2
  exit 1
fi
echo "srep_smoke: $CHECKS checks passed"
exit 0
