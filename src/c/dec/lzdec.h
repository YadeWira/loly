/* SPDX-License-Identifier: MIT */
#ifndef LZDEC_H
#define LZDEC_H

#include <stddef.h>
#include <stdint.h>

typedef enum {
    LZDEC_OK = 0,
    LZDEC_E_ARG,          /* bad argument */
    LZDEC_E_CORRUPT,      /* input violates the format or is truncated */
    LZDEC_E_UNSUPPORTED,  /* valid header, feature not implemented (RZ = 2) */
    LZDEC_E_MEMORY,       /* allocation failed or memory_limit exceeded */
    LZDEC_E_READ,         /* the read callback failed */
    LZDEC_E_WRITE,        /* the write callback failed */
    LZDEC_E_LIMIT,        /* max_output exceeded */
    LZDEC_E_CANCELLED     /* the progress callback asked to stop */
} lzdec_status;

typedef struct {
    /* Fill up to cap bytes; return the count, 0 at end of input, -1 on error. */
    ptrdiff_t (*read)(void *ctx, uint8_t *buf, size_t cap);
    void *read_ctx;
    /* Consume exactly len bytes in order; return 0, or -1 on error. */
    int (*write)(void *ctx, const uint8_t *buf, size_t len);
    void *write_ctx;
    uint64_t max_output;    /* 0 = unlimited */
    uint64_t memory_limit;  /* 0 = unlimited */
    unsigned threads;       /* decoding threads; 0 or 1 = the caller only */
    /* Optional (NULL: none). in_done input bytes have been completely turned
       into delivered output. Return non-zero to stop the decoding. */
    int (*progress)(void *ctx, uint64_t in_done);
    void *progress_ctx;
} lzdec_params;

/* The fields of a stream header. */
typedef struct {
    unsigned du;            /* window size in units of 16 MiB, per stream */
    uint32_t block_size;    /* bytes */
    unsigned lay;           /* layout, 0 or 1 */
    unsigned streams;       /* 1 when lay = 1 */
    unsigned far_copies;    /* 0 or 1; 0 when lay = 1 */
    unsigned rz;
    unsigned mix;
    unsigned raw;
} lzdec_info;

#define LZDEC_HEADER_SIZE 9

/* LZDEC_BUILD is set while the shared library itself is compiled. Without it
   the entry points of the static library stay hidden in whatever it is linked
   into. */
#if defined(LZDEC_BUILD) && defined(_WIN32)
#define LZDEC_API __declspec(dllexport)
#elif defined(LZDEC_BUILD) && defined(__GNUC__)
#define LZDEC_API __attribute__((visibility("default")))
#else
#define LZDEC_API
#endif

/* Decode one complete stream. On failure, writes a NUL-terminated English
   message into msg when msg != NULL and msg_cap > 0. Bytes already passed to
   write before a failure are to be discarded by the caller. */
LZDEC_API lzdec_status lzdec_run(const lzdec_params *params, char *msg, size_t msg_cap);

/* Check the header at the start of a stream (LZDEC_HEADER_SIZE bytes; len may
   be larger) as lzdec_run does, and describe it. Allocates nothing. *info is
   set only on LZDEC_OK. */
LZDEC_API lzdec_status lzdec_inspect(const uint8_t *data, size_t len,
                                     lzdec_info *info, char *msg, size_t msg_cap);

#endif
