#!/bin/bash
# Native legacy compatibility (compat) smoke tests for loly.
# Covers legacy pack/unpack grammar, option mapping, CLS.ini discovery and
# overrides, argv[0] aliases, paths/overwrite/errors and real fixture
# round-trips (decoded with build/loly x; optional Wine oracle check).
# Usage: tests/cli/compat_smoke.sh [path-to-loly]
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BIN="${1:-$ROOT/build/loly}"
FIX="$ROOT/tests/fixtures/inputs"
ORACLE="$ROOT/tools/oracle/oracle.sh"
REF="/mnt/IA_LAB/agentes/loly/ref"

if [ ! -x "$BIN" ]; then
  echo "compat_smoke: $BIN not built; run make first" >&2
  exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/loly-compat-smoke.XXXXXX")" || exit 1
trap 'rm -rf "$WORK"' EXIT

OUT="$WORK/stdout"
ERR="$WORK/stderr"
RC=0
CHECKS=0
FAILS=0

ok() { CHECKS=$((CHECKS + 1)); }

fail_msg() {
  echo "FAIL: $1" >&2
  if [ -s "$ERR" ]; then
    echo "  stderr: $(head -c 300 "$ERR" | tr '\n' ' ')" >&2
  fi
  if [ -s "$OUT" ]; then
    echo "  stdout: $(head -c 300 "$OUT" | tr '\n' ' ')" >&2
  fi
}
fail() { fail_msg "$1"; FAILS=$((FAILS + 1)); }

run_path() {
  "$@" >"$OUT" 2>"$ERR"
  RC=$?
}
run_bin() { run_path "$BIN" "$@"; }
run_env() {
  local e="$1"
  shift
  env "$e" "$@" >"$OUT" 2>"$ERR"
  RC=$?
}

expect_rc() {
  if [ "$RC" -eq "$1" ]; then ok; else fail "$2: exit $RC, wanted $1"; fi
}
expect_out_has() {
  if grep -Fq -- "$1" "$OUT"; then ok; else fail "$2: stdout lacks \"$1\""; fi
}
expect_out_lacks() {
  if grep -Fq -- "$1" "$OUT"; then fail "$2: stdout has \"$1\""; else ok; fi
}
expect_err_has() {
  if grep -Fq -- "$1" "$ERR"; then ok; else fail "$2: stderr lacks \"$1\""; fi
}
expect_out_empty() {
  if [ ! -s "$OUT" ]; then ok; else fail "$1: stdout should be empty"; fi
}
expect_exists() {
  if [ -e "$1" ] || [ -L "$1" ]; then ok; else fail "$2: missing $1"; fi
}
expect_absent() {
  if [ ! -e "$1" ] && [ ! -L "$1" ]; then ok; else fail "$2: should not exist: $1"; fi
}
expect_same() {
  if cmp -s "$1" "$2"; then ok; else fail "$3: files differ ($1 vs $2)"; fi
}
expect_no_temps() {
  local found
  found="$(find "$1" -maxdepth 1 -name '.loly-tmp-*' -print 2>/dev/null | head -n 1)"
  if [ -z "$found" ]; then ok; else fail "$2: left temporary $found"; fi
}

# jget FILE DOTTED_PATH -> scalar value (bool lowercased; null -> "")
jget() {
  python3 -c 'import json,sys
o=json.loads(open(sys.argv[1],encoding="utf-8").read().strip().splitlines()[-1])
for k in sys.argv[2].split("."):
    o = o[int(k)] if k.isdigit() else o.get(k)
if o is None: print("")
elif isinstance(o,bool): print("true" if o else "false")
else: print(o)' "$1" "$2" 2>/dev/null
}
expect_jget() {
  local got
  got="$(jget "$OUT" "$1")"
  if [ "$got" = "$2" ]; then ok; else fail "$3: $1 = $got, wanted $2"; fi
}

mkdir -p "$WORK/sub" "$WORK/bin"
cp "$FIX/text_64k.bin" "$WORK/in.bin"
cp "$FIX/dxt5_16k.bin" "$WORK/dxt.bin"
cp "$FIX/raw16_32k.bin" "$WORK/raw.bin"
cp "$FIX/mixed_64k.bin" "$WORK/mixed.bin"
cp "$FIX/zero_16k.bin" "$WORK/zero.bin"

# --------------------------------------------------------------------------
# 1. Help, version, no-argument banners
# --------------------------------------------------------------------------
run_bin --help
expect_rc 0 "loly --help"
expect_out_has "legacy compatibility" "loly --help compat section"
expect_out_has "loly compat pack" "loly --help compat usage"

run_bin --version
expect_rc 0 "loly --version"
expect_out_has "compat: native legacy" "loly --version compat capability"

