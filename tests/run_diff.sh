#!/bin/sh
# Differential test runner wrapper.  See tests/README.md and tests/run_diff.py.
# Usage: tests/run_diff.sh [options] <decoder-cmd...>
# Example: tests/run_diff.sh python3 -I tools/ref/lolz_refdec.py
set -eu
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec python3 -I "$DIR/run_diff.py" "$@"
