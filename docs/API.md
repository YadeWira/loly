# loly public library / API

`loly` exposes its codec as a small C library (static archive or shared
library, no external dependencies) and a matching FreePascal facade unit. This document is the
stable public contract; the CLI and its internal modules are documented in
`docs/CLI.md`, the container layer in `docs/CONTAINER.md`, and the platform
build matrix in `docs/PLATFORMS.md`.

## Contents

- [Versioning and stability](#versioning-and-stability)
- [Build and link](#build-and-link)
- [Shared libraries](#shared-libraries)
- [Public C API](#public-c-api)
- [Ownership, lifetimes and callbacks](#ownership-lifetimes-and-callbacks)
- [Errors, messages and limits](#errors-messages-and-limits)
- [Progress and cancellation](#progress-and-cancellation)
- [Threading and reentrancy](#threading-and-reentrancy)
- [ABI versioning and integrity/checksum note](#abi-versioning-and-integritychecksum-note)
- [Decoder-only API](#decoder-only-api)
- [Pascal API](#pascal-api)
- [Examples and tests](#examples-and-tests)
- [Current limitations](#current-limitations)

## Versioning and stability

- **C header**: `src/c/loly.h` is the public convenience header; it simply
  includes `src/c/loly_dec.h`, which declares the complete ABI.
- **ABI version**: `LOLY_ABI_VERSION` = `2u` (compile-time macro in
  `loly_dec.h`). The FreePascal mirror is `LOLY_ABI_VERSION = 2` in
  `src/fpc/loly_capi.pas`.
- **Codec version string**: `loly_codec_version()` returns a static string
  (`"0.10.0"` for this tree); `loly_codec_capabilities()` returns a bitmask of
  `LOLY_CAP_DECODE | LOLY_CAP_ENCODE | LOLY_CAP_INSPECT` (`7` in the full
  library, `5` in decoder-only builds). Stream format version is 22 (lolz
  v22c4b). The C API covers raw v22c4b streams only; `.llyc` containers
  (v1-v4: metadata, solid blocks, split volumes) and OSREP/SREP filters are CLI-layer
  features documented in `docs/CONTAINER.md` and `docs/SREP.md`.
- **Designated stable API**:
  - C: the types, constants and functions declared in `src/c/loly_dec.h`
    (included by `src/c/loly.h`), built into `libloly.a`.
  - Pascal: `src/fpc/loly_capi.pas` declarations and helper routines, which
    mirror the C ABI exactly.
- **Not public API**: the CLI units (`loly_cli`, `loly_commands`, `loly_sys`,
  `loly_container`, `loly_filter`, `loly_compat`, `loly_sha256`, `loly_util`
  and the `loly.lpr` program) and internal C modules (`lolz_*` headers,
  `loly_enc.c` internals, `lolz_enc_*`) may change without notice. The
  `LOLY_ENC_*` environment hooks in `loly_enc.c` are internal verification
  knobs of the `loly` program; the libraries are built without them. `src/c/README.md` is implementation notes.

## Build and link

Requirements are the same as the CLI build for the C codec: C99 compiler, GNU
`ar`, no external libraries (the encoder uses the small pthread/Win32 layer in
`src/c/lolz_port.h`).

```sh
make lib                  # alias for lib-linux-x64
make lib-linux-x64        # -> build/lib-linux-x64/libloly.a (decoder+encoder+inspect, PIC)
make lib-linux-x64-decoder  # -> build/lib-linux-x64-decoder/libloly.a (decoder+inspect, encoder stub)
make examples             # -> build/examples/loly_c_api_demo (linked against libloly.a)
```

- `libloly.a` contains the C codec objects (`loly_dec.o`, `loly_enc.o`,
  `lolz_*.o`) compiled with `-fPIC` (safe for PIE/shared-library consumers) and
  the same strict warning flags as the CLI (`-std=c99 -Wall -Wextra -Wpedantic
  -Wshadow -Wstrict-prototypes -Wmissing-prototypes -Wold-style-definition`).
  It excludes the CLI/FreePascal layers and `loly_dec_only.c`.
- Compile a consumer with `-Isrc/c` and link the archive:

  ```sh
  cc -std=c99 -Isrc/c myapp.c build/lib-linux-x64/libloly.a -o myapp
  ```
  On Windows, build the same C sources/objects with the Win64 toolchain used
  by `make windows-x64` (the codec ABI is identical across platforms; see
  `docs/PLATFORMS.md`).
- FreePascal consumers link the same objects (or archive)
  and compile the `loly_capi`/`loly_defs` units; see [Pascal API](#pascal-api).
- Header portability: `loly_dec.h` uses only `<stddef.h>` and `<stdio.h>`,
  fixed-width quiet integer typedefs and fixed-size buffers; it is usable from
  C89/C99 and from C++ (`extern "C"` guards). No allocation crosses the API
  boundary.

## Shared libraries

```sh
make lib-shared    # the four below
make check_shared  # build them, then load and use each (Wine for the DLLs)
```

| target | output (under `build/`) | codec |
|---|---|---|
| `lib-shared-linux-x64` | `shared-linux-x64/libloly.so` | full |
| `lib-shared-linux-x86` | `shared-linux-x86/libloly.so` | decoder-only |
| `lib-shared-windows-x64` | `shared-windows-x64/loly.dll`, `libloly.dll.a`, `loly.def` | full |
| `lib-shared-windows-x86` | `shared-windows-x86/loly.dll`, `libloly.dll.a`, `loly.def` | decoder-only |

- They export the seven functions of `loly_dec.h` (listed in `src/c/loly.def`)
  and nothing else. The calling convention is `cdecl`.
- The Linux SONAME is `libloly.so.2` (the ABI version); the build and the
  release archive have that name as a link to `libloly.so`.
- The DLLs need only `kernel32.dll` and `msvcrt.dll`. MinGW programs link
  `libloly.dll.a`; with MSVC make an import library from the `.def` file
  (`lib /def:loly.def /machine:x64`, or `/machine:x86`).
- The 32-bit libraries are decoder-only: `loly_encode` returns
  `LOLY_ERR_NOT_IMPLEMENTED`. They accept callers with a 4-byte aligned stack.
- Neither the shared libraries nor `libloly.a` read the `LOLY_ENC_*`
  environment variables that the `loly` program has for verification.
- The Windows DLLs contain parts of the MinGW-w64 runtime: ship its notice
  (`tools/release/MINGW-W64-RUNTIME.txt`, `licenses/` in the release archive)
  with them.

## Public C API

Include `"loly.h"` (or `"loly_dec.h"`). Every extensible struct starts with
`loly_u32 struct_size`, which the caller sets to `sizeof(struct)`.
Implementations reject a mismatch, unknown flags, or nonzero reserved fields
with `LOLY_ERR_USAGE` (`error->message` explains which field failed).

### Status codes (`loly_status_t`)

| constant | value | meaning | CLI exit mapping |
|---|---:|---|---:|
| `LOLY_OK` | 0 | success | 0 |
| `LOLY_ERR_FILE` | 1 | malformed/truncated stream, I/O failure, size cap exceeded, sink failure | 1 |
| `LOLY_ERR_USAGE` | 2 | invalid API arguments/options/struct sizes/reserved fields | 2 |
| `LOLY_ERR_INTERNAL` | 3 | invariant violation/OOM/internal bug | 3 |
| `LOLY_ERR_NOT_IMPLEMENTED` | 4 | entry point unavailable in this build (encoder stub in decoder-only builds) | 1 |
| `LOLY_ERR_CANCELLED` | 5 | progress callback requested stop | 1 (130/143 in CLI on signal) |

Status return values are authoritative; `error->status` repeats the status.

### `loly_error_t`

```
loly_u32 status;   /* loly_status_t */
loly_u32 code;     /* codec-specific subcode; currently 0 */
char message[256]; /* NUL-terminated English text, no trailing newline */
```

`error` may be `NULL`; when non-`NULL`, every call clears it and populates
status/code/message for every non-OK return. On success `message` is empty.
Never trust the message as machine-readable; switch on status/code.

### `loly_input_t` (input stream)

```
struct_size, kind, data, size, offset, fd, fp, path
```

Select exactly one source with `kind`:

| kind | fields used | ownership / consumption |
|---|---|---|
| `LOLY_IN_NONE` (0) | — | invalid (usage error) |
| `LOLY_IN_BUFFER` (1) | `data`, `size`, `offset` | Caller owns read-only memory; must remain valid for the call. Bytes in `[offset, size)` are the stream; `size >= offset` is required and `data` may be `NULL` only for zero length. `offset` defaults to 0. |
| `LOLY_IN_FD` (2) | `fd`, optional `size` hint | Reads from current position to EOF; the codec does **not** close `fd` and does not require seekability. |
| `LOLY_IN_FILE` (3) | `fp`, optional `size` hint | Reads with `fread` from current position to EOF; the codec does **not** close `fp`. |
| `LOLY_IN_PATH` (4) | `path`, optional `size` hint | NUL-terminated path opened by the codec read-only and closed before returning. |

`size` is a progress hint for fd/FILE/path inputs (0 = unknown); it is not a
limit. Buffer inputs are used zero-copy. `loly_decode` and `loly_inspect` read
fd/FILE/path inputs as they go; `loly_encode` loads them into an internal
buffer. The codec never retains caller pointers after returning.

### `loly_stream_read_fn` (sequential input callback)

```
typedef long long (*loly_stream_read_fn)(void *user_data,
                                        loly_u8 *data, size_t len);
```

Used by `loly_decode_stream` and `loly_inspect_stream` to read a stream
without materialising it. Fill up to `len` bytes at `data`, return the number
of bytes supplied (short counts are allowed; the codec calls again until the
requested bytes are available or EOF), return `0` at end of input, or a
negative value to report a read error (`LOLY_ERR_FILE`). Returning more than
`len` bytes is treated as an I/O error. The callback is invoked synchronously
on the calling thread, may be called many times, and must not retain `data`
or re-enter the codec; the codec never seeks. `user_data` is passed through
unchanged. `total_size` is an optional stream length hint: `0` means unknown;
when nonzero it is used for progress/`stored_bytes` and as an upper bound for
early truncation detection, so it must match the real stream length if the
consumer supplies it.

### `loly_sink_t` (output callback)

```
struct_size, reserved (must be 0), write, user_data
```

```
typedef loly_status_t (*loly_write_fn)(void *user_data,
                                       const loly_u8 *data, size_t len);
```

- Called synchronously in output order with encoded/decoded bytes. Return
  `LOLY_OK` to continue; return a non-OK status (normally `LOLY_ERR_FILE`) to
  abort. The codec stops and returns that status unchanged.
- `write` may be `NULL` only when decoding with `LOLY_DEC_F_TEST_ONLY`;
  otherwise a valid callback is required (`LOLY_ERR_USAGE`).
- Bytes already delivered to the sink before a late error are the caller's
  responsibility: the library itself does not retract or buffer them. The CLI
  writes regular outputs to a temporary and only publishes after verification;
  its stdout streaming mode documents partial-prefix behavior separately
  (`docs/CLI.md`).
- Callbacks must be reentrant/safe for the call; they must not throw/longjmp
  and must not call back into the same codec call.

### `loly_codec_progress_t` and `loly_progress_fn`

```
loly_u64 input_bytes;      /* input bytes known/loaded so far */
loly_u64 output_bytes;     /* bytes delivered to sink so far */
loly_u64 total_output;     /* expected output size, 0 if unknown */
loly_u32 stage;            /* LOLY_STAGE_* */
loly_u32 reserved;         /* must be 0 */
loly_u64 total_input;      /* total input size, 0 if not known yet (ABI 2) */
loly_u64 processed_input;  /* input bytes fully processed, monotonic per pass (ABI 2) */
loly_u32 pass;             /* current pass 1..pass_count (ABI 2) */
loly_u32 pass_count;       /* total passes >= 1 (ABI 2) */
```

`LOLY_STAGE_INPUT` (0), `HEADER` (1), `DECODE` (2), `ENCODE` (3), `VERIFY`
(4), `OUTPUT` (5), `DONE` (6). Callbacks are optional (`progress = NULL`).
Return `0` to continue; return nonzero to cancel, causing the codec to stop and
return `LOLY_ERR_CANCELLED`. The decoder reports pass 1/1; the encoder's
`auto` parser (levels 3..5) reports multiple passes (`pass`/`pass_count`) and
workers aggregate `processed_input` under an internal mutex. See
[Progress and cancellation](#progress-and-cancellation).

### `loly_codec_stats_t`

```
struct_size (caller sets), reserved (0),
input_bytes, output_bytes, blocks, elapsed_us, peak_memory_bytes
```

Caller allocates and initializes the struct (`struct_size`, `reserved = 0`)
before passing a non-`NULL` pointer. The codec fills it on all return paths
(status failure included): `input_bytes` consumed, `output_bytes` delivered
(or total decoded size in `TEST_ONLY` mode), `blocks` processed (encoder
records/blocks; decoder currently 0), `elapsed_us` wall time in microseconds,
`peak_memory_bytes` currently 0 (unknown). `stats` may be `NULL`.

### `loly_decode`

```
loly_status_t loly_decode(const loly_input_t *input,
                          const loly_sink_t *sink,
                          const loly_dec_options_t *options,
                          loly_codec_stats_t *stats,
                          loly_error_t *error);
```

Options (`loly_dec_options_t`): `struct_size`, `flags` (`LOLY_DEC_F_NONE` or
`LOLY_DEC_F_TEST_ONLY`), `max_output` (hard cap in bytes, 0 = unlimited),
`block_size_hint` (0 = take from stream header; currently reserved/ignored by
the decoder), `progress`/`progress_user`, `threads` (0 = auto: one per CPU,
at most 4 for the independent blocks of an `mtt1` file; 1 = decode on the calling thread alone; see below), `reserved[3]` (must be 0).

Decoding is done by the core in `src/c/dec/`. With `threads` other than 1 it
decodes side by side the streams of a file with several streams (`mtt0`, at
most one thread per stream) or the independent blocks of an `mtt1` file (at
most 64 threads, 16 on 32-bit), never more than one per CPU. Each `mtt1`
thread holds a whole block, so with `threads = 0` there are at most 4, and
for a buffer input no more than it has blocks. `sink->write`,
`progress` and `read_fn` run only on the calling thread, one call at a time,
and output, status and message do not depend on `threads`.

Threads are used only if they cannot make the call fail: with a limited address
space (32-bit, or `RLIMIT_AS`/`RLIMIT_DATA`) room for them is probed first, and
if it is not there, fewer or none are started; a file with far copies
(`info.ldmf`) then uses one thread. Records read ahead, output not yet written
and the states of `mtt1` jobs stay within 512 MiB (128 MiB on 32-bit). The
dictionary of a stream is allocated as output is produced, so a small output
does not cost the declared size. Workers use 512 KiB stacks and, on POSIX,
block all signals except the fault ones.

Contract: validates arguments (`LOLY_ERR_USAGE`); checks `max_output` both
against stream-declared sizes and cumulatively against bytes actually
delivered (fails `LOLY_ERR_FILE` before exceeding it); malformed/truncated
streams return `LOLY_ERR_FILE` without crashes/OOB reads/unbounded allocation;
with `LOLY_DEC_F_TEST_ONLY` it fully parses/decodes and validates without
calling the sink (sink may be `NULL`) and still reports the total decoded size
in `stats->output_bytes`. Output bytes are delivered via `sink->write` in order.

### `loly_decode_stream`

```
loly_status_t loly_decode_stream(loly_stream_read_fn read_fn,
                                 void *user_data, loly_u64 total_size,
                                 const loly_sink_t *sink,
                                 const loly_dec_options_t *options,
                                 loly_codec_stats_t *stats,
                                 loly_error_t *error);
```

Sequential-input counterpart of `loly_decode` for raw v22c4b streams (used by
the CLI for split volumes: the caller chains contiguous `.001`, `.002`, ...
part files inside `read_fn`; container v2/v3 and split-container reading is a
CLI-layer feature, `docs/CONTAINER.md`). It consumes bytes only through
`read_fn` in one pass, never requires seekability, and does not load the whole
stream into memory (per-record/per-chunk buffers only; still bounded by the
format's record/header sizes and `max_output`). Output, verification, error, stats,
progress and cancellation semantics are identical to `loly_decode`: same
`loly_sink_t`/`loly_dec_options_t` option validation and `LOLY_DEC_F_TEST_ONLY`
behavior, same `max_output` cap, and the same `LOLY_ERR_FILE` for malformed/
truncated input or read-callback failure. `read_fn` must be non-`NULL`
(`LOLY_ERR_USAGE` otherwise); sink/options/stats struct rules are identical
to `loly_decode`. `total_size` is the optional stream length hint described
above (0 = unknown); `stats->input_bytes` reports `total_size` when nonzero
or the bytes actually consumed otherwise. `stats->output_bytes` is the total
decoded bytes delivered (or validated in TEST_ONLY mode). As with
`loly_decode`, bytes delivered to the sink before a late error/cancel are the
caller's responsibility.

### `loly_inspect`

```
loly_status_t loly_inspect(const loly_input_t *input,
                           loly_stream_info_t *info,
                           loly_error_t *error);
```

Reads and validates the v22c4b stream header without decoding payload
(`original_size` is 0 because the raw header does not declare it;
non-seekable inputs are read to EOF to count `stored_bytes`). Caller allocates `info` with
`struct_size` set. Fills `format_version` (22), `stored_bytes`, `block_size`,
`dict_size`, `flags` (reserved 0), `ldmf` (0/1/2 unknown), `lmode` (0/1/2
unknown), `threads` (header stream/thread count hint) and a NUL-terminated
`preview[256]`. Returns `LOLY_OK` or `LOLY_ERR_FILE` (`LOLY_ERR_USAGE` for bad
arguments).

### `loly_inspect_stream`

```
loly_status_t loly_inspect_stream(loly_stream_read_fn read_fn,
                                  void *user_data, loly_u64 total_size,
                                  loly_stream_info_t *info,
                                  loly_error_t *error);
```

Sequential-input counterpart of `loly_inspect`: reads and validates only the
9-byte v22c4b settings header through `read_fn` and fills `info` exactly like
`loly_inspect` (`format_version` 22, `original_size` 0, `block_size`,
`dict_size`, flags/ldmf/lmode/threads, `preview[256]`). `stored_bytes` is
`total_size` when nonzero (no payload is read); when `total_size` is 0 the
function drains the remaining stream in bounded 64 KiB chunks to count
`stored_bytes` (it does not validate the payload). `read_fn` must be
non-`NULL` and `info` must carry the matching `struct_size` (`LOLY_ERR_USAGE`);
read-callback failure or a truncated/too-short/malformed header returns
`LOLY_ERR_FILE`. Ownership/lifetime rules for `read_fn`/`user_data` are the
same as `loly_decode_stream`.

### `loly_encode`

```
loly_status_t loly_encode(const loly_input_t *input,
                          const loly_sink_t *sink,
                          const loly_enc_options_t *options,
                          loly_codec_stats_t *stats,
                          loly_error_t *error);
```

Options (`loly_enc_options_t`): `struct_size`, `flags` (`LOLY_ENC_F_NONE`, or
`LOLY_ENC_F_ROLZ` for ROLZ matches, the CLI's `--rolz`: see `docs/CLI.md`),
`dict_size` (bytes; 0 = preset; 16..2032 MiB), `block_size` (bytes; 0 = preset;
2..512 MiB), `progress`/`progress_user`, and signed fields left at `LOLY_AUTO`
(-1) for the preset default: `level` 1..5 (default 3), `threads` `LOLY_AUTO`
(auto at levels 1-3, one stream at 4-5), 0 auto (at least 8 MiB of input per
stream) or 1..256, `lmode` 0/1, `parser_paths` 1..256, `ldmf` 0/1, `ldmf_min_len` 5..12,
`ldmf_memory` 0..9, `ldmf_parser` 0..2, `detect` 0/1, `oh` 8..14, `os` 0..oh
(effective default oh 12), `fba` 0..4096, `fbb` 0..4096; `reserved[8]` must be
0. Explicit values override presets (see the presets table in `docs/CLI.md`).

Same argument/error/stats/callback contract as `loly_decode`, with these
differences: `max_output` does not exist for encoding; the sink always receives
the compressed v22c4b stream; the encoder does **not** verify its own output
(a consumer that needs verification must decode the sink output and compare,
as the CLI does unless `--no-verify`). `mtt1` (`lmode = 1`) forces ldmf off.

`LOLY_ENC_F_ROLZ` adds no field: the struct layout and `struct_size` are those
of ABI 2.  A library that predates the flag refuses it with `LOLY_ERR_USAGE`
("unsupported encoder flags"), so a program can try it and fall back.
The implementation is deterministic for a fixed input, option set and
effective thread count.

### Identity helpers

```
const char *loly_codec_version(void);      /* static storage, never NULL in this library */
loly_u32 loly_codec_capabilities(void);    /* bitmask LOLY_CAP_DECODE|ENCODE|INSPECT */
```

## Ownership, lifetimes and callbacks

- All structs are caller-owned; the library never allocates memory that the
  caller must free (no allocation crosses the boundary). Fixed-size arrays
  (`error.message`, `info.preview`) are owned by the struct.
- Input buffers and strings must stay valid until the call returns. Output
  bytes passed to `sink->write` are valid only for the duration of the
  callback; copy them if you retain them.
- The library never closes caller `fd` or `FILE *`, never retains pointers
  after return, and does not retain `user_data`.
- Callbacks (`write`, `progress`, and the sequential `read_fn` used by
  `loly_decode_stream`/`loly_inspect_stream`) execute synchronously during
  the call on the calling thread; in multi-stream or `mtt1` encoder mode (several
  effective threads), progress callbacks are invoked from worker threads while
  serialized under an internal mutex.  When a single stream's candidate passes
  run on helper threads (`threads` other than 1), the callback stays on the
  calling thread. Treat callbacks as requiring their own
  synchronization if they touch shared application state; keep them short and
  do not block or re-enter the codec. A stream `read_fn` must supply at most
  `len` bytes per call and is called repeatedly on the same thread.
- Use of a callback to cancel is cooperative: encoder workers check the
  shared cancellation flag and stop; decoder loops poll progress.

## Errors, messages and limits

- Always check the returned `loly_status_t`; `error` is optional diagnostics.
- `error->message` is stable-length English (<= 255 chars + NUL), no filename
  and no trailing newline; the caller adds context (e.g. input name).
- `LOLY_ERR_USAGE` reports programming errors (NULL pointers including a NULL
  stream reader, wrong `struct_size`, nonzero reserved fields, unsupported
  flags, out-of-range encoder options, missing sink for a non-TEST_ONLY
  decode). `LOLY_ERR_FILE`
  reports data/I/O/limit failures, including `--max-output` caps and sink
  failures. `LOLY_ERR_INTERNAL` usually indicates OOM or an invariant bug.
  `LOLY_ERR_CANCELLED` means a progress callback returned nonzero.
- `max_output` is a hard cap on decoded bytes; the decoder also rejects
  declared sizes above the cap. The encoder has no output cap.
- Streams in v22c4b have no checksum/CRC (see next section); structural
  malformation is rejected, but arbitrary bit flips inside a valid stream can
  produce wrong decoded bytes without an error.

## Progress and cancellation

`loly_progress_fn` receives a pointer to a `loly_codec_progress_t` owned by
the codec and valid only during the callback. Fields `input_bytes`,
`output_bytes`, `total_output`, `stage`, `reserved`, plus the ABI-2 appended
`total_input`, `processed_input`, `pass`, `pass_count` (layout documented in
`loly_dec.h`; FreePascal `TlolyProgress` is 56 bytes). Progress is called at
start/finish and periodically during long loops; in the encoder's `auto` mode
`pass_count` is 2 (greedy/optimal, plus an internal candidate pass in some
configurations) and `pass` identifies the current pass. Return nonzero to
cancel: the codec stops promptly and returns `LOLY_ERR_CANCELLED`; the sink
may already have received a partial output prefix from before the cancel.
Calling `loly_decode` in `LOLY_DEC_F_TEST_ONLY` mode still reports progress and
honours cancellation.

## Threading and reentrancy

- Codec functions are thread-safe and reentrant: there is no mutable global
  state in the codec core and calls share only read-only tables. Concurrent
  calls on distinct inputs/sinks/options/stats/errors are supported.
- Do not share the same mutable sink state, error/stats struct, or callback
  user data across concurrent calls without your own locking (the library
  does not lock caller structs).
- Internally the encoder and the decoder can spawn worker threads according to
  `options->threads` (the encoder at most 16, the header `mt` field; for the
  decoder see [`loly_decode`](#loly_decode)), on POSIX pthreads or Win32
  threads. Pass
  `threads = 1` to keep a call on the calling thread. On a libc older than
  glibc 2.34 link with `-lpthread`, for the decoder-only archive too.
- Callbacks may be invoked from those encoder workers (serialized through an
  internal mutex) as described above.

## ABI versioning and integrity/checksum note

- `LOLY_ABI_VERSION` is `2u`. Every extensible struct carries `struct_size`;
  passing a struct whose size differs from the library's compiled
  `sizeof(struct)` fails with `LOLY_ERR_USAGE` (this catches header/library
  layout mismatches at runtime). Reserved fields/flags must be 0.
- Compatibility policy: appending fields at the end of a struct while
  preserving the documented prefix is how ABI 2 added the progress fields
  (`total_input`, `processed_input`, `pass`, `pass_count`) after the original
  32-byte prefix; callers compiled against the prefix remain source/binary
  compatible for that prefix. Any layout/signature change that is not an
  append-only extension bumps `LOLY_ABI_VERSION`. New symbols are additive
  within an ABI version (`loly_decode_stream` and `loly_inspect_stream` are
  such additive entry points in ABI 2; existing structs and entry points are
  unchanged); consumers should compile the matching header and check
  `LOLY_ABI_VERSION` at build time and `loly_codec_version()` /
  `loly_codec_capabilities()` at runtime when diagnosis matters.
- There is **no ABI checksum** beyond `struct_size` plus the version string;
  do not rely on the header version alone to assert bit-for-bit identical
  binaries. `error->code` is currently always 0 (reserved for subcodes).
- Stream integrity: lolz v22c4b has no checksum/CRC field. The API validates
  framing/structure and returns `LOLY_ERR_FILE` on malformed or truncated
  input, but cannot detect all corruption inside valid entropy-coded data.
  Callers with an integrity requirement must store/compute their own digest
  (for example SHA-256) over the original data. The CLI's `.llyc` container
  layer adds per-entry SHA-256 checks, but containers are a CLI feature, not
  part of this C API.

## Decoder-only API

Decoder-only builds compile only the decoder modules plus `loly_dec_only.c`:

- `loly_codec_capabilities()` returns `LOLY_CAP_DECODE | LOLY_CAP_INSPECT`
  (`5`; no `LOLY_CAP_ENCODE`).
- `loly_decode`, `loly_inspect`, `loly_decode_stream`, `loly_inspect_stream`
  and `loly_codec_version` work normally.
- `loly_encode` is a stub: it validates nothing beyond the stub's own stats
  zeroing (when `stats` has a valid `struct_size`) and returns
  `LOLY_ERR_NOT_IMPLEMENTED` (`4`) with message
  `encoder is not available in this decoder-only build`; it never emits bytes.
- Build the decoder-only library with `make lib-linux-x64-decoder`
  (`build/lib-linux-x64-decoder/libloly.a`, PIC, no encoder code); the
  CLI decoder-only targets (`linux-x64-decoder`, `windows-x64-decoder`,
  `linux-x86`, `windows-x86`) use the same define `-DLOLY_DECODER_ONLY` / FPC
  `-dLOLY_DECODER_ONLY` and are documented in `docs/PLATFORMS.md`. Consumers
  should branch on `LOLY_CAP_ENCODE` rather than assuming an encode symbol is
  present in a decoder-only link.

## Pascal API

The designated Pascal facade is `src/fpc/loly_capi.pas` (with its constants
and `Tloly*` records matching `loly_dec.h` under `{$PACKRECORDS C}`). It is
callable from FreePascal programs on the same platforms as the C ABI:

- Functions: `loly_codec_version`, `loly_codec_capabilities`, `loly_decode`,
  `loly_decode_stream`, `loly_inspect`, `loly_inspect_stream`,
  `loly_encode` (`cdecl; external`, resolved from the C objects/link units).
  `TlolyStreamReadFn = function(user_data: Pointer; data: PByte;
  len: csize_t): Int64; cdecl;` mirrors `loly_stream_read_fn` (`Int64` bytes
  supplied, 0 EOF, negative read error).
- Helpers: `InitError`, `ErrorMessageOf`, `StatusText`, `StatusExitCode`,
  `InitInput`, `InitSink`, `InitStats`, `InitDecOptions`, `InitEncOptions`,
  `InitStreamInfo`, `StreamInfoPreview`.
- Constants: ABI/status/input/stage/decoder/encoder/capability constants;
  `LOLY_AUTO` is `-1` in the signed encoder fields (`InitEncOptions` sets all
  signed fields to -1, flags/pointers to 0, `struct_size` to `SizeOf`).
- `loly_capi` uses `loly_defs` only for shared definitions; `loly_defs` also
  carries CLI option records (`TOptions`, `TFilterInfo`) that are **not**
  stable API. Every other unit (`loly_cli`, `loly_commands`, `loly_sys`,
  `loly_container`, `loly_filter`, `loly_compat`, `loly_sha256`, `loly_util`)
  is internal CLI implementation and may change without notice; do not
  import them from third-party Pascal code.

Minimal Pascal usage (memory input + memory sink; callbacks must be `cdecl`):

```pascal
uses SysUtils, ctypes, loly_capi;

var inp: TlolyInput; sink: TlolySink; eo: TlolyEncOptions;
    st: TlolyCodecStats; err: TlolyError; rc: cint;
begin
  InitInput(inp);
  inp.kind := LOLY_IN_BUFFER;
  inp.data := @plain[0];       // must stay valid during the call
  inp.size := Length(plain); inp.offset := 0;
  InitSink(sink);
  sink.write := @MyWrite;      // function(...): cint; cdecl;
  sink.user_data := @myState;
  InitEncOptions(eo);
  eo.level := 3;               // other fields remain LOLY_AUTO defaults
  InitStats(st); InitError(err);
  rc := loly_encode(@inp, @sink, @eo, @st, @err);
  if rc <> LOLY_OK then
    raise Exception.Create('encode failed: ' + ErrorMessageOf(err));
end;
```

- Compile `loly_capi.pas` (+ `loly_defs.pas`) with `-Fusrc/fpc`, then link
  the C codec objects (`build/lib-linux-x64/obj/*.o` and `obj/dec/*.o`, or the same under
  `build/release/`)
  with FPC `-k` options. On Unix include the `cthreads` unit first (as
  `loly.lpr` and `examples/loly_pascal_demo.pas` do); it selects the dynamic
  linker/libc and pthread support required by the encoder workers.
- Caveats: the Pascal records are a raw ABI mirror — no managed wrapper, no
  automatic struct initialization beyond the `Init*` helpers, fixed-size
  `error.message`/`info.preview` arrays (use `ErrorMessageOf`/`StreamInfoPreview`),
  and no exceptions across the C boundary. The same lifetime/threading rules
  as the C API apply; do not pass pointers to managed FPC strings/arrays that
  can move during a callback. `loly_capi` succeeds or fails exactly as the C
  ABI does (decoder-only builds return `LOLY_ERR_NOT_IMPLEMENTED` from
  `loly_encode`).

## Examples and tests

- `examples/loly_c_api_demo.c` — compilable C example: buffer input, memory
  sink, `loly_encode` roundtrip, `loly_inspect`, `loly_decode` byte compare,
  `LOLY_DEC_F_TEST_ONLY`, malformed-input and missing-sink error contracts.
  Built by `make examples` (`build/examples/loly_c_api_demo`).
- `examples/loly_pascal_demo.pas` — the same roundtrip through `loly_capi`.
- `tests/api_smoke.sh` (run by `make check`, **19 checks** since 0.4.0) verifies
  the archive contents (full vs decoder-only), runs and recompiles the C
  example with strict warnings, compiles/runs a decoder-only C probe against
  `lib-linux-x64-decoder/libloly.a`, and compiles/runs the Pascal example
  against the public units and C objects. It reports a check count like the
  CLI smoke scripts.
- CLI-level streaming/pipes and the container/filter layers are separate:
  see `docs/CLI.md` and `docs/CONTAINER.md`.

## Current limitations

- `loly_decode` reads `fd`/`FILE *`/path inputs as it decodes (non-seekable
  ones are supported and, when it succeeds, read to EOF), so output is
  delivered through `loly_write_fn` before the whole input has been read; a
  read error or a truncated stream can therefore be reported after some output.
  `loly_decode_stream`/`loly_inspect_stream` do the same from a
  `loly_stream_read_fn` callback (used by the CLI for split volumes and
  containers). The CLI's stdin/stdout
  streaming still spools stdin to a temporary so inputs stay seekable for
  container detection, `bench` reopens, verification and output naming, then
  uses this API; container reading itself is a CLI-layer (`.llyc`) feature.
- The C API handles raw v22c4b streams only; `.llyc` containers and
  OSREP/SREP filters are CLI-layer features (`docs/CONTAINER.md`,
  `docs/SREP.md`) and are not exposed as library entry points.
- No install rules (`make install`, pkg-config) are provided.
- `block_size_hint` is reserved; `stats.blocks` for
  decode and `stats.peak_memory_bytes` are currently 0; `error->code` is 0.
- Progress callback cadence is implementation-defined and may be called from
  encoder worker threads (serialized); it is not a real-time guarantee.
