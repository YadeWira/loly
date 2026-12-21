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
trap 'rm -rf "$WORK"' EXIT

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
expect_stdout_has "tree.llyc -> tree: OK" "x default dest"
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

# existing regular file destination with -f is replaced by the directory
printf 'plain file\n' > "$WORK/file-dest"
run x -o "$WORK/file-dest" "$RUN/tree.llyc"
expect_rc 1 "x file dest no force"
expect_stderr_has "output already exists" "x file dest message"
expect_file_content "$WORK/file-dest" "plain file" "x file dest untouched"
run x -f -o "$WORK/file-dest" "$RUN/tree.llyc"
expect_rc 0 "x file dest force"
expect_file_content "$WORK/file-dest/hello.txt" "hello" "x file dest replaced with dir"
expect_no_temps "$WORK" "x file dest force"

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

# --- final report ---------------------------------------------------------
if [ "$FAILS" -ne 0 ]; then

  echo "container_smoke: $FAILS of $CHECKS checks failed" >&2
  exit 1
fi
echo "container_smoke: $CHECKS checks passed"
exit 0
