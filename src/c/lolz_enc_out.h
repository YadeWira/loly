/*
 * lolz_enc_out.h -- one encoded stream held as a list of pieces, so that an
 * AUTO candidate can be measured, kept or dropped without copying it.
 */
#ifndef LOLZ_ENC_OUT_H
#define LOLZ_ENC_OUT_H

#include <stddef.h>
#include <stdint.h>

#include "lolz_common.h"

typedef struct lolz_enc_piece {
    uint8_t *mem;         /* owned */
    size_t len;
} lolz_enc_piece;

typedef struct lolz_enc_out {
    lolz_enc_piece *p;
    size_t n;
    size_t cap;
    uint64_t len;         /* total bytes */
} lolz_enc_out;

void lolz_enc_out_init(lolz_enc_out *o);
void lolz_enc_out_free(lolz_enc_out *o);
/* Append a copy of len bytes.  0 on failure, recorded in c. */
int lolz_enc_out_copy(lolz_enc_out *o, const uint8_t *data, size_t len,
                      lolz_ctx *c);
/* Append *mem and take it over (*mem becomes NULL), also on failure. */
int lolz_enc_out_take(lolz_enc_out *o, uint8_t **mem, size_t len,
                      lolz_ctx *c);
/* Write all pieces to c's sink, releasing each one as it goes. */
int lolz_enc_out_emit(lolz_enc_out *o, lolz_ctx *c);

#endif /* LOLZ_ENC_OUT_H */
