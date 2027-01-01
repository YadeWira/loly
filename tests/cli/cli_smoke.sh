#!/bin/bash
# CLI smoke tests for loly (raw/store encoder + decoder).
# Usage: tests/cli/cli_smoke.sh [path-to-loly]
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BIN="${1:-$ROOT/build/loly}"

if [ ! -x "$BIN" ]; then
  echo "cli_smoke: $BIN not built; run make first" >&2
  exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/loly-cli-smoke.XXXXXX")" || exit 1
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

expect_rc() {
  local want="$1" label="$2"
  if [ "$RC" -eq "$want" ]; then ok; else fail "$label: exit $RC, wanted $want"; fi
}

expect_stdout_has() {
  local needle="$1" label="$2"
  if grep -Fq -- "$needle" "$OUT"; then ok; else fail "$label: stdout lacks \"$needle\""; fi
}

expect_stderr_has() {
  local needle="$1" label="$2"
  if grep -Fq -- "$needle" "$ERR"; then ok; else fail "$label: stderr lacks \"$needle\""; fi
}

expect_stdout_empty() {
  local label="$1"
  if [ ! -s "$OUT" ]; then ok; else fail "$label: stdout should be empty"; fi
}

expect_stderr_empty() {
  local label="$1"
  if [ ! -s "$ERR" ]; then ok; else fail "$label: stderr should be empty"; fi
}

expect_stderr_lacks() {
  local needle="$1" label="$2"
  if grep -Fq -- "$needle" "$ERR"; then
    fail "$label: stderr has \"$needle\""
  else ok; fi
}

expect_stdout_lacks() {
  local needle="$1" label="$2"
  if grep -Fq -- "$needle" "$OUT"; then
    fail "$label: stdout has \"$needle\""
  else ok; fi
}

expect_stderr_no_cr_ansi() {
  local label="$1"
  if LC_ALL=C grep -q $'\r' "$ERR" 2>/dev/null ||
     LC_ALL=C grep -q $'\033' "$ERR" 2>/dev/null; then
    fail "$label: stderr contains CR or ANSI escape"
  else ok; fi
}

expect_stdout_line() {
  local want="$1" label="$2"
  if [ "$(printf '%s\n' "$(cat "$OUT")" | head -n 1)" = "$want" ]; then
    ok
  else
    fail "$label: first stdout line is not \"$want\""
  fi
}

expect_exists() {
  local path="$1" label="$2"
  if [ -e "$path" ] || [ -L "$path" ]; then ok; else fail "$label: missing $path"; fi
}

expect_absent() {
  local path="$1" label="$2"
  if [ ! -e "$path" ] && [ ! -L "$path" ]; then ok; else fail "$label: should not exist: $path"; fi
}

expect_no_temps() {
  local dir="$1" label="$2"
  local found
  found="$(find "$dir" -maxdepth 1 -name '.loly-tmp-*' -print 2>/dev/null | head -n 1)"
  if [ -z "$found" ]; then ok; else fail "$label: left temporary $found"; fi
}

json_check() {
  # json_check file-with-lines label: every non-empty line must parse as JSON
  local file="$1" label="$2"
  if command -v python3 >/dev/null 2>&1; then
    if python3 -c 'import json,sys
p=sys.argv[1]
n=0
for line in open(p, encoding="utf-8"):
    line=line.strip()
    if line:
        json.loads(line); n+=1
sys.exit(0 if n else 1)' "$file"; then ok; else fail "$label: invalid JSON output"; fi
  else
    # fallback: at least looks like object lines
    if grep -q '^{.*}$' "$file"; then ok; else fail "$label: no JSON-looking line"; fi
  fi
}

json_field() {
  # json_field file line_index field -> prints value as string (or json literal)
  local file="$1" idx="$2" field="$3"
  python3 -c 'import json,sys
lines=[l for l in open(sys.argv[1], encoding="utf-8").read().splitlines() if l.strip()]
o=json.loads(lines[int(sys.argv[2])])
v=o.get(sys.argv[3])
print("" if v is None else v)' "$file" "$idx" "$field" 2>/dev/null
}

# Prepare fixtures
printf 'hello smoke\n' > "$WORK/in.txt"
printf 'existing input\n' > "$WORK/existing.txt"
printf 'existing output\n' > "$WORK/existing.txt.lly"
printf 'other content\n' > "$WORK/thing.lolz"
printf 'not a stream\n' > "$WORK/thing.bin"
mkdir "$WORK/dir" "$WORK/out"

# --- help / version -------------------------------------------------------
run --help
expect_rc 0 "--help"
expect_stdout_has "usage: loly a" "--help"
expect_stdout_has "--max-output=SIZE" "--help"
expect_stdout_has "--level=N" "--help"
expect_stdout_has "--progress=MODE" "--help"
expect_stdout_has "--no-progress" "--help"
expect_stdout_has "--include=GLOB" "--help"
expect_stdout_has "--exclude=GLOB" "--help"

run -h
expect_rc 0 "-h"
expect_stdout_has "usage: loly a" "-h"

run --version
expect_rc 0 "--version"
expect_stdout_has "loly 0.10.2" "--version"
expect_stdout_has "lolz v22c4b" "--version"

run -V
expect_rc 0 "-V"
expect_stdout_has "loly 0.10.2" "-V"

# --- no args / usage errors ----------------------------------------------
run
expect_rc 2 "no args"
expect_stdout_has "usage: loly a" "no args"

run --bogus
expect_rc 2 "unknown option"
expect_stderr_has "ERROR:" "unknown option"
expect_stderr_has "--bogus" "unknown option"
expect_stderr_lacks "did you mean" "unknown option without a close one"
run a --levle=3 x
expect_rc 2 "mistyped option"
expect_stderr_has 'unknown option "--levle=3" (did you mean --level?)' "mistyped option hint"
run a -force x
expect_rc 2 "single-dash long option"
expect_stderr_has "did you mean --force?" "single-dash hint"
run lsit x
expect_rc 2 "mistyped command"
expect_stderr_has "did you mean list?" "mistyped command hint"

run frobnicate
expect_rc 2 "unknown command"
expect_stderr_has "ERROR:" "unknown command"

run a --bogus "$WORK/in.txt"
expect_rc 2 "unknown option after command"

run a -th4 "$WORK/in.txt"
expect_rc 2 "glued -th"
expect_stderr_has "-th N" "glued -th"

run a -oFILE "$WORK/in.txt"
expect_rc 2 "glued -o"
expect_stderr_has "-o PATH" "glued -o"

run a -n --threads=0 "$WORK/in.txt"
expect_rc 0 "threads 0 auto"

# Default threads: auto at levels 1-3, one stream at 4-5; 1 = serial, and the
# parallel passes of the other settings give the same bytes.
i=0
: > "$WORK/thr.bin"
while [ $i -lt 1200 ]; do
  echo "line $i of the thread default test $((i * 7919 % 10007))" >> "$WORK/thr.bin"
  i=$((i + 1))
done
while [ "$(wc -c < "$WORK/thr.bin")" -lt 5242880 ]; do
  cat "$WORK/thr.bin" "$WORK/thr.bin" > "$WORK/thr.tmp" && mv "$WORK/thr.tmp" "$WORK/thr.bin"
done
head -c 300000 "$WORK/thr.bin" > "$WORK/thr-small.bin"
same_as() { # <label> <file> <level> <threads the default must equal>
  run a -q --level=$3 -f -o "$WORK/thr.def.lly" "$2"
  expect_rc 0 "$1: default"
  run a -q --level=$3 --threads=$4 -f -o "$WORK/thr.opt.lly" "$2"
  expect_rc 0 "$1: --threads=$4"
  if cmp -s "$WORK/thr.def.lly" "$WORK/thr.opt.lly"; then ok; else fail "$1: default differs from --threads=$4"; fi
}
same_as "level 1 default is auto" "$WORK/thr.bin" 1 0
same_as "level 3 default is auto" "$WORK/thr.bin" 3 0
same_as "level 4 default is one stream" "$WORK/thr-small.bin" 4 1
same_as "level 3 parallel passes" "$WORK/thr-small.bin" 3 1
same_as "level 5 parallel passes" "$WORK/thr-small.bin" 5 1
run a --level=3 --progress=always -f -o "$WORK/thr.def.lly" "$WORK/thr-small.bin"
expect_rc 0 "parallel passes progress"
expect_stderr_has "Compressing thr-small.bin 100%" "parallel passes reach 100%"
# Automatic count: at least 8 MiB of input per stream; explicit counts split any
# size.  (On a single CPU everything is one stream.)
while [ "$(wc -c < "$WORK/thr.bin")" -lt 16777216 ]; do
  cat "$WORK/thr.bin" "$WORK/thr.bin" > "$WORK/thr.tmp" && mv "$WORK/thr.tmp" "$WORK/thr.bin"
done
two=2
[ "$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)" -ge 2 ] || two=1
stream_count() { # <label> <bytes> <expected> [options...]
  label=$1 bytes=$2 want=$3
  shift 3
  head -c "$bytes" "$WORK/thr.bin" > "$WORK/thr.cut"
  run a -q --level=1 --no-verify -f -o "$WORK/thr.opt.lly" "$@" "$WORK/thr.cut"
  expect_rc 0 "$label: encode"
  run info --json "$WORK/thr.opt.lly"
  expect_stdout_has "\"threads\":$want," "$label"
}
stream_count "auto: under 16 MiB is one stream" 16777215 1
stream_count "auto: 16 MiB is two streams" 16777216 $two
stream_count "--threads=0: under 16 MiB is one stream" 16777215 1 --threads=0
stream_count "--threads=4 ignores the 8 MiB share" 1048576 4 --threads=4
rm -f "$WORK/thr.bin" "$WORK/thr-small.bin" "$WORK/thr.cut" "$WORK/thr.def.lly" "$WORK/thr.opt.lly"

run a --threads=257 "$WORK/in.txt"
expect_rc 2 "threads 257"

run a --dict=8M "$WORK/in.txt"
expect_rc 2 "dict below minimum"

run a --block-size=1G "$WORK/in.txt"
expect_rc 2 "block-size above maximum"

# --rolz: an encoder option of a; the stream sets rt=1 and roundtrips
run a --rolz -q -f -o "$WORK/rolz.lly" "$WORK/in.txt"
expect_rc 0 "--rolz encode"
run x -q -f -o "$WORK/rolz.out" "$WORK/rolz.lly"
expect_rc 0 "--rolz decode"
if cmp -s "$WORK/in.txt" "$WORK/rolz.out"; then ok; else fail "--rolz roundtrip"; fi
run x --rolz "$WORK/rolz.lly"
expect_rc 2 "--rolz with x"
expect_stderr_has "encoder parameter options are for a" "--rolz with x message"
run a --rolz=1 "$WORK/in.txt"
expect_rc 2 "--rolz takes no value"

