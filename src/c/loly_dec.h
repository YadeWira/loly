/*
 * loly_dec.h -- public C codec ABI (also used by the FreePascal CLI layer).
 *
 * loly is an open-source reconstruction of the lolz v22c4b stream format.
 * FreePascal owns argument parsing, paths, bounds, atomic I/O and the CLI.
 * C owns the speed-critical codec (decoder and encoder).  This header is the
 * stable public library contract (ABI version 2); see docs/API.md and
 * src/c/loly.h (its convenience include wrapper) for package/build details.
 *
 * Design rules for this ABI:
 *   - Header-only declarations, no dependencies beyond the C standard library's
 *     <stddef.h> and <stdio.h>.  Usable from C89 and C99 translation units.
 *   - Every extensible struct begins with `struct_size` (set by the caller to
 *     sizeof(struct)); implementations reject unknown sizes with LOLY_ERR_USAGE.
 *   - No allocation crosses the boundary.  Strings in structs are fixed-size,
 *     NUL-terminated buffers.  The codec never retains caller pointers after a
 *     call returns and keeps no mutable global state, so calls are thread-safe.
 *   - Status codes map to the loly CLI exit codes (see loly_status_t).
 *
 * Codec modules implement these entry points (decoder and encoder in
 * src/c/lolz_*.c and loly_dec.c/loly_enc.c).  A decoder-only build may return
 * LOLY_ERR_NOT_IMPLEMENTED from the encoder entry points and omit
 * LOLY_CAP_ENCODE from capabilities.
 */

#ifndef LOLY_DEC_H
#define LOLY_DEC_H

#include <stddef.h>
#include <stdio.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ABI version of the struct layouts and function signatures in this header. */
#define LOLY_ABI_VERSION 2u

/* ------------------------------------------------------------------------- */
/* Status codes (aligned with loly exit codes)                               */
/* ------------------------------------------------------------------------- */

typedef enum loly_status_e {
    LOLY_OK = 0,                  /* success; maps to CLI exit 0              */
    LOLY_ERR_FILE = 1,            /* bad/malformed input, I/O error, limit;
                                     maps to CLI exit 1                       */
    LOLY_ERR_USAGE = 2,           /* invalid API arguments/options;
                                     maps to CLI exit 2                       */
    LOLY_ERR_INTERNAL = 3,        /* invariant violated / bug; CLI exit 3    */
    LOLY_ERR_NOT_IMPLEMENTED = 4, /* feature not built yet; CLI exit 1       */
    LOLY_ERR_CANCELLED = 5        /* progress callback asked to stop;
                                     CLI exit 1 (130/143 when signalled)     */
} loly_status_t;

/* Integer types chosen to be C89-friendly and match FreePascal sizes. */
#if defined(_MSC_VER)
typedef unsigned __int64 loly_u64;
#elif defined(__GNUC__) || defined(__clang__) || defined(__TINYC__)
typedef unsigned long long loly_u64;
#else
typedef unsigned long long loly_u64;
#endif
typedef unsigned int loly_u32;
typedef unsigned char loly_u8;

/* Sentinel for "use the codec/preset default" in signed option fields. */
#define LOLY_AUTO (-1)

/* ------------------------------------------------------------------------- */
/* Error reporting                                                           */
/* ------------------------------------------------------------------------- */

typedef struct loly_error {
    loly_u32 status;        /* a loly_status_t value                          */
    loly_u32 code;          /* codec-specific subcode, 0 if none             */
    char message[256];      /* NUL-terminated, English, no trailing newline  */
} loly_error_t;

/* ------------------------------------------------------------------------- */
/* Input stream (buffer, fd, FILE *, or path)                                */
/* ------------------------------------------------------------------------- */

#define LOLY_IN_NONE   0u
#define LOLY_IN_BUFFER 1u
#define LOLY_IN_FD     2u
#define LOLY_IN_FILE   3u
#define LOLY_IN_PATH   4u

