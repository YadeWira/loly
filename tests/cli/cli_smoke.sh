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

run -h
expect_rc 0 "-h"
expect_stdout_has "usage: loly a" "-h"

run --version
expect_rc 0 "--version"
expect_stdout_has "loly 0.2.0" "--version"
expect_stdout_has "lolz v22c4b" "--version"

run -V
expect_rc 0 "-V"
expect_stdout_has "loly 0.2.0" "-V"

# --- no args / usage errors ----------------------------------------------
run
expect_rc 2 "no args"
expect_stdout_has "usage: loly a" "no args"

run --bogus
expect_rc 2 "unknown option"
expect_stderr_has "ERROR:" "unknown option"
expect_stderr_has "--bogus" "unknown option"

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

run a --threads=257 "$WORK/in.txt"
expect_rc 2 "threads 257"

run a --dict=8M "$WORK/in.txt"
expect_rc 2 "dict below minimum"

run a --block-size=1G "$WORK/in.txt"
expect_rc 2 "block-size above maximum"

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

run a "$WORK/dir"
expect_rc 1 "directory input"
expect_stderr_has "is a directory" "directory input"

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

# --- final report ---------------------------------------------------------
if [ "$FAILS" -ne 0 ]; then
  echo "cli_smoke: $FAILS of $CHECKS checks failed" >&2
  exit 1
fi
echo "cli_smoke: $CHECKS checks passed"
exit 0
