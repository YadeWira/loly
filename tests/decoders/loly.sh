#!/bin/sh
# loly decoder wrapper for tests/run_diff.sh: loly.sh IN OUT
set -eu
DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
exec "$DIR/build/loly" x -q -f -o "$2" "$1"