/*
 * Flat layout (no union) so FreePascal can declare a matching record without
 * variant-record packing surprises.  Exactly one input source is selected by
 * `kind`:
 *
 *   LOLY_IN_BUFFER : `data` points to `size` bytes.  The buffer is read-only
 *                    for the codec and must stay valid during the call.
 *                    `offset` (default 0) is the first byte to consider;
 *                    only bytes in [offset, size) are part of the stream.
 *   LOLY_IN_FD     : `fd` is an OS file descriptor positioned at the start of
 *                    the stream.  The call consumes from the current position
 *                    and does NOT close it.  `size` is an optional size hint
 *                    (0 = unknown); the descriptor need not be seekable.
 *   LOLY_IN_FILE   : `fp` is a stdio stream positioned at the start of the
 *                    stream.  The codec reads from it and does NOT close it.
 *                    `size` is an optional size hint (0 = unknown).
 *   LOLY_IN_PATH   : `path` is a NUL-terminated path; the codec opens it
 *                    read-only and closes it before returning.  `size` is an
 *                    optional size hint (0 = unknown).
 *
 * `size` is always `size_t`: buffer byte count for BUFFER, size hint otherwise.
 */
typedef struct loly_input {
    loly_u32 struct_size;   /* set to sizeof(loly_input_t)                    */
    loly_u32 kind;          /* LOLY_IN_*                                      */
    const loly_u8 *data;    /* LOLY_IN_BUFFER                                 */
    size_t size;            /* buffer length or size hint                     */
    size_t offset;          /* LOLY_IN_BUFFER start offset                    */
    int fd;                 /* LOLY_IN_FD; ignored otherwise                  */
    FILE *fp;               /* LOLY_IN_FILE; ignored otherwise                */
    const char *path;       /* LOLY_IN_PATH; ignored otherwise                */
} loly_input_t;

/* ------------------------------------------------------------------------- */
/* Output sink                                                               */
/* ------------------------------------------------------------------------- */

/*
 * Called with decoded/encoded bytes.  Return LOLY_OK to continue, or a status
 * code (normally LOLY_ERR_FILE) to abort; the codec stops and returns that
 * status.  The callback runs synchronously on the calling thread and must not
 * throw or longjmp.
 */
typedef loly_status_t (*loly_write_fn)(void *user_data,
                                       const loly_u8 *data, size_t len);

typedef struct loly_sink {
    loly_u32 struct_size;   /* set to sizeof(loly_sink_t)                     */
    loly_u32 reserved;      /* must be 0                                      */
    loly_write_fn write;    /* may be NULL only with LOLY_DEC_F_TEST_ONLY     */
    void *user_data;        /* passed to write unchanged                      */
} loly_sink_t;

/* ------------------------------------------------------------------------- */
/* Progress / cancellation callback                                          */
/* ------------------------------------------------------------------------- */

#define LOLY_STAGE_INPUT  0u
#define LOLY_STAGE_HEADER 1u
#define LOLY_STAGE_DECODE 2u
#define LOLY_STAGE_ENCODE 3u
#define LOLY_STAGE_VERIFY 4u
#define LOLY_STAGE_OUTPUT 5u
#define LOLY_STAGE_DONE   6u

/*
 * The first five fields are the original ABI prefix (unchanged layout and
 * meaning).  `total_input`, `processed_input`, `pass` and `pass_count` were
 * appended for the 0.3.0 live-progress feature; callers that only read the
 * prefix remain source/binary compatible.  `reserved` stays zero.
 *
 *   input_bytes      total input stream size once known (0 before loading)
 *   output_bytes     bytes delivered to the sink so far
 *   total_output     expected total output size, 0 if unknown
 *   stage            LOLY_STAGE_*
 *   reserved         must be 0
 *   total_input      total input bytes for the current operation, 0 if not
 *                    yet known (same value as input_bytes once loaded)
 *   processed_input  input bytes completely processed so far (monotonic
 *                    within a pass, <= total_input when total_input != 0)
 *   pass             current pass number, 1..pass_count (default 1)
 *   pass_count       total passes for this operation, >= 1; the encoder's
 *                    `auto` parser runs greedy (pass 1) and optimal (pass 2),
 *                    so overall progress is ((pass-1) + processed/total) /
 *                    pass_count.  Single-pass operations report 1/1.
 */