run_bin compat --help
expect_rc 0 "compat --help"
expect_out_has "loly compat pack" "compat --help usage"
expect_out_has "CLS.ini" "compat --help CLS.ini"
expect_out_has "argv[0] aliases" "compat --help aliases"

run_bin compat --version
expect_rc 0 "compat --version"
expect_out_has "loly-compat" "compat --version text"

run_bin compat pack
expect_rc 0 "compat pack no args banner"
expect_out_has "pack mode" "compat pack banner"

run_bin compat unpack
expect_rc 0 "compat unpack no args banner"
expect_out_has "unpack mode" "compat unpack banner"

run_bin compat
expect_rc 0 "compat no args"
expect_out_has "legacy compatibility layer" "compat no args help"

# --------------------------------------------------------------------------
# 2. Packer option mapping (via --print-json, no files written)
# --------------------------------------------------------------------------
run_bin compat pack --print-json -mt1 -d16m "$WORK/in.bin" "$WORK/map1.lolz"
expect_rc 0 "pack mapping basic"
expect_jget "mode" "pack" "pack json mode"
expect_jget "pack_config.dict_mb" "16" "pack -d16m dict"
expect_jget "pack_config.threads" "1" "pack -mt1 threads"
expect_out_has '"--dict=16M"' "pack argv dict"
expect_out_has '"--threads=1"' "pack argv threads"
expect_out_has '"-f"' "pack legacy overwrite default"
expect_out_has '"--output"' "pack argv output"
expect_out_has '"--"' "pack argv terminator"
expect_out_lacks '"--lmode=' "pack default lmode not emitted"
expect_absent "$WORK/map1.lolz" "pack print-json does not write"

run_bin compat pack --print-json -mt2 -d32m -mtt1 -mtb16m -tt8 -oh13 -os7 \
  -fba128 -fbb64 -ldmf1 -ldl9 -lde1 -ldc2 -dt1 "$WORK/in.bin" "$WORK/map2.lolz"
expect_rc 0 "pack mapping full"
expect_jget "pack_config.block_mb" "16" "full -mtb16m"
expect_jget "pack_config.lmode" "1" "full -mtt1"
expect_jget "pack_config.threads" "2" "full -mt2"
expect_jget "pack_config.parser_paths" "8" "full -tt8"
expect_jget "pack_config.ldmf" "0" "full mtt1 forces ldmf off"
expect_jget "pack_config.ldl" "9" "full -ldl9"
expect_jget "pack_config.lde" "1" "full -lde1"
expect_jget "pack_config.ldc" "2" "full -ldc2"
expect_jget "pack_config.detect" "1" "full -dt1"
expect_jget "pack_config.oh" "13" "full -oh13"
expect_jget "pack_config.os" "7" "full -os7"
expect_jget "pack_config.fbb" "64" "full -fbb64"
expect_out_has '"--lmode=1"' "full argv lmode"
expect_out_has '"--ldmf=off"' "full argv ldmf off"
expect_out_has '"--fbb=64"' "full argv fbb"
expect_out_lacks '"--fba=128"' "fbb clears fba in argv"

run_bin compat pack --print-json -fbb64 -fba128 "$WORK/in.bin" "$WORK/o"
expect_rc 0 "fba after fbb"
expect_out_has '"--fba=128"' "fba last wins"
expect_out_lacks '"--fbb=' "fbb cleared"

for spec in "-d24m:16" "-d4096m:2032" "-d16m:16"; do
  tok="${spec%%:*}"; want="${spec##*:}"
  run_bin compat pack --print-json "$tok" "$WORK/in.bin" "$WORK/o"
  expect_rc 0 "dict clamp $tok"
  expect_jget "pack_config.dict_mb" "$want" "dict clamp $tok"
done

for spec in "-mtb33m:32" "-mtb2m:2" "-mtb1024m:512" "-mtb512m:512"; do
  tok="${spec%%:*}"; want="${spec##*:}"
  run_bin compat pack --print-json "$tok" "$WORK/in.bin" "$WORK/o"
  expect_rc 0 "block clamp $tok"
  expect_jget "pack_config.block_mb" "$want" "block clamp $tok"
done

for spec in "-mt0:16" "-mt17:16" "-mt3:3" "-mt16:16"; do
  tok="${spec%%:*}"; want="${spec##*:}"
  run_bin compat pack --print-json "$tok" "$WORK/in.bin" "$WORK/o"
  expect_rc 0 "threads clamp $tok"
  expect_jget "pack_config.threads" "$want" "threads clamp $tok"
done

run_bin compat pack --print-json -os13 "$WORK/in.bin" "$WORK/o"
expect_rc 0 "-os13 clamp"
expect_jget "pack_config.os" "12" "-os13 clamps to default oh"

run_bin compat pack --print-json -oh14 -os13 "$WORK/in.bin" "$WORK/o"
expect_rc 0 "-oh14 -os13"
expect_jget "pack_config.os" "13" "-oh14 keeps -os13"

