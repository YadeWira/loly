#!/bin/sh
# loly Linux x86 decoder-only wrapper for tests/run_diff.sh: loly32.sh IN OUT
set -eu
DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
exec "$DIR/build/linux-x86/loly" x -q -f -o "$2" "$1"