typedef struct loly_codec_progress {
    loly_u64 input_bytes;   /* bytes read from the input so far               */
    loly_u64 output_bytes;  /* bytes written to the sink so far               */
    loly_u64 total_output;  /* expected total output size, 0 if unknown       */
    loly_u32 stage;         /* LOLY_STAGE_*                                   */
    loly_u32 reserved;      /* must be 0                                      */
    loly_u64 total_input;   /* total input size, 0 if not known yet           */
    loly_u64 processed_input; /* input bytes fully processed so far           */
    loly_u32 pass;          /* current pass, 1..pass_count                    */
    loly_u32 pass_count;    /* number of passes, >= 1                         */
} loly_codec_progress_t;

/*
 * Optional periodic progress callback.  Called synchronously during the call
 * (a multithreaded encoder may call it from worker threads, serialized under
 * an internal mutex).  The codec decides the cadence; it calls it at start
 * and finish and often enough to notice cancellation.  Return 0 to continue;
 * return nonzero to request cancellation.  A cancelled decode or encode
 * returns LOLY_ERR_CANCELLED.  `user_data` is passed unchanged.
 */
typedef int (*loly_progress_fn)(void *user_data,
                                const loly_codec_progress_t *progress);

/* ------------------------------------------------------------------------- */
/* Codec statistics                                                          */
/* ------------------------------------------------------------------------- */

typedef struct loly_codec_stats {
    loly_u32 struct_size;      /* set to sizeof(loly_codec_stats_t)            */
    loly_u32 reserved;         /* must be 0                                    */
    loly_u64 input_bytes;      /* bytes consumed from the input                */
    loly_u64 output_bytes;     /* bytes delivered to the sink; decoded/produced
                                   bytes in TEST_ONLY (no-sink) mode             */
    loly_u64 blocks;           /* blocks processed, 0 if not applicable        */
    loly_u64 elapsed_us;       /* codec wall time in microseconds, 0 if unset  */
    loly_u64 peak_memory_bytes;/* peak codec heap use, 0 if unknown            */
} loly_codec_stats_t;

/* ------------------------------------------------------------------------- */
/* Decoder options and entry point                                           */
/* ------------------------------------------------------------------------- */

/* Decoder flags */
#define LOLY_DEC_F_NONE      0u
/*
 * Validate the stream in memory without consuming an output stream.  The
 * decoder must fully parse/decode and perform all integrity checks, but it
 * must not call sink->write (and sink may be NULL).  Used by `loly t`.
 */
#define LOLY_DEC_F_TEST_ONLY 0x1u

typedef struct loly_dec_options {
    loly_u32 struct_size;      /* set to sizeof(loly_dec_options_t)            */
    loly_u32 flags;            /* LOLY_DEC_F_*                                 */
    loly_u64 max_output;       /* hard cap on decoded bytes; 0 = no limit      */
    loly_u64 block_size_hint;  /* 0 = take from stream header / codec default  */
    loly_progress_fn progress; /* NULL = no progress/cancel callback           */
    void *progress_user;       /* passed to progress unchanged                 */
    loly_u32 threads;          /* decoding threads; 0 = auto (one per CPU,
                                  at most 4 for independent blocks), 1 =
                                  calling thread only.  Callbacks always run
                                  on the calling thread                        */
    loly_u32 reserved[3];      /* must be 0                                    */
} loly_dec_options_t;

/*
 * Decode one lolz stream from `input` to `sink`.
 *
 * Contract:
 *   - Validates input, sink, options and stats struct sizes; returns
 *     LOLY_ERR_USAGE (and fills error->message) on malformed arguments.
 *   - Any declared or produced output size above options->max_output (when
 *     nonzero) fails with LOLY_ERR_FILE before that many bytes are emitted.
 *     The cap is checked both against stream-declared sizes and cumulatively
 *     against bytes actually delivered.
 *   - On malformed/truncated streams the decoder returns LOLY_ERR_FILE, never
 *     crashes, never reads out of bounds, and does not publish partial output
 *     itself (the caller writes to a temporary and discards it on failure).
 *   - On return, `*error` (when non-NULL) is populated with status/code/message;
 *     message is empty on success.  `*stats` (when non-NULL) is zeroed on
 *     entry by the caller and filled as far as known; `output_bytes` must
 *     always be the total decoded size, including in LOLY_DEC_F_TEST_ONLY
 *     mode (the CLI's `t` and verification use it).
 *   - `sink->write` is called in order with the decoded bytes; when
 *     LOLY_DEC_F_TEST_ONLY is set it is not called.
 */
