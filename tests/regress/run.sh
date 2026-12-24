#!/bin/sh
# usage: tests/regress/run.sh [LOLY]   (default build/loly)
# Env: LOLY_ORACLE=tools/oracle/oracle.sh also checks new streams with Wine.
set -eu
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
LOLY=${1:-$DIR/../../build/loly}
case "$LOLY" in /*) ;; *) LOLY=$PWD/$LOLY ;; esac
T=$(mktemp -d "${TMPDIR:-/tmp}/loly-regress.XXXXXX")
trap 'rm -rf "${T:?}"' EXIT
fail() { echo "regress: FAIL $*" >&2; exit 1; }
decode() { # stream sha256
    "$LOLY" x -q -f -o "$T/out" "$DIR/$1.lolz" || fail "$1: decode"
    [ "$(sha256sum < "$T/out" | cut -d' ' -f1)" = "$2" ] || fail "$1: output"
}
decode orig_d64m_17m 5faef65c2d486b0af8b684f79e36712f8a08b99bd476083aa541711f01650826
decode tail_raw24 388ee5cac86665a228a53cfbd514aff716f2bec576b9c35562dee6eacde230e3
decode tail_dxt5 3e1cab1469a28370f33f57c5d23df07678cca0597d5bb6fcfb3af09dd9224537
decode straddle_copy d47785c55f630944237dda469d1f257c7cb71a95eea67ba32d3b70668ff9492e
decode rolz_mix e3ef7e563a3043a06537f3f8fd3779f67f3a940387f0a831a5cdca97a5680a60
decode rolz_raw e3ef7e563a3043a06537f3f8fd3779f67f3a940387f0a831a5cdca97a5680a60
decode rolz_cm0 8aecb4bb9c9234e53c0f347336f61af59ed45833e02f4c39512c072c6ad7b676
if "$LOLY" x -q -f -o "$T/out" "$DIR/rolz_bad_index.lolz" 2>/dev/null; then
    fail "rolz_bad_index: accepted"
fi
if "$LOLY" x -q -f -o "$T/out" "$DIR/cross_chunk.lolz" 2>/dev/null; then
    fail "cross_chunk: accepted"
fi
python3 -I "$DIR/gen_inputs.py" "$T"
if [ -n "${LOLY_ORACLE:-}" ]; then
    O=$(CDPATH= cd -- "$(dirname -- "$LOLY_ORACLE")" && pwd)/$(basename -- "$LOLY_ORACLE")
fi
for n in tail_raw24 tail_dxt5 straddle_copy; do
    "$LOLY" a -q -f --level=1 --ldmf=off --dict=16M -o "$T/$n.lolz" "$T/$n" ||
        fail "$n: encode"
    "$LOLY" x -q -f -o "$T/out" "$T/$n.lolz" || fail "$n: redecode"
    cmp -s "$T/$n" "$T/out" || fail "$n: roundtrip"
    if [ -n "${LOLY_ORACLE:-}" ]; then
        (cd "$T" && "$O" unpack "$n.lolz" "$n.orig") || fail "$n: oracle"
        cmp -s "$T/$n" "$T/$n.orig" || fail "$n: oracle output"
    fi
done

# the encoder's --rolz: roundtrip, rt=1 streams, and the original if asked
rolz() { # name input options...
    n=$1 f=$2
    shift 2
    "$LOLY" a -q -f --rolz "$@" -o "$T/$n.lolz" "$T/$f" || fail "$n: encode"
    # header byte 5, bits 3..4: rt
    [ $(($(od -An -tu1 -j5 -N1 "$T/$n.lolz") >> 3 & 3)) = 1 ] ||
        fail "$n: rt not set"
    "$LOLY" x -q -f -o "$T/out" "$T/$n.lolz" || fail "$n: redecode"
    cmp -s "$T/$f" "$T/out" || fail "$n: roundtrip"
    if [ -n "${LOLY_ORACLE:-}" ]; then
        (cd "$T" && "$O" unpack "$n.lolz" "$n.orig") || fail "$n: oracle"
        cmp -s "$T/$f" "$T/$n.orig" || fail "$n: oracle output"
    fi
}
rolz r1 rolz_mixed -1
rolz r2 rolz_mixed -2
rolz r3 rolz_mixed -3
rolz r3m rolz_mixed -3 --lmode=1 --block-size=2M -th 3
rolz r3t rolz_long -3 -th 3
rolz r4 rolz_mixed -4
rolz r1f rolz_far -1 --ldmf=on --dict=16M -th 1
# a match type that is in use makes the text smaller
"$LOLY" a -q -f -3 -o "$T/plain.lolz" "$T/rolz_long" || fail "plain: encode"
[ "$(wc -c < "$T/r3t.lolz")" != "$(wc -c < "$T/plain.lolz")" ] ||
    fail "rolz: no effect"
echo "regress: all checks passed"
