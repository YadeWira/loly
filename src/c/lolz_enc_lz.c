/* lolz_enc_lz.c -- encoder-side model templates, greedy LZ parser and type-0
 * token event recording (inverse of the decoder LZ core). */
#include "lolz_enc_lz.h"
#include "lolz_enc_models.h"
#include "lolz_enc_parser.h"
#include "lolz_lz.h"
#include "lolz_tables.h"

#include <stdlib.h>
#include <string.h>

#define LOLZ_ENC_DICT_GUARD 32u

/* ------------------------------------------------------------------------- */
/* Model buffer initial templates (mirror of decoder build_b50 / build_b58)  */
/* ------------------------------------------------------------------------- */

static size_t fill_bin16(uint16_t *d, size_t byte_off, size_t count,
                         uint16_t val)
{
    size_t w = byte_off >> 1;
    size_t i;
    for (i = 0; i < count * 16u; i++) {
        d[w + i] = val;
    }
    return byte_off + count * 32u;
}

static size_t fill_models16(uint16_t *d, size_t byte_off, size_t nmodels)
{
    size_t w = byte_off >> 1;
    size_t m;
    size_t i;
    for (m = 0; m < nmodels; m++) {
        size_t b = w + m * 17u;
        for (i = 0; i < 16u; i++) {
            d[b + i] = (uint16_t)(0x800u * i);
        }
        d[b + 16u] = 0x8000u;
    }
    return byte_off + nmodels * 34u;
}

static size_t fill_models8(uint16_t *d, size_t byte_off, size_t nmodels)
{
    size_t w = byte_off >> 1;
    size_t m;
    size_t i;
    for (m = 0; m < nmodels; m++) {
        size_t b = w + m * 9u;
        for (i = 0; i < 8u; i++) {
            d[b + i] = (uint16_t)(0x1000u * i);
        }
        d[b + 8u] = 0x8000u;
    }
    return byte_off + nmodels * 18u;
}

static void build_b50(uint16_t *d)
{
    size_t off = 0;
    memset(d, 0, LOLZ_ENC_B50_BYTES);
    off = fill_bin16(d, off, 0x92u, 0x2000u);
    off = fill_models16(d, off, 0x248u * 2u);
    off = fill_models16(d, off, 0x400u * 2u);
    off = fill_bin16(d, off, 0x40u, 0x8000u);
    off = fill_models8(d, off, 0x24u * 2u);
    off = fill_models8(d, off, 1u);
    off = fill_models8(d, off, 584u * 2u);
    off = fill_bin16(d, off, 73u, 0x2000u);
    off = fill_models16(d, off, 17u * 2u);
    off = fill_bin16(d, off, 1u, 0x8000u);
    off = fill_models16(d, off, 16u * 2u);
    off = fill_models16(d, off, 256u * 2u);
    off = fill_bin16(d, off, 32u, 0x2000u);
    off = fill_models16(d, off, 584u * 2u);
    off = fill_models16(d, off, 16u);
    off = fill_models16(d, off, 17u * 2u);
    off = fill_bin16(d, off, 1u, 0x8000u);
    off = fill_models16(d, off, 16u * 2u);
    off = fill_models16(d, off, 256u * 2u);
    off = fill_bin16(d, off, 32u, 0x2000u);
    off = fill_models16(d, off, 0x248u * 2u);
    off = fill_models8(d, off, 0x490u * 2u);
    off = fill_models16(d, off, 0x2480u * 2u);
    off = fill_models16(d, off, 0x24u * 2u);
    off = fill_models16(d, off, 1u);
    (void)off;
    d[0xE5FE0u >> 1] = 0x2000u;
    d[(0xE5FE2u) >> 1] = 0x6000u;
    d[(0xE5FE4u) >> 1] = 0x0000u;
}

static void build_b58(uint16_t *d)
{
    size_t off = 0;
    memset(d, 0, LOLZ_ENC_B58_BYTES);
    off = fill_models16(d, off, 0x920u * 2u);
    off = fill_models16(d, off, 0x2480u * 2u);
    off = fill_bin16(d, off, 0x1240u, 0x8000u);
    off = fill_models16(d, off, 0x490u * 2u);
    off = fill_models16(d, off, 0x2480u * 2u);
    off = fill_bin16(d, off, 0x1240u, 0x8000u);
    (void)off;
}


static size_t fill_models32(uint16_t *d, size_t byte_off, size_t nmodels)
{
    size_t w = byte_off >> 1;
    size_t m;
    size_t i;
    for (m = 0; m < nmodels; m++) {
        size_t b = w + m * 33u;
        for (i = 0; i < 32u; i++) {
            d[b + i] = (uint16_t)(0x400u * i);
        }
        d[b + 32u] = 0x8000u;
    }
    return byte_off + nmodels * 66u;
}

static size_t fill_tpl7(uint16_t *d, size_t byte_off, size_t count)
{
    size_t w = byte_off >> 1;
    size_t m;
    size_t i;
    for (m = 0; m < count; m++) {
        size_t b = w + m * 8u;
        for (i = 0; i < 7u; i++) {
            d[b + i] = (uint16_t)((32768u * i) / 7u);
        }
        d[b + 7u] = 0x8000u;
    }
    return byte_off + count * 16u;
}

static size_t fill_tpl9(uint16_t *d, size_t byte_off, size_t count)
{
    size_t w = byte_off >> 1;
    size_t m;
    size_t i;
    for (m = 0; m < count; m++) {
        size_t b = w + m * 16u;
        for (i = 0; i < 9u; i++) {
            d[b + i] = (uint16_t)((32768u * i) / 9u);
        }
        d[b + 9u] = 0x8000u;
        for (i = 10u; i < 16u; i++) {
            d[b + i] = 0u;
        }
    }
    return byte_off + count * 32u;
}

static size_t fill_tpl2d(uint16_t *d, size_t byte_off, size_t count)
{
    static const uint16_t pat[8] = {
        0u, 0x2000u, 0x4000u, 0x6000u, 0x8000u, 0u, 0u, 0u
    };
    size_t w = byte_off >> 1;
    size_t m;
    size_t i;
    for (m = 0; m < count; m++) {
        size_t b = w + m * 8u;
        for (i = 0; i < 8u; i++) {
            d[b + i] = pat[i];
        }
    }
    return byte_off + count * 16u;
}

static void build_b70(uint16_t *d)
{
    size_t off = 0;
    memset(d, 0, LOLZ_ENC_B70_BYTES);
    off = fill_tpl7(d, off, 0xE0u * 2u);
    off = fill_models8(d, off, 0xC0u * 2u);
    off = fill_tpl7(d, off, 0x700u * 2u);
    off = fill_models8(d, off, 0xC0u * 2u);
    off = fill_models32(d, off, 0x20u * 2u);
    off = fill_models8(d, off, 0x90u * 2u);
    off = fill_models32(d, off, 0x400u * 2u);
    off = fill_models32(d, off, 0x10u * 2u);
    off = fill_models8(d, off, 0x90u * 2u);
    off = fill_models32(d, off, 0x400u * 2u);
    off = fill_models32(d, off, 0x100u * 2u);
    off = fill_models8(d, off, 0x90u * 2u);
    off = fill_models32(d, off, 0x400u * 2u);
    off = fill_models32(d, off, 0x10u * 2u);
    off = fill_models8(d, off, 0x90u * 2u);
    off = fill_models32(d, off, 0x400u * 2u);
    off = fill_tpl2d(d, off, 0x920u * 2u);
    off = fill_tpl9(d, off, 0x28u * 2u);
    off = fill_tpl9(d, off, 1u);
    off = fill_bin16(d, off, 0x240u, 0x2000u);
    off = fill_models16(d, off, 0x880u * 2u);
    off = fill_bin16(d, off, 1u, 0x4000u);
    off = fill_models16(d, off, 0x1100u * 2u);
    off = fill_bin16(d, off, 2u, 0x4000u);
    off = fill_models16(d, off, 0x880u * 2u);
    off = fill_models16(d, off, 0x440u * 2u);
    off = fill_models16(d, off, 0x1100u * 2u);
    off = fill_models16(d, off, 0x1100u * 2u);
    off = fill_models8(d, off, 0x4220u * 2u);
    off = fill_models16(d, off, 0x800u * 2u);
    (void)off;
}