run_bin compat pack --print-json -oh14 -os-5 "$WORK/in.bin" "$WORK/o"
expect_rc 0 "-os negative"
expect_jget "pack_config.os" "14" "-os negative becomes oh"

run_bin compat pack --print-json -ldl4 "$WORK/in.bin" "$WORK/o"
expect_rc 0 "-ldl4 wrap"
expect_jget "pack_config.ldl" "12" "-ldl4 wraps to 12"

run_bin compat pack --print-json -lde5 -ldc12 "$WORK/in.bin" "$WORK/o"
expect_rc 0 "-lde/-ldc clamp"
expect_jget "pack_config.lde" "2" "-lde5 clamps 2"
expect_jget "pack_config.ldc" "9" "-ldc12 clamps 9"

run_bin compat pack --print-json -dt0 "$WORK/in.bin" "$WORK/o"
expect_rc 0 "-dt0"
expect_jget "pack_config.detect" "0" "-dt0 detect off"

run_bin compat pack --print-json -dto0 -dta0 -dtm0 -dtf0 -dtd0 "$WORK/in.bin" "$WORK/o"
expect_rc 0 "all dt subflags off"
expect_jget "pack_config.detect" "0" "all dt subflags force detect off"

run_bin compat pack --print-json -dtw0 "$WORK/in.bin" "$WORK/o"
expect_rc 0 "-dtw0 tolerated"
expect_jget "pack_config.detect" "1" "-dtw0 keeps detect on"

run_bin compat pack --print-json -mtt0:mt3:d64m "$WORK/in.bin" "$WORK/o"
expect_rc 0 "colon token"
expect_jget "pack_config.lmode" "0" "colon token atoi truncation"
expect_out_has '":"' "colon warning recorded"
expect_out_has 'truncates at atoi' "colon warning text"

run_bin compat pack --print-json -m=lolz:mtt0:mt3:d64m "$WORK/in.bin" "$WORK/o"
expect_rc 0 "FreeArc -m= ignored"
expect_out_has 'FreeArc method syntax' "FreeArc -m= warning"
expect_out_lacks '"--lmode=' "FreeArc -m= emits no switches"

run_bin compat pack --print-json -pc2 -cm0 -dm34 -gm01 -al1 -x2 -ac1 \
  -mc128 -bc4 -bm4 -blo8 -bll8 -blr4 -lm0 -rt0 -trace -zzz -q1 \
  "$WORK/in.bin" "$WORK/o"
expect_rc 0 "unmapped legacy tokens accepted"
expect_jget "pack_config.unmapped.cm" "0" "unmapped -cm0 recorded"
expect_jget "pack_config.unmapped.pc" "2" "unmapped -pc2 recorded"
expect_out_has '"-trace"' "unknown -trace recorded ignored"
expect_out_has '"-zzz"' "unknown -zzz recorded ignored"
expect_out_lacks '"--cm=' "unmapped tokens emit no mapped switch"

run_bin compat pack -d "$WORK/in.bin" "$WORK/o"
expect_rc 2 "short option -d rejected"
expect_err_has "shorter than 3" "short option message"

run_bin compat pack -x "$WORK/in.bin" "$WORK/o"
expect_rc 2 "short option -x rejected"

run_bin compat pack --print-command -mt1 -d16m "$WORK/in.bin" "$WORK/printout.lolz"
expect_rc 0 "pack --print-command"
expect_out_has " a " "print-command a"
expect_out_has "--dict=16M" "print-command dict"
expect_out_has "--output $WORK/printout.lolz" "print-command output"
expect_absent "$WORK/printout.lolz" "print-command does not write"

run_bin compat pack --level=9 --print-json "$WORK/in.bin" "$WORK/o"
expect_rc 0 "pack print-json invalid level tolerated"
run_bin compat pack --level=9 "$WORK/in.bin" "$WORK/o"
expect_rc 2 "pack --level=9 rejected on run"

# --------------------------------------------------------------------------
# 3. File-mode pack/unpack round-trips (modern loly x as reference)
# --------------------------------------------------------------------------
run_bin compat pack -mt1 -d16m "$WORK/in.bin" "$WORK/p1.lolz"
expect_rc 0 "pack basic"
expect_out_has "1 file(s)  1 ok  0 error(s)" "pack summary"
expect_no_temps "$WORK" "pack basic"
run_bin x -q -f --max-output=0 --output "$WORK/p1.out" -- "$WORK/p1.lolz"
expect_rc 0 "modern x compat pack"
expect_same "$WORK/in.bin" "$WORK/p1.out" "modern x byte-exact"
run_bin compat unpack "$WORK/p1.lolz" "$WORK/p1.unp"
expect_rc 0 "compat unpack basic"
expect_out_has "1 file(s)  1 ok  0 error(s)" "unpack summary"
expect_same "$WORK/in.bin" "$WORK/p1.unp" "compat unpack byte-exact"
expect_no_temps "$WORK" "compat unpack"

