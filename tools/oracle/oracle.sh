#!/bin/sh
# Oracle wrapper for lolz v22c4b reference binaries under Wine.
# Usage:
#   oracle.sh pack   <input> <output> [lolz options...]   (default options: -mt1 -d16m)
#   oracle.sh unpack <input.lolz> <output>
#   oracle.sh version
# Env: LOLY_REF (default /mnt/IA_LAB/agentes/loly/ref)
#      LOLY_WINE_PREFIX (default /tmp/loly-wine)
set -eu

REF="${LOLY_REF:-/mnt/IA_LAB/agentes/loly/ref}"
PREFIX="${LOLY_WINE_PREFIX:-/tmp/loly-wine}"
export WINEPREFIX="$PREFIX"
export WINEDEBUG="${WINEDEBUG:--all}"

wpath() {
  winepath -w "$1"
}

case "${1:-}" in
  pack)
    [ $# -ge 3 ] || { echo "usage: $0 pack <input> <output> [options...]" >&2; exit 2; }
    in="$(wpath "$2")"; out="$(wpath "$3")"; shift 3
    if [ $# -eq 0 ]; then set -- -mt1 -d16m; fi
    mkdir -p "$PREFIX"
    if command -v flock >/dev/null 2>&1; then
      exec flock "$PREFIX/../loly-wine-$(echo "$PREFIX" | cksum | cut -d' ' -f1).lock" \
        wine "$REF/pack/lolz_x64.exe" "$@" "$in" "$out"
    else
      exec wine "$REF/pack/lolz_x64.exe" "$@" "$in" "$out"
    fi
    ;;
  unpack)
    [ $# -eq 3 ] || { echo "usage: $0 unpack <input.lolz> <output>" >&2; exit 2; }
    in="$(wpath "$2")"; out="$(wpath "$3")"
    mkdir -p "$PREFIX"
    if command -v flock >/dev/null 2>&1; then
      exec flock "$PREFIX/../loly-wine-$(echo "$PREFIX" | cksum | cut -d' ' -f1).lock" \
        wine "$REF/unpack/cls-lolz_x64.exe" "$in" "$out"
    else
      exec wine "$REF/unpack/cls-lolz_x64.exe" "$in" "$out"
    fi
    ;;
  version)
    mkdir -p "$PREFIX"
    exec wine "$REF/pack/lolz_x64.exe"
    ;;
  *)
    echo "usage: $0 {pack <in> <out> [options...]|unpack <in> <out>|version}" >&2
    exit 2
    ;;
esac
