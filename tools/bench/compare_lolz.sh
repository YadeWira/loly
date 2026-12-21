#!/bin/sh
# Wrapper for tools/bench/compare_lolz.py (stdlib-only, isolated Python).
DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
exec python3 -I "$DIR/compare_lolz.py" "$@"