run a --lmode=2 "$WORK/in.txt"
expect_rc 2 "lmode out of range"

run a --ldmf=maybe "$WORK/in.txt"
expect_rc 2 "ldmf invalid"

run a --os=13 "$WORK/in.txt"
expect_rc 2 "os above default oh"

run a --os=13 --oh=12 "$WORK/in.txt"
expect_rc 2 "os above explicit oh"

run a --oh=7 "$WORK/in.txt"
expect_rc 2 "oh below minimum"

run a --parser-paths=257 "$WORK/in.txt"
expect_rc 2 "parser-paths out of range"

run x --dict=64M "$WORK/in.txt"
expect_rc 2 "encoder option on x"

run t --no-verify "$WORK/in.txt"
expect_rc 2 "--no-verify on t"

run t --force "$WORK/in.txt"
expect_rc 2 "-f on t"

run info -n "$WORK/in.txt"
expect_rc 2 "-n on info"

run a --max-output=1M "$WORK/in.txt"
expect_rc 2 "--max-output on a"

run x --max-output=bogus "$WORK/in.txt"
expect_rc 2 "bad --max-output size"

run a -r 2 "$WORK/in.txt"
expect_rc 2 "-r on a"

run bench --stats "$WORK/in.txt"
expect_rc 2 "--stats on bench"

run selftest --json
expect_rc 2 "--json on selftest"

run a -o "$WORK/notadir" "$WORK/in.txt" "$WORK/thing.bin"
expect_rc 2 "-o file with several inputs"

# --- selftest -------------------------------------------------------------
run selftest
expect_rc 0 "selftest"
expect_stdout_has "checks passed" "selftest"
expect_stdout_has "0 failed" "selftest"

# --- missing/invalid files -----------------------------------------------
run x "$WORK/missing.lolz"
expect_rc 1 "missing file"
expect_stderr_has "ERROR:" "missing file"
expect_stderr_has "missing.lolz" "missing file"
expect_stderr_has "file not found" "missing file"
expect_stdout_line "1 file(s)  0 ok  1 error(s)  0 warning(s)" "missing file summary"

run x "$WORK/dir"
expect_rc 1 "directory input on x"
expect_stderr_has "is a directory" "directory input on x"

run t "$WORK/missing.lolz"
expect_rc 1 "missing file t"
expect_stderr_has "ERROR:" "missing file t"

# --- encoder (raw/store mode): produces valid streams ---------------------
run a -n "$WORK/in.txt"
expect_rc 0 "a dry-run"
expect_stdout_has "OK (dry run)" "a dry-run"
expect_stdout_has "1 file(s)  1 ok  0 error(s)  0 warning(s)" "a dry-run summary"
expect_absent "$WORK/in.txt.lly" "a dry-run"
expect_no_temps "$WORK" "a dry-run"

run a "$WORK/in.txt"
expect_rc 0 "a encode"
expect_stdout_has "1 file(s)  1 ok  0 error(s)  0 warning(s)" "a encode summary"
expect_exists "$WORK/in.txt.lly" "a encode"
expect_no_temps "$WORK" "a encode"

run a -q -f "$WORK/in.txt"
expect_rc 0 "a quiet"
expect_stdout_empty "a quiet"
expect_no_temps "$WORK" "a quiet"

run x "$WORK/thing.lolz"
expect_rc 1 "x invalid stream strip"
expect_stderr_has "ERROR:" "x invalid stream"
expect_absent "$WORK/thing" "x invalid stream strip"
expect_no_temps "$WORK" "x invalid stream"

run x -n --json "$WORK/thing.lolz"
expect_rc 1 "x dry-run json"
json_check "$OUT" "x dry-run json"
expect_stdout_has '"output":"'"$WORK/thing"'"' "x dry-run json output name"
expect_stdout_has '"summary":' "x dry-run json summary"
expect_absent "$WORK/thing" "x dry-run json"
expect_no_temps "$WORK" "x dry-run json"

printf 'other content\n' > "$WORK/other.loly"
run x -n --json "$WORK/other.loly"
expect_rc 1 "x .loly dry-run json"
expect_stdout_has '"output":"'"$WORK/other"'"' "x .loly output name"
expect_absent "$WORK/other" "x .loly dry-run json"
expect_no_temps "$WORK" "x .loly dry-run json"

run x --json "$WORK/thing.bin"
expect_rc 1 "x non-lolz name"
expect_stdout_has '"output":"'"$WORK/thing.bin.out"'"' "x non-lolz .out name"
expect_absent "$WORK/thing.bin.out" "x non-lolz .out name"

run a --json -f "$WORK/in.txt"
expect_rc 0 "a json"
json_check "$OUT" "a json"
expect_stdout_has '"file":"'"$WORK/in.txt"'"' "a json file field"
expect_stdout_has '"ok":true' "a json ok field"
expect_stdout_has '"output":"'"$WORK/in.txt.lly"'"' "a json output name"
expect_stdout_has '"out_bytes":' "a json out_bytes field"
expect_stdout_has '"exit_code":0' "a json summary"

run a --stats --json -f "$WORK/in.txt"
expect_rc 0 "a stats json"
json_check "$OUT" "a stats json"
expect_stdout_has '"stats":{"codec_ms":' "a stats json stats object"

run t "$WORK/in.txt"
expect_rc 1 "t invalid stream"
expect_stderr_has "ERROR:" "t invalid stream"
expect_stdout_line "1 file(s)  0 ok  1 error(s)  0 warning(s)" "t invalid stream summary"

run info "$WORK/in.txt"
expect_rc 1 "info invalid stream"
expect_stderr_has "ERROR:" "info invalid stream"

run list "$WORK/in.txt"
expect_rc 1 "list invalid stream"
expect_stderr_has "ERROR:" "list invalid stream"

run bench -r 1 "$WORK/in.txt"
expect_rc 0 "bench encode/decode"
expect_stdout_has "encode best" "bench output"
expect_no_temps "$WORK" "bench"

# Existing output without -f is refused before any codec call.
run a "$WORK/existing.txt"
expect_rc 1 "a existing output"
expect_stderr_has "output already exists" "a existing output"
if grep -Fq "existing output" "$WORK/existing.txt.lly"; then ok; else fail "existing output changed"; fi

run a -f "$WORK/existing.txt"
expect_rc 0 "a force existing output"
if grep -Fq "existing output" "$WORK/existing.txt.lly"; then fail "force did not replace output"; else ok; fi

# Output equal to input is refused even with -f / dry-run.
run a -f -o "$WORK/in.txt" "$WORK/in.txt"
expect_rc 1 "output overwrites input"
expect_stderr_has "overwrite input" "output overwrites input"

# Output directory mode and -o file mode resolve names.
run a --json --output-dir "$WORK/out" "$WORK/in.txt"
expect_rc 0 "output-dir json"
expect_stdout_has '"output":"'"$WORK/out/in.txt.lly"'"' "output-dir resolution"
expect_exists "$WORK/out/in.txt.lly" "output-dir write"
expect_no_temps "$WORK/out" "output-dir write"

run a --json -o "$WORK/custom.bin" "$WORK/in.txt"
expect_rc 0 "-o file json"
expect_stdout_has '"output":"'"$WORK/custom.bin"'"' "-o file output path"
expect_exists "$WORK/custom.bin" "-o file write"
expect_no_temps "$WORK" "-o file write"

# -- terminates options; a dash-leading relative name is a file, not an option.
( cd "$WORK" && printf 'dash\n' > ./-dash.txt && "$BIN" a -n -q -- -dash.txt >"$OUT" 2>"$ERR" )
RC=$?
# The subshell's stdout/stderr went to the same paths.
expect_rc 0 "-- terminator"
expect_stdout_empty "-- terminator"
expect_absent "$WORK/-dash.txt.lly" "-- terminator dry run"

# --max-output=0 and 1K are accepted on x/t (then fail as a missing file).
run x --max-output=0 "$WORK/missing.lolz"
expect_rc 1 "max-output 0 accepted"
run x --max-output=1K "$WORK/missing.lolz"
expect_rc 1 "max-output 1K accepted"

# --- progress display (--progress=auto|always|never, --no-progress) -------
cp "$ROOT/tests/fixtures/inputs/text_64k.bin" "$WORK/prog.bin"
cp "$ROOT/tests/fixtures/inputs/text_16k.bin" "$WORK/prog2.bin"

# Option validation is strict.
run a --progress=bogus "$WORK/prog.bin"
expect_rc 2 "progress bad value"
expect_stderr_has "--progress" "progress bad value"
expect_stderr_has "auto, always or never" "progress bad value"
run a --progress= "$WORK/prog.bin"
expect_rc 2 "progress empty value"
run a --no-progress=1 "$WORK/prog.bin"
expect_rc 2 "no-progress with value"
run info --progress=always "$WORK/prog.bin"
expect_rc 2 "progress on info"
run selftest --no-progress
expect_rc 2 "no-progress on selftest"

# Default auto is disabled when stderr is not a TTY (redirected here).
run a -f --level=1 -o "$WORK/prog.lly" "$WORK/prog.bin"
expect_rc 0 "default progress non-tty encode"
expect_stderr_empty "default progress non-tty encode"
run x -f -n "$WORK/prog.lly"
expect_rc 0 "default progress non-tty decode"
expect_stderr_empty "default progress non-tty decode"

# Always prints plain periodic progress lines on redirected stderr: no CR/ANSI.
run a --progress=always --level=1 -f -o "$WORK/prog.lly" "$WORK/prog.bin"
expect_rc 0 "progress always encode"
expect_stdout_has "$WORK/prog.bin -> $WORK/prog.lly: OK" "progress encode final line"
expect_stdout_has "1 file(s)  1 ok  0 error(s)  0 warning(s)" "progress encode summary"
expect_stdout_lacks "progress" "progress encode stdout clean"
expect_stderr_has "loly: progress [1/1] Compressing prog.bin 0%" "progress always lines"
expect_stderr_has "loly: progress [1/1] Compressing prog.bin 100%" "progress compress done"
expect_stderr_has "loly: progress [1/1] Verifying prog.bin 100%" "progress verify phase"
expect_stderr_lacks "ETA" "progress no ETA on a short job"
expect_stderr_lacks "left" "progress no time left on a short job"
for word in encode header input "pass "; do
  expect_stderr_lacks "$word" "progress hides internal phase $word"