loly_status_t loly_decode(const loly_input_t *input,
                          const loly_sink_t *sink,
                          const loly_dec_options_t *options,
                          loly_codec_stats_t *stats,
                          loly_error_t *error);

/*
 * Sequential streaming input (split volumes / virtual readers).
 *
 * `read_fn(user_data, data, len)` fills up to `len` bytes and returns the
 * number of bytes supplied, 0 at end of input, or a negative value on read
 * error.  It may return short counts; the codec calls it again until the
 * requested bytes are available or end of input is reached.  `total_size` is
 * an optional total stream length hint (0 = unknown).
 *
 * `loly_decode_stream` produces the same result as `loly_decode` on the
 * concatenation of the stream, without requiring the caller to materialise
 * the whole stream in memory first.  `loly_inspect_stream` reads only the
 * 9-byte settings header (and reports `stored_bytes` from `total_size` when
 * known, or by counting the stream when unknown).
 */
typedef long long (*loly_stream_read_fn)(void *user_data, loly_u8 *data,
                                        size_t len);

loly_status_t loly_decode_stream(loly_stream_read_fn read_fn, void *user_data,
                                 loly_u64 total_size, const loly_sink_t *sink,
                                 const loly_dec_options_t *options,
                                 loly_codec_stats_t *stats,
                                 loly_error_t *error);

/* ------------------------------------------------------------------------- */
/* Stream inspection (`info` / `list`)                                       */
/* ------------------------------------------------------------------------- */

typedef struct loly_stream_info {
    loly_u32 struct_size;      /* set to sizeof(loly_stream_info_t)            */
    loly_u32 format_version;   /* e.g. 22 for lolz v22c4b; 0 if unknown        */
    loly_u64 original_size;    /* declared original size, 0 if unknown         */
    loly_u64 stored_bytes;     /* bytes of the stream including header         */
    loly_u64 block_size;       /* 0 if unknown                                 */
    loly_u64 dict_size;        /* 0 if unknown                                 */
    loly_u32 flags;            /* LOLY_INFO_F_* (reserved for codec use)       */
    loly_u32 ldmf;             /* 0/1; 2 = unknown                             */
    loly_u32 lmode;            /* 0/1; 2 = unknown                             */
    loly_u32 threads;          /* thread/block count hint, 0 if unknown        */
    char preview[256];         /* short human summary, NUL-terminated          */
} loly_stream_info_t;

/*
 * Read and validate the stream header without decoding payload.
 * Fills `info`; returns LOLY_OK or LOLY_ERR_FILE.  Non-seekable fd/FILE
 * inputs are accepted and read to EOF to count stored_bytes; the input
 * position after the call is unspecified.
 */
loly_status_t loly_inspect(const loly_input_t *input,
                           loly_stream_info_t *info,
                           loly_error_t *error);

loly_status_t loly_inspect_stream(loly_stream_read_fn read_fn,
                                  void *user_data, loly_u64 total_size,
                                  loly_stream_info_t *info,
                                  loly_error_t *error);


/* ------------------------------------------------------------------------- */
/* Encoder options and entry point (for `loly a`)                            */
/* ------------------------------------------------------------------------- */

/*
 * Default / range notes (see docs/CLI.md for the CLI mapping):
 *   level        1..5 preset (LOLY_AUTO -> default level 3)
 *   dict_size    bytes; 0 = preset default (16..2032 MiB)
 *   block_size   bytes; 0 = preset default (2..512 MiB)
 *   threads      LOLY_AUTO = level default (auto at levels 1-3, one stream
 *                at 4-5), 0 = auto (at least 8 MiB of input per stream), else
 *                1..256.  Only an explicit 1 is
 *                guaranteed to run on the calling thread alone
 *   lmode        multithread block layout (legacy -mtt): 0 or 1
 *   parser_paths LZ parser paths (legacy -tt): 1..256
 *   ldmf         0 off / 1 on
 *   ldmf_min_len 5..12 (legacy -ldl)
 *   ldmf_memory  0..9 (legacy -ldc)
 *   ldmf_parser  0..2 (legacy -lde)
 *   detect       0 off / 1 on (legacy -dt)
 *   oh           8..14 (legacy -oh)
 *   os           0..oh  (legacy -os)
 *   fba          0..4096 (legacy -fba)
 *   fbb          0..4096 (legacy -fbb)
 * Fields left at LOLY_AUTO (or 0 for the u64 sizes) take the preset value.
 */
