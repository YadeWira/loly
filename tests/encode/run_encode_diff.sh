#!/bin/sh
# Wrapper for tests/encode/run_encode_diff.py.  See tests/encode/README.md.
# Usage: tests/encode/run_encode_diff.sh [options]
set -eu
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec python3 -I "$DIR/run_encode_diff.py" "$@"