done
expect_stdout_has ": OK  64.00 KiB -> " "progress encode sizes"
expect_stderr_no_cr_ansi "progress always redirected plain"

run x --progress=always --no-sync -f -o "$WORK/prog.dec.bin" "$WORK/prog.lly"
expect_rc 0 "progress always decode"
expect_stdout_has "$WORK/prog.lly -> $WORK/prog.dec.bin: OK" "progress decode final line"
expect_stdout_lacks "progress" "progress decode stdout clean"
expect_stderr_has "loly: progress [1/1] Extracting prog.lly 0%" "progress decode lines"
expect_stderr_has "loly: progress [1/1] Extracting prog.lly 100%" "progress decode done"
for word in header decode done; do
  expect_stderr_lacks "$word" "progress decode hides internal phase $word"
done
expect_stderr_no_cr_ansi "progress decode redirected plain"
if cmp -s "$WORK/prog.bin" "$WORK/prog.dec.bin"; then ok; else fail "progress decode output differs"; fi

# --no-progress and --progress=never disable progress even with redirected stderr.
run x --no-progress --no-sync -f -o "$WORK/prog.dec2.bin" "$WORK/prog.lly"
expect_rc 0 "no-progress decode"
expect_stderr_empty "no-progress decode"
run a --progress=never --level=1 -f -o "$WORK/prog2.lly" "$WORK/prog2.bin"
expect_rc 0 "progress never encode"
expect_stderr_empty "progress never encode"
run a --progress=auto -f --level=1 -o "$WORK/prog2.lly" "$WORK/prog2.bin"
expect_rc 0 "progress auto non-tty encode"
expect_stderr_empty "progress auto non-tty encode"
run a --progress always --level=1 --no-verify -f -o "$WORK/prog2.lly" "$WORK/prog2.bin"
expect_rc 0 "progress separate value"
expect_stderr_has "loly: progress" "progress separate value lines"

# info/list of a raw stream: its original size is not stored.
run info "$WORK/prog.lly"
expect_rc 0 "info unknown size"
expect_stdout_has "original_size: unknown (not stored in the stream)" "info unknown size"
expect_stdout_lacks "original_size: 0" "info unknown size not zero"
run list "$WORK/prog.lly"
expect_stdout_has "original unknown, stored " "list unknown size"
run info --json "$WORK/prog.lly"
expect_stdout_has '"original_size":0' "info json keeps original_size"

# A terminal line stays within 78 columns with a long non-ASCII name, on a
# narrow terminal too.
if command -v python3 >/dev/null 2>&1; then
  for cols in 80 200 50 30; do
    if python3 -I - "$BIN" "$WORK" "$cols" <<'PY'
import fcntl, os, pty, re, struct, subprocess, sys, termios, unicodedata
binp, work, cols = sys.argv[1], sys.argv[2], int(sys.argv[3])
name = os.path.join(work, 'donn\u00e9es-\u65e5\u672c\u8a9e' * 3 + '.bin')
with open(name, 'wb') as f:
    f.write(b'abc ' * 4096)
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, cols, 0, 0))
proc = subprocess.Popen([binp, 'a', '-f', '--level=1', '-o', work + '/wide.lly', name],
                        stdout=subprocess.DEVNULL, stderr=slave)
os.close(slave)
data = b''
while True:
    try:
        chunk = os.read(master, 65536)
    except OSError:
        break
    if not chunk:
        break
    data += chunk
assert proc.wait() == 0
limit = min(cols, 80) - 2
text = re.sub(r'\x1b\[[0-9;]*[A-Za-z]', '', data.decode('utf-8'))
parts = text.replace('\n', '\r').split('\r')
for part in parts:
    w = sum(2 if unicodedata.east_asian_width(c) in 'WF' else
            0 if unicodedata.combining(c) else 1 for c in part)
    # the blanks that erase the line may also cover an echoed ^C
    assert w <= (limit if part.strip() else cols), (w, limit, part)
assert any('%' in p for p in parts), parts
PY
    then ok; else fail "progress line width at $cols columns"; fi
  done
else
  ok; ok; ok; ok
fi

# --- terminal layout: working block and summary (stdout/stderr on a pty) ----
run a --no-color --level=1 -f -o "$WORK/ui.lly" "$WORK/prog.bin"
expect_rc 0 "no-color accepted"
expect_stdout_has "$WORK/prog.bin -> $WORK/ui.lly: OK" "piped result line unchanged"
for args in "x --no-color --no-sync -f -o $WORK/ui.out" "t --no-color"; do
  run ${args} "$WORK/ui.lly"
  expect_rc 0 "no-color on ${args%% *}"
done
if command -v python3 >/dev/null 2>&1; then
  if python3 -I "$SCRIPT_DIR/ui_pty.py" "$BIN" "$WORK"; then ok; else fail "terminal layout"; fi
else
  ok
fi

# -q suppresses progress even with --progress=always.
run a -q --progress=always --level=1 -f -o "$WORK/prog2.lly" "$WORK/prog2.bin"
expect_rc 0 "quiet suppresses progress"
expect_stdout_empty "quiet suppresses progress stdout"
expect_stderr_empty "quiet suppresses progress stderr"

# --json stdout stays pure JSON while progress goes to stderr.
run a --json --progress=always --level=1 -f -o "$WORK/prog2.lly" "$WORK/prog2.bin"
expect_rc 0 "json with progress"
json_check "$OUT" "json with progress"
expect_stdout_has '"ok":true' "json with progress ok"
expect_stdout_has '"exit_code":0' "json with progress summary"
expect_stdout_lacks "progress" "json stdout clean with progress"
expect_stderr_has "loly: progress" "json progress stderr"
expect_stderr_no_cr_ansi "json progress plain"

# t (test) also reports progress; --stats lines remain unchanged on stdout.
run t --progress=always --stats "$WORK/prog.lly"
expect_rc 0 "test progress"
expect_stdout_has "$WORK/prog.lly: OK  65536 B decoded" "test progress final line"
expect_stdout_has "  stats: codec " "test progress stats unchanged"
expect_stdout_lacks "progress" "test progress stdout clean"
expect_stderr_has "loly: progress" "test progress stderr"
expect_stderr_has "Testing prog.lly 100%" "test progress stage"
expect_stderr_no_cr_ansi "test progress plain"

# Multi-file runs report per-file index and overall progress on stderr.
mkdir "$WORK/progout"
run a --progress=always --level=1 -f --output-dir "$WORK/progout" "$WORK/prog.bin" "$WORK/prog2.bin"
expect_rc 0 "multi-file progress"
expect_stdout_has "2 file(s)  2 ok  0 error(s)  0 warning(s)" "multi-file progress summary"
expect_stderr_has "[1/2]" "multi-file first index"
expect_stderr_has "[2/2]" "multi-file second index"
expect_stderr_has "[2/2] Compressing prog2.bin" "multi-file second name"
expect_stdout_has "total: 80.00 KiB -> " "multi-file totals line"
expect_stderr_no_cr_ansi "multi-file progress plain"

# The one-line display of a terminal that cannot move the cursor (TERM=dumb;
# ASCII bar + carriage returns, no ANSI) using a pty.
if command -v python3 >/dev/null 2>&1; then
  if python3 - "$BIN" "$WORK/prog.bin" "$WORK/prog.lly" "$WORK/pty_out" "$WORK/pty_err" <<'PY'
import os, pty, select, subprocess, sys
binp, inp, outp, outpath, errpath = sys.argv[1:6]
master, slave = pty.openpty()
with open(outpath, 'wb') as outfd:
    proc = subprocess.Popen(
        [binp, 'a', '--progress=auto', '--level=1', '-f', '-o', outp, inp],
        stdout=outfd, stderr=slave, env=dict(os.environ, TERM='dumb'))
    os.close(slave)
    data = b''
    try:
        while True:
            r, _, _ = select.select([master], [], [], 5)
            if not r:
                if proc.poll() is not None:
                    break
                continue
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            data += chunk
    finally:
        os.close(master)
        rc = proc.wait()
with open(errpath, 'wb') as f:
    f.write(data)
assert rc == 0, f'exit {rc}'
assert b'\r' in data, 'no carriage return progress updates'
assert b'[' in data and b'#' in data and b'-' in data, 'no ASCII progress bar'
assert b'%' in data, 'no percentage'
assert b'\x1b' not in data, 'ANSI escape present'
assert b'Compressing prog.bin [' in data, 'no compressing bar'
assert b'Verifying prog.bin [' in data, 'no verifying bar'
assert all(len(part.split(b'\n')[0]) <= 78 for part in data.split(b'\r')), 'line wider than 78'
PY
  then ok; else fail "tty progress bar rendering"; fi
  if grep -Fq "OK" "$WORK/pty_out"; then ok; else fail "tty progress final line"; fi
else
  ok
  ok
fi

# --- clean-temps ----------------------------------------------------------
CLEAN="$WORK/clean"
mkdir "$CLEAN"
printf 'data\n' > "$CLEAN/in.txt"
printf 'old\n' > "$CLEAN/.loly-tmp-999999-0"
touch -d '2 hours ago' "$CLEAN/.loly-tmp-999999-0"
printf 'young\n' > "$CLEAN/.loly-tmp-999999-1"
printf 'target\n' > "$CLEAN/symtarget"
ln -s "$CLEAN/symtarget" "$CLEAN/.loly-tmp-999999-2"
touch -h -d '2 hours ago' "$CLEAN/.loly-tmp-999999-2"
printf 'old\n' > "$CLEAN/.loly-tmp-$$-0"
touch -d '2 hours ago' "$CLEAN/.loly-tmp-$$-0"
printf 'bad name\n' > "$CLEAN/.loly-tmp-999999"
printf 'unrelated\n' > "$CLEAN/keep.txt"

run a -n --clean-temps "$CLEAN/in.txt"
expect_rc 0 "clean-temps dry-run"
expect_stderr_has "removed 1 stale" "clean-temps reports removal"
expect_absent "$CLEAN/.loly-tmp-999999-0" "clean-temps old own dead pid"
expect_exists "$CLEAN/.loly-tmp-999999-1" "clean-temps young kept"
expect_exists "$CLEAN/.loly-tmp-999999-2" "clean-temps symlink kept"
expect_exists "$CLEAN/.loly-tmp-$$-0" "clean-temps live pid kept"
expect_exists "$CLEAN/.loly-tmp-999999" "clean-temps malformed kept"
expect_exists "$CLEAN/keep.txt" "clean-temps unrelated kept"
expect_exists "$CLEAN/symtarget" "clean-temps symlink target kept"

