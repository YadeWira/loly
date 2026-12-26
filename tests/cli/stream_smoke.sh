#!/bin/bash
# The streaming encoder writes what the in-memory one writes.  LOLY_ENC_STREAM
# forces either (full CLI only); the inputs are larger than the window of a
# 16M dictionary with 2M blocks, so that it slides.
# Usage: tests/cli/stream_smoke.sh [path-to-loly]
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BIN="${1:-$ROOT/build/loly}"
if [ "${BIN#/}" = "$BIN" ]; then
  BIN="$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")"
fi
[ -x "$BIN" ] || { echo "stream_smoke: $BIN not built; run make first" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/loly-stream.XXXXXX")" || exit 1
trap 'rm -rf "$WORK"' EXIT
cd "$WORK" || exit 1

CHECKS=0
FAILS=0

# Zeros with repeats just inside and far outside the dictionary, and a run of
# incompressible data with text after it.
python3 -I - <<'PY'
import random
r = random.Random(7)
M = 1 << 20
def words(n):
    w = [bytes(r.choices(b"abcdefgh", k=r.randrange(2, 9))) for _ in range(300)]
    return b" ".join(r.choices(w, k=n // 5))[:n]
a = r.randbytes(60000) + words(60000)
out = bytearray(a)
for gap in (16 * M - len(a) - 33, 16 * M - len(a) + 70, 40000):
    out += bytes(gap) + a
out += r.randbytes(3 * M) + words(200000) + bytes(2 * M) + a
open("in", "wb").write(out)
PY

# same ARGS...: both ways, from a file and from a pipe
same() {
  CHECKS=$((CHECKS + 1))
  if ! LOLY_ENC_STREAM=0 "$BIN" a -f -q --no-verify "$@" -o mem.lly in 2>err ||
     ! LOLY_ENC_STREAM=1 "$BIN" a -f -q --no-verify "$@" -o file.lly in 2>>err ||
     ! cat in | LOLY_ENC_STREAM=1 "$BIN" a -f -q --no-verify "$@" -o pipe.lly - 2>>err ||
     ! cmp -s mem.lly file.lly || ! cmp -s mem.lly pipe.lly; then
    FAILS=$((FAILS + 1))
    echo "FAIL: $* ($(head -c 300 err | tr '\n' ' '))" >&2
  fi
}

S="-d 16M -b 2M"
same -1 -th 1 $S
same -1 -th 2 $S --rolz
same -1 -th 2 $S --ldmf=on --ldmf-min-len=7
same -1 -th 3 $S --lmode=1

left=$(find . -name 'loly-enc-*' -o -name '.loly-tmp-*' | wc -l)
CHECKS=$((CHECKS + 1))
if [ "$left" -ne 0 ]; then
  FAILS=$((FAILS + 1))
  echo "FAIL: temporaries left behind" >&2
fi

if [ "$FAILS" -ne 0 ]; then
  echo "stream_smoke: $FAILS of $CHECKS checks failed" >&2
  exit 1
fi
echo "stream_smoke: $CHECKS checks passed"
