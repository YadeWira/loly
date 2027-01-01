#!/bin/bash
# Container (.llyc) and folder-support smoke tests.
# Usage: tests/cli/container_smoke.sh [path-to-loly]
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BIN="${1:-$ROOT/build/loly}"

if [ ! -x "$BIN" ]; then
  echo "container_smoke: $BIN not built; run make first" >&2
  exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/loly-wp37-container.XXXXXX")" || exit 1
trap 'find "$WORK" -type d -exec chmod u+rwx {} + 2>/dev/null; rm -rf "$WORK"' EXIT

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
  "$BIN" "$@" >"$OUT" 2>"$ERR"
  RC=$?
}

in_dir() {
  local d="$1"; shift
  ( cd "$d" && "$BIN" "$@" ) >"$OUT" 2>"$ERR"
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

expect_file_content() {
  local path="$1" want="$2" label="$3"
  if [ -f "$path" ] && [ "$(cat "$path")" = "$want" ]; then ok; else fail "$label: bad content in $path"; fi
}

expect_no_temps() {
  local dir="$1" label="$2"
  local found
  found="$(find "$dir" -maxdepth 3 -name '.loly-tmp-*' -print 2>/dev/null | head -n 1)"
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

# --- build a source tree with nested/empty dirs, spaces, unicode, binaries ---
RUN="$WORK/run"
mkdir -p "$RUN/tree/nested/deep" "$RUN/tree/empty-dir" "$RUN/tree/another empty dir"
printf 'hello\n' > "$RUN/tree/hello.txt"
printf 'spaced file\n' > "$RUN/tree/nested/name with spaces.txt"
printf 'unicode-ish\n' > "$RUN/tree/nested/deep/café-ü 日本.txt"
: > "$RUN/tree/empty.bin"
head -c 4096 /dev/urandom > "$RUN/tree/nested/binary.dat"
ln -s hello.txt "$RUN/tree/link-to-hello"
EXPECTED_TOTAL=$(find "$RUN/tree" -type f -printf '%s\n' | awk '{s+=$1} END {print s+0}')
HELLO_SHA=$(sha256sum "$RUN/tree/hello.txt" | cut -d' ' -f1)

# a small raw file for multi-input tests
printf 'raw file\n' > "$RUN/raw2.bin"
printf 'raw content\n' > "$RUN/raw.txt"

# --- a DIR -> DIR.llyc with default naming, warnings, stats ---------------
in_dir "$RUN" a tree --stats
expect_rc 0 "a dir default"
expect_stdout_has "tree -> tree.llyc: OK" "a dir default output line"
expect_stdout_has "(container: 9 entries)" "a dir container entry count"
expect_stdout_has "stats: codec " "a dir stats"
expect_stderr_has 'skipping symlink "link-to-hello"' "a dir symlink warning"
expect_stdout_has "1 warning(s)" "a dir warning count"
expect_exists "$RUN/tree.llyc" "a dir output exists"
expect_no_temps "$RUN" "a dir default"
# 5 files + 4 directories; symlink skipped.
if [ "$EXPECTED_TOTAL" -eq 4126 ]; then ok; else fail "fixture total unexpected: $EXPECTED_TOTAL"; fi

# magic bytes: distinct container magic, not a raw lolz stream
MAGIC="$(head -c 8 "$RUN/tree.llyc" | od -An -tx1 | tr -d ' \n')"
if [ "$MAGIC" = "4c4f4c5943544e1a" ]; then ok; else fail "container magic is $MAGIC"; fi

# raw stream behavior unchanged: output .lly still raw lolz magic, not container
in_dir "$RUN" a raw.txt
expect_rc 0 "a raw default"
expect_exists "$RUN/raw.txt.lly" "a raw output"
RAWMAGIC="$(head -c 8 "$RUN/raw.txt.lly" | od -An -tx1 | tr -d ' \n')"
if [ "$RAWMAGIC" = "444828601f200000" ]; then ok; else fail "raw .lly magic is $RAWMAGIC"; fi
expect_absent "$RUN/raw.txt.llyc" "raw default not container"

# --- list / info ------------------------------------------------------------
run list "$RUN/tree.llyc"
expect_rc 0 "list container"
expect_stdout_has "loly container, 9 entries (5 files, 4 directories)" "list header"
expect_stdout_has "  d  empty-dir/" "list empty dir"
expect_stdout_has "  d  another empty dir/" "list space dir"
expect_stdout_has "  d  nested/deep/" "list nested dir"
expect_stdout_has "  f  6 B  stored " "list file size"
expect_stdout_has "  hello.txt" "list nested file"
expect_stdout_has "name with spaces.txt" "list spaced file"
expect_stdout_has "café-ü 日本.txt" "list unicode file"
expect_stdout_has "empty.bin" "list empty file"
expect_stdout_has "binary.dat" "list binary file"
expect_stdout_lacks "link-to-hello" "list skips symlink"

run info "$RUN/tree.llyc"
expect_rc 0 "info container"
expect_stdout_has "format: loly container (version 2)" "info format"
expect_stdout_has "entries: 9 (5 files, 4 directories)" "info entries"
expect_stdout_has "original_size: $EXPECTED_TOTAL B" "info original size"
expect_stdout_has "manifest_bytes:" "info manifest size"
expect_stdout_has "method: per-entry lolz v22c4b stream" "info method"

run list --json "$RUN/tree.llyc"
expect_rc 0 "list json"
json_check "$OUT" "list json"
expect_stdout_has '"container":true' "list json container"
expect_stdout_has '"container_version":2' "list json version"
expect_stdout_has '"entry_count":9' "list json entry count"
expect_stdout_has '"file_count":5' "list json file count"
expect_stdout_has '"dir_count":4' "list json dir count"
expect_stdout_has '"original_size":'"$EXPECTED_TOTAL" "list json original size"
expect_stdout_has '"entries":[' "list json entries array"
expect_stdout_has '"path":"nested/deep/café-ü 日本.txt"' "list json unicode path"
expect_stdout_has '"sha256":"'"$HELLO_SHA"'"' "list json sha256 matches sha256sum"
expect_stdout_has '"kind":"dir"' "list json dir kind"
expect_stdout_has '"kind":"file"' "list json file kind"
expect_stdout_has '"summary":' "list json summary"

run info --json "$RUN/tree.llyc"
expect_rc 0 "info json"
json_check "$OUT" "info json"
expect_stdout_has '"container":true' "info json container"
expect_stdout_has '"manifest_bytes":' "info json manifest bytes"
expect_stdout_has '"stored_bytes":' "info json stored bytes"
expect_stdout_has '"options":{' "info json options"
expect_stdout_has '"entry_count":9' "info json entries"

# --- test (t) ---------------------------------------------------------------
run t "$RUN/tree.llyc"
expect_rc 0 "t container"
expect_stdout_has "tree.llyc: OK  $EXPECTED_TOTAL B decoded" "t container output"
expect_stdout_has "(container: 9 entries)" "t container entries"

run t --json --stats "$RUN/tree.llyc"
expect_rc 0 "t json stats"
json_check "$OUT" "t json stats"
expect_stdout_has '"command":"t"' "t json command"
expect_stdout_has '"container":true' "t json container"
expect_stdout_has '"out_bytes":'"$EXPECTED_TOTAL" "t json out bytes"
expect_stdout_has '"stats":{"codec_ms":' "t json stats object"

# --- dry-run ---------------------------------------------------------------
in_dir "$RUN" a -n --json -o dry.llyc tree
expect_rc 0 "a dir dry-run json"
json_check "$OUT" "a dir dry-run json"
expect_stdout_has '"dry_run":true' "a dir dry-run flag"
expect_stdout_has '"container":true' "a dir dry-run container"
expect_stdout_has '"out_bytes":' "a dir dry-run out_bytes"
expect_absent "$RUN/dry.llyc" "a dir dry-run output"
expect_no_temps "$RUN" "a dir dry-run"

# dry-run still refuses an existing output without -f
in_dir "$RUN" a -n -o tree.llyc tree
expect_rc 1 "a dir dry-run existing"
expect_stderr_has "output already exists" "a dir dry-run existing message"
expect_absent "$RUN/dry.llyc" "a dir dry-run existing no new output"

# --- quiet and force on a ---------------------------------------------------
in_dir "$RUN" a -q -f tree
expect_rc 0 "a dir quiet force"
expect_stdout_empty "a dir quiet force"
expect_no_temps "$RUN" "a dir quiet force"

# --- extraction with default name (strip .llyc), structure & empty dirs -----
mkdir "$WORK/extractarea"
cp "$RUN/tree.llyc" "$WORK/extractarea/tree.llyc"
in_dir "$WORK/extractarea" x tree.llyc
expect_rc 0 "x default strip"
expect_stdout_has "tree.llyc -> tree/: OK" "x default dest"
expect_dir "$WORK/extractarea/tree" "x creates dir"
( cd "$RUN/tree" && find . ! -name link-to-hello -printf '%y %P\n' | sort ) > "$WORK/list-expected"
( cd "$WORK/extractarea/tree" && find . -printf '%y %P\n' | sort ) > "$WORK/list-actual"
if diff -u "$WORK/list-expected" "$WORK/list-actual" >/dev/null 2>&1; then ok; else fail "extracted tree structure differs from source"; fi
for rel in hello.txt empty.bin "nested/name with spaces.txt" "nested/deep/café-ü 日本.txt" nested/binary.dat; do
  if cmp -s "$RUN/tree/$rel" "$WORK/extractarea/tree/$rel"; then ok; else fail "x content differs: $rel"; fi
done
expect_file_content "$WORK/extractarea/tree/hello.txt" "hello" "x hello content"
expect_file_content "$WORK/extractarea/tree/nested/name with spaces.txt" "spaced file" "x spaced content"
expect_file_content "$WORK/extractarea/tree/nested/deep/café-ü 日本.txt" "unicode-ish" "x unicode content"
cmp -s "$RUN/tree/nested/binary.dat" "$WORK/extractarea/tree/nested/binary.dat"
if [ $? -eq 0 ]; then ok; else fail "x binary differs"; fi
if [ -f "$WORK/extractarea/tree/empty.bin" ] && [ ! -s "$WORK/extractarea/tree/empty.bin" ]; then ok; else fail "x empty file wrong"; fi
expect_dir "$WORK/extractarea/tree/empty-dir" "x empty dir"
expect_dir "$WORK/extractarea/tree/another empty dir" "x space empty dir"
expect_absent "$WORK/extractarea/tree/link-to-hello" "x no symlink entry"
expect_no_temps "$WORK/extractarea" "x default"

# existing destination refused without -f, nothing changed
printf 'marker\n' > "$WORK/extractarea/tree/extra.txt"
printf 'changed\n' > "$WORK/extractarea/tree/hello.txt"
in_dir "$WORK/extractarea" x tree.llyc
expect_rc 1 "x existing dest refused"
expect_stderr_has "output already exists" "x existing dest message"
expect_file_content "$WORK/extractarea/tree/hello.txt" "changed" "x refused keeps dest"
expect_file_content "$WORK/extractarea/tree/extra.txt" "marker" "x refused keeps extra"
expect_no_temps "$WORK/extractarea" "x refused"

# -f merges into an existing directory: files replaced, extra kept
in_dir "$WORK/extractarea" x -f tree.llyc
expect_rc 0 "x force merge"
expect_file_content "$WORK/extractarea/tree/hello.txt" "hello" "x force replaced file"
expect_file_content "$WORK/extractarea/tree/extra.txt" "marker" "x force keeps extra"
expect_no_temps "$WORK/extractarea" "x force merge"

# -o exact dir and --output-dir naming
run x -o "$WORK/exact-dest" "$RUN/tree.llyc"
expect_rc 0 "x -o exact"
expect_file_content "$WORK/exact-dest/hello.txt" "hello" "x -o exact content"
expect_dir "$WORK/exact-dest/empty-dir" "x -o exact empty dir"
expect_no_temps "$WORK" "x -o exact"

mkdir "$WORK/xparent"
run x --output-dir "$WORK/xparent" "$RUN/tree.llyc"
expect_rc 0 "x --output-dir"
expect_file_content "$WORK/xparent/tree/hello.txt" "hello" "x output-dir content"
expect_no_temps "$WORK/xparent" "x --output-dir"

# -n dry-run extraction: validates hashes and creates nothing
run x -n --json -o "$WORK/dry-extract" "$RUN/tree.llyc"
expect_rc 0 "x container dry-run"
json_check "$OUT" "x container dry-run"
expect_stdout_has '"dry_run":true' "x dry-run flag"
expect_stdout_has '"container":true' "x dry-run container"
expect_absent "$WORK/dry-extract" "x dry-run dest absent"
expect_no_temps "$WORK" "x dry-run"

# a folder never replaces an existing file, not even with -f
printf 'plain file\n' > "$WORK/file-dest"
run x -o "$WORK/file-dest" "$RUN/tree.llyc"
expect_rc 1 "x file dest no force"
expect_stderr_has "output is a file" "x file dest message"
expect_file_content "$WORK/file-dest" "plain file" "x file dest untouched"
run x -f -o "$WORK/file-dest" "$RUN/tree.llyc"
expect_rc 1 "x file dest force"
expect_file_content "$WORK/file-dest" "plain file" "x file dest kept with -f"
expect_no_temps "$WORK" "x file dest force"

# a container made from one file gives back the file, not a folder
mkdir "$WORK/one" "$WORK/one/out" "$WORK/one/taken" "$WORK/one/taken/TILIN.tar"
printf 'single payload\n' > "$WORK/one/TILIN.tar"
in_dir "$WORK/one" a -q --osrep TILIN.tar
expect_rc 0 "single a"
in_dir "$WORK/one" x TILIN.tar.llyc
expect_rc 1 "single x keeps original"
expect_stderr_has "output already exists" "single x message"
in_dir "$WORK/one" x -f TILIN.tar.llyc
expect_rc 0 "single x force"
expect_stdout_has "TILIN.tar.llyc -> TILIN.tar: OK" "single x line"
expect_file_content "$WORK/one/TILIN.tar" "single payload" "single x content"
rm "$WORK/one/TILIN.tar"
in_dir "$WORK/one" x TILIN.tar.llyc
expect_rc 0 "single x"
expect_file_content "$WORK/one/TILIN.tar" "single payload" "single x is a file"
in_dir "$WORK/one" x -D out TILIN.tar.llyc
expect_rc 0 "single x -D"
expect_file_content "$WORK/one/out/TILIN.tar" "single payload" "single x -D is a file"
in_dir "$WORK/one" x -f -D taken TILIN.tar.llyc
expect_rc 1 "single x folder in the way"
expect_stderr_has "output is a folder" "single x folder message"
expect_dir "$WORK/one/taken/TILIN.tar" "single x folder kept"
in_dir "$WORK/one" x -o named TILIN.tar.llyc
expect_rc 0 "single x -o"
expect_file_content "$WORK/one/named/TILIN.tar" "single payload" "single x -o stays a folder"
expect_no_temps "$WORK/one" "single x"

# --max-output enforcement on t and x
run t --max-output=100 "$RUN/tree.llyc"
expect_rc 1 "t max-output"
expect_stderr_has "--max-output exceeded" "t max-output message"
run x --max-output=100 -o "$WORK/too-small" "$RUN/tree.llyc"
expect_rc 1 "x max-output"
expect_stderr_has "--max-output exceeded" "x max-output message"
expect_absent "$WORK/too-small" "x max-output no dest"
run t --max-output=5000 "$RUN/tree.llyc"
expect_rc 0 "t max-output large enough"

# --- encoder options and --threads -----------------------------------------
in_dir "$RUN" a -q -o opts.llyc --level=1 --threads=2 tree
expect_rc 0 "a opts container"
expect_no_temps "$RUN" "a opts"
run info --json "$RUN/opts.llyc"
expect_rc 0 "info opts json"
json_check "$OUT" "info opts json"
expect_stdout_has '"level":1' "opts info level"
expect_stdout_has '"threads":2' "opts info threads"
run t --threads=2 "$RUN/opts.llyc"
expect_rc 0 "t opts container"
run x -o "$WORK/opts-out" "$RUN/opts.llyc"
expect_rc 0 "x opts container"
expect_file_content "$WORK/opts-out/hello.txt" "hello" "x opts content"

# --- multiple inputs: directory container + raw file ------------------------
mkdir "$WORK/multi-out"
in_dir "$RUN" a -q -o "$WORK/multi-out" tree raw2.bin
expect_rc 0 "a multi mixed"
expect_exists "$WORK/multi-out/tree.llyc" "a multi container"
expect_exists "$WORK/multi-out/raw2.bin.lly" "a multi raw"
run list "$WORK/multi-out/tree.llyc"
expect_rc 0 "a multi list container"
run t "$WORK/multi-out/tree.llyc"
expect_rc 0 "a multi t container"
run t "$WORK/multi-out/raw2.bin.lly"
expect_rc 0 "a multi t raw"
# raw x to file destination works when destination is not an existing dir
run x -o "$WORK/raw-restored.bin" "$WORK/multi-out/raw2.bin.lly"
expect_rc 0 "x raw to file"
expect_file_content "$WORK/raw-restored.bin" "raw file" "x raw restored"

# trailing slash on directory input still writes sibling .llyc
mkdir "$RUN/slashsrc"
printf 'slash\n' > "$RUN/slashsrc/s.txt"
in_dir "$RUN" a -q slashsrc/
expect_rc 0 "a dir trailing slash"
expect_exists "$RUN/slashsrc.llyc" "a dir trailing slash output"
expect_no_temps "$RUN" "a dir trailing slash"

# output inside the input directory is refused
in_dir "$RUN" a -o tree/inside.llyc tree
expect_rc 1 "a output inside input"
expect_stderr_has "output path is inside the input directory" "a output inside input message"
expect_absent "$RUN/tree/inside.llyc" "a output inside input absent"

# source names that collide case-insensitively are refused on creation
mkdir "$RUN/casetree"
printf 'upper\n' > "$RUN/casetree/Case.txt"
printf 'lower\n' > "$RUN/casetree/case.txt"
in_dir "$RUN" a -q casetree
expect_rc 1 "a case collision"
expect_stderr_has "duplicate or case-colliding path" "a case collision message"
expect_absent "$RUN/casetree.llyc" "a case collision no output"
expect_no_temps "$RUN" "a case collision"

# -f merge refuses to traverse a symlink in an existing destination
mkdir "$WORK/sym-dest" "$WORK/sym-outside"
ln -s "$WORK/sym-outside" "$WORK/sym-dest/nested"
run x -f -o "$WORK/sym-dest" "$RUN/tree.llyc"
expect_rc 1 "x force existing symlink dest"
expect_stderr_has "symlink" "x force existing symlink message"
if [ -z "$(ls -A "$WORK/sym-outside")" ]; then ok; else fail "x wrote through destination symlink"; fi
expect_no_temps "$WORK" "x force existing symlink"

# empty directory container: 0 entries round-trips
mkdir "$RUN/emptytree"
in_dir "$RUN" a -q emptytree
expect_rc 0 "a empty dir"
expect_exists "$RUN/emptytree.llyc" "a empty dir output"
run list "$RUN/emptytree.llyc"
expect_rc 0 "list empty container"
expect_stdout_has "0 entries (0 files, 0 directories)" "list empty container header"
run t "$RUN/emptytree.llyc"
expect_rc 0 "t empty container"
run x -o "$WORK/empty-extracted" "$RUN/emptytree.llyc"
expect_rc 0 "x empty container"
expect_dir "$WORK/empty-extracted" "x empty container creates dir"
expect_no_temps "$WORK" "x empty container"

# --- content-based detection independent of extension -----------------------
cp "$RUN/tree.llyc" "$WORK/renamed.bin"
run list "$WORK/renamed.bin"
expect_rc 0 "list content-detected container"
expect_stdout_has "loly container, 9 entries" "list renamed container"
run info "$WORK/renamed.bin"
expect_rc 0 "info content-detected container"
expect_stdout_has "loly container (version 2)" "info renamed container"
run t "$WORK/renamed.bin"
expect_rc 0 "t content-detected container"
run x -n --json "$WORK/renamed.bin"
expect_rc 0 "x -n content-detected container"
json_check "$OUT" "x renamed json"
expect_stdout_has '"output":"'"$WORK/renamed.bin.out"'"' "x renamed default .out name"
in_dir "$WORK" x -q renamed.bin
expect_rc 0 "x content-detected container"
expect_file_content "$WORK/renamed.bin.out/hello.txt" "hello" "x renamed content"
expect_no_temps "$WORK" "x renamed"

# raw stream renamed to .llyc still decodes as raw by content magic
cp "$RUN/raw.txt.lly" "$WORK/fakeraw.llyc"
run t "$WORK/fakeraw.llyc"
expect_rc 0 "t raw with llyc extension"
run x -q -o "$WORK/fakedecoded.txt" "$WORK/fakeraw.llyc"
expect_rc 0 "x raw with llyc extension"
expect_file_content "$WORK/fakedecoded.txt" "raw content" "x raw llyc extension content"

# --- malformed / truncated containers --------------------------------------
printf 'not a container\n' > "$WORK/bogus.llyc"
run t "$WORK/bogus.llyc"
expect_rc 1 "t bogus"
expect_stderr_has "ERROR:" "t bogus error"

head -c 40 "$RUN/tree.llyc" > "$WORK/trunc40.llyc"
run t "$WORK/trunc40.llyc"
expect_rc 1 "t truncated short"
expect_stderr_has "truncated container" "t truncated short message"
run x -o "$WORK/trunc-out" "$WORK/trunc40.llyc"
expect_rc 1 "x truncated short"
expect_absent "$WORK/trunc-out" "x truncated short no dest"
run info "$WORK/trunc40.llyc"
expect_rc 1 "info truncated short"
run list "$WORK/trunc40.llyc"
expect_rc 1 "list truncated short"

SIZE=$(stat -c%s "$RUN/tree.llyc")
head -c $((SIZE - 10)) "$RUN/tree.llyc" > "$WORK/trunc10.llyc"
run t "$WORK/trunc10.llyc"
expect_rc 1 "t truncated trailer"
expect_stderr_has "bad trailer magic" "t truncated trailer message"

# Python helper: mutate manifest entries and re-seal manifest SHA / trailer.
cat > "$WORK/mutate.py" <<'PY'
import hashlib, struct, sys

base, out, mode, arg = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
b = bytearray(open(base, 'rb').read())
t = len(b) - 80
magic = bytes(b[t:t+8])
assert magic == b'LLYCEOF2', magic
assert struct.unpack_from('<I', b, 8)[0] == 2
mo, ms, ts, ec = struct.unpack_from('<QQQQ', b, t+8)
man = bytearray(b[mo:mo+ms])
assert struct.unpack_from('<I', man, 0)[0] == 2
n = struct.unpack_from('<I', man, 4)[0]
fid, plen, vlen, res2 = struct.unpack_from('<IIII', man, 64)
assert res2 == 0
pos = 80
gparams = bytes(man[pos:pos+plen]); pos += plen
gver = bytes(man[pos:pos+vlen]); pos += vlen
entries = []
for _ in range(n):
    fixed = bytearray(man[pos:pos+84]); pos += 84
    nlen = struct.unpack_from('<I', fixed, 4)[0]
    epl, evl = struct.unpack_from('<II', fixed, 76)
    name = bytes(man[pos:pos+nlen]); pos += nlen
    ep = bytes(man[pos:pos+epl]); pos += epl
    ev = bytes(man[pos:pos+evl]); pos += evl
    entries.append((fixed, name, ep, ev))
assert pos == len(man)

if mode == 'name':
    idx = int(arg.split('=', 1)[0])
    newname = arg.split('=', 1)[1].encode('utf-8')
    fixed, _, ep, ev = entries[idx]
    struct.pack_into('<I', fixed, 4, len(newname))
    entries[idx] = (fixed, newname, ep, ev)
elif mode == 'dup':
    fixed, _old, ep, ev = entries[1]
    newname = entries[0][1]
    struct.pack_into('<I', fixed, 4, len(newname))
    entries[1] = (fixed, newname, ep, ev)
elif mode == 'casecollide':
    newname = entries[0][1].upper()
    fixed, _old, ep, ev = entries[1]
    struct.pack_into('<I', fixed, 4, len(newname))
    entries[1] = (fixed, newname, ep, ev)
elif mode == 'kind':
    idx = int(arg)
    fixed, name, ep, ev = entries[idx]
    struct.pack_into('<I', fixed, 0, 0)  # change dir -> file
elif mode == 'ancestor':
    fixed, _old, ep, ev = entries[4]
    nn = b'nested2'
    struct.pack_into('<I', fixed, 4, len(nn))
    entries[4] = (fixed, nn, ep, ev)
    fixed, _old, ep, ev = entries[3]
    nn = b'nested'
    struct.pack_into('<I', fixed, 4, len(nn))
    entries[3] = (fixed, nn, ep, ev)
elif mode == 'emptyname':
    idx = int(arg)
    fixed, name, ep, ev = entries[idx]
    struct.pack_into('<I', fixed, 4, 0)
    entries[idx] = (fixed, b'', ep, ev)
elif mode == 'hugelen':
    idx = int(arg)
    fixed, name, ep, ev = entries[idx]
    struct.pack_into('<I', fixed, 4, 0xFFFFFFFF)
    entries[idx] = (fixed, name, ep, ev)
elif mode == 'badkind':
    idx = int(arg)
    fixed, name, ep, ev = entries[idx]
    struct.pack_into('<I', fixed, 0, 2)
else:
    raise SystemExit('unknown mode')

newman = bytearray(man[:64])
newman += struct.pack('<IIII', fid, len(gparams), len(gver), 0)
newman += gparams + gver
for fixed, name, ep, ev in entries:
    newman += fixed + name + ep + ev
newsha = hashlib.sha256(newman).digest()
new_total = mo + len(newman) + 80
trailer = bytearray()
trailer += b'LLYCEOF2'
trailer += struct.pack('<QQQQ', mo, len(newman), new_total, n)
trailer += newsha
trailer += struct.pack('<Q', 0)
open(out, 'wb').write(bytes(b[:mo]) + bytes(newman) + bytes(trailer))
PY

# Corrupt manifest byte (header still valid, checksum must fail)
python3 -I - "$RUN/tree.llyc" "$WORK/corrupt-manifest.llyc" <<'PY'
import struct, sys
b = bytearray(open(sys.argv[1], 'rb').read())
mo = struct.unpack_from('<Q', b, len(b) - 80 + 8)[0]
b[mo + 20] ^= 0xFF
open(sys.argv[2], 'wb').write(b)
PY
run t "$WORK/corrupt-manifest.llyc"
expect_rc 1 "t corrupt manifest"
expect_stderr_has "manifest checksum mismatch" "t corrupt manifest message"
run list "$WORK/corrupt-manifest.llyc"
expect_rc 1 "list corrupt manifest"
run info "$WORK/corrupt-manifest.llyc"
expect_rc 1 "info corrupt manifest"

# Corrupt a payload byte: t catches decode/hash failure and x publishes nothing
python3 -I - "$RUN/tree.llyc" "$WORK/corrupt-payload.llyc" <<'PY'
import sys
b = bytearray(open(sys.argv[1], 'rb').read())
b[32 + 20] ^= 0xFF
open(sys.argv[2], 'wb').write(b)
PY
run t "$WORK/corrupt-payload.llyc"
expect_rc 1 "t corrupt payload"
expect_stderr_has "ERROR:" "t corrupt payload error"
run x -o "$WORK/corrupt-payload-out" "$WORK/corrupt-payload.llyc"
expect_rc 1 "x corrupt payload"
expect_absent "$WORK/corrupt-payload-out" "x corrupt payload no dest"
expect_no_temps "$WORK" "x corrupt payload"

# --- malicious paths re-sealed in a valid manifest SHA/trailer -------------
for spec in \
  "dotdot:name:0=../x" \
  "absolute:name:0=/abs/path" \
  "backslash:name:0=nested\\\\evil" \
  "colon:name:0=bad:name" \
  "duplicate:dup:x" \
  "casecollide:casecollide:x" \
  "emptyname:emptyname:0" \
  "hugelen:hugelen:0" \
  "badkind:badkind:0" \
  "dirconflict:ancestor:x"; do
  label="${spec%%:*}"
  rest="${spec#*:}"
  mode="${rest%%:*}"
  arg="${rest#*:}"
  python3 -I "$WORK/mutate.py" "$RUN/tree.llyc" "$WORK/bad-$label.llyc" "$mode" "$arg" || fail "mutate $label"
  run t "$WORK/bad-$label.llyc"
  expect_rc 1 "t malicious $label"
  expect_stderr_has "ERROR:" "t malicious $label error"
  run x -o "$WORK/bad-$label-out" "$WORK/bad-$label.llyc"
  expect_rc 1 "x malicious $label"
  expect_absent "$WORK/bad-$label-out" "x malicious $label no dest"
done
run t "$WORK/bad-dotdot.llyc"; expect_stderr_has "path traversal" "malicious dotdot message"
run t "$WORK/bad-absolute.llyc"; expect_stderr_has "absolute" "malicious absolute message"
run t "$WORK/bad-backslash.llyc"; expect_stderr_has "backslash" "malicious backslash message"
run t "$WORK/bad-colon.llyc"; expect_stderr_has "colon" "malicious colon message"
run t "$WORK/bad-duplicate.llyc"; expect_stderr_has "duplicate or case-colliding" "malicious duplicate message"
run t "$WORK/bad-casecollide.llyc"; expect_stderr_has "duplicate or case-colliding" "malicious casecollide message"
run t "$WORK/bad-emptyname.llyc"; expect_stderr_has "invalid entry name length" "malicious emptyname message"
run t "$WORK/bad-hugelen.llyc"; expect_stderr_has "invalid entry name length" "malicious hugelen message"
run t "$WORK/bad-badkind.llyc"; expect_stderr_has "unknown entry kind" "malicious badkind message"
run t "$WORK/bad-dirconflict.llyc"; expect_stderr_has "is used as a directory but is a file" "malicious dirconflict message"
expect_no_temps "$WORK" "malicious tampering outputs"
expect_no_temps "$WORK" "malicious containers"

# --- backward compatibility: version 1 containers -------------------------
V1FIX="$ROOT/tests/fixtures/containers/v1_single.llyc"
if [ -f "$V1FIX" ]; then
  run list "$V1FIX"
  expect_rc 0 "list v1 fixture"
  expect_stdout_has "loly container, 1 entries (1 files, 0 directories), filter none" "list v1 fixture header"
  expect_stdout_has "zero_1.bin" "list v1 fixture entry"
  run info --json "$V1FIX"
  expect_rc 0 "info v1 fixture json"
  json_check "$OUT" "info v1 fixture json"
  expect_stdout_has '"container_version":1' "info v1 fixture version"
  expect_stdout_has '"filter":"none"' "info v1 fixture filter"
  run t "$V1FIX"
  expect_rc 0 "t v1 fixture"
  expect_stdout_has "v1_single.llyc: OK  1 B decoded" "t v1 fixture output"
  run x -o "$WORK/v1-extract" "$V1FIX"
  expect_rc 0 "x v1 fixture"
  if cmp -s "$ROOT/tests/fixtures/inputs/zero_1.bin" "$WORK/v1-extract/zero_1.bin"; then ok; else fail "x v1 fixture content"; fi
  expect_no_temps "$WORK" "x v1 fixture"
else
  fail "missing v1 fixture $V1FIX"
fi

# Convert the unfiltered v2 tree container into a multi-entry v1 container
# (old header/manifest/trailer layout, no filter metadata) and read/extract it.
cat > "$WORK/v2_to_v1.py" <<'PY'
import hashlib, struct, sys
src, dst = sys.argv[1], sys.argv[2]
b = open(src, 'rb').read()
assert b[:8] == b'LOLYCTN\x1a' and struct.unpack_from('<I', b, 8)[0] == 2
t = len(b) - 80
assert b[t:t+8] == b'LLYCEOF2'
mo, ms, ts, ec = struct.unpack_from('<QQQQ', b, t+8)
man = b[mo:mo+ms]
assert struct.unpack_from('<I', man, 0)[0] == 2
n = struct.unpack_from('<I', man, 4)[0]
fid, plen, vlen, res2 = struct.unpack_from('<IIII', man, 64)
assert fid == 0 and plen == 0 and vlen == 0 and res2 == 0
pos = 80
entries = []
for _ in range(n):
    fixed = bytearray(man[pos:pos+84]); pos += 84
    nlen = struct.unpack_from('<I', fixed, 4)[0]
    epl, evl = struct.unpack_from('<II', fixed, 76)
    assert epl == 0 and evl == 0
    name = man[pos:pos+nlen]; pos += nlen
    entries.append((fixed[:72], name))
assert pos == len(man)
v1man = bytearray(man[:64])
struct.pack_into('<I', v1man, 0, 1)
for fixed, name in entries:
    v1man += fixed + name
header = b'LOLYCTN\x1a' + struct.pack('<IIQQ', 1, 0, 32, 0)
total = mo + len(v1man) + 80
trailer = b'LLYCEOF1' + struct.pack('<QQQQ', mo, len(v1man), total, n)
trailer += hashlib.sha256(v1man).digest() + struct.pack('<Q', 0)
open(dst, 'wb').write(header + b[32:mo] + bytes(v1man) + trailer)
PY
python3 -I "$WORK/v2_to_v1.py" "$RUN/tree.llyc" "$WORK/tree-v1.llyc" || fail "convert tree to v1"
run list "$WORK/tree-v1.llyc"
expect_rc 0 "list converted v1 tree"
expect_stdout_has "loly container, 9 entries (5 files, 4 directories), filter none" "list converted v1 header"
run info --json "$WORK/tree-v1.llyc"
expect_rc 0 "info converted v1 tree"
json_check "$OUT" "info converted v1 json"
expect_stdout_has '"container_version":1' "info converted v1 version"
expect_stdout_has '"filter":"none"' "info converted v1 filter"
run t --stats "$WORK/tree-v1.llyc"
expect_rc 0 "t converted v1 tree"
expect_stdout_has "tree-v1.llyc: OK  $EXPECTED_TOTAL B decoded" "t converted v1 output"
run x -q -o "$WORK/v1-tree-extract" "$WORK/tree-v1.llyc"
expect_rc 0 "x converted v1 tree"
for rel in hello.txt empty.bin "nested/name with spaces.txt" "nested/deep/café-ü 日本.txt" nested/binary.dat; do
  if cmp -s "$RUN/tree/$rel" "$WORK/v1-tree-extract/$rel"; then ok; else fail "x converted v1 content: $rel"; fi
done
expect_dir "$WORK/v1-tree-extract/empty-dir" "x converted v1 empty dir"
expect_no_temps "$WORK" "x converted v1 tree"


# --- container entry selection (--include/--exclude) -----------------------
SEL="$WORK/select"
mkdir -p "$SEL/tree/sub/deep" "$SEL/tree/docs" "$SEL/tree/empty-keep" \
         "$SEL/tree/empty-drop"
printf 'keep\n' > "$SEL/tree/keep.txt"
printf 'log\n' > "$SEL/tree/skip.log"
printf 'a\n' > "$SEL/tree/sub/a.txt"
printf 'tmp\n' > "$SEL/tree/sub/b.tmp"
printf 'c\n' > "$SEL/tree/sub/deep/c.log"
printf 'd\n' > "$SEL/tree/sub/deep/d.txt"
printf 'doc\n' > "$SEL/tree/docs/readme.md"
printf 'raw\n' > "$SEL/raw.txt"

# include: only matching files; ancestor directories kept; * crosses '/'
in_dir "$SEL" a -o inc-txt.llyc --include='*.txt' tree
expect_rc 0 "include *.txt"
expect_stdout_has "(container: 5 entries)" "include *.txt entry count"
expect_stdout_has "0 warning(s)" "include *.txt no warnings"
run list "$SEL/inc-txt.llyc"
expect_rc 0 "list include *.txt"
expect_stdout_has "5 entries (3 files, 2 directories)" "include *.txt counts"
expect_stdout_has "  d  sub/" "include ancestor dir sub"
expect_stdout_has "  d  sub/deep/" "include ancestor dir sub/deep"
expect_stdout_has "keep.txt" "include root match"
expect_stdout_has "sub/a.txt" "include nested match"
expect_stdout_has "sub/deep/d.txt" "include star crosses slash"
expect_stdout_lacks "skip.log" "include drops *.log"
expect_stdout_lacks "b.tmp" "include drops *.tmp"
expect_stdout_lacks "docs" "include drops non-matching dir"
expect_stdout_lacks "empty-keep" "include drops non-matching empty dir"
run x -q -o "$SEL/inc-out" "$SEL/inc-txt.llyc"
expect_rc 0 "extract include selection"
expect_file_content "$SEL/inc-out/keep.txt" "keep" "include extracted content"
expect_dir "$SEL/inc-out/sub/deep" "include extracted ancestor dir"
expect_absent "$SEL/inc-out/skip.log" "include skipped file absent"
expect_absent "$SEL/inc-out/docs" "include skipped dir absent"
expect_no_temps "$SEL" "include extraction"

# multiple includes are OR; space-separated option value and '?' wildcard
in_dir "$SEL" a -q -o multi-inc.llyc --include 'docs/*' --include 'sub/?.tmp' tree
expect_rc 0 "multiple include OR"
run list --json "$SEL/multi-inc.llyc"
expect_rc 0 "list multiple include json"
json_check "$OUT" "list multiple include json"
expect_stdout_has '"entry_count":4' "multiple include entry count"
expect_stdout_has '"file_count":2' "multiple include file count"
expect_stdout_has '"dir_count":2' "multiple include dir count"
expect_stdout_has '"path":"docs/readme.md"' "multiple include docs file"
expect_stdout_has '"path":"sub/b.tmp"' "multiple include ? wildcard"
expect_stdout_lacks "sub/deep" "multiple include drops non-matching subtree"
expect_stdout_lacks "empty-keep" "multiple include drops empty dir"

# exclude wins over include and prunes the excluded directory subtree
in_dir "$SEL" a -q -o prune.llyc --include='sub/*' --exclude='sub/deep' tree
expect_rc 0 "exclude wins and prunes dir"
run list "$SEL/prune.llyc"
expect_rc 0 "list exclude prune"
expect_stdout_has "3 entries (2 files, 1 directories)" "exclude prune counts"
expect_stdout_has "sub/a.txt" "exclude keeps unpruned file"
expect_stdout_has "sub/b.tmp" "exclude keeps unpruned tmp"
expect_stdout_lacks "sub/deep" "exclude pruned dir entry"
expect_stdout_lacks "c.log" "exclude pruned subtree file"
expect_stdout_lacks "d.txt" "exclude pruned subtree file 2"

# exclude only: all non-excluded entries (including empty dirs) stay
in_dir "$SEL" a -q -o ex-log.llyc --exclude='*.log' tree
expect_rc 0 "exclude only"
run list "$SEL/ex-log.llyc"
expect_rc 0 "list exclude only"
expect_stdout_has "10 entries (5 files, 5 directories)" "exclude only counts"
expect_stdout_lacks "skip.log" "exclude only drops root log"
expect_stdout_lacks "c.log" "exclude only drops nested log"
expect_stdout_has "  d  empty-drop/" "exclude only keeps empty dir"

# include matching an empty directory preserves it
in_dir "$SEL" a -q -o empty-match.llyc --include='empty-keep' tree
expect_rc 0 "include matching empty dir"
run list "$SEL/empty-match.llyc"
expect_rc 0 "list include empty dir"
expect_stdout_has "1 entries (0 files, 1 directories)" "include empty dir counts"
expect_stdout_has "  d  empty-keep/" "include empty dir entry"
expect_stdout_lacks "empty-drop" "include empty dir drops other"
expect_stdout_lacks "keep.txt" "include empty dir drops files"

# include matching a non-empty directory keeps the dir but not its file
in_dir "$SEL" a -q -o docs-dir.llyc --include='docs' tree
expect_rc 0 "include matching non-empty dir"
run list "$SEL/docs-dir.llyc"
expect_rc 0 "list include dir only"
expect_stdout_has "1 entries (0 files, 1 directories)" "include dir only counts"
expect_stdout_has "  d  docs/" "include dir only entry"
expect_stdout_lacks "readme.md" "include dir only drops file"

# exclude '*' / include with no match -> valid empty container
in_dir "$SEL" a -q -o ex-all.llyc --exclude='*' tree
expect_rc 0 "exclude everything"
run list "$SEL/ex-all.llyc"
expect_rc 0 "list exclude everything"
expect_stdout_has "0 entries (0 files, 0 directories)" "exclude everything empty"
in_dir "$SEL" a -q -o no-match.llyc --include='*.nomatch' tree
expect_rc 0 "include no match"
run list "$SEL/no-match.llyc"
expect_rc 0 "list include no match"
expect_stdout_has "0 entries (0 files, 0 directories)" "include no match empty"
run t "$SEL/no-match.llyc"
expect_rc 0 "t empty selection container"
expect_stdout_has "no-match.llyc: OK  0 B decoded  (container: 0 entries)" "t empty selection output"
run x -o "$SEL/no-match-out" "$SEL/no-match.llyc"
expect_rc 0 "x empty selection container"
expect_dir "$SEL/no-match-out" "x empty selection creates dir"
expect_absent "$SEL/no-match-out/keep.txt" "x empty selection has no files"
expect_no_temps "$SEL" "empty selection extraction"

# dry-run reports selected counts and creates no output
in_dir "$SEL" a -n --json -o dry-sel.llyc --include='*.txt' tree
expect_rc 0 "dry-run include"
json_check "$OUT" "dry-run include json"
expect_stdout_has '"entry_count":5' "dry-run include entries"
expect_stdout_has '"file_count":3' "dry-run include files"
expect_stdout_has '"dir_count":2' "dry-run include dirs"
expect_absent "$SEL/dry-sel.llyc" "dry-run include no output"

# filtered regular file -> single-entry container, selection applies to entry
in_dir "$SEL" a -q --osrep --include='raw.txt' -o single-match.llyc raw.txt
expect_rc 0 "filtered single include match"
run list "$SEL/single-match.llyc"
expect_rc 0 "list filtered single include"
expect_stdout_has "1 entries (1 files, 0 directories), filter osrep" "single include counts"
expect_stdout_has "raw.txt" "single include entry"
run t "$SEL/single-match.llyc"
expect_rc 0 "t filtered single include"
in_dir "$SEL" a -q --osrep --exclude='raw.txt' -o single-empty.llyc raw.txt
expect_rc 0 "filtered single exclude empty"
run list "$SEL/single-empty.llyc"
expect_rc 0 "list filtered single empty"
expect_stdout_has "0 entries (0 files, 0 directories), filter osrep" "single exclude empty counts"
run t "$SEL/single-empty.llyc"
expect_rc 0 "t filtered single empty"

# unfiltered regular file with include/exclude is a usage error, no output
in_dir "$SEL" a --include='*.txt' -o rawbad.lly raw.txt
expect_rc 2 "selection raw input rejected"
expect_stderr_has "--include/--exclude" "selection raw input message"
expect_absent "$SEL/rawbad.lly" "selection raw input no output"
in_dir "$SEL" a --exclude='*.log' -o rawbad2.lly raw.txt
expect_rc 2 "selection raw input exclude rejected"
expect_absent "$SEL/rawbad2.lly" "selection raw input exclude no output"
mkdir "$SEL/mixedout"
in_dir "$SEL" a --include='*.txt' -o mixedout tree raw.txt
expect_rc 2 "selection mixed dir+raw rejected"
expect_stdout_empty "selection mixed no success output"
if [ -z "$(ls -A "$SEL/mixedout")" ]; then ok; else fail "selection mixed wrote output"; fi
expect_no_temps "$SEL" "selection raw rejection"

# option validation: empty/missing glob and non-a commands are usage errors
in_dir "$SEL" a --include= -o emptyglob.lly tree
expect_rc 2 "empty include glob rejected"
expect_stderr_has "--include: empty glob pattern" "empty include glob message"
expect_absent "$SEL/emptyglob.lly" "empty include glob no output"
in_dir "$SEL" a --exclude= -o emptyglob2.lly tree
expect_rc 2 "empty exclude glob rejected"
expect_stderr_has "--exclude: empty glob pattern" "empty exclude glob message"
run a --include
expect_rc 2 "missing include value rejected"
expect_stderr_has "needs a value" "missing include value message"
run t --include='*.txt' "$SEL/no-match.llyc"
expect_rc 2 "include on t rejected"
expect_stderr_has "--include/--exclude are for a and x" "include on t message"
run t --exclude='*.log' "$SEL/no-match.llyc"
expect_rc 2 "exclude on t rejected"
run list --include='*.txt' "$SEL/no-match.llyc"
expect_rc 2 "include on list rejected"
run info --exclude='*' "$SEL/no-match.llyc"
expect_rc 2 "exclude on info rejected"

# --- clean-temps: stale staging directories ---------------------------------
CS="$WORK/cleanstaging"
mkdir -p "$CS" "$CS/outside-target"
printf 'data\n' > "$CS/in.txt"
printf 'precious\n' > "$CS/outside-target/keep.txt"
mkdir -p "$CS/.loly-tmp-999999-0/sub"
printf 'old staging file\n' > "$CS/.loly-tmp-999999-0/sub/f"
ln -s "$CS/outside-target" "$CS/.loly-tmp-999999-0/link-out"
touch -d '2 hours ago' "$CS/.loly-tmp-999999-0"
ln -s "$CS/outside-target" "$CS/.loly-tmp-999999-1"
touch -h -d '2 hours ago' "$CS/.loly-tmp-999999-1"
mkdir "$CS/.loly-tmp-999999-2"
printf 'young staging\n' > "$CS/.loly-tmp-999999-2/f"
mkdir "$CS/.loly-tmp-$$-3"
printf 'live staging\n' > "$CS/.loly-tmp-$$-3/f"
touch -d '2 hours ago' "$CS/.loly-tmp-$$-3"
mkdir "$CS/.loly-tmp-999999"
touch -d '2 hours ago' "$CS/.loly-tmp-999999"
printf 'old temp\n' > "$CS/.loly-tmp-999999-4"
touch -d '2 hours ago' "$CS/.loly-tmp-999999-4"
mkdir "$CS/keepdir"
touch -d '2 hours ago' "$CS/keepdir"

in_dir "$CS" a -n --clean-temps --json in.txt
expect_rc 0 "clean-temps staging json"
json_check "$OUT" "clean-temps staging json"
expect_stdout_has '"temps_removed":2' "clean-temps staging counts dir and file"
expect_absent "$CS/.loly-tmp-999999-0" "clean-temps stale staging dir removed"
expect_absent "$CS/.loly-tmp-999999-4" "clean-temps stale temp file still removed"
expect_exists "$CS/.loly-tmp-999999-1" "clean-temps symlink staging dir kept"
expect_exists "$CS/.loly-tmp-999999-2" "clean-temps young staging dir kept"
expect_exists "$CS/.loly-tmp-$$-3" "clean-temps live pid staging dir kept"
expect_exists "$CS/.loly-tmp-999999" "clean-temps malformed staging dir kept"
expect_file_content "$CS/outside-target/keep.txt" "precious" "clean-temps did not follow dir symlink"
expect_dir "$CS/keepdir" "clean-temps unrelated dir kept"

mkdir "$CS/.loly-tmp-999999-5"
printf 'stale2\n' > "$CS/.loly-tmp-999999-5/f"
touch -d '2 hours ago' "$CS/.loly-tmp-999999-5"
in_dir "$CS" a -n --clean-temps in.txt
expect_rc 0 "clean-temps staging human"
expect_stderr_has "removed 1 stale" "clean-temps staging human report"
expect_absent "$CS/.loly-tmp-999999-5" "clean-temps second stale staging dir removed"

# --- split volumes (.llyc containers and filtered containers) ---------------
SC="$WORK/splitc"
mkdir -p "$SC/tree/nested" "$SC/tree/empty-dir"
cp "$ROOT/tests/fixtures/inputs/random_16k.bin" "$SC/tree/nested/random.bin"
printf 'hello split\n' > "$SC/tree/hello.txt"
printf 'unicode split\n' > "$SC/tree/nested/café.txt"

in_dir "$SC" a -q --split=1K tree
expect_rc 0 "split container a"
expect_absent "$SC/tree.llyc" "split container no base file"
expect_exists "$SC/tree.llyc.001" "split container part 001"
expect_exists "$SC/tree.llyc.010" "split container part 010"
SNPARTS=$(find "$SC" -maxdepth 1 -name 'tree.llyc.[0-9]*' -type f | wc -l | tr -d ' ')
if [ "$SNPARTS" -ge 10 ]; then ok; else fail "split container produced only $SNPARTS parts"; fi
expect_no_temps "$SC" "split container cleanup"

in_dir "$SC" a -q -o "$SC/tree.unsplit.llyc" tree
expect_rc 0 "split container unsplit reference"
: > "$SC/joined.llyc"
for f in $(find "$SC" -maxdepth 1 -name 'tree.llyc.[0-9]*' -type f -printf '%f\n' | sort); do
  cat "$SC/$f" >> "$SC/joined.llyc"
done
if cmp -s "$SC/joined.llyc" "$SC/tree.unsplit.llyc"; then ok; else fail "split container concat differs from unsplit"; fi

run t "$SC/joined.llyc"
expect_rc 0 "t joined split container"
run t "$SC/tree.llyc.001"
expect_rc 0 "t split container"
expect_stdout_has "(input: $SNPARTS parts)" "t split container parts"
run t --json "$SC/tree.llyc.001"
expect_rc 0 "t split container json"
json_check "$OUT" "t split container json"
expect_stdout_has '"parts":'"$SNPARTS" "t split container json parts"
run list "$SC/tree.llyc.001"
expect_rc 0 "list split container"
expect_stdout_has "loly container, 5 entries (3 files, 2 directories)" "list split container entries"
expect_stdout_has "parts: $SNPARTS" "list split container parts"
run list --json "$SC/tree.llyc.001"
expect_rc 0 "list split container json"
json_check "$OUT" "list split container json"
expect_stdout_has '"parts":'"$SNPARTS" "list split container json parts"
expect_stdout_has '"entries":[' "list split container json entries"
run info "$SC/tree.llyc.001"
expect_rc 0 "info split container"
expect_stdout_has "parts: $SNPARTS" "info split container parts"
XAREA="$WORK/splitxarea"
mkdir "$XAREA"
run x -q -o "$XAREA/extract" "$SC/tree.llyc.001"
expect_rc 0 "x split container"
if diff -r "$SC/tree" "$XAREA/extract" >/dev/null 2>&1; then ok; else fail "x split container tree differs"; fi
expect_no_temps "$XAREA" "x split container cleanup"
run x -n --json -o "$XAREA/extract-dry" "$SC/tree.llyc.001"
expect_rc 0 "x split container dry-run"
json_check "$OUT" "x split container dry-run json"
expect_stdout_has '"parts":'"$SNPARTS" "x split container dry-run parts"
expect_absent "$XAREA/extract-dry" "x split container dry-run no dest"

# .002 rejected pointing at .001; gaps name the missing part
run t "$SC/tree.llyc.002"
expect_rc 1 "split container .002 rejected"
expect_stderr_has "first part" "split container .002 message"
expect_stderr_has ".001" "split container .002 points at 001"
run list "$SC/tree.llyc.002"
expect_rc 1 "list split container .002 rejected"
run info "$SC/tree.llyc.002"
expect_rc 1 "info split container .002 rejected"
SGAP="$WORK/splitc-gap"
mkdir "$SGAP"
for f in $(find "$SC" -maxdepth 1 -name 'tree.llyc.[0-9]*' -type f -printf '%f\n' | sort); do
  [ "$f" = "tree.llyc.002" ] && continue
  cp "$SC/$f" "$SGAP/$f"
done
run t "$SGAP/tree.llyc.001"
expect_rc 1 "split container gap rejected"
expect_stderr_has "missing split part" "split container gap message"
expect_stderr_has ".002" "split container gap names missing part"
run x -o "$SGAP/out" "$SGAP/tree.llyc.001"
expect_rc 1 "x split container gap rejected"
expect_absent "$SGAP/out" "x split container gap no dest"
run x -n --json "$SGAP/tree.llyc.001"
expect_rc 1 "x -n split container gap rejected"
expect_absent "$SGAP/out" "x -n split container gap no dest"

# symlink part refused
mv "$SC/tree.llyc.002" "$SC/tree.llyc.002.save"
ln -s tree.llyc.001 "$SC/tree.llyc.002"
run t "$SC/tree.llyc.001"
expect_rc 1 "split container symlink part rejected"
expect_stderr_has "not a regular file" "split container symlink message"
mv "$SC/tree.llyc.002.save" "$SC/tree.llyc.002"

# filtered container split (OSREP) roundtrip matches unsplit container
in_dir "$SC" a -q --osrep --split=1K -o "$SC/osrep.llyc" tree
expect_rc 0 "split osrep container a"
expect_exists "$SC/osrep.llyc.001" "split osrep container 001"
expect_exists "$SC/osrep.llyc.010" "split osrep container 010"
ONPARTS=$(find "$SC" -maxdepth 1 -name 'osrep.llyc.[0-9]*' -type f | wc -l | tr -d ' ')
if [ "$ONPARTS" -ge 10 ]; then ok; else fail "split osrep container produced only $ONPARTS parts"; fi
expect_absent "$SC/osrep.llyc" "split osrep no base file"
expect_no_temps "$SC" "split osrep cleanup"
in_dir "$SC" a -q --osrep -o "$SC/osrep.unsplit.llyc" tree
expect_rc 0 "split osrep unsplit reference"
: > "$SC/osrep-joined.llyc"
for f in $(find "$SC" -maxdepth 1 -name 'osrep.llyc.[0-9]*' -type f -printf '%f\n' | sort); do
  cat "$SC/$f" >> "$SC/osrep-joined.llyc"
done
if cmp -s "$SC/osrep-joined.llyc" "$SC/osrep.unsplit.llyc"; then ok; else fail "split osrep concat differs from unsplit"; fi
run t "$SC/osrep.llyc.001"
expect_rc 0 "t split osrep container"
expect_stdout_has "(input: $ONPARTS parts)" "t split osrep parts"
run list --json "$SC/osrep.llyc.001"
expect_rc 0 "list split osrep json"
json_check "$OUT" "list split osrep json"
expect_stdout_has '"filter":"osrep"' "list split osrep filter"
expect_stdout_has '"parts":'"$ONPARTS" "list split osrep parts"
run x -q -o "$XAREA/osrep-extract" "$SC/osrep.llyc.001"
expect_rc 0 "x split osrep container"
if diff -r "$SC/tree" "$XAREA/osrep-extract" >/dev/null 2>&1; then ok; else fail "x split osrep tree differs"; fi
expect_no_temps "$XAREA" "x split osrep cleanup"

# single filtered regular file with --split
in_dir "$SC" a -q --osrep --split=1K -o "$SC/single.llyc" tree/nested/random.bin
expect_rc 0 "split single filtered file"
expect_exists "$SC/single.llyc.001" "split single filtered 001"
expect_exists "$SC/single.llyc.010" "split single filtered 010"
run t "$SC/single.llyc.001"
expect_rc 0 "t split single filtered"
run list "$SC/single.llyc.001"
expect_rc 0 "list split single filtered"
expect_stdout_has "random.bin" "list split single filtered entry"

# no-clobber, --force shrink and stale cleanup for containers
SCF="$WORK/splitcforce"
mkdir "$SCF"
cp -R "$SC/tree" "$SCF/tree"
in_dir "$SCF" a -q --split=1K -o "$SCF/force.llyc" tree
expect_rc 0 "split container force fixture"
printf 'keep\n' > "$SCF/force.llyc.keep"
in_dir "$SCF" a --split=1K -o "$SCF/force.llyc" tree
expect_rc 1 "split container no-clobber"
expect_stderr_has "output already exists" "split container no-clobber message"
in_dir "$SCF" a -q -f --split=64K --json -o "$SCF/force.llyc" tree
expect_rc 0 "split container force shrink"
json_check "$OUT" "split container force json"
expect_stdout_has '"split_size":65536' "split container force json size"
expect_stdout_has '"split_parts":1' "split container force json parts"
expect_exists "$SCF/force.llyc.001" "split container force keeps 001"
expect_absent "$SCF/force.llyc.010" "split container force removes stale part"
if [ -f "$SCF/force.llyc.keep" ]; then ok; else fail "split container force removed unrelated file"; fi
run t "$SCF/force.llyc.001"
expect_rc 0 "t split container force result"
expect_no_temps "$SCF" "split container force cleanup"

# dry-run container split writes no parts and reports count
SCD="$WORK/splitcdry"
mkdir "$SCD"
cp -R "$SC/tree" "$SCD/tree"
in_dir "$SCD" a -n --split=1K --json -o "$SCD/dry.llyc" tree
expect_rc 0 "split container dry-run"
json_check "$OUT" "split container dry-run json"
expect_stdout_has '"dry_run":true' "split container dry-run flag"
expect_stdout_has '"split_parts":'"$SNPARTS" "split container dry-run parts"
if [ -z "$(find "$SCD" -maxdepth 1 -name 'dry.llyc*' -print)" ]; then ok; else fail "split container dry-run created parts"; fi
expect_no_temps "$SCD" "split container dry-run cleanup"
printf 'marker\n' > "$SCD/dry.llyc.001"
in_dir "$SCD" a -n --split=1K -o "$SCD/dry.llyc" tree
expect_rc 1 "split container dry-run existing part refused"
expect_stderr_has "output already exists" "split container dry-run existing message"
if [ "$(cat "$SCD/dry.llyc.001")" = "marker" ]; then ok; else fail "split container dry-run changed existing part"; fi

# empty container split still produces one .001 part
SCE="$WORK/splitcempty"
mkdir -p "$SCE/empty"
in_dir "$SCE" a -q --split=1K -o "$SCE/empty.llyc" empty
expect_rc 0 "split empty container"
expect_exists "$SCE/empty.llyc.001" "split empty container part 001"
expect_absent "$SCE/empty.llyc.002" "split empty container no part 002"
EMPTY_SZ=$(stat -c%s "$SCE/empty.llyc.001")
if [ "$EMPTY_SZ" -eq 192 ]; then ok; else fail "split empty container part size $EMPTY_SZ, wanted 192"; fi
run list "$SCE/empty.llyc.001"
expect_rc 0 "list split empty container"
expect_stdout_has "0 entries (0 files, 0 directories)" "list split empty container header"
run t "$SCE/empty.llyc.001"
expect_rc 0 "t split empty container"
run x -q -o "$SCE/extracted" "$SCE/empty.llyc.001"
expect_rc 0 "x split empty container"
expect_dir "$SCE/extracted" "x split empty container dir"
# --- container metadata policy (v3: --metadata=basic|full; WP44) ----------
py_assert() {
  local label="$1" code="$2"; shift 2
  if python3 -I -c "$code" "$@" >/dev/null 2>&1; then ok; else fail "$label"; fi
}

META="$WORK/meta"
mkdir -p "$META/tree/sub/deep" "$META/tree/empty" "$META/tree/ro-dir"
printf 'file body\n' > "$META/tree/file.txt"
printf '#!/bin/sh\n' > "$META/tree/run.sh"
printf 'ro\n' > "$META/tree/ro-dir/ro.txt"
chmod 640 "$META/tree/file.txt"
chmod 751 "$META/tree/run.sh"
chmod 600 "$META/tree/ro-dir/ro.txt"
chmod 750 "$META/tree/empty"
chmod 705 "$META/tree/sub"
chmod 700 "$META/tree/sub/deep"
chmod 555 "$META/tree/ro-dir"
ln "$META/tree/file.txt" "$META/tree/hard.txt"
ln -s file.txt "$META/tree/link.txt"
ln -s ../file.txt "$META/tree/sub/uplink.txt"
ln -s ../../outside "$META/tree/escape"
ln -s /etc/passwd "$META/tree/abs-escape"
touch -d '2020-01-02 03:04:05.123456789' "$META/tree/file.txt"
touch -d '2020-02-03 04:05:06.234567891' "$META/tree/run.sh"
touch -d '2020-03-04 05:06:07.345678912' "$META/tree/ro-dir/ro.txt"
touch -d '2021-02-03 04:05:06.987654321' "$META/tree/empty"
touch -d '2021-03-04 05:06:07.111111111' "$META/tree/sub"
touch -d '2021-04-05 06:07:08.222222222' "$META/tree/sub/deep"
touch -d '2021-05-06 07:08:09.333333333' "$META/tree/ro-dir"
FILE_MTIME_NS=$(python3 -I -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$META/tree/file.txt")
RUN_MTIME_NS=$(python3 -I -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$META/tree/run.sh")
EMPTY_MTIME_NS=$(python3 -I -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$META/tree/empty")
RODIR_MTIME_NS=$(python3 -I -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$META/tree/ro-dir")
ROFILE_MTIME_NS=$(python3 -I -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$META/tree/ro-dir/ro.txt")
META_UID=$(id -u)
META_GID=$(id -g)
META_TOTAL=$(find "$META/tree" -type f -printf '%s\n' | awk '{s+=$1} END {print s+0}')

XATTR_OK=0
if python3 -I - "$META/tree/file.txt" "$META/tree/sub" <<'PY' >/dev/null 2>&1
import os, sys
os.setxattr(sys.argv[1], b'user.test', b'value\x00bin')
os.setxattr(sys.argv[2], b'user.dir', b'dv')
assert os.getxattr(sys.argv[1], b'user.test') == b'value\x00bin'
assert os.getxattr(sys.argv[2], b'user.dir') == b'dv'
PY
then XATTR_OK=1; fi

# default creation remains v2 and --metadata=none is byte-identical to default
in_dir "$META" a -q -o def-meta.llyc tree
expect_rc 0 "meta default a"
in_dir "$META" a -q --metadata=none -o none-meta.llyc tree
expect_rc 0 "meta none a"
if cmp -s "$META/def-meta.llyc" "$META/none-meta.llyc"; then ok; else fail "--metadata=none differs from default v2"; fi
run info --json "$META/def-meta.llyc"
expect_rc 0 "meta default info json"
expect_stdout_has '"container_version":2' "meta default stays v2"
expect_stdout_has '"metadata_policy":"none"' "meta default policy none"

# basic: mtime seconds+nanoseconds and rwx bits for files and directories
in_dir "$META" a -o basic.llyc --metadata=basic tree
expect_rc 0 "meta basic a"
expect_stdout_has "(container: 8 entries)" "meta basic entry count"
expect_stdout_has "4 warning(s)" "meta basic symlink warnings"
expect_stderr_has 'skipping symlink "link.txt"' "meta basic skips symlinks"
expect_no_temps "$META" "meta basic a"
run info "$META/basic.llyc"
expect_rc 0 "meta basic info"
expect_stdout_has "format: loly container (version 3)" "meta basic version 3"
expect_stdout_has "metadata: basic" "meta basic policy line"
expect_stdout_has "metadata_features: mtime, mode" "meta basic features line"
run list --json "$META/basic.llyc"
expect_rc 0 "meta basic list json"
json_check "$OUT" "meta basic list json valid"
expect_stdout_has '"container_version":3' "meta basic json version"
expect_stdout_has '"metadata_policy":"basic"' "meta basic json policy"
expect_stdout_has '"metadata_features":["mtime","mode"]' "meta basic json features"
expect_stdout_has '"mode":"0751"' "meta basic json executable mode"
expect_stdout_has '"mtime_sec":' "meta basic json mtime sec"
expect_stdout_has '"mtime_nsec":' "meta basic json mtime nsec"
run t "$META/basic.llyc"
expect_rc 0 "meta basic t"
in_dir "$META" x -q -o basic-out basic.llyc
expect_rc 0 "meta basic x"
expect_no_temps "$META" "meta basic x"
expect_file_content "$META/basic-out/file.txt" "file body" "meta basic file content"
expect_file_content "$META/basic-out/ro-dir/ro.txt" "ro" "meta basic read-only dir child"
expect_dir "$META/basic-out/empty" "meta basic empty dir"
expect_dir "$META/basic-out/sub/deep" "meta basic nested dir"
expect_absent "$META/basic-out/link.txt" "meta basic no symlink entry"
expect_absent "$META/basic-out/escape" "meta basic no unsafe symlink"
py_assert "meta basic file mode" 'import os,stat,sys; assert "%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == sys.argv[2]' "$META/basic-out/file.txt" "640"
py_assert "meta basic executable bit" 'import os,stat,sys; assert "%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == sys.argv[2]' "$META/basic-out/run.sh" "751"
py_assert "meta basic read-only file mode" 'import os,stat,sys; assert "%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == sys.argv[2]' "$META/basic-out/ro-dir/ro.txt" "600"
py_assert "meta basic empty dir mode" 'import os,stat,sys; assert "%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == sys.argv[2]' "$META/basic-out/empty" "750"
py_assert "meta basic sub dir mode" 'import os,stat,sys; assert "%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == sys.argv[2]' "$META/basic-out/sub" "705"
py_assert "meta basic deep dir mode" 'import os,stat,sys; assert "%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == sys.argv[2]' "$META/basic-out/sub/deep" "700"
py_assert "meta basic read-only dir mode" 'import os,stat,sys; assert "%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == sys.argv[2]' "$META/basic-out/ro-dir" "555"
py_assert "meta basic file mtime ns" 'import os,sys; assert os.stat(sys.argv[1]).st_mtime_ns == int(sys.argv[2])' "$META/basic-out/file.txt" "$FILE_MTIME_NS"
py_assert "meta basic exec mtime ns" 'import os,sys; assert os.stat(sys.argv[1]).st_mtime_ns == int(sys.argv[2])' "$META/basic-out/run.sh" "$RUN_MTIME_NS"
py_assert "meta basic empty dir mtime ns" 'import os,sys; assert os.stat(sys.argv[1]).st_mtime_ns == int(sys.argv[2])' "$META/basic-out/empty" "$EMPTY_MTIME_NS"
py_assert "meta basic ro-dir mtime ns" 'import os,sys; assert os.stat(sys.argv[1]).st_mtime_ns == int(sys.argv[2])' "$META/basic-out/ro-dir" "$RODIR_MTIME_NS"
py_assert "meta basic ro-file mtime ns" 'import os,sys; assert os.stat(sys.argv[1]).st_mtime_ns == int(sys.argv[2])' "$META/basic-out/ro-dir/ro.txt" "$ROFILE_MTIME_NS"
py_assert "meta basic hardlink independent" 'import os,sys; a=os.stat(sys.argv[1]); b=os.stat(sys.argv[2]); assert a.st_ino != b.st_ino and a.st_nlink == 1' "$META/basic-out/file.txt" "$META/basic-out/hard.txt"

# --no-metadata / --metadata=none on x suppresses applying modes/times
in_dir "$META" x -q --no-metadata -o basic-nometa basic.llyc
expect_rc 0 "meta x --no-metadata"
expect_file_content "$META/basic-nometa/file.txt" "file body" "meta x --no-metadata content"
py_assert "meta x --no-metadata suppresses mode/time" 'import os,stat,sys; s=os.stat(sys.argv[1]); assert "%o" % stat.S_IMODE(s.st_mode) != sys.argv[2] and s.st_mtime_ns != int(sys.argv[3])' "$META/basic-nometa/file.txt" "640" "$FILE_MTIME_NS"
in_dir "$META" x -q --metadata=none -o basic-nometa2 basic.llyc
expect_rc 0 "meta x --metadata=none"
py_assert "meta x --metadata=none suppresses mode/time" 'import os,stat,sys; s=os.stat(sys.argv[1]); assert "%o" % stat.S_IMODE(s.st_mode) != sys.argv[2] and s.st_mtime_ns != int(sys.argv[3])' "$META/basic-nometa2/run.sh" "751" "$RUN_MTIME_NS"
expect_no_temps "$META" "meta x --no-metadata"

# full: owner uid/gid, hardlink identity, safe symlinks, xattrs where supported
in_dir "$META" a -o full.llyc --metadata=full tree
expect_rc 0 "meta full a"
expect_stdout_has "(container: 10 entries)" "meta full entry count"
expect_stdout_has "2 warning(s)" "meta full unsafe symlink warning count"
expect_stderr_has 'skipping symlink "escape": symlink target escapes container root' "meta full unsafe escape warning"
expect_stderr_has 'skipping symlink "abs-escape": symlink target is absolute' "meta full unsafe absolute warning"
expect_no_temps "$META" "meta full a"
run info "$META/full.llyc"
expect_rc 0 "meta full info"
expect_stdout_has "format: loly container (version 3)" "meta full version 3"
expect_stdout_has "entries: 10 (3 files, 4 directories, 2 symlinks, 1 hardlinks)" "meta full info entry breakdown"
expect_stdout_has "metadata: full" "meta full policy line"
expect_stdout_has "metadata_features: mtime, mode, owner, hardlink, symlink, xattr" "meta full features line"
expect_stdout_has "original_size: $META_TOTAL B" "meta full original size includes hardlink path"
run list "$META/full.llyc"
expect_rc 0 "meta full list"
expect_stdout_has "l  link.txt -> file.txt" "meta full list symlink"
expect_stdout_has "h  " "meta full list hardlink"
expect_stdout_has "hardlink_group 1" "meta full list hardlink group"
expect_stdout_has "uid $META_UID, gid $META_GID" "meta full list owner ids"
run list --json "$META/full.llyc"
expect_rc 0 "meta full list json"
json_check "$OUT" "meta full list json valid"
expect_stdout_has '"container_version":3' "meta full json version"
expect_stdout_has '"metadata_policy":"full"' "meta full json policy"
expect_stdout_has '"symlink_count":2' "meta full json symlink count"
expect_stdout_has '"hardlink_count":1' "meta full json hardlink count"
expect_stdout_has '"kind":"symlink"' "meta full json symlink kind"
expect_stdout_has '"kind":"hardlink"' "meta full json hardlink kind"
expect_stdout_has '"symlink_target":"file.txt"' "meta full json symlink target"
expect_stdout_has '"hardlink_group":1' "meta full json hardlink group"
expect_stdout_has '"uid":'"$META_UID" "meta full json uid"
expect_stdout_has '"gid":'"$META_GID" "meta full json gid"
if [ "$XATTR_OK" -eq 1 ]; then
  expect_stdout_has '"xattrs":["user.test"]' "meta full json xattr names"
fi
run t "$META/full.llyc"
expect_rc 0 "meta full t"
run t --max-output=$((META_TOTAL - 1)) "$META/full.llyc"
expect_rc 1 "meta full max-output counts hardlink paths"
expect_stderr_has "--max-output exceeded" "meta full max-output message"
run t --max-output="$META_TOTAL" "$META/full.llyc"
expect_rc 0 "meta full max-output exact total"
in_dir "$META" x -q -o full-out full.llyc
expect_rc 0 "meta full x"
expect_no_temps "$META" "meta full x"
expect_file_content "$META/full-out/file.txt" "file body" "meta full file content"
expect_file_content "$META/full-out/hard.txt" "file body" "meta full hardlink content"
expect_file_content "$META/full-out/ro-dir/ro.txt" "ro" "meta full read-only child"
expect_absent "$META/full-out/escape" "meta full unsafe symlink absent"
expect_absent "$META/full-out/abs-escape" "meta full absolute symlink absent"
py_assert "meta full symlink readlink" 'import os,sys; assert os.path.islink(sys.argv[1]) and os.readlink(sys.argv[1]) == sys.argv[2]' "$META/full-out/link.txt" "file.txt"
py_assert "meta full nested symlink readlink" 'import os,sys; assert os.path.islink(sys.argv[1]) and os.readlink(sys.argv[1]) == sys.argv[2]' "$META/full-out/sub/uplink.txt" "../file.txt"
py_assert "meta full hardlink inode/link count" 'import os,sys; a=os.stat(sys.argv[1]); b=os.stat(sys.argv[2]); assert a.st_ino == b.st_ino and a.st_nlink == 2 and b.st_nlink == 2' "$META/full-out/file.txt" "$META/full-out/hard.txt"
py_assert "meta full file mode" 'import os,stat,sys; assert "%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == sys.argv[2]' "$META/full-out/file.txt" "640"
py_assert "meta full exec mode" 'import os,stat,sys; assert "%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == sys.argv[2]' "$META/full-out/run.sh" "751"
py_assert "meta full ro-dir mode" 'import os,stat,sys; assert "%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == sys.argv[2]' "$META/full-out/ro-dir" "555"
py_assert "meta full empty dir mtime ns" 'import os,sys; assert os.stat(sys.argv[1]).st_mtime_ns == int(sys.argv[2])' "$META/full-out/empty" "$EMPTY_MTIME_NS"
py_assert "meta full file mtime ns" 'import os,sys; assert os.stat(sys.argv[1]).st_mtime_ns == int(sys.argv[2])' "$META/full-out/file.txt" "$FILE_MTIME_NS"
py_assert "meta full owner uid/gid" 'import os,sys; s=os.stat(sys.argv[1]); assert s.st_uid == int(sys.argv[2]) and s.st_gid == int(sys.argv[3])' "$META/full-out/file.txt" "$META_UID" "$META_GID"
if [ "$XATTR_OK" -eq 1 ]; then
  py_assert "meta full file xattr roundtrip" 'import os,sys; assert os.getxattr(sys.argv[1], b"user.test") == b"value\x00bin"' "$META/full-out/file.txt"
  py_assert "meta full dir xattr roundtrip" 'import os,sys; assert os.getxattr(sys.argv[1], b"user.dir") == b"dv"' "$META/full-out/sub"
fi

# x --no-metadata on full: entries still materialized, metadata not applied
in_dir "$META" x -q --no-metadata -o full-nometa full.llyc
expect_rc 0 "meta full x --no-metadata"
py_assert "meta full --no-metadata keeps hardlink/symlink" 'import os,sys; a=os.stat(sys.argv[1]); b=os.stat(sys.argv[2]); assert a.st_ino == b.st_ino and os.readlink(sys.argv[3]) == os.readlink(sys.argv[4])' "$META/full-nometa/file.txt" "$META/full-nometa/hard.txt" "$META/full-nometa/link.txt" "$META/full-out/link.txt"
py_assert "meta full --no-metadata suppresses mode/time/xattr" 'import os,stat,sys; s=os.stat(sys.argv[1]); assert "%o" % stat.S_IMODE(s.st_mode) != sys.argv[2] and s.st_mtime_ns != int(sys.argv[3])' "$META/full-nometa/file.txt" "640" "$FILE_MTIME_NS"
if [ "$XATTR_OK" -eq 1 ]; then
  py_assert "meta full --no-metadata suppresses xattr" 'import os,sys; assert "user.test" not in os.listxattr(sys.argv[1])' "$META/full-nometa/file.txt"
fi
expect_no_temps "$META" "meta full x --no-metadata"

# filter + metadata full combination
in_dir "$META" a -q --metadata=full --osrep -o full-osrep.llyc tree
expect_rc 0 "meta full osrep a"
run t "$META/full-osrep.llyc"
expect_rc 0 "meta full osrep t"
in_dir "$META" x -q -o full-osrep-out full-osrep.llyc
expect_rc 0 "meta full osrep x"
expect_file_content "$META/full-osrep-out/file.txt" "file body" "meta full osrep content"
py_assert "meta full osrep hardlink+mode" 'import os,stat,sys; a=os.stat(sys.argv[1]); b=os.stat(sys.argv[2]); assert a.st_ino == b.st_ino and "%o" % stat.S_IMODE(a.st_mode) == sys.argv[3]' "$META/full-osrep-out/file.txt" "$META/full-osrep-out/hard.txt" "640"
expect_no_temps "$META" "meta full osrep"

# extraction -f merge into existing directory with v3 metadata
mkdir -p "$META/merge-out/sub"
printf 'old\n' > "$META/merge-out/file.txt"
printf 'extra\n' > "$META/merge-out/extra.txt"
in_dir "$META" x -f -o merge-out full.llyc
expect_rc 0 "meta v3 merge force"
expect_file_content "$META/merge-out/file.txt" "file body" "meta v3 merge replaces file"
expect_file_content "$META/merge-out/extra.txt" "extra" "meta v3 merge keeps extra"
expect_no_temps "$META" "meta v3 merge force"
py_assert "meta v3 merge metadata/hardlink/symlink" 'import os,stat,sys; a=os.stat(sys.argv[1]); b=os.stat(sys.argv[2]); assert a.st_ino == b.st_ino and a.st_nlink == 2 and "%o" % stat.S_IMODE(a.st_mode) == "640" and a.st_mtime_ns == int(sys.argv[3]) and os.readlink(sys.argv[4]) == "file.txt"' "$META/merge-out/file.txt" "$META/merge-out/hard.txt" "$FILE_MTIME_NS" "$META/merge-out/link.txt"
py_assert "meta v3 merge dir metadata" 'import os,stat,sys; s=os.stat(sys.argv[1]); assert "%o" % stat.S_IMODE(s.st_mode) == "555" and s.st_mtime_ns == int(sys.argv[2])' "$META/merge-out/ro-dir" "$RODIR_MTIME_NS"
# existing destination conflict: symlink entry cannot replace a directory
mkdir -p "$META/conflict-out/link.txt"
in_dir "$META" x -f -o conflict-out full.llyc
expect_rc 1 "meta v3 symlink cannot replace dir"
expect_stderr_has "cannot replace directory with file" "meta v3 symlink/dir conflict message"
expect_dir "$META/conflict-out/link.txt" "meta v3 conflict dir preserved"
expect_no_temps "$META" "meta v3 conflict"
# merge refuses a symlink target that would traverse an existing dest symlink
mkdir -p "$META/symsrc" "$META/evil-out"
printf 'keep\n' > "$META/symsrc/keep.txt"
ln -s missing/file.txt "$META/symsrc/s"
in_dir "$META" a -q --metadata=full -o symonly.llyc symsrc
expect_rc 0 "meta symonly a"
printf 'outside precious\n' > "$META/outside.txt"
ln -s "$META/outside.txt" "$META/evil-out/missing"
in_dir "$META" x -f -o evil-out symonly.llyc
expect_rc 1 "meta v3 merge symlink target through dest symlink refused"
expect_stderr_has "destination symlink target contains a symlink" "meta v3 merge symlink target message"
expect_file_content "$META/outside.txt" "outside precious" "meta v3 merge did not follow/alter outside target"
expect_absent "$META/evil-out/s" "meta v3 merge refused no partial symlink"
expect_no_temps "$META" "meta v3 merge target refusal"

# decoder-only build extracts/verifies v3 safely (metadata or --no-metadata)
DECBIN="${LOLY_TEST_DECODER_BIN:-$ROOT/build/linux-x64-decoder/loly}"
if [ -x "$DECBIN" ]; then
  "$DECBIN" t "$META/full.llyc" >"$OUT" 2>"$ERR"; RC=$?
  expect_rc 0 "meta v3 decoder-only t"
  "$DECBIN" x -q -o "$META/dec-out" "$META/full.llyc" >"$OUT" 2>"$ERR"; RC=$?
  expect_rc 0 "meta v3 decoder-only x"
  py_assert "meta v3 decoder-only metadata/hardlink/symlink" 'import os,stat,sys; a=os.stat(sys.argv[1]); b=os.stat(sys.argv[2]); assert a.st_ino == b.st_ino and a.st_nlink == 2 and "%o" % stat.S_IMODE(a.st_mode) == "640" and a.st_mtime_ns == int(sys.argv[3]) and os.readlink(sys.argv[4]) == "file.txt"' "$META/dec-out/file.txt" "$META/dec-out/hard.txt" "$FILE_MTIME_NS" "$META/dec-out/link.txt"
  "$DECBIN" x -q --no-metadata -o "$META/dec-nometa" "$META/full.llyc" >"$OUT" 2>"$ERR"; RC=$?
  expect_rc 0 "meta v3 decoder-only x --no-metadata"
  py_assert "meta v3 decoder-only --no-metadata suppresses meta" 'import os,stat,sys; s=os.stat(sys.argv[1]); assert "%o" % stat.S_IMODE(s.st_mode) != "640" and s.st_mtime_ns != int(sys.argv[2])' "$META/dec-nometa/file.txt" "$FILE_MTIME_NS"
  expect_no_temps "$META" "meta v3 decoder-only"
fi

# malformed / truncated v3 metadata and path traversal attempts via metadata
cat > "$WORK/mutate3.py" <<'PY'
import hashlib, struct, sys
base, out, mode = sys.argv[1], sys.argv[2], sys.argv[3]
b = bytearray(open(base, 'rb').read())
t = len(b) - 80
assert b[t:t+8] == b'LLYCEOF3', b[t:t+8]
assert struct.unpack_from('<I', b, 8)[0] == 3
mo, ms, ts, ec = struct.unpack_from('<QQQQ', b, t+8)
man = bytearray(b[mo:mo+ms])
assert struct.unpack_from('<I', man, 0)[0] == 3
n = struct.unpack_from('<I', man, 4)[0]
assert struct.unpack_from('<I', man, 88)[0] == 0
assert struct.unpack_from('<I', man, 92)[0] == 0
fid, plen, vlen, res2 = struct.unpack_from('<IIII', man, 64)
assert res2 == 0
policy, feat = struct.unpack_from('<II', man, 80)
pos = 96
gparams = bytes(man[pos:pos+plen]); pos += plen
gver = bytes(man[pos:pos+vlen]); pos += vlen
entries = []
for _ in range(n):
    fixed = bytearray(man[pos:pos+124]); pos += 124
    nlen = struct.unpack_from('<I', fixed, 4)[0]
    epl, evl = struct.unpack_from('<II', fixed, 76)
    ml, tl = struct.unpack_from('<II', fixed, 112)
    name = bytes(man[pos:pos+nlen]); pos += nlen
    ep = bytes(man[pos:pos+epl]); pos += epl
    ev = bytes(man[pos:pos+evl]); pos += evl
    meta = bytearray(man[pos:pos+ml]); pos += ml
    tgt = bytes(man[pos:pos+tl]); pos += tl
    entries.append([fixed, name, ep, ev, meta, tgt])
assert pos == len(man)

def first_kind(k):
    for e in entries:
        if struct.unpack_from('<I', e[0], 0)[0] == k:
            return e
    raise SystemExit('no entry kind %d' % k)

if mode == 'nsec':
    e = first_kind(0)
    struct.pack_into('<I', e[0], 104, 1000000000)
elif mode == 'mode':
    e = first_kind(0)
    struct.pack_into('<I', e[0], 84, 0o7777)
elif mode == 'xattrname':
    found = False
    for e in entries:
        if e[4]:
            nl, vl = struct.unpack_from('<II', e[4], 0)
            e[4][8:8+min(5, nl)] = b'secur'[:min(5, nl)]
            found = True
            break
    if not found:
        raise SystemExit('no xattrs in fixture')
elif mode in ('target_escape', 'target_abs'):
    e = first_kind(2)
    tgt = b'../../escape' if mode == 'target_escape' else b'/etc/passwd'
    struct.pack_into('<I', e[0], 116, len(tgt))
    e[0][40:72] = hashlib.sha256(tgt).digest()
    e[5] = tgt
elif mode == 'feature_clear_symlink':
    feat &= ~16
elif mode == 'features_incomplete':
    feat = 2
elif mode == 'features_unknown':
    feat = 0x43
elif mode == 'policy_bad':
    policy = 9
elif mode == 'link_bad':
    e = first_kind(3)
    struct.pack_into('<I', e[0], 108, 99)
elif mode == 'link_zero':
    e = first_kind(3)
    struct.pack_into('<I', e[0], 108, 0)
elif mode == 'link_size':
    e = first_kind(3)
    struct.pack_into('<Q', e[0], 8, struct.unpack_from('<Q', e[0], 8)[0] + 1)
elif mode == 'meta_too_large':
    e = first_kind(0)
    struct.pack_into('<I', e[0], 112, 262145)
elif mode == 'meta_truncated':
    e = first_kind(0)
    struct.pack_into('<I', e[0], 112, 200000)
elif mode == 'under_symlink':
    e = first_kind(0)
    nn = b'link.txt/' + e[1]
    struct.pack_into('<I', e[0], 4, len(nn))
    e[1] = nn
elif mode == 'link_under_symlink':
    e = first_kind(3)
    nn = b'link.txt/' + e[1]
    struct.pack_into('<I', e[0], 4, len(nn))
    e[1] = nn
elif mode == 'reserved':
    e = first_kind(0)
    struct.pack_into('<I', e[0], 120, 1)
elif mode == 'kind_unknown':
    e = first_kind(0)
    struct.pack_into('<I', e[0], 0, 9)
else:
    raise SystemExit('unknown mode')

hdr = bytearray(man[:96])
struct.pack_into('<I', hdr, 80, policy)
struct.pack_into('<I', hdr, 84, feat)
newman = bytearray(hdr) + gparams + gver
for fixed, name, ep, ev, meta, tgt in entries:
    newman += fixed + name + ep + ev + meta + tgt
newsha = hashlib.sha256(newman).digest()
total = mo + len(newman) + 80
trailer = b'LLYCEOF3' + struct.pack('<QQQQ', mo, len(newman), total, n)
trailer += newsha + struct.pack('<Q', 0)
open(out, 'wb').write(bytes(b[:mo]) + bytes(newman) + trailer)
PY

for spec in \
  "nsec:invalid metadata timestamp" \
  "mode:invalid file mode in metadata" \
  "target_escape:unsafe symlink target: symlink target escapes container root" \
  "target_abs:unsafe symlink target: symlink target is absolute" \
  "feature_clear_symlink:symlink entry without symlink metadata feature" \
  "features_incomplete:incomplete metadata features" \
  "features_unknown:unsupported metadata features" \
  "policy_bad:unsupported metadata policy 9" \
  "link_bad:hardlink group 99 has no base file" \
  "link_zero:hardlink entry without link group" \
  "link_size:hardlink size or hash mismatch" \
  "meta_too_large:extended attribute metadata is too large" \
  "meta_truncated:truncated entry metadata" \
  "under_symlink:used as a directory" \
  "link_under_symlink:used as a directory" \
  "reserved:nonzero entry reserved field" \
  "kind_unknown:unknown entry kind 9"; do
  label="${spec%%:*}"
  needle="${spec#*:}"
  python3 -I "$WORK/mutate3.py" "$META/full.llyc" "$META/bad3-$label.llyc" "$label" || fail "mutate3 $label"
  run t "$META/bad3-$label.llyc"
  expect_rc 1 "t malformed v3 $label"
  expect_stderr_has "$needle" "t malformed v3 $label message"
  expect_stderr_has "ERROR:" "t malformed v3 $label error prefix"
  run x -o "$META/bad3-$label-out" "$META/bad3-$label.llyc"
  expect_rc 1 "x malformed v3 $label"
  expect_absent "$META/bad3-$label-out" "x malformed v3 $label no output"
done
if [ "$XATTR_OK" -eq 1 ]; then
  python3 -I "$WORK/mutate3.py" "$META/full.llyc" "$META/bad3-xattrname.llyc" xattrname || fail "mutate3 xattrname"
  run t "$META/bad3-xattrname.llyc"
  expect_rc 1 "t malformed v3 xattrname"
  expect_stderr_has "only user.* allowed" "t malformed v3 xattrname message"
  run x -o "$META/bad3-xattrname-out" "$META/bad3-xattrname.llyc"
  expect_rc 1 "x malformed v3 xattrname"
  expect_absent "$META/bad3-xattrname-out" "x malformed v3 xattrname no output"
fi
# list/info also reject the crafted unsafe symlink target and truncated files
run list "$META/bad3-target_escape.llyc"
expect_rc 1 "list malformed v3 target"
run info "$META/bad3-nsec.llyc"
expect_rc 1 "info malformed v3 nsec"
V3SIZE=$(stat -c%s "$META/full.llyc")
head -c $((V3SIZE - 10)) "$META/full.llyc" > "$META/trunc3-10.llyc"
run t "$META/trunc3-10.llyc"
expect_rc 1 "t truncated v3 trailer"
expect_stderr_has "bad trailer magic" "t truncated v3 trailer message"
head -c 40 "$META/full.llyc" > "$META/trunc3-40.llyc"
run t "$META/trunc3-40.llyc"
expect_rc 1 "t truncated v3 header"
expect_stderr_has "truncated container" "t truncated v3 header message"
# adapt the v2 corrupt-manifest helper idea: flip a manifest byte of v3
python3 -I - "$META/full.llyc" "$META/corrupt3-manifest.llyc" <<'PY'
import struct, sys
b = bytearray(open(sys.argv[1], 'rb').read())
mo = struct.unpack_from('<Q', b, len(b) - 80 + 8)[0]
b[mo + 20] ^= 0xFF
open(sys.argv[2], 'wb').write(b)
PY
run t "$META/corrupt3-manifest.llyc"
expect_rc 1 "t corrupt v3 manifest checksum"
expect_stderr_has "manifest checksum mismatch" "t corrupt v3 manifest message"
expect_no_temps "$META" "malformed v3 metadata outputs"

# CLI validation: metadata options are strict and command-scoped
in_dir "$META" a --metadata=bogus -o bad-meta.llyc tree
expect_rc 2 "metadata invalid value rejected"
expect_stderr_has "--metadata: none, basic or full" "metadata invalid value message"
expect_absent "$META/bad-meta.llyc" "metadata invalid value no output"
in_dir "$META" a --metadata=basic tree/file.txt -o badraw-meta.lly
expect_rc 2 "metadata basic raw input rejected"
expect_stderr_has "--metadata needs a directory or filtered file input" "metadata raw input message"
expect_absent "$META/badraw-meta.lly" "metadata raw input no output"
run x --metadata=full "$META/full.llyc"
expect_rc 2 "metadata full on x rejected"
expect_stderr_has "--metadata=basic|full is for a" "metadata full on x message"
run t --no-metadata "$META/full.llyc"
expect_rc 2 "no-metadata on t rejected"
run list --metadata=none "$META/full.llyc"
expect_rc 2 "metadata on list rejected"
run info --no-metadata "$META/full.llyc"
expect_rc 2 "no-metadata on info rejected"

# Wine quick v3 basic roundtrip (Windows build under Wine; optional)
WINEBIN="$ROOT/build/windows-x64/loly.exe"
if command -v wine >/dev/null 2>&1 && [ -x "$WINEBIN" ]; then
  WT="$META/wine"
  mkdir -p "$WT/tree/sub"
  printf 'wine data\n' > "$WT/tree/file.txt"
  printf 'wine sub\n' > "$WT/tree/sub/s.txt"
  touch -d '2020-06-07 08:09:10.123456700' "$WT/tree/file.txt"
  touch -d '2021-07-08 09:10:11.234567800' "$WT/tree/sub"
  WFILE_NS=$(python3 -I -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$WT/tree/file.txt")
  ( cd "$WT" && WINEPREFIX="$WT/wineprefix" WINEDEBUG=-all wine "$WINEBIN" a --metadata=basic tree -o win-basic.llyc ) >"$OUT" 2>"$ERR"
  RC=$?
  expect_rc 0 "wine v3 basic a"
  run list --json "$WT/win-basic.llyc"
  expect_rc 0 "wine v3 basic list json"
  json_check "$OUT" "wine v3 basic list json valid"
  expect_stdout_has '"container_version":3' "wine v3 basic version"
  expect_stdout_has '"metadata_policy":"basic"' "wine v3 basic policy"
  run t "$WT/win-basic.llyc"
  expect_rc 0 "wine v3 basic t (Linux)"
  in_dir "$WT" x -q -o win-basic-out win-basic.llyc
  expect_rc 0 "wine v3 basic x (Linux)"
  expect_file_content "$WT/win-basic-out/file.txt" "wine data" "wine v3 basic file content"
  py_assert "wine v3 basic mtime roundtrip" 'import os,sys; assert os.stat(sys.argv[1]).st_mtime_ns == int(sys.argv[2])' "$WT/win-basic-out/file.txt" "$WFILE_NS"
  # Linux-created v3 basic extracted by the Windows build under Wine
  in_dir "$WT" a -q -o linux-basic.llyc --metadata=basic tree
  expect_rc 0 "wine v3 linux basic a"
  ( cd "$WT" && WINEPREFIX="$WT/wineprefix" WINEDEBUG=-all wine "$WINEBIN" x -o win-extracted linux-basic.llyc ) >"$OUT" 2>"$ERR"
  RC=$?
  expect_rc 0 "wine v3 basic x (Windows)"
  expect_file_content "$WT/win-extracted/file.txt" "wine data" "wine v3 basic Windows-extracted content"
  py_assert "wine v3 basic Windows-extracted mtime" 'import os,sys; assert os.stat(sys.argv[1]).st_mtime_ns == int(sys.argv[2])' "$WT/win-extracted/file.txt" "$WFILE_NS"
  # Windows test on a Linux-created full container with symlinks/hardlinks
  ( cd "$META" && WINEPREFIX="$WT/wineprefix" WINEDEBUG=-all wine "$WINEBIN" t full.llyc ) >"$OUT" 2>"$ERR"
  RC=$?
  expect_rc 0 "wine v3 full t (Windows)"
  expect_stdout_has "full.llyc: OK" "wine v3 full t output"
  WINDECBIN="$ROOT/build/windows-x64-decoder/loly.exe"
  if [ -x "$WINDECBIN" ]; then
    ( cd "$WT" && WINEPREFIX="$WT/wineprefix" WINEDEBUG=-all wine "$WINDECBIN" x -q -o win-dec-out linux-basic.llyc ) >"$OUT" 2>"$ERR"
    RC=$?
    expect_rc 0 "wine v3 basic decoder-only x (Windows)"
    expect_file_content "$WT/win-dec-out/file.txt" "wine data" "wine v3 decoder-only content"
    py_assert "wine v3 decoder-only mtime" 'import os,sys; assert os.stat(sys.argv[1]).st_mtime_ns == int(sys.argv[2])' "$WT/win-dec-out/file.txt" "$WFILE_NS"
  fi
  expect_no_temps "$WT" "wine v3 basic"
else
  echo "container_smoke: Wine v3 checks skipped (wine or windows-x64 binary unavailable)" >&2
fi


# --- v3 metadata + split volumes interaction ------------------------------
MS="$WORK/meta-split"
mkdir -p "$MS/tree/sub" "$MS/tree/empty"
printf 'split metadata file\n' > "$MS/tree/file.txt"
chmod 640 "$MS/tree/file.txt"
printf 'sub content\n' > "$MS/tree/sub/s.txt"
chmod 751 "$MS/tree/sub/s.txt"
chmod 750 "$MS/tree/empty"
cp "$ROOT/tests/fixtures/inputs/random_16k.bin" "$MS/tree/big.bin"
ln -s file.txt "$MS/tree/link.txt"
ln "$MS/tree/file.txt" "$MS/tree/hard.txt"
touch -d '2020-01-02 03:04:05.123456789' "$MS/tree/file.txt"

in_dir "$MS" a -q --metadata=basic --split=1K -o basic-split.llyc tree
expect_rc 0 "meta split basic a"
expect_exists "$MS/basic-split.llyc.001" "meta split basic part 001"
BSP=$(find "$MS" -maxdepth 1 -name 'basic-split.llyc.[0-9]*' -type f | wc -l | tr -d ' ')
if [ "$BSP" -ge 2 ]; then ok; else fail "meta split basic produced only $BSP parts"; fi
expect_absent "$MS/basic-split.llyc" "meta split basic no base file"
MS_MTIME_NS=$(python3 -I -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$MS/tree/file.txt")
run info --json "$MS/basic-split.llyc.001"
expect_rc 0 "meta split basic info json"
json_check "$OUT" "meta split basic info json valid"
expect_stdout_has '"container_version":3' "meta split basic version"
expect_stdout_has '"metadata_policy":"basic"' "meta split basic policy"
expect_stdout_has '"parts":'"$BSP" "meta split basic parts"
run list "$MS/basic-split.llyc.001"
expect_rc 0 "meta split basic list"
expect_stdout_has "metadata basic (mtime,mode)" "meta split basic list metadata"
expect_stdout_has "parts: $BSP" "meta split basic list parts"
run t "$MS/basic-split.llyc.001"
expect_rc 0 "meta split basic t"
in_dir "$MS" x -q -o basic-split-out basic-split.llyc.001
expect_rc 0 "meta split basic x"
py_assert "meta split basic mode" 'import os,stat,sys; assert "%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == sys.argv[2]' "$MS/basic-split-out/file.txt" "640"
py_assert "meta split basic dir mode" 'import os,stat,sys; assert "%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == sys.argv[2]' "$MS/basic-split-out/empty" "750"
py_assert "meta split basic mtime" 'import os,sys; assert os.stat(sys.argv[1]).st_mtime_ns == int(sys.argv[2])' "$MS/basic-split-out/file.txt" "$MS_MTIME_NS"
in_dir "$MS" x -q --no-metadata -o basic-split-nometa basic-split.llyc.001
expect_rc 0 "meta split basic x --no-metadata"
expect_file_content "$MS/basic-split-nometa/file.txt" "split metadata file" "meta split no-metadata content"
py_assert "meta split no-metadata suppresses mode" 'import os,stat,sys; s=os.stat(sys.argv[1]); assert "%o" % stat.S_IMODE(s.st_mode) != sys.argv[2]' "$MS/basic-split-nometa/file.txt" "640"

in_dir "$MS" a -q --metadata=full --split=1K -o full-split.llyc tree
expect_rc 0 "meta split full a"
expect_exists "$MS/full-split.llyc.001" "meta split full part 001"
run list --json "$MS/full-split.llyc.001"
expect_rc 0 "meta split full list json"
json_check "$OUT" "meta split full list json valid"
expect_stdout_has '"container_version":3' "meta split full version"
expect_stdout_has '"metadata_policy":"full"' "meta split full policy"
expect_stdout_has '"kind":"symlink"' "meta split full symlink entry"
expect_stdout_has '"kind":"hardlink"' "meta split full hardlink entry"
expect_stdout_has '"hardlink_group":1' "meta split full hardlink group"
in_dir "$MS" x -q -o full-split-out full-split.llyc.001
expect_rc 0 "meta split full x"
if [ -L "$MS/full-split-out/link.txt" ] && [ "$(readlink "$MS/full-split-out/link.txt")" = "file.txt" ]; then ok; else fail "meta split full symlink"; fi
py_assert "meta split full hardlink" 'import os,sys; a=os.stat(sys.argv[1]); b=os.stat(sys.argv[2]); assert a.st_ino == b.st_ino' "$MS/full-split-out/file.txt" "$MS/full-split-out/hard.txt"
in_dir "$MS" x -q --no-metadata -o full-split-nometa full-split.llyc.001
expect_rc 0 "meta split full x --no-metadata"
if [ -L "$MS/full-split-nometa/link.txt" ]; then ok; else fail "meta split full no-metadata symlink"; fi

# metadata validation with split/filter/include/dry-run
in_dir "$MS" a --metadata=bogus --split=1K -o bad.llyc tree
expect_rc 2 "meta split bad mode rejected"
expect_absent "$MS/bad.llyc.001" "meta split bad mode no start"
in_dir "$MS" a --metadata=basic --include='file.txt' -q --split=1K -o inc-split.llyc tree
expect_rc 0 "meta split include a"
run list "$MS/inc-split.llyc.001"
expect_rc 0 "meta split include list"
expect_stdout_has "file.txt" "meta split include file"
expect_stdout_lacks "sub/s.txt" "meta split include excludes sub"
in_dir "$MS" a -n --metadata=full --split=1K --json -o dry-split.llyc tree
expect_rc 0 "meta split dry-run json"
json_check "$OUT" "meta split dry-run json valid"
expect_stdout_has '"metadata_policy":"full"' "meta split dry-run policy"
expect_stdout_has '"split_parts":' "meta split dry-run split parts"

# v3 container extraction/test/info/list from stdin spool
"$BIN" x -q -o "$MS/stdin-out" - < "$META/basic.llyc" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "meta stdin x"
expect_file_content "$MS/stdin-out/file.txt" "file body" "meta stdin content"
py_assert "meta stdin x restores mode" 'import os,stat,sys; assert "%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == "640"' "$MS/stdin-out/file.txt"
"$BIN" info - < "$META/basic.llyc" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "meta stdin info"
expect_stdout_has "metadata: basic" "meta stdin info metadata"
"$BIN" a --metadata=basic - -o "$MS/stdin-bad.lly" < "$MS/tree/file.txt" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 2 "meta stdin creation rejected"
expect_stderr_has "--metadata" "meta stdin creation message"
expect_absent "$MS/stdin-bad.lly" "meta stdin creation no output"

in_dir "$MS" a -q --metadata=full --osrep --split=1K -o osrep-meta.llyc tree
expect_rc 0 "meta split osrep full a"
expect_exists "$MS/osrep-meta.llyc.001" "meta split osrep part 001"
run list --json "$MS/osrep-meta.llyc.001"
expect_rc 0 "meta split osrep list json"
json_check "$OUT" "meta split osrep list json valid"
expect_stdout_has '"filter":"osrep"' "meta split osrep filter"
expect_stdout_has '"metadata_policy":"full"' "meta split osrep metadata"
expect_stdout_has '"kind":"hardlink"' "meta split osrep hardlink"
in_dir "$MS" x -q -o osrep-meta-out osrep-meta.llyc.001
expect_rc 0 "meta split osrep x"
if [ -L "$MS/osrep-meta-out/link.txt" ] && [ -f "$MS/osrep-meta-out/big.bin" ]; then ok; else fail "meta split osrep links/content"; fi
if cmp -s "$MS/tree/big.bin" "$MS/osrep-meta-out/big.bin"; then ok; else fail "meta split osrep big content differs"; fi

CORRUPT="$MS/corrupt"
mkdir "$CORRUPT"
for f in "$MS"/full-split.llyc.[0-9]*; do cp "$f" "$CORRUPT/"; done
LASTPART=$(find "$CORRUPT" -maxdepth 1 -name 'full-split.llyc.[0-9]*' -type f -printf '%f\n' | sort | tail -n 1)
truncate -s -8 "$CORRUPT/$LASTPART"
run t "$CORRUPT/full-split.llyc.001"
expect_rc 1 "meta split corrupt v3 t rejected"
run x -o "$CORRUPT/out" "$CORRUPT/full-split.llyc.001"
expect_rc 1 "meta split corrupt v3 x rejected"
expect_absent "$CORRUPT/out" "meta split corrupt v3 no output"

if [ -x "$DECBIN" ]; then
  "$DECBIN" x -q -o "$MS/dec-split-out" "$MS/full-split.llyc.001" >"$OUT" 2>"$ERR"
  RC=$?
  expect_rc 0 "meta split decoder-only x"
  if [ -L "$MS/dec-split-out/link.txt" ]; then ok; else fail "meta split decoder-only symlink"; fi
  py_assert "meta split decoder-only hardlink/mode" 'import os,stat,sys; a=os.stat(sys.argv[1]); b=os.stat(sys.argv[2]); assert a.st_ino == b.st_ino and "%o" % stat.S_IMODE(a.st_mode) == "640"' "$MS/dec-split-out/file.txt" "$MS/dec-split-out/hard.txt"
  "$DECBIN" x -q --no-metadata -o "$MS/dec-split-nometa" "$MS/full-split.llyc.001" >"$OUT" 2>"$ERR"
  RC=$?
  expect_rc 0 "meta split decoder-only x --no-metadata"
  expect_file_content "$MS/dec-split-nometa/file.txt" "split metadata file" "meta split decoder-only no-metadata content"
fi
expect_no_temps "$MS" "meta split cleanup"

# --- default output limit (free space of the destination) -------------------
LM="$WORK/limit"
mkdir -p "$LM/two" "$LM/links" "$LM/fs"
head -c 700000 /dev/zero >"$LM/two/a"
head -c 700000 /dev/zero >"$LM/two/b"
head -c 600000 /dev/zero >"$LM/links/a"
for n in 1 2 3; do ln "$LM/links/a" "$LM/links/h$n"; done
run a -1 -q -o "$LM/two.llyc" "$LM/two"; expect_rc 0 "limit: add two"
run a -1 -q --metadata=full -o "$LM/links.llyc" "$LM/links"; expect_rc 0 "limit: add links"
run x -n -o /proc/loly-none "$LM/two.llyc"
[ "$(uname -s)" != Linux ] || expect_rc 0 "limit: small container, unknown free space"
if unshare -Urm mount -t tmpfs -o size=1m tmpfs "$LM/fs" 2>/dev/null; then
  cat >"$LM/fs.sh" <<'EOS'
BIN="$1"; L="$2"; F="$L/fs"
mount -t tmpfs -o size=1m tmpfs "$F" || exit 1
bad() { echo "FAIL: full fs: $1" >&2; cat "$L/err" >&2; exit 1; }
# each entry fits, the declared total does not: nothing is written
"$BIN" x -o "$F/out" "$L/two.llyc" >/dev/null 2>"$L/err" && bad "total accepted"
grep -q 'not enough free space: container declares 1400000 B' "$L/err" || bad "message"
[ -z "$(ls -A "$F")" ] || bad "leftovers"
"$BIN" x -n -D "$F" "$L/two.llyc" >/dev/null 2>"$L/err" && bad "dry run accepted"
"$BIN" x --max-output=0 -o "$F/out" "$L/two.llyc" >/dev/null 2>"$L/err" && bad "ENOSPC"
grep -q 'write failed' "$L/err" || bad "ENOSPC message"
[ -z "$(ls -A "$F")" ] || bad "leftovers after ENOSPC"
"$BIN" t "$L/two.llyc" >/dev/null 2>"$L/err" || bad "t"
# hardlink paths take no space
"$BIN" x -o "$F/links" "$L/links.llyc" >/dev/null 2>"$L/err" || bad "hardlinks"
cmp -s "$F/links/h3" "$L/links/a" || bad "hardlink content"
EOS
  if unshare -Urm bash "$LM/fs.sh" "$BIN" "$LM"; then ok; else fail "full filesystem cases"; fi
else
  echo "container_smoke: note: no user namespaces, full-filesystem cases skipped" >&2
fi
rm -rf "$LM"

# --- symlinks judged against the whole tree -------------------------------
SL="$WORK/links"
mkdir -p "$SL/base/e" "$SL/legit/sub/deeper" "$SL/trap/d"
in_dir "$SL" a -q --metadata=full -o base.llyc base
expect_rc 0 "links base a"
craft() {
  local out="$1"; shift
  python3 -I "$SCRIPT_DIR/manifest_craft.py" "$SL/base.llyc" "$SL/$out" "$@" || fail "craft $out"
}
# escapes that only show when other links are followed
craft dot.llyc l:a:. l:b:a/..
craft dotrev.llyc l:b:z/.. l:z:.
craft chain.llyc l:s1:s2/.. l:s2:s3 l:s3:.
craft deep.llyc d:p d:p/q l:p/q/up:../.. l:p/out:q/up/..
craft fold.llyc l:a:. l:b:A/..
for c in dot dotrev chain deep fold; do
  run x -o "$SL/$c-out" "$SL/$c.llyc"
  expect_rc 1 "x $c escape refused"
  expect_stderr_has "escapes container root (or nests too deep) through another symlink" "x $c escape message"
  expect_absent "$SL/$c-out" "x $c no output"
  run t "$SL/$c.llyc"
  expect_rc 1 "t $c escape refused"
done
# a ".." behind something that is no directory could be redirected later
craft unbacked.llyc l:b:a/.. l:ok:b
run x -o "$SL/unbacked-out" "$SL/unbacked.llyc"
expect_rc 0 "x unbacked"
expect_stderr_has 'skipping symlink "b"' "x unbacked warning"
expect_absent "$SL/unbacked-out/b" "x unbacked not created"

# a loop must not hide a ".." from the check
craft loopdd.llyc l:a:gone/../b l:b:a/.. l:s:s
run x -o "$SL/loopdd-out" "$SL/loopdd.llyc"
expect_rc 0 "x loop with .."
expect_absent "$SL/loopdd-out/a" "x loop with .. a"
expect_absent "$SL/loopdd-out/b" "x loop with .. b"
if [ -L "$SL/loopdd-out/s" ]; then ok; else fail "x self loop kept"; fi

# legitimate relative links, through other links, dangling and looping
printf 'data\n' > "$SL/legit/file"
ln -s ../file "$SL/legit/sub/up"
ln -s ../../file "$SL/legit/sub/deeper/up2"
ln -s . "$SL/legit/here"
ln -s sub/deeper "$SL/legit/dirlink"
ln -s dirlink/../up "$SL/legit/via"
ln -s dirlink/../deeper/up2 "$SL/legit/via2"
ln -s sub/deeper/../../file "$SL/legit/dots"
ln -s chain2 "$SL/legit/chain1"
ln -s here/file "$SL/legit/chain2"
ln -s nothing/yet "$SL/legit/dangling"
ln -s loop2 "$SL/legit/loop1"
ln -s loop1 "$SL/legit/loop2"
in_dir "$SL" a --metadata=full -o legit.llyc legit
expect_rc 0 "links legit a"
expect_stdout_has "0 warning(s)" "links legit a no warnings"
in_dir "$SL" x -o legit-out legit.llyc
expect_rc 0 "links legit x"
expect_stdout_has "0 warning(s)" "links legit x no warnings"
for l in sub/up sub/deeper/up2 here dirlink via via2 dots chain1 chain2 dangling loop1 loop2; do
  if [ "$(readlink "$SL/legit-out/$l")" = "$(readlink "$SL/legit/$l")" ]; then ok; else fail "links legit $l"; fi
done
for l in via via2 dots chain1; do
  expect_file_content "$SL/legit-out/$l" "data" "links legit $l resolves"
done
# a selection that leaves out a directory a link backs out of
printf 'x\n' > "$SL/trap/file"
ln -s d/../file "$SL/trap/w"
in_dir "$SL" a -q --metadata=full -o sel.llyc trap
run x --exclude=d -o "$SL/sel-out" "$SL/sel.llyc"
expect_rc 0 "links selection x"
expect_stderr_has 'skipping symlink "w"' "links selection warning"
expect_absent "$SL/sel-out/w" "links selection not created"

# creation leaves out what extraction would refuse
ln -s . "$SL/trap/a"
ln -s a/.. "$SL/trap/b"
ln -s b "$SL/trap/c"
ln -s gone/.. "$SL/trap/g"
in_dir "$SL" a --metadata=full -o trap.llyc trap
expect_rc 0 "links trap a"
for l in b c g; do
  expect_stderr_has "skipping symlink \"$l\"" "links trap a warns $l"
done
in_dir "$SL" x -o trap-out trap.llyc
expect_rc 0 "links trap x"
expect_absent "$SL/trap-out/b" "links trap b not stored"
expect_file_content "$SL/trap-out/w" "x" "links trap good link kept"

# merging: a link of the archive must not lead into one already on disk
mkdir -p "$SL/merge/d" "$SL/merge-dest/d" "$SL/outside"
printf 'precious\n' > "$SL/outside/x"
ln -s d "$SL/merge/j"
ln -s j/out/x "$SL/merge/s"
ln -s "$SL/outside" "$SL/merge-dest/d/out"
in_dir "$SL" a -q --metadata=full -o merge.llyc merge
expect_rc 0 "links merge a"
in_dir "$SL" x -f -o merge-dest merge.llyc
expect_rc 1 "links merge through manifest link refused"
expect_stderr_has "destination symlink target contains a symlink" "links merge message"
expect_absent "$SL/merge-dest/s" "links merge nothing published"
expect_no_temps "$SL" "links merge"

# a link that is left out still gets its parent directories: another link was
# judged with them there
mkdir -p "$SL/later"
ln -s . "$SL/later/m"
in_dir "$SL" a -q --metadata=full -o later.llyc later
expect_rc 0 "links later a"
craft parent.llyc l:b:m/.. l:m/s:zz/..
craft deepparent.llyc 'l:b:m/m/m/m/../../../..' l:m/m/m/m/s:zz/..
for c in parent deepparent; do
  run x -o "$SL/$c-out" "$SL/$c.llyc"
  expect_rc 0 "x $c"
  run x -f -o "$SL/$c-merge" "$SL/base.llyc"
  run x -f -o "$SL/$c-merge" "$SL/$c.llyc"
  expect_rc 0 "x $c merged"
  for o in out merge; do
    if [ -d "$SL/$c-$o/m" ]; then ok; else fail "links $c $o parent missing"; fi
    run x -q -f -o "$SL/$c-$o" "$SL/later.llyc"
    expect_rc 1 "links $c $o later x refused"
    expect_stderr_has "cannot replace directory with file" "links $c $o later message"
    if [ "$(realpath -m "$SL/$c-$o/b")" = "$(realpath "$SL/$c-$o")" ]; then ok; else fail "links $c $o later escape"; fi
  done
done

# a link that cannot be created takes those backing out of it with it
D="$(printf 'd%.0s' $(seq 200))"
long="$(printf "$D/../%.0s" $(seq 20))eeeeeeeeeeeeeeee"
craft nocreate.llyc "d:$D" d:eeeeeeeeeeeeeeee l:b:a/.. "l:a:$long"
run x -o "$SL/nocreate-out" "$SL/nocreate.llyc"
expect_rc 0 "x link that cannot be created"
expect_stderr_has 'skipping symlink "a": cannot create symlink' "x nocreate a warning"
expect_stderr_has 'skipping symlink "b"' "x nocreate b warning"
if [ -L "$SL/nocreate-out/b" ]; then fail "x nocreate b kept"; else ok; fi
chmod -R u+rwx "$SL/nocreate-out"

# merging: a failed move leaves no link going through a missing one
if [ "$(id -u)" -ne 0 ]; then
  craft move.llyc d:d l:b:d/a/.. l:d/a:.
  mkdir -p "$SL/move-dest/d"
  chmod 500 "$SL/move-dest/d"
  run x -f --no-metadata -o "$SL/move-dest" "$SL/move.llyc"
  expect_rc 1 "x merge failed link move"
  if [ -L "$SL/move-dest/b" ]; then fail "x merge left link b"; else ok; fi
  chmod 700 "$SL/move-dest/d"
fi

# a length with the top bit set is a malformed container, not a crash
craft xattr.llyc x:e
run info "$SL/xattr.llyc"
expect_rc 1 "info huge xattr length"
expect_stderr_has "invalid extended attribute value length" "info huge xattr length message"

# path validation stays fast with many entries (was quadratic)
craft many.llyc many:300000
timeout -s KILL 20 "$BIN" info "$SL/many.llyc" >"$OUT" 2>"$ERR"; RC=$?
expect_rc 0 "info 300000 entries in time"

# --- final report ---------------------------------------------------------
if [ "$FAILS" -ne 0 ]; then

  echo "container_smoke: $FAILS of $CHECKS checks failed" >&2
  exit 1
fi
echo "container_smoke: $CHECKS checks passed"
exit 0