# --- JSON validity for info/list errors as well ---------------------------
run info --json "$WORK/missing.lolz"
expect_rc 1 "info json error"
json_check "$OUT" "info json error"
expect_stdout_has '"error":"' "info json error message"
expect_stdout_has '"file":"'"$WORK/missing.lolz"'"' "info json error file"


# --- container entry selection option validation --------------------------
SELV="$WORK/selval"
mkdir "$SELV"
printf 'x\n' > "$SELV/f.txt"
run a --include='*.txt' -o "$SELV/bad.lly" "$SELV/f.txt"
expect_rc 2 "selection on raw file is usage error"
expect_stderr_has "--include/--exclude" "selection raw file message"
expect_absent "$SELV/bad.lly" "selection raw file no output"
run a --exclude= -o "$SELV/bad2.lly" "$SELV/f.txt"
expect_rc 2 "empty exclude is usage error"
expect_stderr_has "empty glob pattern" "empty exclude message"
expect_absent "$SELV/bad2.lly" "empty exclude no output"
run t --include='*.txt' "$SELV/f.txt"
expect_rc 2 "selection on t is usage error"
expect_stderr_has "--include/--exclude are for a and x" "selection on t message"

# --- streaming stdin/stdout and pipes ------------------------------------
PIPETMP="$WORK/pipe-tmp"
mkdir "$PIPETMP"
printf 'alpha\r\n\000beta\r\ngamma 1234567890\n' > "$WORK/pipe.bin"
PIPE_BYTES=$(wc -c < "$WORK/pipe.bin" | tr -d ' ')

# raw encode: stdin -> stdout stream; binary exact; no stdout text/temps.
TMPDIR="$PIPETMP" "$BIN" a --level=1 --json -o - "$WORK/pipe.bin" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 2 "pipe json conflict a"
expect_stderr_has "--json" "pipe json conflict a"
expect_stderr_has "stdout" "pipe json conflict a stdout"
expect_stdout_empty "pipe json conflict a stdout"
expect_no_temps "$PIPETMP" "pipe json conflict a"

TMPDIR="$PIPETMP" "$BIN" a --level=1 -q - -o - < "$WORK/pipe.bin" > "$WORK/pipe.lly" 2>"$ERR"
RC=$?
expect_rc 0 "pipe encode"
if [ -s "$WORK/pipe.lly" ]; then ok; else fail "pipe encode produced empty stream"; fi
expect_stderr_empty "pipe encode quiet stderr"
expect_no_temps "$PIPETMP" "pipe encode"

# decode: stdin stream -> stdout exact bytes; human status/summary on stderr.
TMPDIR="$PIPETMP" "$BIN" x -o - - < "$WORK/pipe.lly" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "pipe decode"
if cmp -s "$WORK/pipe.bin" "$OUT"; then ok; else fail "pipe decode bytes differ"; fi
expect_stderr_has "- -> -: OK" "pipe decode status on stderr"
expect_stderr_has "1 file(s)  1 ok  0 error(s)  0 warning(s)" "pipe decode summary stderr"
expect_no_temps "$PIPETMP" "pipe decode"

# named input -> stdout and stdin -> named output paths.
TMPDIR="$PIPETMP" "$BIN" a --level=1 -q -o - "$WORK/pipe.bin" >"$WORK/pipe2.lly" 2>"$ERR"
RC=$?
expect_rc 0 "named input stdout encode"
if cmp -s "$WORK/pipe.lly" "$WORK/pipe2.lly"; then ok; else fail "named input stdout stream differs"; fi
TMPDIR="$PIPETMP" "$BIN" x -q -o - "$WORK/pipe2.lly" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "named input stdout decode"
if cmp -s "$WORK/pipe.bin" "$OUT"; then ok; else fail "named input stdout decode differs"; fi

TMPDIR="$PIPETMP" "$BIN" a --level=1 -q - -o "$WORK/fromstdin.lly" < "$WORK/pipe.bin" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "stdin to file encode"
expect_exists "$WORK/fromstdin.lly" "stdin to file encode"
expect_stdout_empty "stdin to file encode stdout"
if cmp -s "$WORK/pipe.lly" "$WORK/fromstdin.lly"; then ok; else fail "stdin to file stream differs"; fi
TMPDIR="$PIPETMP" "$BIN" x -q - -o "$WORK/fromstdin.out" < "$WORK/fromstdin.lly" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "stdin to file decode"
if cmp -s "$WORK/pipe.bin" "$WORK/fromstdin.out"; then ok; else fail "stdin to file decode differs"; fi
expect_no_temps "$PIPETMP" "stdin named outputs"

# stdin + --output-dir base names (stdin.lly / stdin.out).
mkdir "$WORK/pipeout"
TMPDIR="$PIPETMP" "$BIN" a --level=1 -q - --output-dir "$WORK/pipeout" < "$WORK/pipe.bin" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "stdin output-dir encode"
expect_exists "$WORK/pipeout/stdin.lly" "stdin output-dir name a"
TMPDIR="$PIPETMP" "$BIN" x -q - --output-dir "$WORK/pipeout" < "$WORK/pipeout/stdin.lly" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "stdin output-dir decode"
if cmp -s "$WORK/pipe.bin" "$WORK/pipeout/stdin.out"; then ok; else fail "stdin output-dir raw name x"; fi
expect_no_temps "$PIPETMP" "stdin output-dir"

# --stats with -o - goes to stderr; stdout stays the exact stream.
TMPDIR="$PIPETMP" "$BIN" a --level=1 --stats -q - -o - < "$WORK/pipe.bin" >"$WORK/pipe_stats.lly" 2>"$ERR"
RC=$?
expect_rc 0 "pipe encode stats quiet"
if cmp -s "$WORK/pipe.lly" "$WORK/pipe_stats.lly"; then ok; else fail "pipe encode stats stream differs"; fi
expect_stderr_empty "pipe encode quiet stats stderr"
TMPDIR="$PIPETMP" "$BIN" a --level=1 --stats - -o - < "$WORK/pipe.bin" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "pipe encode status stats"
expect_stderr_has "- -> -: OK" "pipe encode status on stderr"
expect_stderr_has "stats: codec" "pipe encode stats nonquiet stderr"
expect_stdout_lacks "file(s)" "pipe encode stdout binary clean"
if cmp -s "$WORK/pipe.lly" "$OUT"; then ok; else fail "pipe encode nonquiet stdout differs"; fi
TMPDIR="$PIPETMP" "$BIN" x --stats -o - - < "$WORK/pipe.lly" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "pipe decode stats"
if cmp -s "$WORK/pipe.bin" "$OUT"; then ok; else fail "pipe decode stats bytes differ"; fi
expect_stderr_has "stats: codec" "pipe decode stats on stderr"
expect_stderr_has "- -> -: OK" "pipe decode status stderr"

# progress always on stderr stays clean on binary stdout.
TMPDIR="$PIPETMP" "$BIN" a --progress=always --level=1 - -o - < "$WORK/pipe.bin" >"$WORK/pipe_prog.lly" 2>"$ERR"
RC=$?
expect_rc 0 "pipe encode progress"
if cmp -s "$WORK/pipe.lly" "$WORK/pipe_prog.lly"; then ok; else fail "pipe encode progress stream differs"; fi
expect_stderr_has "loly: progress" "pipe encode progress stderr"
expect_stderr_no_cr_ansi "pipe encode progress plain"
TMPDIR="$PIPETMP" "$BIN" x --progress=always -o - - < "$WORK/pipe.lly" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "pipe decode progress"
if cmp -s "$WORK/pipe.bin" "$OUT"; then ok; else fail "pipe decode progress bytes differ"; fi
expect_stderr_has "loly: progress" "pipe decode progress stderr"
expect_stderr_no_cr_ansi "pipe decode progress plain"

# t / info / list read streams from stdin (raw and --json).
TMPDIR="$PIPETMP" "$BIN" t --stats - < "$WORK/pipe.lly" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "pipe test"
expect_stdout_has "-: OK  $PIPE_BYTES B decoded" "pipe test output"
expect_stdout_has "  stats: codec " "pipe test stats"
expect_stderr_empty "pipe test stderr"
TMPDIR="$PIPETMP" "$BIN" info - < "$WORK/pipe.lly" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "pipe info"
expect_stdout_has "format: lolz v22c4b (version 22)" "pipe info header"
expect_stdout_has "stored_bytes:" "pipe info stored"
TMPDIR="$PIPETMP" "$BIN" list - < "$WORK/pipe.lly" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "pipe list"
expect_stdout_has "-  original unknown, stored" "pipe list line"
TMPDIR="$PIPETMP" "$BIN" info --json - < "$WORK/pipe.lly" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "pipe info json"
json_check "$OUT" "pipe info json"
expect_stdout_has '"file":"-"' "pipe info json file"
expect_stdout_has '"command":"info"' "pipe info json command"
TMPDIR="$PIPETMP" "$BIN" list --json - < "$WORK/pipe.lly" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "pipe list json"
json_check "$OUT" "pipe list json"
expect_stdout_has '"command":"list"' "pipe list json command"
TMPDIR="$PIPETMP" "$BIN" bench -r 1 - < "$WORK/pipe.bin" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "pipe bench"
expect_stdout_has "-: encode best" "pipe bench output"
expect_no_temps "$PIPETMP" "pipe t/info/list/bench"

# dry-run: stdin read/spooled, no output temp, stdout empty, status stderr.
TMPDIR="$PIPETMP" "$BIN" a -n --level=1 - -o - < "$WORK/pipe.bin" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "pipe add dry-run"
expect_stdout_empty "pipe add dry-run stdout"
expect_stderr_has "- -> -: OK (dry run)" "pipe add dry-run stderr"
expect_stderr_has "1 file(s)  1 ok  0 error(s)  0 warning(s)" "pipe add dry-run summary"
expect_no_temps "$PIPETMP" "pipe add dry-run"
TMPDIR="$PIPETMP" "$BIN" x -n -o - - < "$WORK/pipe.lly" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "pipe x dry-run"
expect_stdout_empty "pipe x dry-run stdout"
expect_stderr_has "- -> -: OK (dry run)" "pipe x dry-run stderr"
expect_no_temps "$PIPETMP" "pipe x dry-run"