static void build_b78(uint16_t *d)
{
    size_t off;
    size_t i;
    memset(d, 0, LOLZ_ENC_B78_BYTES);
    off = 0x38u;
    off = fill_models16(d, off, 0x800u * 2u);
    off = fill_tpl9(d, off, 0x48u * 2u);
    off = fill_bin16(d, off, 0x40u, 0x8000u);
    for (i = 0; i < 2u; i++) {
        fill_models16(d, 0x023A38u + 0x38u + i * 0x22030u, 0x800u * 2u);
    }
    off = 0x067AA0u;
    off = fill_tpl9(d, off, 0x90u * 2u);
    off = fill_bin16(d, off, 0x400u, 0x8000u);
    for (i = 0; i < 3u; i++) {
        fill_models16(d, 0x071EA0u + 0x38u + i * 0x22030u, 0x800u * 2u);
    }
    off = 0x0D7F38u;
    off = fill_tpl9(d, off, 0x120u * 2u);
    off = fill_models8(d, off, 0x800u * 2u);
    for (i = 0; i < 4u; i++) {
        fill_models16(d, 0x0EE738u + 0x38u + i * 0x22030u, 0x800u * 2u);
    }
    off = 0x176800u;
    off = fill_tpl9(d, off, 0x240u * 2u);
    off = fill_models16(d, off, 0x2000u * 2u);
    (void)off;
}

/* ------------------------------------------------------------------------- */
/* Encoder state and rollback snapshots                                      */
/* ------------------------------------------------------------------------- */

int lolz_enc_state_init(lolz_enc_state *st, int cm, uint32_t dict_field,
                        int gm, int dmX, int dmY,
                        int bm, int bc, int bll, int blr, int blo,
                        lolz_ctx *c)
{
    uint64_t dict_bytes;
    memset(st, 0, sizeof(*st));
    dict_field &= 0x7Fu;
    if (dict_field == 0u) {
        return lolz_fail(c, LOLY_ERR_FILE, "zero dictionary");
    }
    dict_bytes = ((uint64_t)dict_field) << 24;
    st->cm = cm ? 1 : 0;
    st->dict_bytes = dict_bytes;
    st->block_count = dict_field;
    if (!lolz_ring_init(&st->ring, dict_bytes, c)) {
        return 0;
    }
    st->b50 = (uint16_t *)malloc((size_t)LOLZ_ENC_B50_BYTES);
    st->b58 = (uint16_t *)malloc((size_t)LOLZ_ENC_B58_BYTES);
    st->b70 = (uint16_t *)malloc((size_t)LOLZ_ENC_B70_BYTES);
    st->b78 = (uint16_t *)malloc((size_t)LOLZ_ENC_B78_BYTES);
    if (st->b50 == NULL || st->b58 == NULL || st->b70 == NULL ||
        st->b78 == NULL) {
        lolz_enc_state_free(st);
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    build_b50(st->b50);
    build_b58(st->b58);
    build_b70(st->b70);
    build_b78(st->b78);
    memset(st->hist, 0, sizeof(st->hist));
    st->lit_state = 0;
    st->ppos = 0u;
    st->abs_pos = 0u;
    st->ctx_mask = 0u;
    /* Model-context shifts = 8 - header values (bm=4, bc=4, bll=8,
     * blr=4, blo=8 by default). */
    st->sh_bm = (uint32_t)((8 - bm) & 0x3F);
    st->sh_bc = (uint32_t)((8 - bc) & 0x3F);
    st->sh_bll = (uint32_t)((8 - bll) & 0x3F);
    st->sh_blo = (uint32_t)((8 - blo) & 0x3F);
    st->sh_blr = (uint32_t)((8 - blr) & 0x3F);
    st->gm = gm;
    st->dmX = dmX;
    st->dmY = dmY;
    st->predictor_state[0] = st->b50[0xE5FE0u >> 1];
    st->predictor_state[1] = st->b50[0xE5FE2u >> 1];
    st->predictor_state[2] = st->b50[0xE5FE4u >> 1];
    memset(st->raw_last, 0, sizeof(st->raw_last));
    return 1;
}

void lolz_enc_state_free(lolz_enc_state *st)
{
    if (st == NULL) {
        return;
    }
    free(st->b50);
    free(st->b58);
    free(st->b70);
    free(st->b78);
    free(st->b68);
    st->b50 = NULL;
    st->b58 = NULL;
    st->b70 = NULL;
    st->b78 = NULL;
    lolz_ring_free(&st->ring);
    memset(st, 0, sizeof(*st));
}

int lolz_enc_state_enable_rolz(lolz_enc_state *st, int rd, lolz_ctx *c)
{
    if (!lolz_enc_rolz_codes_init(&st->rolz_codes, rd)) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "unsupported rolz rd");
    }
    st->b68 = (uint16_t *)calloc(ROLZ_BYTES / 2u, sizeof(uint16_t));
    if (st->b68 == NULL) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    /* mirror of the decoder's rolz_create */
    (void)fill_models16(st->b68, 0u, 0x2480u * 2u);
    (void)fill_models16(st->b68, ROLZ_LEN_ESC, 0x24u * 2u + 1u);
    (void)fill_models16(st->b68, ROLZ_SLOT, 8u);
    (void)fill_bin16(st->b68, ROLZ_BITS, (ROLZ_BYTES - ROLZ_BITS) >> 5,
                     0x2000u);
    return 1;
}

