/* lolz_enc_out.c -- encoded streams as lists of pieces. */
#include "lolz_enc_out.h"

#include <stdlib.h>
#include <string.h>

void lolz_enc_out_init(lolz_enc_out *o)
{
    memset(o, 0, sizeof(*o));
}

void lolz_enc_out_free(lolz_enc_out *o)
{
    size_t i;
    for (i = 0u; i < o->n; i++) {
        free(o->p[i].mem);
    }
    free(o->p);
    memset(o, 0, sizeof(*o));
}

int lolz_enc_out_take(lolz_enc_out *o, uint8_t **mem, size_t len,
                      lolz_ctx *c)
{
    uint8_t *m = *mem;
    *mem = NULL;
    if (len == 0u) {
        free(m);
        return 1;
    }
    if (o->n == o->cap) {
        size_t ncap = (o->cap == 0u) ? 16u : o->cap * 2u;
        lolz_enc_piece *np = NULL;
        if (ncap > o->cap && ncap <= (~(size_t)0) / sizeof(*np)) {
            np = (lolz_enc_piece *)realloc(o->p, ncap * sizeof(*np));
        }
        if (np == NULL) {
            free(m);
            return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        }
        o->p = np;
        o->cap = ncap;
    }
    o->p[o->n].mem = m;
    o->p[o->n].len = len;
    o->n++;
    o->len += (uint64_t)len;
    return 1;
}

int lolz_enc_out_copy(lolz_enc_out *o, const uint8_t *data, size_t len,
                      lolz_ctx *c)
{
    uint8_t *m;
    if (len == 0u) {
        return 1;
    }
    m = (uint8_t *)malloc(len);
    if (m == NULL) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    memcpy(m, data, len);
    return lolz_enc_out_take(o, &m, len, c);
}

int lolz_enc_out_emit(lolz_enc_out *o, lolz_ctx *c)
{
    size_t i;
    for (i = 0u; i < o->n; i++) {
        if (!lolz_out_bytes(c, o->p[i].mem, o->p[i].len)) {
            return 0;
        }
        free(o->p[i].mem);
        o->p[i].mem = NULL;
    }
    return 1;
}