# corrupt/truncated streams: nonzero clean failure, no temps.
head -c 10 "$WORK/pipe.lly" > "$WORK/trunc.lly"
TMPDIR="$PIPETMP" "$BIN" t - < "$WORK/trunc.lly" >"$OUT" 2>"$ERR"
RC=$?
if [ "$RC" -ne 0 ] && [ "$RC" -ne 2 ]; then ok; else fail "pipe test truncated nonzero"; fi
expect_stderr_has "ERROR: -:" "pipe test truncated error"
expect_no_temps "$PIPETMP" "pipe test truncated"
TMPDIR="$PIPETMP" "$BIN" x -o - - < "$WORK/trunc.lly" >"$OUT" 2>"$ERR"
RC=$?
if [ "$RC" -ne 0 ] && [ "$RC" -ne 2 ]; then ok; else fail "pipe decode truncated nonzero"; fi
expect_stderr_has "ERROR: -:" "pipe decode truncated error"
expect_no_temps "$PIPETMP" "pipe decode truncated"
printf 'not a lolz stream\n' > "$WORK/garbage.lolz"
TMPDIR="$PIPETMP" "$BIN" t - < "$WORK/garbage.lolz" >"$OUT" 2>"$ERR"
RC=$?
if [ "$RC" -ne 0 ] && [ "$RC" -ne 2 ]; then ok; else fail "pipe test garbage nonzero"; fi
expect_stderr_has "ERROR: -:" "pipe test garbage error"
expect_no_temps "$PIPETMP" "pipe test garbage"

# A cut file says it is incomplete, wherever it was cut (both block layouts and
# a container; file, pipe and split parts). A complete damaged one does not.
ADVICE="the file is incomplete"
CUT="$WORK/cut"
mkdir -p "$CUT/tree"
seq 1 600000 > "$CUT/data"
cp "$CUT/data" "$CUT/tree/a"
seq 1 1000 > "$CUT/tree/b"
run a -q -1 -th 2 --block-size=2M -o "$CUT/inter.lly" "$CUT/data"
expect_rc 0 "cut: make interleaved"
run a -q -1 -th 1 --lmode=1 --block-size=2M -o "$CUT/indep.lly" "$CUT/data"
expect_rc 0 "cut: make independent"
run a -q -1 -o "$CUT/tree.llyc" "$CUT/tree"
expect_rc 0 "cut: make container"
for f in inter.lly indep.lly tree.llyc; do
  size=$(($(wc -c < "$CUT/$f")))
  for at in 10 11 40 $((size / 3)) $((size / 2)) $((size - 70000)) \
            $((size - 9)) $((size - 5)); do
    head -c "$at" "$CUT/$f" > "$CUT/short.${f##*.}"
    run t "$CUT/short.${f##*.}"
    expect_rc 1 "cut $f at $at: test"
    expect_stderr_has "$ADVICE" "cut $f at $at: test"
    run x -f -o "$CUT/out" "$CUT/short.${f##*.}"
    expect_rc 1 "cut $f at $at: extract"
    expect_stderr_has "$ADVICE" "cut $f at $at: extract"
    TMPDIR="$PIPETMP" "$BIN" t - < "$CUT/short.${f##*.}" >"$OUT" 2>"$ERR"
    RC=$?
    expect_rc 1 "cut $f at $at: pipe"
    expect_stderr_has "$ADVICE" "cut $f at $at: pipe"
    # the last split part is missing
    rm -f "$CUT"/vol.*
    head -c $((at / 2)) "$CUT/$f" > "$CUT/vol.${f##*.}.001"
    head -c "$at" "$CUT/$f" | tail -c +$((at / 2 + 1)) > "$CUT/vol.${f##*.}.002"
    run t "$CUT/vol.${f##*.}.001"
    expect_rc 1 "cut $f at $at: split"
    expect_stderr_has "$ADVICE" "cut $f at $at: split"
  done
done
# one stream, no far copies: header, record size, side stream length and data,
# then the first record's length; make that length impossibly large
run a -q -1 -th 1 --ldmf=0 --block-size=2M -o "$CUT/one.lly" "$CUT/data"
expect_rc 0 "cut: make one stream"
side=$(($(od -An -tu4 -j11 -N4 "$CUT/one.lly")))
printf '\177' | dd of="$CUT/one.lly" bs=1 seek=$((15 + side + 3)) conv=notrunc 2>/dev/null
run t "$CUT/one.lly"
expect_rc 1 "damaged record length: test"
expect_stderr_has "record larger than declared" "damaged record length: message"
expect_stderr_lacks "$ADVICE" "damaged record length: advice"
rm -rf "$CUT"

# --max-output cap on stdout decode fails cleanly (partial prefix allowed).
TMPDIR="$PIPETMP" "$BIN" x --max-output=4 -o - - < "$WORK/pipe.lly" >"$OUT" 2>"$ERR"
RC=$?
if [ "$RC" -eq 1 ]; then ok; else fail "pipe decode max-output rc"; fi
expect_stderr_has "max_output" "pipe decode max-output message"
expect_no_temps "$PIPETMP" "pipe decode max-output"

# usage errors for stdin/stdout rules (exit 2).
run a - < "$WORK/pipe.bin"
expect_rc 2 "stdin a requires -o"
expect_stderr_has "requires -o" "stdin a requires -o message"
TMPDIR="$PIPETMP" "$BIN" x - < "$WORK/pipe.lly" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 2 "stdin x requires -o"
run a - "$WORK/pipe.bin"
expect_rc 2 "stdin plus file"
expect_stderr_has "cannot be combined" "stdin plus file message"
run t - -
expect_rc 2 "stdin repeated"
run t - "$WORK/pipe.lly"
expect_rc 2 "stdin t plus file"
run a -o - "$WORK/pipe.bin" "$WORK/in.txt"
expect_rc 2 "stdout with several inputs"
expect_stderr_has "single input" "stdout with several inputs message"
run a --output-dir=- "$WORK/pipe.bin"
expect_rc 2 "output-dir dash"
expect_stderr_has "output-dir" "output-dir dash message"
run x --json -o - - < /dev/null
expect_rc 2 "pipe json conflict x"
expect_stderr_has "--json" "pipe json conflict x"
run info -o - "$WORK/pipe.lly"
expect_rc 2 "info -o usage"
run list -o - "$WORK/pipe.lly"
expect_rc 2 "list -o usage"

# container/filter stream policy: reject container stdout (exit 2), support
# container stdin via spool.
run a --osrep -o - "$WORK/pipe.bin"
expect_rc 2 "osrep stdout rejected"
expect_stderr_has "stdout" "osrep stdout rejected message"
expect_stdout_empty "osrep stdout rejected empty"
TMPDIR="$PIPETMP" "$BIN" a --osrep -o "$WORK/osrep.llyc" "$WORK/pipe.bin" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "make osrep container"
mkdir "$WORK/ctree"
printf 'container file\n' > "$WORK/ctree/a.txt"
TMPDIR="$PIPETMP" "$BIN" a -q -o "$WORK/tree.llyc" "$WORK/ctree" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "make tree container"
run x -o - "$WORK/tree.llyc"
expect_rc 2 "container x stdout rejected"
expect_stderr_has "container extraction cannot be written to stdout" "container x stdout message"
run a -o - "$WORK/ctree"
expect_rc 2 "container a dir stdout rejected"
expect_stderr_has "container output cannot be written to stdout" "container a dir stdout message"
printf 'stdin filter\n' | TMPDIR="$PIPETMP" "$BIN" a --osrep -o - - >"$OUT" 2>"$ERR"
RC=$?
expect_rc 2 "stdin filter stdout rejected"
# container stdin: test/info/list/x work through the spool.
TMPDIR="$PIPETMP" "$BIN" t - < "$WORK/tree.llyc" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "container stdin test"
expect_stdout_has "-: OK  " "container stdin test output"
expect_stdout_has "container: 1 entries" "container stdin test container note"
TMPDIR="$PIPETMP" "$BIN" info - < "$WORK/tree.llyc" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "container stdin info"
expect_stdout_has "format: loly container" "container stdin info output"
TMPDIR="$PIPETMP" "$BIN" list - < "$WORK/tree.llyc" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "container stdin list"
expect_stdout_has "f  15 B" "container stdin list entry"
TMPDIR="$PIPETMP" "$BIN" x - -o "$WORK/cext" < "$WORK/tree.llyc" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "container stdin extract"
expect_exists "$WORK/cext/a.txt" "container stdin extract file"
TMPDIR="$PIPETMP" "$BIN" x -o - - < "$WORK/tree.llyc" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 2 "container stdin x stdout rejected"
expect_stderr_has "container extraction cannot be written to stdout" "container stdin x stdout message"
expect_no_temps "$PIPETMP" "container stream policy"

# --clean-temps sweeps the system temp dir used for stdin/stdout spooling.
printf 'old\n' > "$PIPETMP/.loly-tmp-999999-0"
touch -d '2 hours ago' "$PIPETMP/.loly-tmp-999999-0"
TMPDIR="$PIPETMP" "$BIN" a --clean-temps --level=1 -q - -o - < "$WORK/pipe.bin" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "pipe clean-temps"
expect_absent "$PIPETMP/.loly-tmp-999999-0" "pipe clean-temps stale removed"
expect_no_temps "$PIPETMP" "pipe clean-temps no leftovers"
printf 'old\n' > "$PIPETMP/.loly-tmp-999999-0"
touch -d '2 hours ago' "$PIPETMP/.loly-tmp-999999-0"
TMPDIR="$PIPETMP" "$BIN" a --clean-temps --level=1 - -o - < "$WORK/pipe.bin" >"$WORK/pclean.lly" 2>"$ERR"
RC=$?
expect_rc 0 "pipe clean-temps report"
expect_stderr_has "removed 1 stale temporary file(s) in $PIPETMP" "pipe clean-temps report stderr"
expect_absent "$PIPETMP/.loly-tmp-999999-0" "pipe clean-temps report removed"
if cmp -s "$WORK/pipe.lly" "$WORK/pclean.lly"; then ok; else fail "pipe clean-temps stream differs"; fi

# SIGINT while blocked spooling stdin: exit 130 and no temp remains.
SIGTMP="$WORK/sigtmp"
mkdir "$SIGTMP" "$WORK/sigout"
mkfifo "$WORK/sigfifo"
TMPDIR="$SIGTMP" "$BIN" a --level=1 -q - -o - < "$WORK/sigfifo" >"$WORK/sigstream" 2>"$WORK/sigerr" &
SIGPID=$!
exec 9>"$WORK/sigfifo"
for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  if find "$SIGTMP" -maxdepth 1 -name '.loly-tmp-*' -print 2>/dev/null | grep -q .; then break; fi
  sleep 0.05