run_bin compat pack -mtt0 -mt3 -d64m "$WORK/dxt.bin" "$WORK/p2.lolz"
expect_rc 0 "pack FreeArc tokens dxt"
run_bin x -q -f --max-output=0 --output "$WORK/p2.out" -- "$WORK/p2.lolz"
expect_rc 0 "modern x FreeArc pack"
expect_same "$WORK/dxt.bin" "$WORK/p2.out" "FreeArc pack byte-exact"
run_bin compat unpack "$WORK/p2.lolz" "$WORK/p2.unp"
expect_rc 0 "compat unpack dxt"
expect_same "$WORK/dxt.bin" "$WORK/p2.unp" "dxt unpack byte-exact"

run_bin compat pack -mt2 -d32m -mtt0 -mtb16m -tt8 -oh13 -os7 \
  -fba128 -fbb64 -ldmf1 -ldl9 -lde1 -ldc2 -dt1 "$WORK/raw.bin" "$WORK/p3.lolz"
expect_rc 0 "pack full mapped set"
run_bin x -q -f --max-output=0 --output "$WORK/p3.out" -- "$WORK/p3.lolz"
expect_rc 0 "modern x full mapped"
expect_same "$WORK/raw.bin" "$WORK/p3.out" "full mapped byte-exact"

run_bin compat pack -mt1 -d16m -mtt1 "$WORK/mixed.bin" "$WORK/p4.lolz"
expect_rc 0 "pack mtt1"
run_bin compat unpack "$WORK/p4.lolz" "$WORK/p4.unp"
expect_rc 0 "compat unpack mtt1"
expect_same "$WORK/mixed.bin" "$WORK/p4.unp" "mtt1 unpack byte-exact"

run_bin compat pack -mt1 -d16m -ldmf0 -dt0 -pc2 -cm0 -dm34 -gm01 \
  -al1 -x0 -ac1 -mc128 -trace -zzz "$WORK/zero.bin" "$WORK/p5.lolz"
expect_rc 0 "pack ldmf0 dt0 unmapped"
run_bin compat unpack "$WORK/p5.lolz" "$WORK/p5.unp"
expect_rc 0 "unpack ldmf0 dt0"
expect_same "$WORK/zero.bin" "$WORK/p5.unp" "ldmf0 dt0 byte-exact"

run_bin compat pack --no-verify -mt1 -d16m "$WORK/in.bin" "$WORK/p6.lolz"
expect_rc 0 "pack --no-verify"
run_bin x -q -f --max-output=0 --output "$WORK/p6.out" -- "$WORK/p6.lolz"
expect_rc 0 "decode --no-verify pack"
expect_same "$WORK/in.bin" "$WORK/p6.out" "--no-verify pack decodes"

run_bin compat pack --no-sync --quiet -mt1 -d16m "$WORK/in.bin" "$WORK/p7.lolz"
expect_rc 0 "pack --no-sync --quiet"
expect_out_empty "pack --quiet stdout empty"
expect_exists "$WORK/p7.lolz" "pack --quiet output exists"

# Optional Python reference decoder check (independent decoder).
if [ -f "$ROOT/tools/ref/lolz_refdec.py" ]; then
  run_path python3 -I "$ROOT/tools/ref/lolz_refdec.py" "$WORK/p1.lolz" "$WORK/p1.ref"
  expect_rc 0 "python refdec compat pack"
  expect_same "$WORK/in.bin" "$WORK/p1.ref" "refdec byte-exact"
fi

# --------------------------------------------------------------------------
# 4. Overwrite, paths, errors, option overrides
# --------------------------------------------------------------------------
run_bin compat pack -mt1 -d16m "$WORK/in.bin" "$WORK/p1.lolz"
expect_rc 0 "legacy overwrite pack existing"
printf 'stale content\n' > "$WORK/p1.unp"
run_bin compat unpack "$WORK/p1.lolz" "$WORK/p1.unp"
expect_rc 0 "legacy overwrite unpack existing"
expect_same "$WORK/in.bin" "$WORK/p1.unp" "unpack overwrote stale output"

run_bin compat pack --no-overwrite -mt1 -d16m "$WORK/in.bin" "$WORK/p1.lolz"
expect_rc 1 "pack --no-overwrite existing"
expect_err_has "already exists" "pack --no-overwrite message"
run_bin compat unpack --no-overwrite "$WORK/p1.lolz" "$WORK/p1.unp"
expect_rc 1 "unpack --no-overwrite existing"
expect_err_has "already exists" "unpack --no-overwrite message"
expect_same "$WORK/in.bin" "$WORK/p1.unp" "no-overwrite keeps existing output"

