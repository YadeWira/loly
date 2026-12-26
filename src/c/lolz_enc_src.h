/*
 * lolz_enc_src.h -- the encoder's input: in memory, or a regular file read by
 * position so that it never has to be held whole.
 */
#ifndef LOLZ_ENC_SRC_H
#define LOLZ_ENC_SRC_H

#include <stddef.h>
#include <stdint.h>

#include "lolz_common.h"

#define LOLZ_ENC_MAX_STREAMS 16

/*
 * One of three forms:
 *  - data: the whole input in a buffer (not owned);
 *  - stream[]: one owned buffer per mtt0 stream (lolz_enc_src_split);
 *  - paged: a regular file, read where needed (lolz_enc_src_page).
 * With streams > 1 the data and paged forms need lolz_enc_src_map.
 */
typedef struct lolz_enc_src {
    const uint8_t *data;
    size_t len;
    int streams;          /* mtt0 streams; 1 means no split */
    uint8_t *stream[LOLZ_ENC_MAX_STREAMS];
    int paged;
    lolz_input_file file; /* paged: owned, closed by lolz_enc_src_free */
    uint8_t *sums;        /* paged: SHA-256 state of each piece of the file */
    /* How mtt0 deals the input out to its streams. */
    uint64_t block_target;
    uint64_t full_rounds;
    uint64_t tail_off[LOLZ_ENC_MAX_STREAMS]; /* of each share of the rest */
} lolz_enc_src;

/* One stream's bytes. */
typedef struct lolz_enc_view {
    const uint8_t *mem;   /* all of them, or NULL: use lolz_enc_view_read */
    size_t len;
    const lolz_enc_src *src;
    int stream;
} lolz_enc_view;

/*
 * Take over file (at its start position) as the input: read it once to record
 * what it holds, so that a later change is noticed.  Returns 1 on success
 * (file then belongs to src), 0 when it cannot be read, -1 out of memory
 * (recorded in c only in the last case).
 */
int lolz_enc_src_page(lolz_enc_src *src, const lolz_input_file *file,
                      lolz_ctx *c);

/* The bytes [off, off+len) of one stream.  0 on failure, recorded in c. */
int lolz_enc_view_read(const lolz_enc_view *v, uint64_t off, uint8_t *dst,
                       size_t len, lolz_ctx *c);

#endif /* LOLZ_ENC_SRC_H */