done
kill -INT "$SIGPID" 2>/dev/null
wait "$SIGPID"
RC=$?
exec 9>&-
expect_rc 130 "pipe spool SIGINT exit"
if grep -Fq "interrupted" "$WORK/sigerr"; then ok; else fail "pipe spool SIGINT message"; fi
expect_no_temps "$SIGTMP" "pipe spool SIGINT temps"
if [ ! -s "$WORK/sigstream" ]; then ok; else fail "pipe spool SIGINT wrote stdout"; fi
rm -f "$WORK/sigfifo"
# --- split volumes (--split=SIZE, raw streams) -----------------------------
SPLIT="$WORK/split"
mkdir "$SPLIT"
cp "$ROOT/tests/fixtures/inputs/random_16k.bin" "$SPLIT/raw.bin"

run --help
expect_stdout_has "--split=SIZE" "--help lists split"

run a --split=0 "$SPLIT/raw.bin"
expect_rc 2 "split 0 rejected"
expect_stderr_has "--split" "split 0 message"
run a --split=512 "$SPLIT/raw.bin"
expect_rc 2 "split below minimum"
run a --split=1.5K "$SPLIT/raw.bin"
expect_rc 2 "split decimal rejected"
run a --split=2T "$SPLIT/raw.bin"
expect_rc 2 "split unknown suffix rejected"
run a --split=2048G "$SPLIT/raw.bin"
expect_rc 2 "split above maximum"
run a --split= "$SPLIT/raw.bin"
expect_rc 2 "split empty rejected"
run x --split=1K "$SPLIT/raw.bin"
expect_rc 2 "split on x rejected"
expect_stderr_has "--split is for a" "split on x message"
run t --split=1K "$SPLIT/raw.bin"
expect_rc 2 "split on t rejected"
run info --split=1K "$SPLIT/raw.bin"
expect_rc 2 "split on info rejected"
run list --split=1K "$SPLIT/raw.bin"
expect_rc 2 "split on list rejected"

run a -q --split=1K "$SPLIT/raw.bin"
expect_rc 0 "a raw split"
expect_stdout_empty "a raw split quiet"
expect_absent "$SPLIT/raw.bin.lly" "a raw split no base file"
expect_exists "$SPLIT/raw.bin.lly.001" "a raw split part 001"
expect_exists "$SPLIT/raw.bin.lly.010" "a raw split part 010"
NPARTS=$(find "$SPLIT" -maxdepth 1 -name 'raw.bin.lly.[0-9]*' -type f | wc -l | tr -d ' ')
if [ "$NPARTS" -ge 10 ]; then ok; else fail "a raw split produced only $NPARTS parts"; fi
FIRST_SZ=$(stat -c%s "$SPLIT/raw.bin.lly.001")
if [ "$FIRST_SZ" -eq 1024 ]; then ok; else fail "a raw split first part is $FIRST_SZ B, wanted 1024"; fi
BAD_SZ=$(find "$SPLIT" -maxdepth 1 -name 'raw.bin.lly.[0-9]*' -type f -size +1024c | wc -l | tr -d ' ')
if [ "$BAD_SZ" -eq 0 ]; then ok; else fail "a raw split has $BAD_SZ part(s) larger than 1024 B"; fi
expect_no_temps "$SPLIT" "a raw split cleanup"

run a -q -o "$SPLIT/raw.unsplit.lly" "$SPLIT/raw.bin"
expect_rc 0 "a raw unsplit reference"
: > "$SPLIT/joined.lly"
for f in $(find "$SPLIT" -maxdepth 1 -name 'raw.bin.lly.[0-9]*' -type f -printf '%f\n' | sort); do
  cat "$SPLIT/$f" >> "$SPLIT/joined.lly"
done
if cmp -s "$SPLIT/joined.lly" "$SPLIT/raw.unsplit.lly"; then ok; else fail "split concat differs from unsplit raw stream"; fi

run t "$SPLIT/joined.lly"
expect_rc 0 "t joined split raw"
run t "$SPLIT/raw.bin.lly.001"
expect_rc 0 "t split raw input"
expect_stdout_has "(input: $NPARTS parts)" "t split raw part count"
run t --json "$SPLIT/raw.bin.lly.001"
expect_rc 0 "t split raw json"
json_check "$OUT" "t split raw json"
expect_stdout_has '"parts":'"$NPARTS" "t split raw json parts"
run info "$SPLIT/raw.bin.lly.001"
expect_rc 0 "info split raw"
expect_stdout_has "parts: $NPARTS" "info split raw parts"
run list "$SPLIT/raw.bin.lly.001"
expect_rc 0 "list split raw"
run x -q -o "$SPLIT/restored.bin" "$SPLIT/raw.bin.lly.001"
expect_rc 0 "x split raw"
if cmp -s "$SPLIT/raw.bin" "$SPLIT/restored.bin"; then ok; else fail "x split raw content differs"; fi
expect_no_temps "$SPLIT" "x split raw cleanup"

# .002+ is rejected and points at .001; gaps identify the missing part
run t "$SPLIT/raw.bin.lly.002"
expect_rc 1 "split .002 rejected"
expect_stderr_has "first part" "split .002 message"
expect_stderr_has ".001" "split .002 points at 001"
run x -o "$SPLIT/bad.out" "$SPLIT/raw.bin.lly.002"
expect_rc 1 "x split .002 rejected"
expect_absent "$SPLIT/bad.out" "x split .002 no output"

GAP="$WORK/splitgap"
mkdir "$GAP"
for f in $(find "$SPLIT" -maxdepth 1 -name 'raw.bin.lly.[0-9]*' -type f -printf '%f\n' | sort); do
  [ "$f" = "raw.bin.lly.002" ] && continue
  cp "$SPLIT/$f" "$GAP/$f"
done
run t "$GAP/raw.bin.lly.001"
expect_rc 1 "split gap rejected"
expect_stderr_has "missing split part" "split gap message"
expect_stderr_has ".002" "split gap names missing part"
run x -o "$GAP/out.bin" "$GAP/raw.bin.lly.001"
expect_rc 1 "x split gap rejected"
expect_absent "$GAP/out.bin" "x split gap no output"

# ambiguous numeric part name and symlink part refused
cp "$SPLIT/raw.bin.lly.002" "$SPLIT/raw.bin.lly.0002"
run t "$SPLIT/raw.bin.lly.001"
expect_rc 1 "split ambiguous part rejected"
expect_stderr_has "ambiguous or invalid split part name" "split ambiguous message"
expect_stderr_has ".0002" "split ambiguous names file"
rm -f "$SPLIT/raw.bin.lly.0002"

mv "$SPLIT/raw.bin.lly.002" "$SPLIT/raw.bin.lly.002.save"
ln -s raw.bin.lly.001 "$SPLIT/raw.bin.lly.002"
run t "$SPLIT/raw.bin.lly.001"
expect_rc 1 "split symlink part rejected"
expect_stderr_has "not a regular file" "split symlink part message"
mv "$SPLIT/raw.bin.lly.002.save" "$SPLIT/raw.bin.lly.002"

# no-clobber, --force replacement and stale part removal
FORCE="$WORK/splitforce"
mkdir "$FORCE"
cp "$WORK/split/raw.bin" "$FORCE/raw.bin"
run a -q --split=1K "$FORCE/raw.bin"
expect_rc 0 "split force fixture create"
FPARTS=$(find "$FORCE" -maxdepth 1 -name 'raw.bin.lly.[0-9]*' -type f | wc -l | tr -d ' ')
printf 'keep me\n' > "$FORCE/raw.bin.lly.keep"
OLD_SHA=$(sha256sum "$FORCE/raw.bin.lly.001" | cut -d' ' -f1)
run a --split=1K "$FORCE/raw.bin"
expect_rc 1 "split existing parts no-clobber"
expect_stderr_has "output already exists" "split no-clobber message"
NEW_SHA=$(sha256sum "$FORCE/raw.bin.lly.001" | cut -d' ' -f1)
if [ "$OLD_SHA" = "$NEW_SHA" ]; then ok; else fail "split no-clobber changed existing part"; fi
expect_no_temps "$FORCE" "split no-clobber cleanup"

run a -q -f --split=32K --json "$FORCE/raw.bin"
expect_rc 0 "split force shrink"
json_check "$OUT" "split force json"
expect_stdout_has '"split_size":32768' "split force json size"
expect_stdout_has '"split_parts":1' "split force json parts"
expect_exists "$FORCE/raw.bin.lly.001" "split force keeps 001"
expect_absent "$FORCE/raw.bin.lly.002" "split force removes stale 002"
expect_absent "$FORCE/raw.bin.lly.010" "split force removes stale higher part"
if [ -f "$FORCE/raw.bin.lly.keep" ] && [ "$(cat "$FORCE/raw.bin.lly.keep")" = "keep me" ]; then ok; else fail "split force touched unrelated file"; fi
if [ "$FPARTS" -ge 10 ]; then ok; else fail "split force fixture had too few parts"; fi
expect_no_temps "$FORCE" "split force cleanup"

printf 'stale\n' > "$FORCE/raw.bin.lly.005"
printf 'symlink target\n' > "$FORCE/sym-target"
ln -s sym-target "$FORCE/raw.bin.lly.009"
run a -q -f --split=32K "$FORCE/raw.bin"
expect_rc 0 "split force stale cleanup run"
expect_absent "$FORCE/raw.bin.lly.005" "split force removes stale regular 005"
if [ -L "$FORCE/raw.bin.lly.009" ]; then ok; else fail "split force removed stale symlink part"; fi
if [ "$(cat "$FORCE/sym-target")" = "symlink target" ]; then ok; else fail "split force followed stale symlink target"; fi
rm -f "$FORCE/raw.bin.lly.009"

# dry-run writes no parts, reports split count; still refuses existing part
DRY="$WORK/splitdry"
mkdir "$DRY"
cp "$WORK/split/raw.bin" "$DRY/raw.bin"
run a -n --split=1K --json "$DRY/raw.bin"
expect_rc 0 "split dry-run"
json_check "$OUT" "split dry-run json"
expect_stdout_has '"dry_run":true' "split dry-run flag"
expect_stdout_has '"output":"'"$DRY/raw.bin.lly.001"'"' "split dry-run output name"
expect_stdout_has '"split_size":1024' "split dry-run json size"
expect_stdout_has '"split_parts":'"$NPARTS" "split dry-run json parts"
if [ -z "$(find "$DRY" -maxdepth 1 -name 'raw.bin.lly*' -print)" ]; then ok; else fail "split dry-run created output parts"; fi
expect_no_temps "$DRY" "split dry-run cleanup"
printf 'marker\n' > "$DRY/raw.bin.lly.001"
run a -n --split=1K "$DRY/raw.bin"
expect_rc 1 "split dry-run existing part refused"
expect_stderr_has "output already exists" "split dry-run existing message"
if [ "$(cat "$DRY/raw.bin.lly.001")" = "marker" ]; then ok; else fail "split dry-run changed existing part"; fi