mkdir -p "$WORK/space dir"
cp "$FIX/text_64k.bin" "$WORK/space dir/in file name.bin"
( cd "$WORK/space dir" && "$BIN" compat pack -mt1 -d16m "in file name.bin" "out file.lolz" ) >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "relative paths with spaces pack"
( cd "$WORK/space dir" && "$BIN" compat unpack "out file.lolz" "restored file.bin" ) >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "relative paths with spaces unpack"
expect_same "$WORK/space dir/in file name.bin" "$WORK/space dir/restored file.bin" "space paths byte-exact"

cp "$FIX/text_64k.bin" "$WORK/sub/abs-in.bin"
run_path "$BIN" compat pack "$WORK/sub/abs-in.bin" "$WORK/sub/abs-out.lolz"
# (run from current dir; absolute paths)
expect_rc 0 "absolute input/output pack"
run_path "$BIN" compat unpack "$WORK/sub/abs-out.lolz" "$WORK/sub/abs-restored.bin"
expect_rc 0 "absolute input/output unpack"
expect_same "$WORK/sub/abs-in.bin" "$WORK/sub/abs-restored.bin" "absolute paths byte-exact"

cp "$FIX/text_64k.bin" "$WORK/sub/-weird.bin"
( cd "$WORK/sub" && "$BIN" compat pack -mt1 -d16m -- "-weird.bin" "dash.lolz" ) >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "dash-leading input after --"
expect_exists "$WORK/sub/dash.lolz" "dash pack output"
cp "$WORK/sub/dash.lolz" "$WORK/sub/-stream.lolz"
( cd "$WORK/sub" && "$BIN" compat unpack -- "-stream.lolz" "dash-restored.bin" ) >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "dash-leading input after -- unpack"
expect_same "$WORK/sub/-weird.bin" "$WORK/sub/dash-restored.bin" "dash unpack byte-exact"

run_bin compat pack -mt1 -d16m "$WORK/missing.bin" "$WORK/missing.lolz"
expect_rc 1 "missing input"
expect_err_has "file not found" "missing input message"
expect_absent "$WORK/missing.lolz" "missing input no output"

cp "$FIX/text_64k.bin" "$WORK/same.bin"
cp "$WORK/same.bin" "$WORK/same.before"
run_bin compat pack -mt1 -d16m "$WORK/same.bin" "$WORK/same.bin"
expect_rc 1 "output equals input"
expect_err_has "overwrite input" "output equals input message"
expect_same "$WORK/same.before" "$WORK/same.bin" "output equals input untouched"

mkdir -p "$WORK/outdir"
run_bin compat pack -mt1 -d16m "$WORK/in.bin" "$WORK/outdir"
expect_rc 1 "output directory rejected"
expect_err_has "is a directory" "output directory message"

run_bin compat pack "$WORK/in.bin"
expect_rc 2 "pack missing output"
expect_err_has "missing output" "pack missing output message"
run_bin compat package "$WORK/in.bin" "$WORK/o"
expect_rc 2 "unknown command-like positional count"
run_bin compat unpack "$WORK/in.bin" "$WORK/o" extra
expect_rc 2 "too many positionals"

printf 'not a lolz stream\n' > "$WORK/bad.lolz"
run_bin compat unpack "$WORK/bad.lolz" "$WORK/bad.out"
expect_rc 1 "malformed stream clean failure"
expect_absent "$WORK/bad.out" "malformed stream no output"
expect_no_temps "$WORK" "malformed stream no temps"

run_bin compat unpack -unknownopt -x "$WORK/p1.lolz" "$WORK/unk.out"
expect_rc 0 "unpack unknown options tolerated"
expect_same "$WORK/in.bin" "$WORK/unk.out" "unknown option unpack byte-exact"

run_bin compat unpack --quiet "$WORK/p1.lolz" "$WORK/q.out"
expect_rc 0 "unpack --quiet"
expect_out_empty "unpack --quiet stdout empty"
expect_same "$WORK/in.bin" "$WORK/q.out" "unpack --quiet output"

run_bin compat unpack --max-output=1K "$WORK/p1.lolz" "$WORK/cap.out"
expect_rc 1 "unpack max-output too small"
expect_err_has "max" "unpack max-output error"
expect_absent "$WORK/cap.out" "unpack max-output no output"
run_bin compat unpack --max-output=1M "$WORK/p1.lolz" "$WORK/cap2.out"
expect_rc 0 "unpack max-output 1M"
expect_same "$WORK/in.bin" "$WORK/cap2.out" "unpack max-output 1M output"
run_bin compat unpack --max-output=bogus "$WORK/p1.lolz" "$WORK/cap3.out"
expect_rc 2 "unpack max-output bogus"
run_bin compat unpack --max-output=0 "$WORK/p1.lolz" "$WORK/cap4.out"
expect_rc 0 "unpack max-output 0"

