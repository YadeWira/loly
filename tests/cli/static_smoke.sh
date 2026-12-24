#!/bin/sh
# --osrep on a static binary with several threads asked for, on an input of
# many finder pieces and v6 blocks: must neither crash nor hang.
set -eu
BIN=$(realpath "$1")
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
cd "$T"
i=0
while [ $i -lt 30 ]; do seq 1 20000; i=$((i+1)); done > in.bin
for spec in --osrep --osrep=mode=m3,block=64K; do
  for th in "" --threads=4; do
    rm -rf out out.lz
    timeout -s KILL 300 "$BIN" a $spec $th in.bin -o out.lz >log 2>&1 ||
      { echo "static_smoke: a $spec $th failed" >&2; cat log >&2; exit 1; }
    timeout -s KILL 300 "$BIN" x out.lz -o out >log 2>&1 ||
      { echo "static_smoke: x $spec $th failed" >&2; cat log >&2; exit 1; }
    cmp in.bin out/in.bin 2>/dev/null || cmp in.bin out ||
      { echo "static_smoke: $spec $th differs" >&2; exit 1; }
  done
done
echo "static_smoke: ok"
