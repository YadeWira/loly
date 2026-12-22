#!/bin/sh
# Compare the loly_sha256 unit with sha256sum: every length 0..200 and a few
# larger random files, whole and in random-sized pieces.
#   usage: tests/sha256/sha256_smoke.sh [path/to/sha256_kat]
# RUN may name an emulator, e.g. RUN="qemu-x86_64 -cpu max".
set -eu
KAT=${1:-build/test-sha256/sha256_kat}
case "$KAT" in /*) ;; *) KAT=$PWD/$KAT ;; esac
RUN=${RUN:-}

if command -v sha256sum >/dev/null 2>&1; then
  SUM=sha256sum
else
  SUM="shasum -a 256"
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/loly-sha.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"

dd if=/dev/urandom of=pool bs=1024 count=300 2>/dev/null
n=0
while [ "$n" -le 200 ]; do
  head -c "$n" pool > "$(printf 'len%03d' "$n")"
  n=$((n + 1))
done
for n in 4095 4096 4097 65535 65536 131071 300000; do
  head -c "$n" pool > "big$n"
done
rm pool

$SUM len* big* > expected
for seed in 0 1 2 3 12345; do
  $RUN "$KAT" "$seed" len* big* > actual
  if ! cmp -s expected actual; then
    echo "FAIL: sha256 differs from sha256sum (seed $seed)" >&2
    diff expected actual | head -5 >&2
    exit 1
  fi
done
echo "sha256 smoke: $(wc -l < expected | tr -d ' ') files x 5 chunkings match ($($RUN "$KAT" --impl))"