# single-part .001 set (unrelated raw stream treated as part set of length 1)
cp "$WORK/split/raw.unsplit.lly" "$SPLIT/named.lly.001"
run t "$SPLIT/named.lly.001"
expect_rc 0 "single part .001 t"
run info --json "$SPLIT/named.lly.001"
expect_rc 0 "single part .001 info json"
json_check "$OUT" "single part .001 json"
expect_stdout_has '"parts":1' "single part .001 json parts"
( cd "$SPLIT" && "$BIN" x -q named.lly.001 ) >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "single part .001 x default name"
if [ -f "$SPLIT/named" ] && cmp -s "$SPLIT/named" "$SPLIT/raw.bin"; then ok; else fail "single part .001 x content differs"; fi

# custom -o base: parts use the exact output path as base, no base file
run a -q --split=1K -o "$SPLIT/custom.lly" "$SPLIT/raw.bin"
expect_rc 0 "split custom output base"
expect_absent "$SPLIT/custom.lly" "split custom no base file"
expect_exists "$SPLIT/custom.lly.001" "split custom part 001"
expect_exists "$SPLIT/custom.lly.010" "split custom part 010"

# cancellation during split encode removes staging dirs and publishes nothing
if command -v python3 >/dev/null 2>&1; then
  CANCEL="$WORK/splitcancel"
  mkdir "$CANCEL"
  python3 -I - "$CANCEL/big.bin" <<'PYDATA'
import os, sys
with open(sys.argv[1], 'wb') as f:
    for _ in range(64):
        f.write(os.urandom(65536))
PYDATA
  "$BIN" a --split=1K --level=1 --progress=always -o "$CANCEL/big.lly" "$CANCEL/big.bin" >"$OUT" 2>"$ERR" &
  CPID=$!
  SAW=0
  for i in $(seq 1 200); do
    if [ -s "$ERR" ] && grep -Fq "Compressing" "$ERR"; then SAW=1; break; fi
    if ! kill -0 "$CPID" 2>/dev/null; then break; fi
    sleep 0.01
  done
  if [ "$SAW" -eq 1 ] && kill -0 "$CPID" 2>/dev/null; then
    kill -INT "$CPID" 2>/dev/null
    wait "$CPID"; CRC=$?
    if [ "$CRC" -eq 130 ]; then ok; else fail "split cancel exit $CRC, wanted 130"; fi
    if grep -Fq "interrupted" "$ERR"; then ok; else fail "split cancel stderr lacks interrupted"; fi
    if [ -z "$(find "$CANCEL" -maxdepth 1 -name 'big.lly*' -print)" ]; then ok; else fail "split cancel left output parts"; fi
    expect_no_temps "$CANCEL" "split cancel cleanup"
  else
    kill -INT "$CPID" 2>/dev/null
    wait "$CPID" 2>/dev/null
    fail "split cancel progress line never appeared"
  fi
else
  ok; ok; ok; ok
fi

# --- streaming stdin/stdout + split-volume interactions -------------------
SPLITPIPE_TMP="$WORK/splitpipe-tmp"
SPLITPIPE_DIR="$WORK/splitpipe-out"
mkdir "$SPLITPIPE_TMP" "$SPLITPIPE_DIR"
cp "$ROOT/tests/fixtures/inputs/random_16k.bin" "$WORK/splitpipe.bin"

# --split cannot target stdout (-o -), with a named input or stdin.
run a --split=1K -o - "$WORK/splitpipe.bin"
expect_rc 2 "split stdout named input rejected"
expect_stderr_has "--split" "split stdout named message"
expect_stderr_has "stdout" "split stdout named message stdout"
expect_stdout_empty "split stdout named empty"
TMPDIR="$SPLITPIPE_TMP" "$BIN" a --split=1K - -o - < "$WORK/splitpipe.bin" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 2 "split stdout stdin rejected"
expect_stderr_has "stdout" "split stdout stdin message"
expect_stdout_empty "split stdout stdin empty"
expect_no_temps "$SPLITPIPE_TMP" "split stdout stdin no spool"
run a --split=1K --json -o - "$WORK/splitpipe.bin"
expect_rc 2 "split stdout json rejected"

# stdin -> regular split output base (stdin spooled then encoded and split).
TMPDIR="$SPLITPIPE_TMP" "$BIN" a -q --level=1 --split=1K - -o "$WORK/splitpipe.lly" < "$WORK/splitpipe.bin" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "split stdin to file"
expect_stdout_empty "split stdin to file stdout"
expect_absent "$WORK/splitpipe.lly" "split stdin no base file"
expect_exists "$WORK/splitpipe.lly.001" "split stdin part 001"
expect_exists "$WORK/splitpipe.lly.010" "split stdin part 010"
expect_no_temps "$SPLITPIPE_TMP" "split stdin spool cleanup"
expect_no_temps "$WORK" "split stdin staging cleanup"
SPNP=$(find "$WORK" -maxdepth 1 -name 'splitpipe.lly.[0-9]*' -type f | wc -l | tr -d ' ')
if [ "$SPNP" -ge 10 ]; then ok; else fail "split stdin produced only $SPNP parts"; fi
run a -q --level=1 -o "$WORK/splitpipe.unsplit.lly" "$WORK/splitpipe.bin"
expect_rc 0 "split stdin unsplit reference"
: > "$WORK/splitpipe.joined.lly"
for f in $(find "$WORK" -maxdepth 1 -name 'splitpipe.lly.[0-9]*' -type f -printf '%f\n' | sort); do
  cat "$WORK/$f" >> "$WORK/splitpipe.joined.lly"
done
if cmp -s "$WORK/splitpipe.joined.lly" "$WORK/splitpipe.unsplit.lly"; then ok; else fail "stdin split concat differs from unsplit"; fi

# stdin + --output-dir uses the stdin.lly base and writes parts inside it.
TMPDIR="$SPLITPIPE_TMP" "$BIN" a -q --level=1 --split=1K - --output-dir "$SPLITPIPE_DIR" < "$WORK/splitpipe.bin" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "split stdin output-dir"
expect_absent "$SPLITPIPE_DIR/stdin.lly" "split stdin output-dir no base file"
expect_exists "$SPLITPIPE_DIR/stdin.lly.001" "split stdin output-dir part 001"
expect_no_temps "$SPLITPIPE_DIR" "split stdin output-dir cleanup"
expect_no_temps "$SPLITPIPE_TMP" "split stdin output-dir spool cleanup"

# JSON and dry-run with stdin + split report split metadata, create nothing.
TMPDIR="$SPLITPIPE_TMP" "$BIN" a --level=1 --json --split=1K - -o "$WORK/splitpipe_json.lly" < "$WORK/splitpipe.bin" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "split stdin json"
json_check "$OUT" "split stdin json parse"
expect_stdout_has '"split_size":1024' "split stdin json size"
expect_stdout_has '"split_parts":'"$SPNP" "split stdin json parts"
TMPDIR="$SPLITPIPE_TMP" "$BIN" a -n --level=1 --json --split=1K - -o "$WORK/splitpipe_dry.lly" < "$WORK/splitpipe.bin" >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "split stdin dry-run"
json_check "$OUT" "split stdin dry-run parse"
expect_stdout_has '"dry_run":true' "split stdin dry-run flag"
expect_stdout_has '"split_parts":'"$SPNP" "split stdin dry-run parts"
if [ -z "$(find "$WORK" -maxdepth 1 -name 'splitpipe_dry.lly*' -print)" ]; then ok; else fail "split stdin dry-run created parts"; fi
expect_no_temps "$SPLITPIPE_TMP" "split stdin dry-run spool cleanup"

# split input auto-join via t/info/x, including raw decode streamed to stdout.
run t "$WORK/splitpipe.lly.001"
expect_rc 0 "split stdin t"
expect_stdout_has "(input: $SPNP parts)" "split stdin t parts"
run t --json "$WORK/splitpipe.lly.001"
expect_rc 0 "split stdin t json"
json_check "$OUT" "split stdin t json parse"
expect_stdout_has '"parts":'"$SPNP" "split stdin t json parts"
run info "$WORK/splitpipe.lly.001"
expect_rc 0 "split stdin info"
expect_stdout_has "parts: $SPNP" "split stdin info parts"
run x -q -o "$WORK/splitpipe.dec" "$WORK/splitpipe.lly.001"
expect_rc 0 "split stdin x"
if cmp -s "$WORK/splitpipe.bin" "$WORK/splitpipe.dec"; then ok; else fail "split stdin x differs"; fi
TMPDIR="$SPLITPIPE_TMP" "$BIN" x -q -o - "$WORK/splitpipe.lly.001" >"$WORK/splitpipe.stdout" 2>"$ERR"
RC=$?
expect_rc 0 "split input stdout decode"
if cmp -s "$WORK/splitpipe.bin" "$WORK/splitpipe.stdout"; then ok; else fail "split input stdout decode differs"; fi
expect_no_temps "$SPLITPIPE_TMP" "split input stdout decode spool cleanup"
run x -n --json -o "$WORK/splitpipe.drydec" "$WORK/splitpipe.lly.001"
expect_rc 0 "split input x dry-run json"
json_check "$OUT" "split input x dry-run parse"
expect_stdout_has '"parts":'"$SPNP" "split input x dry-run parts"
expect_absent "$WORK/splitpipe.drydec" "split input x dry-run output absent"

# split container to stdout is rejected (container extraction never stdout).
mkdir "$WORK/splitctree"
printf 'split container file\n' > "$WORK/splitctree/a.txt"
run a -q --level=1 --split=1K -o "$WORK/splitctree.llyc" "$WORK/splitctree"
expect_rc 0 "split container fixture"
expect_exists "$WORK/splitctree.llyc.001" "split container part 001"
run x -o - "$WORK/splitctree.llyc.001"
expect_rc 2 "split container stdout rejected"
expect_stderr_has "container extraction cannot be written to stdout" "split container stdout message"

# --- higher levels never lose to the default level on data with models ------
# Level 5 also tries segmented chunks; it keeps them only when smaller.
for f in structured_64k raw24_48k raw32_64k text_64k zero_64k; do
  run a -q -f --level=3 -o "$WORK/lv3.lly" "$ROOT/tests/fixtures/inputs/$f.bin"
  expect_rc 0 "level 3 $f"
  run a -q -f --level=5 -o "$WORK/lv5.lly" "$ROOT/tests/fixtures/inputs/$f.bin"
  expect_rc 0 "level 5 $f"
  if [ "$(wc -c < "$WORK/lv5.lly")" -le "$(wc -c < "$WORK/lv3.lly")" ]; then
    ok
  else
    fail "level 5 larger than level 3: $f"
  fi
