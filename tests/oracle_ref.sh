#!/bin/bash
# Verify that the committed (and optionally large) fixtures are reproducible
# with the original lolz v22c4b oracle under Wine.
#
# For each selected fixture the script:
#  1. checks the packed fixture's SHA-256 against manifest.tsv;
#  2. for source=oracle re-runs `oracle.sh pack <input> <out> <options>` from a
#     deterministic input and compares the packed SHA-256;
#     for source=mutation re-derives the bytes from the base fixture with
#     `gen_corpus.py --emit-fixture` and compares SHA-256;
#  3. for expect=exact (valid streams, plus trailing-bytes/missing-terminator
#     edge fixtures) runs `oracle.sh unpack <packed> <out>` and compares the
#     decoded bytes with the expected input.
#
# Malformed fixtures with expect=fail/safe are NOT unpacked here: the original
# decoder is known to page-fault/hang/return garbage on many of them (see
# docs/re/stream-format.md §6); the differential harness checks that our clean
# decoder fails safely instead.
#
# Usage:
#   tests/oracle_ref.sh [--quick] [--large] [--no-pack] [--no-unpack]
#                       [--fixtures-dir DIR] [--work-dir DIR] [--oracle PATH]
#                       [--filter REGEX]
# Env: LOLY_TEST_WORK (default large work dir), LOLY_ORACLE (default oracle.sh)
#
# Timing note: Wine startup is ~1.5 s for pack and ~2.7 s for unpack; a full
# core run (about 100 fixtures) takes several minutes because calls are
# serialized by oracle.sh's flock.  Use --quick for a fast subset.
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
FIXTURES_DIR="$SCRIPT_DIR/fixtures"
WORK_DIR="${LOLY_TEST_WORK:-/mnt/IA_LAB/agentes/loly/work/wp10/corpus}"
ORACLE="${LOLY_ORACLE:-$REPO_ROOT/tools/oracle/oracle.sh}"
GEN="$SCRIPT_DIR/gen_corpus.py"
QUICK=0
INCLUDE_LARGE=0
DO_PACK=1
DO_UNPACK=1
FILTER=""

while [ $# -gt 0 ]; do
  case "$1" in
    --quick) QUICK=1; shift ;;
    --large|--include-large|--all) INCLUDE_LARGE=1; shift ;;
    --no-pack) DO_PACK=0; shift ;;
    --no-unpack) DO_UNPACK=0; shift ;;
    --fixtures-dir) FIXTURES_DIR="$2"; shift 2 ;;
    --fixtures-dir=*) FIXTURES_DIR="${1#*=}"; shift ;;
    --work-dir) WORK_DIR="$2"; shift 2 ;;
    --work-dir=*) WORK_DIR="${1#*=}"; shift ;;
    --oracle) ORACLE="$2"; shift 2 ;;
    --oracle=*) ORACLE="${1#*=}"; shift ;;
    --filter) FILTER="$2"; shift 2 ;;
    --filter=*) FILTER="${1#*=}"; shift ;;
    -h|--help) sed -n '1,50p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

TSV="$FIXTURES_DIR/manifest.tsv"
[ -f "$TSV" ] || { echo "manifest.tsv not found: $TSV" >&2; exit 2; }
[ -x "$ORACLE" ] || { echo "oracle wrapper not executable: $ORACLE" >&2; exit 2; }
command -v python3 >/dev/null || { echo "python3 not found" >&2; exit 2; }
command -v sha256sum >/dev/null || { echo "sha256sum not found" >&2; exit 2; }

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/loly_oracle_ref.XXXXXX") || exit 2
trap 'rm -rf "$TMP_ROOT"' EXIT
mkdir -p "$TMP_ROOT/inputs" "$TMP_ROOT/work"

PASS=0
FAIL=0
SKIP=0
TOTAL=0

sha() { sha256sum "$1" | awk '{print $1}'; }

fail() {
  FAIL=$((FAIL + 1))
  echo "FAIL  $*"
}

materialize_input() {
  # $1 = input id, $2 = destination path; echoes sha on success
  local iid="$1" dest="$2" cache="$TMP_ROOT/inputs/$1.bin"
  if [ ! -f "$cache" ]; then
    if [ -f "$FIXTURES_DIR/inputs/$iid.bin" ]; then
      cp "$FIXTURES_DIR/inputs/$iid.bin" "$cache"
    else
      python3 -I "$GEN" --fixtures-dir "$FIXTURES_DIR" --work-dir "$WORK_DIR" \
        --emit-input "$iid" "$cache" >/dev/null || return 1
    fi
  fi
  cp "$cache" "$dest"
  sha "$dest"
}

