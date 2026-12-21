#!/bin/sh
# Self-test adapter: encode with the ORIGINAL lolz v22c4b packer via the
# Wine oracle wrapper (tools/oracle/oracle.sh pack).  For use as
# --encoder-cmd 'tests/encode/oracle_encoder_adapter.sh <in> <out>' to
# validate run_encode_diff.py PASS/FAIL logic before/alongside loly a.
#
# Usage: oracle_encoder_adapter.sh <in> <out> [extra lolz packer options...]
#
# Wine/packer notes:
#   * the original packer/decoder are invoked from a temp cwd with relative
#     filenames (Unix-absolute paths break the original decoder);
#   * default explicit options -mt1 -d16m -ldmf0 are used because the original
#     packer page-faults on 0-byte input with default ldmf1 settings; -ldmf0
#     lets it produce a valid tiny stream for empty input.  Override with
#     LOLY_ENCODE_ORACLE_OPTS='...' (space-separated).
#   * no reference binaries are stored in the repository; the wrapper locates
#     them via $LOLY_REF (default /mnt/IA_LAB/agentes/loly/ref).
set -eu

[ $# -ge 2 ] || {
  echo "usage: $0 <in> <out> [extra lolz packer options...]" >&2
  exit 2
}
in="$1"
out="$2"
shift 2

DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
ORACLE="${LOLY_ORACLE:-$DIR/tools/oracle/oracle.sh}"
[ -x "$ORACLE" ] || {
  echo "oracle wrapper not executable: $ORACLE" >&2
  exit 1
}
[ -f "$in" ] || {
  echo "input file not found: $in" >&2
  exit 1
}

td=$(mktemp -d "${TMPDIR:-/tmp}/loly-enc-adapter.XXXXXX") || exit 1
trap 'rm -rf "$td"' EXIT HUP INT TERM
cp "$in" "$td/in.bin"

opts="${LOLY_ENCODE_ORACLE_OPTS:--mt1 -d16m -ldmf0}"
# shellcheck disable=SC2086
if ! ( cd "$td" && "$ORACLE" pack in.bin out.lolz $opts "$@" ) \
    >"$td/stdout" 2>"$td/stderr"; then
  rc=$?
  [ -s "$td/stderr" ] && tail -n 5 "$td/stderr" >&2
  exit "$rc"
fi
if [ ! -f "$td/out.lolz" ]; then
  echo "oracle pack succeeded but produced no output file" >&2
  exit 1
fi

outdir=$(dirname -- "$out")
mkdir -p "$outdir"
cp "$td/out.lolz" "$out"