done

# --- original stream that crosses a 16 MiB block boundary -------------------
run x -q -f --max-output=0 -o "$WORK/orig17m" "$ROOT/tests/regress/orig_d64m_17m.lolz"
expect_rc 0 "original -d64m stream over 16 MiB"
if [ "$(sha256sum < "$WORK/orig17m" | cut -d' ' -f1)" = "5faef65c2d486b0af8b684f79e36712f8a08b99bd476083aa541711f01650826" ]; then
  ok
else
  fail "original -d64m stream over 16 MiB: wrong output"
fi

# --- Windows build under Wine: non-ASCII names must stay exact UTF-8 in arguments
# and in redirected output (they used to come out double encoded).
WINBIN="$ROOT/build/windows-x64/loly.exe"
if command -v wine >/dev/null 2>&1 && [ -f "$WINBIN" ]; then
  U="$WORK/utf8"
  N='año ñandú 日本 Ω.txt'
  mkdir -p "$U/dír"
  printf 'utf8 name payload\n' >"$U/dír/$N"
  runw() {
    ( cd "$U" && LC_ALL=C.UTF-8 WINEPREFIX="$U/wineprefix" WINEDEBUG=-all \
        wine "$WINBIN" "$@" ) >"$OUT" 2>"$ERR"
    RC=$?
  }
  runw a -o "dír/$N.lly" "dír/$N"
  expect_rc 0 "wine utf8 a"
  [ -f "$U/dír/$N.lly" ] && ok || fail "wine utf8 a: output name"
  runw t "dír/$N.lly"
  expect_rc 0 "wine utf8 t"
  expect_stdout_has "$N.lly: OK" "wine utf8 t name"
  runw list "dír/$N.lly"
  expect_rc 0 "wine utf8 list"
  expect_stdout_has "$N" "wine utf8 list name"
  runw x -o "back $N" "dír/$N.lly"
  expect_rc 0 "wine utf8 x -o"
  cmp -s "$U/back $N" "$U/dír/$N" && ok || fail "wine utf8 x: content"
  runw a -o c.llyc dír
  expect_rc 0 "wine utf8 container a"
  runw list --json c.llyc
  expect_rc 0 "wine utf8 container list --json"
  expect_stdout_has "\"path\":\"$N\"" "wine utf8 json path"
  runw t "missing $N"
  expect_rc 1 "wine utf8 missing input"
  expect_stderr_has "missing $N" "wine utf8 error name"
  # an empty argument ("" on the command line) must not become a quote character
  runw t ""
  expect_rc 1 "wine empty argument"
  expect_stderr_has "empty file name" "wine empty argument message"
  # let wineserver exit before the EXIT trap removes its prefix
  WINEPREFIX="$U/wineprefix" wineserver -w 2>/dev/null || true
fi

# --- short option aliases -------------------------------------------------
S="$WORK/short"
mkdir -p "$S/tree" "$S/out"
printf 'short option test data %.0s' $(seq 1 4000) >"$S/in.bin"
cp "$S/in.bin" "$S/tree/keep.txt"; cp "$S/in.bin" "$S/tree/drop.tmp"
for n in 1 2 3 4 5; do
  run a -q -f -$n -o "$S/s$n.lly" "$S/in.bin"; expect_rc 0 "short -$n"
  run a -q -f --level=$n -o "$S/l$n.lly" "$S/in.bin"
  cmp -s "$S/s$n.lly" "$S/l$n.lly" && ok || fail "short -$n differs from --level=$n"
done
run a -q -f -d 32M -b 4M -o "$S/sd.lly" "$S/in.bin"; expect_rc 0 "short -d -b"
run a -q -f --dict=32M --block-size=4M -o "$S/ld.lly" "$S/in.bin"
cmp -s "$S/sd.lly" "$S/ld.lly" && ok || fail "short -d/-b differ from long"
run a -q -f -s 1K -o "$S/sp.lly" "$S/in.bin"; expect_rc 0 "short -s"
run x -q -f -D "$S/out" "$S/s3.lly"; expect_rc 0 "short -D"
cmp -s "$S/out/s3" "$S/in.bin" && ok || fail "short -D output"
run a -q -m full -i '*.txt' -x '*.tmp' -o "$S/c.llyc" "$S/tree"; expect_rc 0 "short -m -i -x"
run list "$S/c.llyc"; expect_stdout_has "keep.txt" "short -i keeps"
expect_stdout_lacks "drop.tmp" "short -x drops"
run a -d; expect_rc 2 "short -d without value"
run a -d64M "$S/in.bin"; expect_rc 2 "glued -d"; expect_stderr_has "write -d SIZE" "glued -d hint"
run a -s 1 "$S/in.bin"; expect_rc 2 "short -s range"
run a -6 "$S/in.bin"; expect_rc 2 "no level 6"
run x -3 "$S/s3.lly"; expect_rc 2 "short level is for a"

# --- default output limit (no --max-output) --------------------------------
L="$WORK/limit"
mkdir -p "$L"
head -c 270000000 /dev/zero >"$L/big"   # above the old fixed 256M cap
run a -1 -d 16M -b 2M -q -f -o "$L/big.lly" "$L/big"; expect_rc 0 "limit: add big"
run x -q -f -o "$L/big.out" "$L/big.lly"; expect_rc 0 "x above 256M by default"
cmp -s "$L/big" "$L/big.out" && ok || fail "x above 256M output"
rm -f "$L/big.out"
run t -q "$L/big.lly"; expect_rc 0 "t unlimited by default"
if [ "$("$BIN" x -q -o - "$L/big.lly" 2>"$ERR" | wc -c)" -eq 270000000 ]; then
  ok
else
  fail "x to stdout unlimited by default"
fi
run x --max-output=256M -o "$L/capped" "$L/big.lly"; expect_rc 1 "explicit cap still applies"
expect_stderr_has "raise it, or use --max-output=0" "explicit cap hint"
expect_absent "$L/capped" "explicit cap no dest"
run t --max-output=1M "$L/big.lly"; expect_rc 1 "explicit cap on t"
# /proc reports no filesystem size: x falls back to the fixed 256M cap.
if [ "$(uname -s)" = Linux ] && [ -d /proc/self ]; then
  run x -n -o /proc/loly-none "$L/big.lly"; expect_rc 1 "unknown free space fallback"
  expect_stderr_has "the free space of /proc is unknown" "fallback message"
  run x -n --max-output=0 -o /proc/loly-none "$L/big.lly"; expect_rc 0 "fallback overridden"
fi

# Full filesystem cases: a private 1M tmpfs, where user namespaces allow it.
mkdir -p "$L/fs"
head -c 700000 /dev/zero >"$L/mid"
head -c 3000000 /dev/zero >"$L/large"
run a -1 -q -f -o "$L/mid.lly" "$L/mid"; expect_rc 0 "limit: add mid"
run a -1 -q -f -o "$L/large.lly" "$L/large"; expect_rc 0 "limit: add large"
if unshare -Urm mount -t tmpfs -o size=1m tmpfs "$L/fs" 2>/dev/null; then
  cat >"$L/fs.sh" <<'EOS'
BIN="$1"; L="$2"; F="$L/fs"
mount -t tmpfs -o size=1m tmpfs "$F" || exit 1
bad() { echo "FAIL: full fs: $1" >&2; cat "$L/err" >&2; exit 1; }
"$BIN" x -o "$F/out" "$L/large.lly" >/dev/null 2>"$L/err" && bad "large accepted"
grep -q 'B free in .*--max-output=0' "$L/err" || bad "raw message"
[ -z "$(ls -A "$F")" ] || bad "leftovers after refusal"
"$BIN" x -n -o "$F/out" "$L/large.lly" >/dev/null 2>"$L/err" && bad "dry run accepted"
"$BIN" x --max-output=0 -o "$F/out" "$L/large.lly" >/dev/null 2>"$L/err" && bad "ENOSPC"
grep -q 'write failed' "$L/err" || bad "ENOSPC message"
[ -z "$(ls -A "$F")" ] || bad "leftovers after ENOSPC"
# free space is queried again for each input
cp "$L/mid.lly" "$L/mid2.lly"
"$BIN" x -D "$F" "$L/mid.lly" "$L/mid2.lly" >/dev/null 2>"$L/err" && bad "second input"
grep -q 'mid2.lly: .*B free in' "$L/err" || bad "second input message"
cmp -s "$F/mid" "$L/mid" || bad "first input"
[ ! -e "$F/mid2" ] || bad "second input published"
# -f needs room for the new output next to the old one
"$BIN" x -f -o "$F/mid" "$L/mid.lly" >/dev/null 2>"$L/err" && bad "replace without room"
cmp -s "$F/mid" "$L/mid" || bad "replaced file damaged"
EOS
  if unshare -Urm bash "$L/fs.sh" "$BIN" "$L"; then ok; else fail "full filesystem cases"; fi
else
  echo "cli_smoke: note: no user namespaces, full-filesystem cases skipped" >&2
fi
rm -rf "$L"

# --- raw sample models ----------------------------------------------------
# 16-bit random-walk samples: byte LZ does poorly, the 16-bit model must be
# found (about 209 kB with it, 239 kB without).
if command -v python3 >/dev/null 2>&1; then
  python3 -I - "$WORK/pcm16.bin" <<'PY'
import random, struct, sys
r = random.Random(11)
v = 0
out = bytearray()
for _ in range(150000):
    v = max(-30000, min(30000, v + r.randrange(-900, 901)))
    out += struct.pack('<h', v)
open(sys.argv[1], 'wb').write(out)
PY
  run a -q -f --threads=1 -o "$WORK/pcm16.lly" "$WORK/pcm16.bin"
  expect_rc 0 "raw samples: compress"
  if [ "$(wc -c <"$WORK/pcm16.lly")" -lt 222000 ]; then ok; else fail "raw samples: 16-bit model not used"; fi
  run x -q -f -o "$WORK/pcm16.out" "$WORK/pcm16.lly"
  expect_rc 0 "raw samples: extract"
  if cmp -s "$WORK/pcm16.bin" "$WORK/pcm16.out"; then ok; else fail "raw samples: roundtrip differs"; fi
fi

# --- final report ---------------------------------------------------------
if [ "$FAILS" -ne 0 ]; then
  echo "cli_smoke: $FAILS of $CHECKS checks failed" >&2
  exit 1
fi
echo "cli_smoke: $CHECKS checks passed"
exit 0