run_bin compat unpack --threads=2 "$WORK/p1.lolz" "$WORK/thr.out"
expect_rc 0 "unpack --threads=2"
expect_same "$WORK/in.bin" "$WORK/thr.out" "unpack --threads output"
run_bin compat unpack --threads=0 "$WORK/p1.lolz" "$WORK/thr2.out"
expect_rc 2 "unpack --threads=0 rejected"
run_bin compat unpack --threads=257 "$WORK/p1.lolz" "$WORK/thr3.out"
expect_rc 2 "unpack --threads=257 rejected"

run_bin compat pack --verbose -mt1 -d16m --print-json "$WORK/in.bin" "$WORK/verbose.lolz"
expect_rc 0 "pack --verbose --print-json"
run_bin compat pack --verbose -mt1 -d16m "$WORK/in.bin" "$WORK/verbose.lolz"
expect_rc 0 "pack --verbose"
# --verbose stderr has the mapped config line
if grep -Fq "mapped config" "$ERR"; then ok; else fail "verbose mapped config on stderr"; fi
run_bin compat pack --no-overwrite --no-verify --no-sync --quiet --level=2 \
  --print-json "$WORK/in.bin" "$WORK/flags.lolz"
expect_rc 0 "pack compat flags json"
expect_out_has '"--level=2"' "pack --level argv"
expect_out_has '"--no-verify"' "pack --no-verify argv"
expect_out_has '"--no-sync"' "pack --no-sync argv"
expect_out_has '"-q"' "pack --quiet argv"
expect_out_lacks '"-f"' "pack --no-overwrite omits -f"

run_bin compat unpack --print-command -Bufsize=1m "$WORK/p1.lolz" "$WORK/o"
expect_rc 0 "unpack --print-command"
expect_out_has " x " "unpack print-command x"
expect_out_has "--max-output=0" "unpack print-command max-output=0"
expect_out_has "--output" "unpack print-command output"

# --------------------------------------------------------------------------
# 5. CLS.ini discovery, parsing, overrides; argv[0] aliases; transfer mode
# --------------------------------------------------------------------------
APP="$WORK/app"
mkdir -p "$APP"
cat > "$APP/CLS.ini" <<'EOF'
[Srep]
Bufsize=24m
transfer_ReadBufSize=512k
transfer_WriteBufSize=512k
Memory=80%-512m
TempPath=.\

[lolz]
Bufsize=512k
transfer_ReadBufSize=512k
transfer_WriteBufSize=512k
MaxThreadsUsage=75%
MaxMemoryUsage=75%
ldmfTempPath=.\
ldmfMaxMemoryUsage=32m
ldmfDeleteTmp=0
EOF
ln -s "$BIN" "$APP/cls-lolz_x64.exe"
ln -s "$BIN" "$APP/cls-lolz_x86.exe"
ln -s "$BIN" "$APP/lolz_x64.exe"
ln -s "$BIN" "$APP/loly-compat"

run_path "$APP/lolz_x64.exe" -mt1 -d16m "$WORK/in.bin" "$WORK/alias.lolz"
expect_rc 0 "argv0 alias lolz_x64.exe pack"
expect_out_has "1 file(s)  1 ok  0 error(s)" "alias pack summary"
run_path "$APP/cls-lolz_x64.exe" "$WORK/alias.lolz" "$WORK/alias.out"
expect_rc 0 "argv0 alias cls-lolz_x64.exe unpack"
expect_same "$WORK/in.bin" "$WORK/alias.out" "alias unpack byte-exact"
run_path "$APP/cls-lolz_x86.exe" "$WORK/alias.lolz" "$WORK/alias86.out"
expect_rc 0 "argv0 alias cls-lolz_x86.exe unpack"
expect_same "$WORK/in.bin" "$WORK/alias86.out" "x86 alias unpack byte-exact"

run_path "$APP/lolz_x64.exe"
expect_rc 0 "alias no-arg banner"
expect_out_has "pack mode" "alias pack banner"
run_path "$APP/loly-compat" --print-json unpack "$WORK/alias.lolz" "$WORK/o"
expect_rc 0 "loly-compat alias subcommand"

# CLS.ini next to invoked symlink is discovered (source path + shipped values).
run_path "$APP/cls-lolz_x64.exe" --print-json "$WORK/alias.lolz" "$WORK/alsout"
expect_rc 0 "alias CLS.ini json"
expect_jget "cls_ini.source" "$APP/CLS.ini" "CLS.ini discovered beside argv0 symlink"
expect_jget "cls_ini.values.Bufsize" "524288" "shipped [lolz] Bufsize"
expect_jget "cls_ini.values.transfer_ReadBufsize" "524288" "shipped ReadBufsize"
expect_jget "cls_ini.values.transfer_WriteBufsize" "524288" "shipped WriteBufsize"
expect_jget "cls_ini.values.ldmfDeleteTmp" "false" "shipped ldmfDeleteTmp=0"
expect_jget "cls_ini.values.ldmfTempPath" '.\' "shipped ldmfTempPath normalized"

