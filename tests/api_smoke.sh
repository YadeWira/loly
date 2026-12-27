#!/bin/bash
# Public library/API smoke tests: static archive build, C API demo, decoder-only
# archive and Pascal facade demo (docs/API.md).
# Usage: tests/api_smoke.sh [path-to-loly_c_api_demo]
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DEMO="${1:-$ROOT/build/examples/loly_c_api_demo}"
LIBFULL="$ROOT/build/lib-linux-x64/libloly.a"
LIBDEC="$ROOT/build/lib-linux-x64-decoder/libloly.a"
CC="${CC:-gcc}"
FPC="${FPC:-fpc}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/loly-api-smoke.XXXXXX")" || exit 1
trap 'rm -rf "$WORK"' EXIT

OUT="$WORK/stdout"
ERR="$WORK/stderr"
RC=0
CHECKS=0
FAILS=0

ok() { CHECKS=$((CHECKS + 1)); }

fail() {
  echo "FAIL: $1" >&2
  if [ -s "$ERR" ]; then
    echo "  stderr: $(head -c 400 "$ERR" | tr '\n' ' ')" >&2
  fi
  if [ -s "$OUT" ]; then
    echo "  stdout: $(head -c 400 "$OUT" | tr '\n' ' ')" >&2
  fi
  FAILS=$((FAILS + 1))
}

run() {
  "$@" >"$OUT" 2>"$ERR"
  RC=$?
}

expect_rc() {
  local want="$1" label="$2"
  if [ "$RC" -eq "$want" ]; then ok; else fail "$label: exit $RC, wanted $want"; fi
}

expect_stdout_has() {
  local needle="$1" label="$2"
  if grep -Fq -- "$needle" "$OUT"; then ok; else fail "$label: stdout lacks \"$needle\""; fi
}

expect_exists() {
  local path="$1" label="$2"
  if [ -e "$path" ]; then ok; else fail "$label: missing $path"; fi
}

for f in "$DEMO" "$LIBFULL" "$LIBDEC" "$ROOT/src/c/loly.h" "$ROOT/src/c/loly_dec.h"; do
  expect_exists "$f" "required API artifact"
done
if [ -x "$DEMO" ]; then
  run "$DEMO"
  expect_rc 0 "C API demo"
  expect_stdout_has "PASS: loly C API demo" "C API demo pass line"
  expect_stdout_has "ABI 2" "C API demo ABI version"
  expect_stdout_has "-> 16384 B" "C API demo roundtrip size"
fi

# Recompile the example from source against the public header/archive with
# strict warnings; this also proves the header/archive is self-contained.
if [ -f "$LIBFULL" ] && command -v "$CC" >/dev/null 2>&1; then
  run "$CC" -std=c99 -O2 -Wall -Wextra -Wpedantic -Wshadow -Werror \
    -I"$ROOT/src/c" "$ROOT/examples/loly_c_api_demo.c" "$LIBFULL" \
    -o "$WORK/demo_rebuilt"
  expect_rc 0 "C API demo rebuild"
  if [ -x "$WORK/demo_rebuilt" ]; then
    run "$WORK/demo_rebuilt"
    expect_rc 0 "C API demo rebuilt run"
    expect_stdout_has "PASS: loly C API demo" "C API demo rebuilt pass line"
  fi
fi

# Archive content: full library has decoder + encoder + inspect; the
# decoder-only archive excludes encoder modules and includes the stub.
if command -v ar >/dev/null 2>&1 && [ -f "$LIBFULL" ]; then
  ar t "$LIBFULL" > "$WORK/full.list" 2>"$ERR"
  if grep -Fxq "loly_dec.o" "$WORK/full.list" &&
     grep -Fxq "loly_enc.o" "$WORK/full.list" &&
     grep -Fxq "lolz_enc_stream.o" "$WORK/full.list" &&
     ! grep -Fxq "loly_dec_only.o" "$WORK/full.list"; then ok
  else fail "full libloly.a objects"; fi
fi
if command -v ar >/dev/null 2>&1 && [ -f "$LIBDEC" ]; then
  ar t "$LIBDEC" > "$WORK/dec.list" 2>"$ERR"
  if grep -Fxq "loly_dec.o" "$WORK/dec.list" &&
     grep -Fxq "loly_dec_only.o" "$WORK/dec.list" &&
     ! grep -Fxq "loly_enc.o" "$WORK/dec.list" &&
     ! grep -Fxq "lolz_enc_stream.o" "$WORK/dec.list"; then ok
  else fail "decoder-only libloly.a objects"; fi
fi