#define LOLY_ENC_F_NONE 0u
/*
 * LOLY_ENC_F_ROLZ: also use rolz tokens (match class 11; the stream declares
 * rt=1).  Text usually gets 1-3 % smaller; encoding and decoding get slower
 * and decoding needs up to 56 MiB more memory per stream.  The original lolz
 * decoder reads these streams; its packer never writes them.  Libraries that
 * do not know the flag reject it ("unsupported encoder flags").
 */
#define LOLY_ENC_F_ROLZ 0x1u

typedef struct loly_enc_options {
    loly_u32 struct_size;      /* set to sizeof(loly_enc_options_t)            */
    loly_u32 flags;            /* LOLY_ENC_F_*                                 */
    loly_u64 dict_size;        /* bytes; 0 = preset                            */
    loly_u64 block_size;       /* bytes; 0 = preset                            */
    loly_progress_fn progress; /* NULL = none                                  */
    void *progress_user;       /* passed to progress unchanged                 */
    int level;                 /* LOLY_AUTO or 1..5                            */
    int threads;               /* LOLY_AUTO; 0 = auto; 1..256                  */
    int lmode;                 /* LOLY_AUTO or 0..1                            */
    int parser_paths;          /* LOLY_AUTO or 1..256                          */
    int ldmf;                  /* LOLY_AUTO or 0..1                            */
    int ldmf_min_len;          /* LOLY_AUTO or 5..12                           */
    int ldmf_memory;           /* LOLY_AUTO or 0..9                            */
    int ldmf_parser;           /* LOLY_AUTO or 0..2                            */
    int detect;                /* LOLY_AUTO or 0..1                            */
    int oh;                    /* LOLY_AUTO or 8..14                           */
    int os;                    /* LOLY_AUTO or 0..oh                           */
    int fba;                   /* LOLY_AUTO or 0..4096                         */
    int fbb;                   /* LOLY_AUTO or 0..4096                         */
    loly_u32 reserved[8];      /* must be 0                                    */
} loly_enc_options_t;

/*
 * Encode one lolz stream from `input` to `sink`.
 *
 * Inputs of 256 MiB or more are not held in memory: a regular file is read
 * again as needed (and must not change meanwhile), a pipe or FILE* is copied
 * to a private temporary, and so are the compressed records.  Temporaries go
 * to TMPDIR, else /var/tmp (Windows: the system temporary directory), and are
 * gone when the call returns.  Without a usable directory everything stays in
 * memory.  A buffer input stays the caller's.  The output does not depend on
 * which way was taken.
 *
 * Same error/stats/callback contract as loly_decode.  The encoder must emit a
 * valid v22c4b stream readable by both loly and the original decoder.  It does
 * not verify its own output; the CLI optionally round-trips the temp file
 * through loly_decode before publishing (unless --no-verify).  `max_output`
 * does not apply; the sink receives the encoded stream.
 */
loly_status_t loly_encode(const loly_input_t *input,
                          const loly_sink_t *sink,
                          const loly_enc_options_t *options,
                          loly_codec_stats_t *stats,
                          loly_error_t *error);

/* ------------------------------------------------------------------------- */
/* Codec identity / capabilities                                             */
/* ------------------------------------------------------------------------- */

#define LOLY_CAP_DECODE  0x1u
#define LOLY_CAP_ENCODE  0x2u
#define LOLY_CAP_INSPECT 0x4u

/* Short version string of the linked codec core (static storage). */
const char *loly_codec_version(void);

/* Bitmask of LOLY_CAP_* implemented in this build. */
loly_u32 loly_codec_capabilities(void);

#ifdef __cplusplus
}
#endif

#endif /* LOLY_DEC_H */