run_env "LOLY_COMPAT_MEM_AVAIL=104857600" "$APP/cls-lolz_x64.exe" --print-json \
  -Bufsize=1m -transfer_WriteBufSize=256k -MaxThreadsUsage=50% \
  -ldmfTempPath=/tmp/x -ldmfDeleteTmp=1 "$WORK/alias.lolz" "$WORK/ovout"
expect_rc 0 "CLS CLI overrides json"
expect_jget "cls_ini.values.Bufsize" "1048576" "override -Bufsize=1m"
expect_jget "cls_ini.values.transfer_WriteBufsize" "262144" "override capital-S"
expect_jget "cls_ini.values.ldmfDeleteTmp" "true" "override -ldmfDeleteTmp=1"
expect_jget "cls_ini.values.ldmfTempPath" '/tmp/x\' "override ldmfTempPath slash appended"
expect_jget "overrides.Bufsize" "1m" "overrides json entry"

run_path "$APP/cls-lolz_x64.exe" -Bufsize512k -transfer_ReadBufsize=256k \
  --print-json "$WORK/alias.lolz" "$WORK/ovout2"
expect_rc 0 "CLS attached overrides without equals"
expect_jget "cls_ini.values.Bufsize" "524288" "-Bufsize512k"
expect_jget "cls_ini.values.transfer_ReadBufsize" "262144" "-transfer_ReadBufsize=256k"

run_path "$APP/cls-lolz_x64.exe" -Bufsize=1m -transfer_WriteBufSize=256k \
  -MaxThreadsUsage=50% -ldmfTempPath=/tmp/x -ldmfDeleteTmp=1 \
  "$WORK/alias.lolz" "$WORK/ovfile.out"
expect_rc 0 "unpack with CLS overrides succeeds"
expect_same "$WORK/in.bin" "$WORK/ovfile.out" "CLS override unpack byte-exact"

# Floors and caps.
run_env "LOLY_COMPAT_MEM_AVAIL=104857600" "$APP/cls-lolz_x64.exe" --print-json \
  -Bufsize=1k -transfer_ReadBufsize=1 -transfer_WriteBufsize=1g \
  -MaxMemoryUsage=75% -ldmfMaxMemoryUsage=1% "$WORK/alias.lolz" "$WORK/floors.out"
expect_rc 0 "CLS floors json"
expect_jget "cls_ini.values.Bufsize" "524288" "Bufsize floor 512K"
expect_jget "cls_ini.values.transfer_ReadBufsize" "65536" "Read floor 64K"
expect_jget "cls_ini.values.transfer_WriteBufsize" "1073741824" "Write 1g"
expect_jget "cls_ini.values.MaxMemoryUsage" "78643200" "MaxMemoryUsage 75% of env base"
expect_jget "cls_ini.values.ldmfMaxMemoryUsage" "33554432" "ldmfMaxMemoryUsage floor 32M"
run_env "LOLY_COMPAT_MEM_AVAIL=104857600" "$APP/cls-lolz_x64.exe" --print-json \
  -Bufsize=1g "$WORK/alias.lolz" "$WORK/cap.out"
expect_rc 0 "Bufsize cap json"
expect_jget "cls_ini.values.Bufsize" "268435456" "Bufsize capped 256M"

# Section derivation from cls-<method> name, --cls-ini explicit, env path, cwd fallback.
cat > "$WORK/other.ini" <<'EOF'
[lolz]
Bufsize=512k
[other]
Bufsize=2m
ldmfDeleteTmp=0
EOF
cp "$WORK/other.ini" "$APP/CLS.ini"
ln -s "$BIN" "$APP/cls-other_x64.exe"
run_path "$APP/cls-other_x64.exe" --print-json "$WORK/alias.lolz" "$WORK/sec.out"
expect_rc 0 "derived section json"
expect_jget "cls_ini.values.Bufsize" "2097152" "section [other] Bufsize"

run_path "$APP/cls-lolz_x64.exe" --cls-ini="$WORK/other.ini" --section=other \
  --print-json "$WORK/alias.lolz" "$WORK/sec2.out"
expect_rc 0 "explicit --cls-ini and --section"
expect_jget "cls_ini.source" "$WORK/other.ini" "explicit cls-ini source"
expect_jget "cls_ini.values.Bufsize" "2097152" "explicit section value"

run_env "LOLY_COMPAT_CLS_INI=$WORK/other.ini" "$APP/cls-lolz_x64.exe" \
  --print-json "$WORK/alias.lolz" "$WORK/sec3.out"