# Decoder-only C API probe: capabilities omit encode, loly_encode returns
# LOLY_ERR_NOT_IMPLEMENTED, malformed decode returns LOLY_ERR_FILE.
cat > "$WORK/dec_probe.c" <<'EOF'
#include "loly.h"
#include <stdio.h>
#include <string.h>
static loly_status_t dummy(void *u, const loly_u8 *d, size_t n)
{
    (void)u; (void)d; (void)n;
    return LOLY_OK;
}
int main(void)
{
    loly_u32 caps = loly_codec_capabilities();
    loly_input_t in;
    loly_sink_t sink;
    loly_enc_options_t eo;
    loly_dec_options_t dopt;
    loly_codec_stats_t stats;
    loly_error_t err;
    loly_status_t st;
    if ((caps & (LOLY_CAP_DECODE | LOLY_CAP_INSPECT)) !=
        (LOLY_CAP_DECODE | LOLY_CAP_INSPECT)) return 1;
    if ((caps & LOLY_CAP_ENCODE) != 0u) return 2;
    memset(&in, 0, sizeof(in));
    in.struct_size = (loly_u32)sizeof(in);
    in.kind = LOLY_IN_BUFFER;
    in.data = (const loly_u8 *)"x";
    in.size = 1u;
    in.fd = -1;
    memset(&sink, 0, sizeof(sink));
    sink.struct_size = (loly_u32)sizeof(sink);
    sink.write = dummy;
    memset(&eo, 0, sizeof(eo));
    eo.struct_size = (loly_u32)sizeof(eo);
    eo.level = LOLY_AUTO;
    eo.threads = 0;
    eo.lmode = LOLY_AUTO;
    eo.parser_paths = LOLY_AUTO;
    eo.ldmf = LOLY_AUTO;
    eo.ldmf_min_len = LOLY_AUTO;
    eo.ldmf_memory = LOLY_AUTO;
    eo.ldmf_parser = LOLY_AUTO;
    eo.detect = LOLY_AUTO;
    eo.oh = LOLY_AUTO;
    eo.os = LOLY_AUTO;
    eo.fba = LOLY_AUTO;
    eo.fbb = LOLY_AUTO;
    memset(&err, 0, sizeof(err));
    st = loly_encode(&in, &sink, &eo, NULL, &err);
    if (st != LOLY_ERR_NOT_IMPLEMENTED ||
        err.status != (loly_u32)LOLY_ERR_NOT_IMPLEMENTED ||
        err.message[0] == '\0') return 3;
    memset(&dopt, 0, sizeof(dopt));
    dopt.struct_size = (loly_u32)sizeof(dopt);
    dopt.threads = 1u;
    memset(&stats, 0, sizeof(stats));
    stats.struct_size = (loly_u32)sizeof(stats);
    memset(&err, 0, sizeof(err));
    st = loly_decode(&in, &sink, &dopt, &stats, &err);
    if (st != LOLY_ERR_FILE || err.status != (loly_u32)LOLY_ERR_FILE ||
        err.message[0] == '\0') return 4;
    return 0;
}
EOF
if command -v "$CC" >/dev/null 2>&1 && [ -f "$LIBDEC" ]; then
  run "$CC" -std=c99 -O2 -Wall -Wextra -Wpedantic -Wshadow -Werror \
    -I"$ROOT/src/c" "$WORK/dec_probe.c" "$LIBDEC" -o "$WORK/dec_probe"
  expect_rc 0 "decoder-only C probe compile"
  if [ -x "$WORK/dec_probe" ]; then
    run "$WORK/dec_probe"
    expect_rc 0 "decoder-only C probe run"
  fi
fi

# Pascal facade demo: loly_capi + public C objects.
if command -v "$FPC" >/dev/null 2>&1 && [ -d "$ROOT/build/lib-linux-x64/obj" ]; then
  mkdir -p "$WORK/pasunits"
  pas_objs=""
  for o in "$ROOT"/build/lib-linux-x64/obj/*.o "$ROOT"/build/lib-linux-x64/obj/dec/*.o; do
    [ -e "$o" ] || continue
    pas_objs="$pas_objs -k$o"
  done
  # shellcheck disable=SC2086
  run "$FPC" -Mobjfpc -Sh -O2 -Fu"$ROOT/src/fpc" -Fu"$ROOT/src/c" \
    -FU"$WORK/pasunits" -FE"$WORK" -o"$WORK/loly_pascal_demo" $pas_objs \
    "$ROOT/examples/loly_pascal_demo.pas"
  expect_rc 0 "Pascal API demo compile"
  if [ -x "$WORK/loly_pascal_demo" ]; then
    run "$WORK/loly_pascal_demo"
    expect_rc 0 "Pascal API demo run"
    expect_stdout_has "PASS: loly Pascal API demo" "Pascal API demo pass line"
  fi
fi

if [ "$FAILS" -ne 0 ]; then
  echo "api_smoke: $FAILS of $CHECKS checks failed" >&2
  exit 1
fi
echo "api_smoke: $CHECKS checks passed"
exit 0