line_no=0
while IFS=$'\x1e' read -r id tier kind expect oracle_unpack input input_size options source packed_root packed_path packed_size packed_sha expected_sha expected_size quick features notes; do
  line_no=$((line_no + 1))
  [ "$line_no" -eq 1 ] && continue   # header
  [ -z "$id" ] && continue
  if [ "$tier" = "large" ] && [ "$INCLUDE_LARGE" -eq 0 ]; then
    continue
  fi
  if [ "$QUICK" -eq 1 ] && [ "$quick" != "1" ]; then
    continue
  fi
  if [ -n "$FILTER" ]; then
    printf '%s\n' "$id" | grep -Eqi -- "$FILTER" || continue
  fi
  TOTAL=$((TOTAL + 1))

  if [ "$packed_root" = "fixtures" ]; then
    packed_file="$FIXTURES_DIR/$packed_path"
  else
    packed_file="$WORK_DIR/$packed_path"
  fi
  if [ ! -f "$packed_file" ]; then
    fail "$id: packed file missing: $packed_file"
    continue
  fi
  got_sha=$(sha "$packed_file")
  if [ "$got_sha" != "$packed_sha" ]; then
    fail "$id: committed packed sha256 mismatch ($got_sha != $packed_sha)"
    continue
  fi

  td=$(mktemp -d "$TMP_ROOT/work/case.XXXXXX")
  case_ok=1

  # Materialize expected input (also used to compare unpack output).
  input_sha=$(materialize_input "$input" "$td/expected.bin") || {
    fail "$id: could not materialize input $input"
    continue
  }
  if [ "$input_sha" != "$expected_sha" ]; then
    fail "$id: materialized input sha256 mismatch ($input_sha != $expected_sha)"
    case_ok=0
  fi

  if [ "$source" = "oracle" ]; then
    if [ "$DO_PACK" -eq 1 ]; then
      read -r -a opt_arr <<< "$options"
      cp "$td/expected.bin" "$td/in.bin"
      pack_timeout=90
      [ "$tier" = "large" ] && pack_timeout=240
      outlog="$td/pack.log"
      ( cd "$td" && timeout -k 5s "$pack_timeout" "$ORACLE" pack in.bin packed_repro.lolz "${opt_arr[@]}" ) >"$outlog" 2>&1
      rc=$?
      if [ "$rc" -ne 0 ] || [ ! -f "$td/packed_repro.lolz" ]; then
        fail "$id: oracle repack failed (rc=$rc, options='$options')"
        [ -s "$outlog" ] && tail -n 3 "$outlog" | sed 's/^/      /'
        case_ok=0
      else
        repro_sha=$(sha "$td/packed_repro.lolz")
        if [ "$repro_sha" != "$packed_sha" ]; then
          fail "$id: oracle repack sha256 differs ($repro_sha != $packed_sha)"
          case_ok=0
        fi
      fi
    fi
  elif [ "$source" = "mutation" ]; then
    if [ "$DO_PACK" -eq 1 ]; then
      python3 -I "$GEN" --fixtures-dir "$FIXTURES_DIR" --work-dir "$WORK_DIR" \
        --emit-fixture "$id" "$td/derived.lolz" >/dev/null 2>"$td/derive.err"
      rc=$?
      if [ "$rc" -ne 0 ] || [ ! -f "$td/derived.lolz" ]; then
        fail "$id: mutation replay failed (rc=$rc)"
        [ -s "$td/derive.err" ] && tail -n 2 "$td/derive.err" | sed 's/^/      /'
        case_ok=0
      else
        derived_sha=$(sha "$td/derived.lolz")
        if [ "$derived_sha" != "$packed_sha" ]; then
          fail "$id: derived bytes sha256 differs ($derived_sha != $packed_sha)"
          case_ok=0
        fi
      fi
    fi
  else
    fail "$id: unknown source '$source'"
    case_ok=0
  fi

  if [ "$DO_UNPACK" -eq 1 ] && [ "$expect" = "exact" ] && [ "$oracle_unpack" != "crash" ]; then
    cp "$packed_file" "$td/packed.lolz"
    unpack_timeout=90
    [ "$tier" = "large" ] && unpack_timeout=300
    ( cd "$td" && timeout -k 5s "$unpack_timeout" "$ORACLE" unpack packed.lolz out.bin ) >"$td/unpack.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then
      fail "$id: oracle unpack failed (rc=$rc)"
      [ -s "$td/unpack.log" ] && tail -n 3 "$td/unpack.log" | sed 's/^/      /'
      case_ok=0
    elif [ ! -f "$td/out.bin" ]; then
      fail "$id: oracle unpack exit 0 but no output file"
      case_ok=0
    elif ! cmp -s "$td/out.bin" "$td/expected.bin"; then
      fail "$id: oracle unpack output differs from expected input"
      case_ok=0
    fi
  fi

  if [ "$case_ok" -eq 1 ]; then
    PASS=$((PASS + 1))
    if [ "$oracle_unpack" = "crash" ]; then
      echo "PASS  $id ($kind/$expect, source=$source) [oracle unpack skipped: original decoder fails on this option/stream, see manifest notes]"
    else
      echo "PASS  $id ($kind/$expect, source=$source)"
    fi
  fi
done < <(tr '\t' '\036' < "$TSV")

echo "ORACLE_REF SUMMARY: $PASS/$TOTAL passed, $FAIL failed (quick=$QUICK large=$INCLUDE_LARGE pack=$DO_PACK unpack=$DO_UNPACK)"
[ "$FAIL" -eq 0 ]