expect_rc 0 "LOLY_COMPAT_CLS_INI env"
expect_jget "cls_ini.source" "$WORK/other.ini" "env cls-ini source"
expect_jget "cls_ini.values.Bufsize" "524288" "default lolz section from env ini"

mkdir -p "$WORK/cwdini"
cat > "$WORK/cwdini/CLS.ini" <<'EOF'
[lolz]
Bufsize=512k
ldmfDeleteTmp=1
EOF
( cd "$WORK/cwdini" && "$BIN" compat unpack --print-json --exe-path "/nonexistent/dir/cls-lolz_x64.exe" "$WORK/alias.lolz" "$WORK/cwd.out" ) >"$OUT" 2>"$ERR"
RC=$?
expect_rc 0 "cwd CLS.ini fallback"
expect_out_has "$WORK/cwdini/CLS.ini" "cwd CLS.ini source"
expect_jget "cls_ini.values.ldmfDeleteTmp" "true" "cwd CLS.ini value"

# Missing/empty CLS.ini falls back to defaults.
printf '' > "$WORK/empty.ini"
run_env "LOLY_COMPAT_MEM_AVAIL=104857600" "$BIN" compat unpack --print-json \
  --cls-ini="$WORK/empty.ini" "$WORK/alias.lolz" "$WORK/def.out"
expect_rc 0 "empty CLS.ini defaults"
expect_jget "cls_ini.source" "" "empty ini source null"
expect_jget "cls_ini.values.Bufsize" "1048576" "default Bufsize 1024k"
expect_jget "cls_ini.values.ldmfDeleteTmp" "true" "default ldmfDeleteTmp true"

# CLS transfer mode detection / refusal.
run_path "$APP/cls-lolz_x86.exe" e - - -idx=07
expect_rc 1 "CLS transfer refusal exit 1"
expect_err_has "CLS transfer" "CLS transfer refusal message"
run_path "$APP/cls-lolz_x64.exe" --print-command e - - -idx=07
expect_rc 0 "CLS transfer --print-command"
expect_out_has "base=cls-lolz" "CLS transfer base"
expect_out_has "section=lolz" "CLS transfer section"
expect_out_has "idx=07" "CLS transfer idx"
expect_out_has "dir=e" "CLS transfer dir"
run_path "$APP/cls-lolz_x64.exe" --print-json d - - -idx=12
expect_rc 0 "CLS transfer --print-json"
expect_jget "mode" "cls-transfer" "CLS json mode"
expect_jget "suffix" "12" "CLS json suffix"
expect_jget "direction" "d" "CLS json direction"
expect_jget "placeholders" "2" "CLS json placeholders"
expect_jget "base" "cls-lolz" "CLS json base"
expect_jget "section" "lolz" "CLS json section"
run_bin compat unpack d - - -idx=12
expect_rc 1 "compat unpack CLS invocation refused"
run_bin compat cls e - - -idx=09
expect_rc 1 "compat cls subcommand refused"

# Simulated FreeArc packcmd/unpackcmd using the alias.
run_path "$APP/lolz_x64.exe" -mtt0 -mt3 -d64m "$WORK/mixed.bin" "$WORK/arcpacked.tmp"
expect_rc 0 "simulated FreeArc packcmd"
run_path "$APP/cls-lolz_x64.exe" "$WORK/arcpacked.tmp" "$WORK/arcdata.tmp"
expect_rc 0 "simulated FreeArc unpack via alias"
expect_same "$WORK/mixed.bin" "$WORK/arcdata.tmp" "FreeArc round-trip byte-exact"

# --------------------------------------------------------------------------
# Optional Wine oracle checks (skipped when Wine/reference are unavailable)
# --------------------------------------------------------------------------
if command -v wine >/dev/null 2>&1 && [ -f "$REF/unpack/cls-lolz_x64.exe" ] && [ -x "$ORACLE" ]; then
  run_path "$ORACLE" unpack "$WORK/alias.lolz" "$WORK/oracle.out"
  expect_rc 0 "oracle unpack compat pack"
  expect_same "$WORK/in.bin" "$WORK/oracle.out" "oracle decodes compat pack byte-exact"
  run_path "$ORACLE" pack "$WORK/mixed.bin" "$WORK/orig.lolz" -mt1 -d16m
  expect_rc 0 "oracle pack for compat unpack"
  run_path "$BIN" compat unpack "$WORK/orig.lolz" "$WORK/orig.out"
  expect_rc 0 "compat unpack oracle pack"
  expect_same "$WORK/mixed.bin" "$WORK/orig.out" "compat unpack oracle stream byte-exact"
else
  echo "compat_smoke: oracle checks skipped (wine or reference package unavailable)"
fi

if [ "$FAILS" -ne 0 ]; then
  echo "compat_smoke: $FAILS of $CHECKS checks failed" >&2
  exit 1
fi
echo "compat_smoke: $CHECKS checks passed"
exit 0