int lolz_enc_snap_init(lolz_enc_snap *snap, int rolz, lolz_ctx *c)
{
    memset(snap, 0, sizeof(*snap));
    snap->b50 = (uint16_t *)malloc((size_t)LOLZ_ENC_B50_BYTES);
    snap->b58 = (uint16_t *)malloc((size_t)LOLZ_ENC_B58_BYTES);
    snap->b70 = (uint16_t *)malloc((size_t)LOLZ_ENC_B70_BYTES);
    snap->b78 = (uint16_t *)malloc((size_t)LOLZ_ENC_B78_BYTES);
    if (rolz) {
        snap->b68 = (uint16_t *)malloc((size_t)ROLZ_BYTES);
    }
    if (snap->b50 == NULL || snap->b58 == NULL || snap->b70 == NULL ||
        snap->b78 == NULL || (rolz && snap->b68 == NULL)) {
        lolz_enc_snap_free(snap);
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    return 1;
}

void lolz_enc_snap_free(lolz_enc_snap *snap)
{
    if (snap == NULL) {
        return;
    }
    free(snap->b50);
    free(snap->b58);
    free(snap->b70);
    free(snap->b78);
    free(snap->b68);
    snap->b68 = NULL;
    snap->b50 = NULL;
    snap->b58 = NULL;
    snap->b70 = NULL;
    snap->b78 = NULL;
}

void lolz_enc_state_snapshot(const lolz_enc_state *st, lolz_enc_snap *snap)
{
    memcpy(snap->b50, st->b50, (size_t)LOLZ_ENC_B50_BYTES);
    memcpy(snap->b58, st->b58, (size_t)LOLZ_ENC_B58_BYTES);
    memcpy(snap->b70, st->b70, (size_t)LOLZ_ENC_B70_BYTES);
    memcpy(snap->b78, st->b78, (size_t)LOLZ_ENC_B78_BYTES);
    if (st->b68 != NULL) {
        memcpy(snap->b68, st->b68, (size_t)ROLZ_BYTES);
    }
    memcpy(snap->hist, st->hist, sizeof(snap->hist));
    snap->lit_state = st->lit_state;
    snap->ppos = st->ppos;
    snap->abs_pos = st->abs_pos;
    snap->ctx_mask = st->ctx_mask;
    memcpy(snap->predictor_state, st->predictor_state,
           sizeof(snap->predictor_state));
    memcpy(snap->raw_last, st->raw_last, sizeof(snap->raw_last));
}

void lolz_enc_state_restore(lolz_enc_state *st, const lolz_enc_snap *snap)
{
    memcpy(st->b50, snap->b50, (size_t)LOLZ_ENC_B50_BYTES);
    memcpy(st->b58, snap->b58, (size_t)LOLZ_ENC_B58_BYTES);
    memcpy(st->b70, snap->b70, (size_t)LOLZ_ENC_B70_BYTES);
    memcpy(st->b78, snap->b78, (size_t)LOLZ_ENC_B78_BYTES);
    if (st->b68 != NULL) {
        memcpy(st->b68, snap->b68, (size_t)ROLZ_BYTES);
    }
    memcpy(st->hist, snap->hist, sizeof(st->hist));
    st->lit_state = snap->lit_state;
    st->ppos = snap->ppos;
    st->abs_pos = snap->abs_pos;
    st->ctx_mask = snap->ctx_mask;
    memcpy(st->predictor_state, snap->predictor_state,
           sizeof(st->predictor_state));
    memcpy(st->raw_last, snap->raw_last, sizeof(st->raw_last));
}

void lolz_enc_state_rollback_raw(lolz_enc_state *st,
                                 const lolz_enc_snap *snap, uint64_t clen)
{
    lolz_enc_state_restore(st, snap);
    /* Raw chunks do not run the token loop, but advance output position.
     * The ring already holds the raw bytes written by the attempted token
     * simulation (tokens reconstruct exactly the chunk bytes). */
    st->ppos = (snap->ppos + clen) % st->dict_bytes;
    st->abs_pos = snap->abs_pos + clen;
}

/* ------------------------------------------------------------------------- */
/* Greedy hash-chain matcher                                                 */
/* ------------------------------------------------------------------------- */

static uint32_t hash3(const uint8_t *p)
{
    uint32_t key = ((uint32_t)p[0] << 16) | ((uint32_t)p[1] << 8) |
                   (uint32_t)p[2];
    return (key * 2654435761u) >> 14; /* 18-bit bucket index */
}

int lolz_enc_matcher_init(lolz_enc_matcher *m, const uint8_t *data,
                          size_t n, uint64_t dict_bytes, uint32_t chunk_max,
                          uint32_t max_chain, int no_lz, uint64_t *hist,
                          lolz_ctx *c)
{
    memset(m, 0, sizeof(*m));
    if ((uint64_t)n > 0x7FFFFFF0ULL) {
        return lolz_fail(c, LOLY_ERR_FILE, "input too large for encoder");
    }
    m->data = data;
    m->n = n;
    /* The original decoder clobbers a few bytes just ahead of the cursor
       (see lolz_ring_special_tail and the 16-byte match copy), so never
       reference the oldest bytes of the window. */
    m->dict_bytes = (dict_bytes > LOLZ_ENC_DICT_GUARD)
                        ? dict_bytes - LOLZ_ENC_DICT_GUARD : dict_bytes;
    if (max_chain < 1u) {
        max_chain = 1u;
    }
    if (max_chain > 1024u) {
        max_chain = 1024u;
    }
    m->max_chain = max_chain;
    m->no_lz = no_lz ? 1 : 0;
    m->hist = hist;
    m->head3 = (int32_t *)malloc((size_t)LOLZ_ENC_H3_BUCKETS *
                                 sizeof(int32_t));
    m->head2 = (int32_t *)malloc(65536u * sizeof(int32_t));
    /*
     * A search at pos only follows candidates >= pos - m->dict_bytes, and
     * every position inserted so far (trials included) lies before the end
     * of the chunk holding pos.  So a ring of window + one chunk entries
     * never overwrites an entry that can still be read.
     */
    {
        uint64_t ring = m->dict_bytes + (uint64_t)chunk_max;
        m->prev_size = ((uint64_t)n < ring) ? n : (size_t)ring;
    }
    m->prev3 = (n > 0u)
                   ? (int32_t *)malloc(m->prev_size * sizeof(int32_t))
                   : NULL;
    if (m->head3 == NULL || m->head2 == NULL ||
        (n > 0u && m->prev3 == NULL)) {
        lolz_enc_matcher_free(m);
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    {
        size_t i;
        for (i = 0u; i < (size_t)LOLZ_ENC_H3_BUCKETS; i++) {
            m->head3[i] = -1;
        }
        for (i = 0u; i < 65536u; i++) {
            m->head2[i] = -1;
        }
    }
    m->inserted = 0u;
    m->chunk_start = 0u;
    m->chunk_end = 0u;
    return 1;
}

void lolz_enc_matcher_free(lolz_enc_matcher *m)
{
    if (m == NULL) {
        return;
    }
    lolz_enc_parser_free(m);
    free(m->head3);
    free(m->head2);
    free(m->prev3);
    free(m->rolz);
    memset(m, 0, sizeof(*m));
}

int lolz_enc_matcher_enable_rolz(lolz_enc_matcher *m, lolz_ctx *c)
{
    m->rolz = (lolz_enc_rolz *)malloc(sizeof(*m->rolz));
    if (m->rolz == NULL) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    lolz_enc_rolz_reset(m->rolz);
    return 1;
}

int lolz_enc_msnap_init(lolz_enc_msnap *snap, const lolz_enc_matcher *m,
                        lolz_ctx *c)
{
    memset(snap, 0, sizeof(*snap));
    snap->n = m->n;
    snap->head3 = (int32_t *)malloc((size_t)LOLZ_ENC_H3_BUCKETS *
                                    sizeof(int32_t));
    snap->head2 = (int32_t *)malloc(65536u * sizeof(int32_t));
    if (m->rolz != NULL) {
        snap->rolz = (lolz_enc_rolz *)malloc(sizeof(*snap->rolz));
    }
    if (snap->head3 == NULL || snap->head2 == NULL ||
        (m->rolz != NULL && snap->rolz == NULL)) {
        lolz_enc_msnap_free(snap);
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    return 1;
}

void lolz_enc_msnap_free(lolz_enc_msnap *snap)
{
    if (snap == NULL) {
        return;
    }
    free(snap->head3);
    free(snap->head2);
    free(snap->rolz);
    memset(snap, 0, sizeof(*snap));
}

void lolz_enc_msnap_take(const lolz_enc_matcher *m, lolz_enc_msnap *snap)
{
    memcpy(snap->head3, m->head3,
           (size_t)LOLZ_ENC_H3_BUCKETS * sizeof(int32_t));
    memcpy(snap->head2, m->head2, 65536u * sizeof(int32_t));
    snap->inserted = m->inserted;
    lolz_enc_msnap_take_rolz(m, snap);
}

void lolz_enc_msnap_take_rolz(const lolz_enc_matcher *m,
                              lolz_enc_msnap *snap)
{
    if (m->rolz != NULL) {
        memcpy(snap->rolz, m->rolz, sizeof(*m->rolz));
    }
}

void lolz_enc_msnap_restore_rolz(lolz_enc_matcher *m,
                                 const lolz_enc_msnap *snap)
{
    if (m->rolz != NULL) {
        memcpy(m->rolz, snap->rolz, sizeof(*m->rolz));
    }
}

/* prev3[] is not saved: a trial only writes entries at or after
 * snap->inserted, and those are written again when reinserted.  The ring
 * slots it took over belong to positions already out of the window. */
void lolz_enc_msnap_restore(lolz_enc_matcher *m, const lolz_enc_msnap *snap)
{
    memcpy(m->head3, snap->head3,
           (size_t)LOLZ_ENC_H3_BUCKETS * sizeof(int32_t));
    memcpy(m->head2, snap->head2, 65536u * sizeof(int32_t));
    m->inserted = snap->inserted;
    lolz_enc_msnap_restore_rolz(m, snap);
}

static void matcher_insert_until(lolz_enc_matcher *m, size_t limit)
{
    const uint8_t *data = m->data;
    size_t n = m->n;
    size_t i = m->inserted;
    size_t slot;
    if (limit > n) {
        limit = n;
    }
    if (i >= limit) {
        return;
    }
    slot = i % m->prev_size;
    while (i < limit) {
        if (i + 3u <= n) {
            uint32_t hb = hash3(data + i);
            m->prev3[slot] = m->head3[hb];
            m->head3[hb] = (int32_t)i;
        }
        if (i + 2u <= n) {
            uint32_t k2 = ((uint32_t)data[i] << 8) | (uint32_t)data[i + 1u];
            m->head2[k2] = (int32_t)i;
        }
        i++;
        if (++slot == m->prev_size) {
            slot = 0u;
        }
    }
    m->inserted = i;
}

void lolz_enc_matcher_advance(lolz_enc_matcher *m, size_t limit)
{
    /* Inserting and recording are otherwise done as late as the next search,
     * which may be far behind: both would then read bytes no longer held.
     * Nothing at or after limit is touched, so doing it early changes
     * nothing that a search can see. */
    if (!m->no_lz) {
        matcher_insert_until(m, limit);
    }
    if (m->rolz != NULL) {
        /* a position is recorded under the byte before it */
        lolz_enc_rolz_sync(m->rolz, m->data, limit + 1u);
    }
}

static size_t matcher_lcp_start(const uint8_t *data, size_t pos,
                                size_t src, size_t maxlen, size_t start)
{
    size_t l = start;
    while (l + 64u <= maxlen &&
           memcmp(data + pos + l, data + src + l, 64u) == 0) {
        l += 64u;
    }
    while (l + 8u <= maxlen) {
        uint64_t a;
        uint64_t b;
        memcpy(&a, data + pos + l, 8u);
        memcpy(&b, data + src + l, 8u);
        if (a != b) {
            break;
        }
        l += 8u;
    }
    while (l < maxlen && data[pos + l] == data[src + l]) {
        l++;
    }
    return l;
}

static uint32_t bitlen64(uint64_t v)
{
    uint32_t n = 0u;
    while (v != 0u) {
        n++;
        v >>= 1;
    }
    return n;
}

#define ENC_REP_LEN_MAX 4201u
#define ENC_NEW_LEN_MAX 4196u

static const uint8_t rep_slots[22] = {
    0u, 1u, 2u, 3u, 17u, 18u, 4u, 5u, 6u, 7u, 8u, 9u, 10u, 11u,
    12u, 13u, 14u, 15u, 16u, 19u, 20u, 21u
};

int lolz_enc_matcher_candidates(lolz_enc_matcher *m, size_t pos,
                                uint32_t maxlen_cap, lolz_enc_cand *out,
                                int cap)
{
    const uint8_t *data = m->data;
    size_t n = m->n;
    uint64_t win;
    int nres = 0;
    uint32_t bestlen = 0u;
    int32_t cand;
    uint32_t steps = 0u;

    if (m->no_lz || cap <= 0 || maxlen_cap < 2u || n == 0u || pos >= n) {
        return 0;
    }
    matcher_insert_until(m, pos);
    win = ((uint64_t)pos < m->dict_bytes) ? (uint64_t)pos : m->dict_bytes;
    /* 2-byte class-1 candidate (dm1 < 64). */
    if (pos + 2u <= n) {
        uint32_t k2 = ((uint32_t)data[pos] << 8) | (uint32_t)data[pos + 1u];
        int32_t cand2 = m->head2[k2];
        if (cand2 >= 0 && (size_t)cand2 < pos) {
            uint64_t dist = (uint64_t)(pos - (size_t)cand2);
            if (dist >= 1u && dist <= 64u && dist <= win) {
                if (nres < cap) {
                    out[nres].len = 2u;
                    out[nres].dm1 = (uint32_t)(dist - 1u);
                    nres++;
                }
                bestlen = 2u;
            }
        }
    }
    if (maxlen_cap < 3u || pos + 3u > n) {
        return nres;
    }
    {
        uint32_t hb = hash3(data + pos);
        uint8_t d0 = data[pos];
        uint8_t d1 = data[pos + 1u];
        uint8_t d2 = data[pos + 2u];
        size_t ring = m->prev_size;
        size_t pos_slot = pos % ring;
        cand = m->head3[hb];
        while (cand >= 0 && steps < m->max_chain) {
            size_t c = (size_t)cand;
            uint64_t dist;
            size_t slot;
            size_t l;

            steps++;
            if (c >= pos) {
                break;
            }
            dist = (uint64_t)(pos - c);
            if (dist > win) {
                break;
            }
            /* c mod ring, from dist <= win < ring or ring == n */
            slot = pos_slot - (size_t)dist;
            if (pos_slot < (size_t)dist) {
                slot += ring;
            }
            if (data[c] != d0 || data[c + 1u] != d1 ||
                data[c + 2u] != d2) {
                cand = m->prev3[slot];
                continue;
            }
            if (bestlen > 0u &&
                data[pos + bestlen] != data[c + bestlen]) {
                cand = m->prev3[slot];
                continue;
            }
            l = matcher_lcp_start(data, pos, c, (size_t)maxlen_cap, 3u);
            if (l > (size_t)bestlen) {
                uint64_t dm1 = dist - 1u;
                if (l >= 5u || dm1 < 524320u) {
                    if (nres < cap) {
                        out[nres].len = (uint32_t)l;
                        out[nres].dm1 = (uint32_t)dm1;
                        nres++;
                    }
                    bestlen = (uint32_t)l;
                    if (l >= (size_t)maxlen_cap) {
                        break;
                    }
                }
            }
            cand = m->prev3[slot];
        }
    }
    return nres;
}

int lolz_enc_matcher_choose(lolz_enc_matcher *m, size_t rel,
                            uint32_t *len_out, uint64_t *arg_out)
{
    const uint8_t *data = m->data;
    size_t pos;
    size_t remaining;
    size_t max_rep;
    size_t dict_bytes;
    uint64_t *hist = m->hist;
    int have_best = 0;
    uint32_t best_len = 0u;
    int best_kind = 0; /* 1 new, 2 rep */
    uint64_t best_arg = 0u;
    int si;
    lolz_enc_cand cands[LOLZ_ENC_MAX_CANDS];
    int ncand;
    int ci;

    if (m->no_lz) {
        return 0;
    }
    pos = m->chunk_start + rel;
    remaining = (m->chunk_end > pos) ? (m->chunk_end - pos) : 0u;
    if (remaining < 2u || m->n == 0u || pos >= m->n) {
        return 0;
    }
    dict_bytes = (size_t)m->dict_bytes;
    max_rep = remaining < (size_t)ENC_REP_LEN_MAX ?
                  remaining : (size_t)ENC_REP_LEN_MAX;

    /* Rep candidates against current live history. */
    for (si = 0; si < 22; si++) {
        int idx = (int)rep_slots[si];
        uint64_t dm1 = hist[idx];
        uint64_t dist = dm1 + 1u;
        size_t src;
        uint32_t minl;
        size_t l;
        if (dist < 1u || dist > (uint64_t)pos ||
            dist > (uint64_t)dict_bytes) {
            continue;
        }
        src = pos - (size_t)dist;
        minl = (idx <= 3) ? 2u : 3u;
        if (max_rep < (size_t)minl) {
            continue;
        }
        if (data[pos] != data[src] ||
            data[pos + 1u] != data[src + 1u]) {
            continue;
        }
        if (minl == 3u && data[pos + 2u] != data[src + 2u]) {
            continue;
        }
        l = matcher_lcp_start(data, pos, src, max_rep, (size_t)minl);
        if (l < (size_t)minl) {
            continue;
        }
        if (!have_best || l > (size_t)best_len ||
            (l == (size_t)best_len && best_kind == 2 &&
             (uint64_t)idx < best_arg)) {
            have_best = 1;
            best_len = (uint32_t)l;
            best_kind = 2;
            best_arg = (uint64_t)idx;
        }
    }

    /* New matches via candidate list. */
    {
        size_t max_new = remaining < (size_t)ENC_NEW_LEN_MAX ?
                             remaining : (size_t)ENC_NEW_LEN_MAX;
        ncand = lolz_enc_matcher_candidates(m, pos, (uint32_t)max_new,
                                            cands, LOLZ_ENC_MAX_CANDS);
        for (ci = 0; ci < ncand; ci++) {
            uint32_t L = cands[ci].len;
            uint32_t dm1 = cands[ci].dm1;
            int better = 0;
            if (!have_best) {
                better = 1;
            } else if (L > best_len) {
                better = 1;
            } else if (L == best_len && best_kind == 1 &&
                       (uint64_t)dm1 < best_arg) {
                better = 1;
            }
            if (better) {
                have_best = 1;
                best_len = L;
                best_kind = 1;
                best_arg = (uint64_t)dm1;
            }
        }
    }
    if (!have_best) {
        return 0;
    }
    *len_out = best_len;
    *arg_out = best_arg;
    return best_kind;
}

/* ------------------------------------------------------------------------- */
/* Length / distance / token event encoders                                  */
/* ------------------------------------------------------------------------- */

#define TGT_16x2 (&lolz_targets_sym16_step2[0][0])
#define TGT_16x4 (&lolz_targets_sym16_step4[0][0])
#define TGT_16x8 (&lolz_targets_sym16_step8[0][0])
#define TGT_8x8 (&lolz_targets_sym8_step8[0][0])
#define TGT_8x16 (&lolz_targets_sym8_step16[0][0])

static uint32_t enc_len_max(void)
{
    uint32_t base = 0u;
    int i;
    for (i = 0; i < 15; i++) {
        base += 1u << lolz_len_code_bits[i];
    }
    return base + (1u << lolz_len_code_bits[15]) + 7u;
}

static uint64_t enc_dist_base(int slot, uint32_t *bits_out)
{
    uint64_t base = 0u;
    int i;
    for (i = 0; i < slot; i++) {
        base += (uint64_t)1u << lolz_dist_code_bits[i];
    }
    *bits_out = (uint32_t)lolz_dist_code_bits[slot];
    return base;
}

static int dist_slot_value(uint64_t dm1, uint32_t *slot_out)
{
    int slot;
    uint64_t acc = 0u;
    for (slot = 0; slot < 31; slot++) {
        uint64_t width = (uint64_t)1u << lolz_dist_code_bits[slot];
        if (dm1 >= acc && dm1 < acc + width) {
            *slot_out = (uint32_t)slot;
            return slot;
        }
        acc += width;
    }
    return -1;
}

static int dist_slot_for(uint64_t dm1, uint32_t *slot_out,
                         lolz_enc_evvec *ev)
{
    int chosen = dist_slot_value(dm1, slot_out);
    if (chosen < 0) {
        ev->failed = 1;
    }
    return chosen;
}

static void encode_length(lolz_enc_evvec *ev, uint16_t *m16,
                          uint32_t off4, uint32_t off5, uint32_t length)
{
    uint32_t maxlen;
    int s2;
    uint32_t base = 0u;
    uint32_t bits = 0u;
    uint32_t off;
    uint32_t s1;
    uint32_t low;
    int i;

    if (ev->failed) {
        return;
    }
    if (length < 8u) {
        lolz_enc_ev_sym16(ev, m16, off4, TGT_16x4, 6u, (int)length);
        return;
    }
    maxlen = enc_len_max();
    if (length > maxlen) {
        ev->failed = 1;
        return;
    }
    s2 = 0;
    base = 0u;
    bits = (uint32_t)lolz_len_code_bits[0];
    {
        uint64_t acc = 0u;
        for (i = 0; i < 16; i++) {
            uint32_t b = (uint32_t)lolz_len_code_bits[i];
            if ((uint64_t)length >= acc + 8u) {
                s2 = i;
                base = (uint32_t)acc;
                bits = b;
            } else {
                break;
            }
            acc += (uint64_t)1u << b;
        }
    }
    off = length - base;
    s1 = 8u + (off & 7u);
    low = (off - s1) >> 3;
    if (s1 < 8u || s1 > 15u) {
        ev->failed = 1;
        return;
    }
    lolz_enc_ev_sym16(ev, m16, off4, TGT_16x4, 6u, (int)s1);
    lolz_enc_ev_sym16(ev, m16, off5, TGT_16x4, 6u, s2);
    if (bits > 3u) {
        if (low >= (1u << (bits - 3u))) {
            ev->failed = 1;
            return;
        }
        lolz_enc_ev_low_bits(ev, bits - 3u, low);
    }
}

static void encode_dist_tail(lolz_enc_evvec *ev, uint16_t *m16,
                             uint32_t base_off, int slot, uint64_t dm1)
{
    uint64_t base_val;
    uint32_t bitlen;
    uint64_t off;
    uint32_t low5;
    uint32_t extra = 0u;
    uint32_t raw = 0u;
    uint32_t s3;
    int bit;

    if (ev->failed) {
        return;
    }
    base_val = enc_dist_base(slot, &bitlen);
    if (dm1 < base_val) {
        ev->failed = 1;
        return;
    }
    off = dm1 - base_val;
    if (bitlen < 32u && off >= ((uint64_t)1u << bitlen)) {
        ev->failed = 1;
        return;
    }
    low5 = (uint32_t)(off & 31u);
    if (bitlen >= 6u) {
        if (bitlen >= 10u) {
            unsigned sh = bitlen - 4u;
            uint64_t rem;
            extra = (uint32_t)(off >> sh);
            rem = off - ((uint64_t)extra << sh);
            raw = (uint32_t)(rem >> 5);
        } else {
            extra = (uint32_t)(off >> 5);
            raw = 0u;
        }
        if (extra > 15u) {
            ev->failed = 1;
            return;
        }
        lolz_enc_ev_sym16(ev, m16,
                          base_off + 0x4A4u + (uint32_t)slot * 0x22u,
                          TGT_16x4, 6u, (int)extra);
        if (bitlen >= 10u) {
            lolz_enc_ev_low_bits(ev, bitlen - 9u, raw);
        }
    }
    s3 = low5 >> 1;
    bit = (int)(low5 & 1u);
    lolz_enc_ev_sym16(ev, m16,
                      base_off + 0x8E4u + extra * 0x440u +
                          (uint32_t)slot * 0x22u,
                      TGT_16x8, 7u, (int)s3);
    lolz_enc_ev_bin(ev, m16,
                    base_off + 0x4CE4u + extra * 0x40u +
                        (uint32_t)slot * 2u,
                    14u, 5u, bit);
}

static void code_sym16(const lolz_enc_state *st, lolz_enc_evvec *ev,
                       uint16_t *mv, uint32_t a_off, uint32_t b_off,
                       uint32_t w_off, const uint16_t *tgt,
                       unsigned shift, int sym)
{
    if (st->cm) {
        lolz_enc_ev_sym16_mixed(ev, mv, a_off, b_off, w_off, tgt, shift,
                                sym);
    } else {
        lolz_enc_ev_sym16(ev, mv, a_off, tgt, shift, sym);
    }
}

static void code_literal(const lolz_enc_state *st, lolz_enc_evvec *ev,
                         uint32_t ctx, uint8_t byte, int lit_state,
                         uint8_t last, uint32_t rep0s)
{
    uint16_t *m58 = st->b58;
    uint32_t hi = (uint32_t)byte >> 4;
    uint32_t lo = (uint32_t)byte & 0xFu;
    uint32_t a_off = ctx * 0x880u +
                     ((uint32_t)rep0s >> st->sh_blr) * 0x22u;
    uint32_t b_off = 0x26C80u + ctx * 0x2200u +
                     (((uint32_t)last >> st->sh_blo) * 0x22u);
    uint32_t w_off = 0xC1E80u +
                     (((uint32_t)last >> st->sh_bc) * 0x920u) +
                     ctx * 0x20u + (uint32_t)lit_state * 2u;
    uint32_t lowctx;
    uint32_t a2_off;
    uint32_t b2_off;
    uint32_t w2_off;

    code_sym16(st, ev, m58, a_off, b_off, w_off, TGT_16x4, 6u, (int)hi);
    lowctx = (hi != ((uint32_t)rep0s >> 4)) ? hi
                                            : (0x10u + ((uint32_t)rep0s & 0xFu));
    a2_off = 0xE6680u + ctx * 0x440u + lowctx * 0x22u;
    b2_off = 0xF9CC0u + ctx * 0x2200u +
             (((uint32_t)last >> st->sh_bll) * 0x22u);
    w2_off = 0x194EC0u +
             (((uint32_t)last >> st->sh_bc) * 0x920u) +
             ctx * 0x20u + (uint32_t)lit_state * 2u;
    code_sym16(st, ev, m58, a2_off, b2_off, w2_off, TGT_16x8, 7u, (int)lo);
}

static void code_match_class(const lolz_enc_state *st, lolz_enc_evvec *ev,
                             uint32_t ctx, int k, int lit_state, uint8_t last,
                             uint32_t rep0s, uint64_t rep0_dist)
{
    uint16_t *m16 = st->b50;
    uint32_t a_off = 0x1240u + ctx * 0x220u +
                     (uint32_t)lit_state * 0x22u;
    uint32_t b_off = 0xAD60u +
                     ((rep0s >> st->sh_bm) * 0x440u) +
                     bitlen64(rep0_dist) * 0x22u;
    uint32_t w_off = 0x1BD60u +
                     (((uint32_t)last >> st->sh_bc) * 0x20u) +
                     (uint32_t)lit_state * 2u;
    code_sym16(st, ev, m16, a_off, b_off, w_off, TGT_16x4, 6u, k);
}

static void emit_dist_slot(const lolz_enc_state *st, lolz_enc_evvec *ev,
                           uint32_t base_off, int slot, int lit_state,
                           uint64_t rep0_dist)
{
    uint32_t bl = bitlen64(rep0_dist);
    uint16_t *m16 = st->b50;
    code_sym16(st, ev, m16, base_off,
               base_off + 0x44u + bl * 0x22u,
               base_off + 0x484u + (uint32_t)lit_state * 2u,
               TGT_16x2, 5u, slot);
}

static void hist_insert17(lolz_enc_state *st, uint64_t dm1)
{
    st->hist[21] = st->hist[20];
    st->hist[20] = st->hist[19];
    st->hist[19] = st->hist[18];
    st->hist[18] = st->hist[17];
    st->hist[17] = dm1;
}

static int emit_new_match(lolz_enc_state *st, lolz_enc_evvec *ev,
                          uint32_t ctx, uint32_t length, uint64_t dm1,
                          int lit_state, uint8_t last, uint32_t rep0s,
                          int *newst)
{
    uint16_t *m16 = st->b50;
    uint64_t rep0_dist = st->hist[0];

    if (length == 2u) {
        uint32_t s1;
        uint32_t s2;
        uint64_t pos_off;
        if (dm1 >= 64u) {
            ev->failed = 1;
            return 0;
        }
        code_match_class(st, ev, ctx, 1, lit_state, last, rep0s, rep0_dist);
        s1 = (uint32_t)(dm1 >> 3);
        s2 = (uint32_t)(dm1 & 7u);
        lolz_enc_ev_sym8(ev, m16, 0x1C560u + ctx * 0x12u, TGT_8x8, 6u, (int)s1);
        pos_off = 0x1CA82u + (uint64_t)ctx * 0x120u +
                  ((lit_state > 9) ? 0x90u : 0u) +
                  (uint64_t)s1 * 0x12u;
        lolz_enc_ev_sym8(ev, m16, (uint32_t)pos_off, TGT_8x16, 7u, (int)s2);
        hist_insert17(st, dm1);
        *newst = (int)lolz_next_state_new_match[lit_state];
        return 1;
    } else {
        uint32_t slot = 0u;
        if (dist_slot_for(dm1, &slot, ev) < 0) {
            return 0;
        }
        if (length == 3u || length == 4u) {
            uint32_t g;
            uint32_t p_off;
            int bit;
            if (slot > 15u) {
                ev->failed = 1;
                return 0;
            }
            code_match_class(st, ev, ctx, 2, lit_state, last, rep0s, rep0_dist);
            emit_dist_slot(st, ev, 0x225C2u, (int)slot, lit_state, rep0_dist);
            encode_dist_tail(ev, m16, 0x225C2u, (int)slot, dm1);
            g = (dm1 != 0u) ? (bitlen64(dm1) & ~3u) : 0u;
            p_off = 0x21CA2u + ctx * 0x20u +
                    ((lit_state == 0) ? 2u : 0u) + g;
            bit = (int)(length - 3u);
            lolz_enc_ev_bin(ev, m16, p_off, 14u, 5u, bit);
            hist_insert17(st, dm1);
            *newst = (int)lolz_next_state_new_match[lit_state];
            return 1;
        }
        if (length > 4196u) {
            ev->failed = 1;
            return 0;
        }
        code_match_class(st, ev, ctx, 3, lit_state, last, rep0s, rep0_dist);
        if (slot < 15u) {
            emit_dist_slot(st, ev, 0x313E6u, (int)slot, lit_state,
                           rep0_dist);
        } else {
            emit_dist_slot(st, ev, 0x313E6u, 15, lit_state, rep0_dist);
            lolz_enc_ev_sym16(ev, m16, 0x313E6u + 0x22u, TGT_16x2, 5u,
                              (int)(slot - 15u));
        }
        encode_dist_tail(ev, m16, 0x313E6u, (int)slot, dm1);
        {
            uint32_t g = bitlen64(dm1);
            uint32_t q = (g >> 2) * 0x44u;
            uint32_t off4 = 0x276A6u + ctx * 0x220u +
                            ((lit_state == 0) ? 0x22u : 0u) + q;
            uint32_t off5 = 0x311C6u + ((g >> 2) * 0x22u);
            encode_length(ev, m16, off4, off5, length - 5u);
        }
        hist_insert17(st, dm1);
        *newst = (int)lolz_next_state_new_match[lit_state];
        return 1;
    }
}

/* Class 11: length, then the age of the history entry.  The distance it
 * stands for enters the history like that of a new match. */
static int emit_rolz_match(lolz_enc_state *st, lolz_enc_evvec *ev,
                           uint32_t ctx, uint32_t length, uint32_t u,
                           uint64_t dm1, int lit_state, uint8_t last,
                           uint32_t rep0s, int *newst)
{
    const lolz_enc_rolz_codes *k = &st->rolz_codes;
    uint16_t *m68 = st->b68;
    uint32_t len = length - 2u;
    uint32_t row;
    int slot;

    if (m68 == NULL || length < 2u || length > LOLZ_ENC_ROLZ_LEN_MAX ||
        u > k->umax) {
        ev->failed = 1;
        return 0;
    }
    code_match_class(st, ev, ctx, 11, lit_state, last, rep0s, st->hist[0]);
    encode_length(ev, m68, ctx * 0x2200u + (uint32_t)lit_state * 0x22u,
                  ROLZ_LEN_ESC, len);
    row = bitlen64(len);
    if (row > 7u) {
        row = 7u;
    }
    slot = lolz_enc_rolz_slot(k, u);
    lolz_enc_ev_sym16(ev, m68, ROLZ_SLOT + row * 0x22u, TGT_16x2, 5u, slot);
    {
        uint32_t v = u - k->base[slot];
        uint32_t node = 1u;
        uint32_t b;
        for (b = k->bits[slot]; b-- > 0u;) {
            int bit = (int)((v >> b) & 1u);
            lolz_enc_ev_bin(ev, m68,
                            ROLZ_BITS + k->base[slot] * 2u + node * 2u,
                            14u, 5u, bit);
            node = node * 2u + (uint32_t)bit;
        }
    }
    hist_insert17(st, dm1);
    *newst = (int)lolz_next_state_new_match[lit_state];
    return 1;
}

static int rep_selector_for(uint64_t idx)
{
    int i;
    for (i = 0; i < 16; i++) {
        if ((uint64_t)lolz_rep_slot_by_symbol[i] == idx) {
            return i;
        }
    }
    return -1;
}

static int emit_rep_match(lolz_enc_state *st, lolz_enc_evvec *ev,
                          uint32_t ctx, uint32_t length, int idx,
                          int lit_state, uint8_t last, uint32_t rep0s,
                          int *newst)
{
    uint16_t *m16 = st->b50;
    uint64_t rep0_dist = st->hist[0];
    uint64_t dm1 = st->hist[idx];

    if (length == 1u) {
        if (idx != 0) {
            ev->failed = 1;
            return 0;
        }
        code_match_class(st, ev, ctx, 0, lit_state, last, rep0s, rep0_dist);
        *newst = (int)lolz_next_state_rep0_byte[lit_state];
        return 1;
    }
    if (length == 2u) {
        int k;
        if (idx > 3) {
            ev->failed = 1;
            return 0;
        }
        k = 12 + idx;
        code_match_class(st, ev, ctx, k, lit_state, last, rep0s, rep0_dist);
        if (idx != 0) {
            int i;
            for (i = idx; i >= 1; i--) {
                st->hist[i] = st->hist[i - 1];
            }
            st->hist[0] = dm1;
        }
        *newst = (int)lolz_next_state_rep_match[lit_state];
        return 1;
    }
    {
        int k;
        uint32_t flag;
        if (idx <= 3) {
            k = 4 + idx;
        } else if (idx == 17) {
            k = 8;
        } else if (idx == 18) {
            k = 9;
        } else if ((idx >= 4 && idx <= 16) ||
                   (idx >= 19 && idx <= 21)) {
            k = 10;
        } else {
            ev->failed = 1;
            return 0;
        }
        if (length < 3u || length > 4201u) {
            ev->failed = 1;
            return 0;
        }
        code_match_class(st, ev, ctx, k, lit_state, last, rep0s, rep0_dist);
        flag = (idx != 0) ? 1u : 0u;
        if (k == 10) {
            int sel = rep_selector_for((uint64_t)idx);
            if (sel < 0) {
                ev->failed = 1;
                return 0;
            }
            lolz_enc_ev_sym16(ev, m16,
                              0x364CAu + ctx * 0x220u +
                                  (uint32_t)lit_state * 0x22u,
                              TGT_16x4, 6u, sel);
        }
        {
            uint32_t base = 0x3FFEAu + ctx * 0x240u +
                            (uint32_t)lit_state * 0x24u + flag * 0x12u;
            if (length <= 9u) {
                lolz_enc_ev_sym8(ev, m16, base, TGT_8x16, 7u,
                                 (int)(length - 3u));
            } else {
                uint32_t extra = length - 10u;
                uint32_t off4 = 0x4A42Au + ctx * 0x2200u +
                                (uint32_t)lit_state * 0x22u +
                                flag * 0x220u;
                uint32_t off5 = 0xE562Au + flag * 0x22u;
                lolz_enc_ev_sym8(ev, m16, base, TGT_8x16, 7u, 7);
                encode_length(ev, m16, off4, off5, extra);
            }
        }
        if (idx != 0) {
            if (idx < 17) {
                int i;
                for (i = idx; i >= 1; i--) {
                    st->hist[i] = st->hist[i - 1];
                }
                st->hist[0] = dm1;
            } else {
                int i;
                for (i = 16; i >= 1; i--) {
                    st->hist[i] = st->hist[i - 1];
                }
                if (idx < 21) {
                    for (i = idx; i < 21; i++) {
                        st->hist[i] = st->hist[i + 1];
                    }
                }
                st->hist[0] = dm1;
                st->hist[21] = (st->ctx_mask > 7u) ?
                                   (uint64_t)st->ctx_mask : 7u;
            }
        }
        *newst = (int)lolz_next_state_rep_match[lit_state];
        return 1;
    }
}

static void ring_write_slice(lolz_enc_state *st, uint64_t cur,
                             const uint8_t *data, size_t len)
{
    uint64_t d = st->dict_bytes;
    uint64_t pos = cur;
    size_t i;
    for (i = 0u; i < len; i++) {
        lolz_ring_write_u(&st->ring, pos, data[i]);
        pos++;
        if (pos == d) {
            pos = 0u;
        }
    }
}

static int chunk_ctx_sid(const lolz_enc_state *st, int typ, size_t rel,
                         uint32_t *ctx_out, uint32_t *sid_out)
{
    uint32_t row_off;
    uint32_t phase;
    uint32_t ctx;
    const uint8_t *rows = (const uint8_t *)lolz_ctx_class_rows;
    if (typ == 0x3E) {
        row_off = 0x0Fu * 16u;
    } else if (typ < 0x24) {
        row_off = (uint32_t)typ * 16u;
    } else {
        row_off = 0x24u * 16u;
    }
    phase = (uint32_t)((uint64_t)rel & (uint64_t)st->ctx_mask);
    ctx = (uint32_t)rows[row_off + phase];
    *ctx_out = ctx;
    *sid_out = (uint32_t)lolz_ctx_special_model[ctx];
    return 1;
}

static uint32_t special_width(int sid)
{
    static const uint8_t widths[9] = { 2u, 6u, 4u, 4u, 8u, 1u, 2u, 3u, 4u };
    if (sid >= 0 && sid <= 8) {
        return (uint32_t)widths[sid];
    }
    return 0u;
}

static int match_len_valid(int kind, uint32_t l, uint64_t arg)
{
    if (kind == 1) {
        uint32_t slot = 0u;
        if (l == 2u) {
            return arg < 64u;
        }
        if (l <= 4u) {
            return dist_slot_value(arg, &slot) >= 0 && slot <= 15u;
        }
        return l <= 4196u;
    }
    if (l == 2u) {
        return arg <= 3u;
    }
    return l >= 3u && l <= 4201u;
}

static int encode_chunk_lz(lolz_enc_state *st, lolz_enc_matcher *m,
                           lolz_enc_evvec *ev, const uint8_t *sdata,
                           size_t total, int typ, int match_min,
                           const lolz_enc_ldmf_span *spans, size_t nspans,
                           lolz_ctx *c)
{
    uint64_t dict_bytes = st->dict_bytes;
    uint64_t ppos_start = st->ppos;
    uint64_t cur = ppos_start % dict_bytes;
    uint64_t abs_start = st->abs_pos;
    uint64_t abs_end = abs_start + (uint64_t)total;
    uint32_t block_idx = (uint32_t)(ppos_start >> 24);
    uint64_t pos_start = ppos_start & 0xFFFFFFu;
    uint8_t last;
    int lit_state = st->lit_state;
    size_t rel = 0u;
    size_t si = 0u;
    uint32_t next_progress = 4096u;
    (void)match_min;

    if (typ < 0x25) {
        st->ctx_mask = (uint32_t)lolz_chunk_pos_mask[typ];
    }
    if (block_idx >= st->block_count) {
        block_idx = 0u;
    }
    if (pos_start == 0u) {
        uint64_t idx = ((uint64_t)block_idx * 0x1000000ULL + dict_bytes - 1u) %
                       dict_bytes;
        last = lolz_ring_read_u(&st->ring, idx);
    } else {
        last = lolz_ring_read_u(&st->ring, cur - 1u);
    }
    while (rel < total) {
        uint32_t ctx = 0u;
        uint32_t sid = 99u;
        int stslot = lit_state;
        uint32_t slot_off;
        uint32_t rep0s;
        uint32_t mlen = 0u;
        uint64_t marg = 0u;
        int kind = 0;
        int64_t src_idx;
        uint64_t abs_pos = abs_start + (uint64_t)rel;
        uint64_t boundary_abs = abs_end;

        if (nspans > 0u && spans != NULL) {
            while (si < nspans && spans[si].end <= abs_pos) {
                si++;
            }
            if (si < nspans && spans[si].start <= abs_pos) {
                uint64_t send = spans[si].end;
                size_t nb;
                if (send > abs_end) {
                    send = abs_end;
                }
                nb = (size_t)(send - abs_pos);
                if (nb == 0u) {
                    si++;
                    continue;
                }
                ring_write_slice(st, cur, sdata + rel, nb);
                if (m != NULL && m->rolz != NULL) {
                    lolz_enc_rolz_skip(m->rolz, m->data, (size_t)abs_pos,
                                       (size_t)abs_pos + nb);
                }
                cur = (cur + (uint64_t)nb) % dict_bytes;
                last = sdata[rel + nb - 1u];
                lit_state = (int)lolz_next_state_ldmf[lit_state];
                rel += nb;
                if (abs_start + (uint64_t)rel >= spans[si].end) {
                    si++;
                }
                if (m != NULL) {
                    lolz_enc_parser_reset(m);
                }
                if (rel >= (size_t)next_progress) {
                    next_progress = (uint32_t)(rel + 4096u);
                    c->progress_partial = rel;
                    if (!lolz_progress(c, LOLY_STAGE_ENCODE)) {
                        return 0;
                    }
                }
                continue;
            }
            if (si < nspans && spans[si].start < boundary_abs) {
                boundary_abs = spans[si].start;
            }
        }
        if (m != NULL) {
            m->chunk_start = (size_t)abs_start;
            m->chunk_end = (size_t)boundary_abs;
        }

        (void)chunk_ctx_sid(st, typ, rel, &ctx, &sid);
        slot_off = ctx * 0x40u + (uint32_t)stslot * 4u;
        src_idx = (int64_t)cur - (int64_t)st->hist[0] - 1;
        rep0s = (uint32_t)lolz_ring_read(&st->ring, src_idx);
        if (m != NULL) {
            kind = lolz_enc_parser_choose(st, m, typ, rel, lit_state,
                                          &mlen, &marg, c);
            if (kind < 0) {
                return 0;
            }
        }
        if (kind != 0 && (uint64_t)mlen > boundary_abs - abs_pos) {
            ev->failed = 1;
            return 0;
        }
        if (kind == 0) {
            uint8_t byte = sdata[rel];
            lolz_enc_ev_bin(ev, st->b50, slot_off, 14u, 5u, 0);
            if (sid != 99u) {
                lolz_enc_ev_bin(ev, st->b50, slot_off + 2u, 14u, 5u, 0);
            }
            code_literal(st, ev, ctx, byte, stslot, last, rep0s);
            lolz_ring_write_u(&st->ring, cur, byte);
            cur++;
            if (cur == dict_bytes) {
                cur = 0u;
            }
            last = byte;
            lit_state = (int)lolz_next_state_literal[stslot];
            rel++;
        } else {
            uint32_t length = mlen;
            uint64_t dm1;
            int newst = 0;
            lolz_enc_ev_bin(ev, st->b50, slot_off, 14u, 5u, 1);
            if (kind == 1) {
                dm1 = marg;
                if (!emit_new_match(st, ev, ctx, length, dm1, stslot, last,
                                    rep0s, &newst)) {
                    return 0;
                }
            } else if (kind == LOLZ_ENC_TOKEN_ROLZ) {
                dm1 = marg & 0xFFFFFFFFu;
                if (!emit_rolz_match(st, ev, ctx, length,
                                     (uint32_t)(marg >> 32), dm1, stslot,
                                     last, rep0s, &newst)) {
                    return 0;
                }
            } else {
                int idx = (int)marg;
                if (idx < 0 || idx >= 22) {
                    ev->failed = 1;
                    return 0;
                }
                dm1 = st->hist[idx];
                if (!emit_rep_match(st, ev, ctx, length, idx, stslot, last,
                                    rep0s, &newst)) {
                    return 0;
                }
            }
            if (rel + (size_t)length > total) {
                ev->failed = 1;
                return 0;
            }
            ring_write_slice(st, cur, sdata + rel, (size_t)length);
            cur = (cur + (uint64_t)length) % dict_bytes;
            last = sdata[rel + (size_t)length - 1u];
            lit_state = newst;
            rel += (size_t)length;
        }
        if (ev->failed) {
            return 0;
        }
        if (rel >= (size_t)next_progress) {
            next_progress = (uint32_t)(rel + 4096u);
            c->progress_partial = rel;
            if (!lolz_progress(c, LOLY_STAGE_ENCODE)) {
                return 0;
            }
        }
    }
    if (m != NULL) {
        m->chunk_end = (size_t)abs_end;
    }
    st->lit_state = lit_state;
    st->ppos = cur;
    st->abs_pos += (uint64_t)total;
    return 1;
}

/* Price of the events ev->ev[from..], in the parser's units (1/4096 bit). */
static uint64_t events_price(const lolz_enc_evvec *ev, size_t from)
{
    uint64_t p = 0u;
    size_t i;
    for (i = from; i < ev->count; i++) {
        uint32_t bits = ev->ev[i].bits;
        uint32_t freq = ev->ev[i].freq;
        uint32_t ti = (bits >= 13u) ? (freq >> (bits - 13u))
                                    : (freq << (13u - bits));
        if (ti < 1u) {
            ti = 1u;
        } else if (ti > 8191u) {
            ti = 8191u;
        }
        p += lolz_price_bits[ti];
    }
    return p;
}

static int encode_chunk_special(lolz_enc_state *st, lolz_enc_matcher *m,
                                lolz_enc_evvec *ev, const uint8_t *sdata,
                                size_t total, int typ, uint32_t aux,
                                int match_min, lolz_ctx *c)
{
    uint64_t dict_bytes = st->dict_bytes;
    uint64_t ppos_start = st->ppos;
    uint64_t cur = ppos_start % dict_bytes;
    uint32_t block_idx = (uint32_t)(ppos_start >> 24);
    uint64_t pos_start = ppos_start & 0xFFFFFFu;
    uint32_t unit;
    int64_t stride;
    uint8_t last;
    int lit_state = st->lit_state;
    size_t rel = 0u;
    uint32_t next_progress = 4096u;
    /* Recent price per byte of the special tokens, times 256; 0 = none yet. */
    uint64_t byte_price = 0u;

    if (typ < 0x25) {
        st->ctx_mask = (uint32_t)lolz_chunk_pos_mask[typ];
    }
    if (typ >= 1 && typ <= 4) {
        unit = (uint32_t)typ;
    } else if (typ == 5) {
        unit = 2u;
    } else if (typ == 6 || typ == 7) {
        unit = 4u;
    } else {
        unit = 1u;
    }
    stride = -((int64_t)aux * (int64_t)unit);
    if (block_idx >= st->block_count) {
        block_idx = 0u;
    }
    if (pos_start == 0u) {
        uint64_t idx = ((uint64_t)block_idx * 0x1000000ULL + dict_bytes - 1u) %
                       dict_bytes;
        last = lolz_ring_read_u(&st->ring, idx);
    } else {
        last = lolz_ring_read_u(&st->ring, cur - 1u);
    }
    if (m != NULL) {
        /* matches must not run past this chunk (or trial sample) */
        m->chunk_start = (size_t)st->abs_pos;
        m->chunk_end = (size_t)st->abs_pos + total;
    }
    while (rel < total) {
        uint32_t ctx = 0u;
        uint32_t sid = 99u;
        int stslot = lit_state;
        uint32_t slot_off;
        uint32_t rep0s;
        uint32_t width;
        uint32_t mlen = 0u;
        uint64_t marg = 0u;
        int kind = 0;
        int64_t src_idx;
        uint32_t min_len;

        (void)chunk_ctx_sid(st, typ, rel, &ctx, &sid);
        slot_off = ctx * 0x40u + (uint32_t)stslot * 4u;
        src_idx = (int64_t)cur - (int64_t)st->hist[0] - 1;
        rep0s = (uint32_t)lolz_ring_read(&st->ring, src_idx);
        width = special_width((int)sid);
        if (m != NULL) {
            kind = lolz_enc_matcher_choose(m, rel, &mlen, &marg);
        }
        if (match_min >= 0) {
            min_len = (uint32_t)match_min;
        } else if (sid == 0u || sid == 2u || sid == 4u) {
            min_len = (width * 4u > 8u) ? (width * 4u) : 8u;
        } else if (sid == 1u || sid == 3u) {
            min_len = width;
        } else if (sid >= 5u && sid <= 8u) {
            min_len = (width <= 1u) ? 2u : (8u * width);
        } else {
            min_len = 2u;
        }
        if (kind != 0 && mlen < min_len) {
            kind = 0;
        }
        if (kind != 0 && typ >= 1 && typ <= 7) {
            const uint8_t *rows = (const uint8_t *)lolz_ctx_class_rows;
            uint32_t row_off = (uint32_t)typ * 16u;
            uint32_t chosen = 0u;
            int found = 0;
            uint32_t l;
            uint32_t start_l = (mlen < 4201u) ? mlen : 4201u;
            if (min_len > 0u) {
                for (l = start_l; l >= min_len; l--) {
                    uint32_t end_phase = (uint32_t)((rel + (size_t)l) &
                                                    (size_t)st->ctx_mask);
                    uint32_t ec = (uint32_t)rows[row_off + end_phase];
                    if (lolz_ctx_special_model[ec] <= 8u) {
                        int ok;
                        if (kind == 1) {
                            ok = match_len_valid(1, l, marg);
                        } else {
                            ok = match_len_valid(2, l, marg);
                        }
                        if (ok) {
                            chosen = l;
                            found = 1;
                            break;
                        }
                    }
                    if (l == 0u) {
                        break;
                    }
                }
            }
            if (!found) {
                kind = 0;
            } else {
                mlen = chosen;
            }
        }
        /* Take the match only if it is cheaper than coding the same bytes
           with the special model at its recent price. */
        if (kind != 0 && byte_price != 0u) {
            uint32_t mc[16];
            uint32_t price;
            memset(mc, 0, sizeof(mc));
            if (kind == 1) {
                price = lolz_enc_price_new_match(st, ctx, stslot, last, rep0s,
                                                 st->hist[0] + 1u, mlen, marg,
                                                 mc);
            } else {
                price = lolz_enc_price_rep_match(st, ctx, stslot, last, rep0s,
                                                 st->hist[0] + 1u, mlen,
                                                 (int)marg,
                                                 st->hist[(int)marg], mc);
            }
            if ((uint64_t)price > (uint64_t)mlen * byte_price / 256u) {
                kind = 0;
            }
        }
        if (kind != 0) {
            uint32_t length = mlen;
            uint64_t dm1;
            int newst = 0;
            lolz_enc_ev_bin(ev, st->b50, slot_off, 14u, 5u, 1);
            if (kind == 1) {
                dm1 = marg;
                if (!emit_new_match(st, ev, ctx, length, dm1, stslot, last,
                                    rep0s, &newst)) {
                    return 0;
                }
            } else {
                int idx = (int)marg;
                if (idx < 0 || idx >= 22) {
                    ev->failed = 1;
                    return 0;
                }
                dm1 = st->hist[idx];
                if (!emit_rep_match(st, ev, ctx, length, idx, stslot, last,
                                    rep0s, &newst)) {
                    return 0;
                }
            }
            if (rel + (size_t)length > total) {
                ev->failed = 1;
                return 0;
            }
            ring_write_slice(st, cur, sdata + rel, (size_t)length);
            cur = (cur + (uint64_t)length) % dict_bytes;
            last = sdata[rel + (size_t)length - 1u];
            lit_state = newst;
            rel += (size_t)length;
        } else if (width != 0u && rel + (size_t)width <= total) {
            uint64_t block_pos;
            size_t price_from;
            const uint8_t *outbytes = sdata + rel;
            lolz_enc_ev_bin(ev, st->b50, slot_off, 14u, 5u, 0);
            lolz_enc_ev_bin(ev, st->b50, slot_off + 2u, 14u, 5u, 1);
            block_pos = ((ppos_start & 0xFFFFFFu) + (uint64_t)rel) &
                        0xFFFFFFu;
            price_from = ev->count;
            if (!lolz_enc_models_encode_special(st, ev, c, (int)sid, cur,
                                                (uint32_t)block_pos, stride,
                                                outbytes, width)) {
                return 0;
            }
            {
                uint64_t now = events_price(ev, price_from) * 256u / width;
                byte_price = (byte_price == 0u)
                                 ? now
                                 : byte_price - byte_price / 16u + now / 16u;
            }
            ring_write_slice(st, cur, outbytes, (size_t)width);
            if (sid >= 5u && m != NULL && m->rolz != NULL) {
                size_t at = (size_t)st->abs_pos + rel;
                lolz_enc_rolz_skip(m->rolz, m->data, at, at + width);
            }
            lolz_ring_special_tail(&st->ring, cur, (int)sid);
            cur = (cur + (uint64_t)width) % dict_bytes;
            rel += (size_t)width;
            last = outbytes[width - 1u];
            lit_state = (int)lolz_next_state_data[stslot];
        } else {
            uint8_t byte = sdata[rel];
            lolz_enc_ev_bin(ev, st->b50, slot_off, 14u, 5u, 0);
            if (sid != 99u) {
                lolz_enc_ev_bin(ev, st->b50, slot_off + 2u, 14u, 5u, 0);
            }
            code_literal(st, ev, ctx, byte, stslot, last, rep0s);
            lolz_ring_write_u(&st->ring, cur, byte);
            cur++;
            if (cur == dict_bytes) {
                cur = 0u;
            }
            last = byte;
            lit_state = (int)lolz_next_state_literal[stslot];
            rel++;
        }
        if (ev->failed) {
            return 0;
        }
        if (rel >= (size_t)next_progress) {
            next_progress = (uint32_t)(rel + 4096u);
            c->progress_partial = rel;
            if (!lolz_progress(c, LOLY_STAGE_ENCODE)) {
                return 0;
            }
        }
    }
    st->lit_state = lit_state;
    st->ppos = cur;
    st->abs_pos += (uint64_t)total;
    return 1;
}

int lolz_enc_state_encode_chunk_ldmf(lolz_enc_state *st,
                                     lolz_enc_matcher *m,
                                     lolz_enc_evvec *ev,
                                     const uint8_t *sdata, size_t total,
                                     int typ, uint32_t aux, int match_min,
                                     const lolz_enc_ldmf_span *spans,
                                     size_t nspans, lolz_ctx *c)
{
    int ok;
    if (m != NULL) {
        lolz_enc_parser_reset(m);
    }
    if (typ >= 1 && typ <= 7) {
        if (nspans > 0u) {
            return lolz_fail(c, LOLY_ERR_INTERNAL,
                             "ldmf spans require a type-0 chunk");
        }
        ok = encode_chunk_special(st, m, ev, sdata, total, typ, aux,
                                  match_min, c);
    } else {
        ok = encode_chunk_lz(st, m, ev, sdata, total, typ, match_min,
                             spans, nspans, c);
    }
    /* a dictionary page that could not be allocated: the models no longer
       follow what a decoder would see */
    if (ok && st->ring.oom) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    return ok;
}

int lolz_enc_state_encode_chunk(lolz_enc_state *st, lolz_enc_matcher *m,
                                lolz_enc_evvec *ev,
                                const uint8_t *sdata, size_t total,
                                int typ, uint32_t aux, int match_min,
                                lolz_ctx *c)
{
    return lolz_enc_state_encode_chunk_ldmf(st, m, ev, sdata, total, typ,
                                            aux, match_min, NULL, 0u, c);
}
