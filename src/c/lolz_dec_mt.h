/* lolz_dec_mt.h -- threaded decode of multi-stream (mtt0) files, and the
   input framing it shares with the serial decoder in loly_dec.c. */
#ifndef LOLZ_DEC_MT_H
#define LOLZ_DEC_MT_H

#include <stddef.h>
#include <stdint.h>

#include "lolz_common.h"
#include "lolz_lz.h"

/* Sequential input of the decoder: a buffer or a read callback. */
typedef struct decode_reader decode_reader;

uint64_t lolz_reader_pos(const decode_reader *r);

/*
 * Read data record number `idx` of a mtt0 file; a16 is the buffer size field
 * of the stream it belongs to.  Returns 1 with rec and len set (owned is the
 * copy to free, NULL for buffer input), 0 at the terminator, -1 after
 * reporting the error on `c`.
 */
int lolz_mt0_record(decode_reader *rd, uint64_t idx, uint32_t a16,
                    const uint8_t **rec, uint8_t **owned, size_t *len,
                    lolz_ctx *c);

/*
 * Decode all data records of a mtt0 file on one thread per stream, at most
 * `threads` of them running (0: one per CPU).  `states` are the S streams,
 * with their headers read.  Only the calling thread touches `rd`, the output
 * sink and the progress callback of `c`.
 *
 * Returns 1 when done, 0 after an error on `c`, and -1 when nothing was read
 * or written and the caller must decode serially.
 */
int lolz_mt0_decode(lolz_ctx *c, lolz_dec_state *states, const uint32_t *A16,
                    int S, uint64_t block_size, decode_reader *rd,
                    uint32_t threads);

#endif /* LOLZ_DEC_MT_H */
