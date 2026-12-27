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
    lolz_tmp_free(o->tmp);
    memset(o, 0, sizeof(*o));
}

static int out_add(lolz_enc_out *o, uint8_t *mem, uint64_t off, size_t len,
                   lolz_ctx *c)
{
    if (o->n == o->cap) {
        size_t ncap = (o->cap == 0u) ? 16u : o->cap * 2u;
        lolz_enc_piece *np = NULL;
        if (ncap > o->cap && ncap <= (~(size_t)0) / sizeof(*np)) {
            np = (lolz_enc_piece *)realloc(o->p, ncap * sizeof(*np));
        }
        if (np == NULL) {
            free(mem);
            return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        }
        o->p = np;
        o->cap = ncap;
    }
    o->p[o->n].mem = mem;
    o->p[o->n].off = off;
    o->p[o->n].len = len;
    o->n++;
    o->len += (uint64_t)len;
    return 1;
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
    return out_add(o, m, 0u, len, c);
}

int lolz_enc_out_spooled(lolz_enc_out *o, uint64_t off, size_t len,
                         lolz_ctx *c)
{
    if (len == 0u) {
        return 1;
    }
    return out_add(o, NULL, off, len, c);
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

#define ENC_OUT_COPY ((size_t)1u << 20)

int lolz_enc_out_emit(lolz_enc_out *o, lolz_ctx *c)
{
    size_t i;
    uint8_t *buf = NULL;
    int ok = 0;
    for (i = 0u; i < o->n; i++) {
        lolz_enc_piece *pc = &o->p[i];
        if (pc->mem != NULL) {
            if (!lolz_out_bytes(c, pc->mem, pc->len)) {
                goto done;
            }
            free(pc->mem);
            pc->mem = NULL;
        } else {
            uint64_t off = pc->off;
            size_t left = pc->len;
            if (buf == NULL) {
                buf = (uint8_t *)malloc(ENC_OUT_COPY);
                if (buf == NULL) {
                    (void)lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
                    goto done;
                }
            }
            while (left > 0u) {
                size_t n = (left < ENC_OUT_COPY) ? left : ENC_OUT_COPY;
                if (!lolz_tmp_read(o->tmp, off, buf, n)) {
                    (void)lolz_fail(c, LOLY_ERR_FILE,
                                    "cannot read the encoder temporary");
                    goto done;
                }
                if (!lolz_out_bytes(c, buf, n)) {
                    goto done;
                }
                off += n;
                left -= n;
            }
        }
    }
    ok = 1;
done:
    free(buf);
    return ok;
}
