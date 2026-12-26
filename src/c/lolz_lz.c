/* lolz_lz.c -- model templates, chunk header and LZ core decoder. */
#include "lolz_lz.h"
#include "lolz_models.h"
#include "lolz_tables.h"

#include <stdlib.h>
#include <string.h>

#define B50_BYTES 0xE5FE8u
#define B58_BYTES 0x1B96C0u
#define B70_BYTES 0x2A7C00u
#define B78_BYTES 0x207800u
#define B90_BYTES 0x4A5Cu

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

static void build_b50(uint16_t *d)
{
    size_t off = 0;
    size_t base;
    memset(d, 0, B50_BYTES);
    off = fill_bin16(d, off, 0x92u, 0x2000u);
    off = fill_models16(d, off, 0x248u * 2u);
    off = fill_models16(d, off, 0x400u * 2u);
    off = fill_bin16(d, off, 0x40u, 0x8000u);
    base = off;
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
    (void)base;
    d[0xE5FE0u >> 1] = 0x2000u;
    d[(0xE5FE2u) >> 1] = 0x6000u;
    d[(0xE5FE4u) >> 1] = 0x0000u;
}

static void build_b58(uint16_t *d)
{
    size_t off = 0;
    memset(d, 0, B58_BYTES);
    off = fill_models16(d, off, 0x920u * 2u);
    off = fill_models16(d, off, 0x2480u * 2u);
    off = fill_bin16(d, off, 0x1240u, 0x8000u);
    off = fill_models16(d, off, 0x490u * 2u);
    off = fill_models16(d, off, 0x2480u * 2u);
    off = fill_bin16(d, off, 0x1240u, 0x8000u);
    (void)off;
}

static void build_b70(uint16_t *d)
{
    size_t off = 0;
    memset(d, 0, B70_BYTES);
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
    memset(d, 0, B78_BYTES);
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

static void build_b90(uint16_t *d)
{
    static const size_t Ts[3] = { 0x54u, 0x1900u, 0x31ACu };
    size_t i;
    size_t t;
    memset(d, 0, B90_BYTES);
    for (i = 0; i < 8u; i++) {
        d[i] = 0x4000u;
    }
    for (i = 0; i < 16u; i++) {
        d[(0x10u >> 1) + i] = (uint16_t)(0x800u * i);
    }
    d[0x30u >> 1] = 0x8000u;
    for (i = 0; i < 16u; i++) {
        d[(0x32u >> 1) + i] = (uint16_t)(0x800u * i);
    }
    d[0x52u >> 1] = 0x8000u;
    for (t = 0; t < 3u; t++) {
        size_t T = Ts[t];
        size_t off;
        off = fill_bin16(d, T + 0x0Cu, 1u, 0x4000u);
        off = fill_models16(d, T + 0x2Cu, 32u);
        off = fill_models16(d, T + 0x46Cu, 32u);
        off = fill_bin16(d, T + 0x8ACu, 128u, 0x4000u);
        (void)off;
    }
}

int lolz_templates_build(lolz_templates *t, lolz_ctx *c)
{
    t->b50 = NULL;
    t->b58 = NULL;
    t->b70 = NULL;
    t->b78 = NULL;
    t->b90 = NULL;
    t->ldmf = NULL;
    t->built = 0;
    t->b50 = (uint16_t *)malloc((B50_BYTES / 2u) * sizeof(uint16_t));
    t->b58 = (uint16_t *)malloc((B58_BYTES / 2u) * sizeof(uint16_t));
    t->b70 = (uint16_t *)malloc((B70_BYTES / 2u) * sizeof(uint16_t));
    t->b78 = (uint16_t *)malloc((B78_BYTES / 2u) * sizeof(uint16_t));
    t->b90 = (uint16_t *)malloc((B90_BYTES / 2u) * sizeof(uint16_t));
    t->ldmf = (uint16_t *)malloc(LOLZ_LDMF_MODEL_WORDS * sizeof(uint16_t));
    if (t->b50 == NULL || t->b58 == NULL || t->b70 == NULL ||
        t->b78 == NULL || t->b90 == NULL || t->ldmf == NULL) {
        lolz_templates_free(t);
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    build_b50(t->b50);
    build_b58(t->b58);
    build_b70(t->b70);
    build_b78(t->b78);
    build_b90(t->b90);
    lolz_ldmf_template_build(t->ldmf);
    t->built = 1;
    return 1;
}

void lolz_templates_free(lolz_templates *t)
{
    free(t->b50);
    free(t->b58);
    free(t->b70);
    free(t->b78);
    free(t->b90);
    free(t->ldmf);
    t->b50 = NULL;
    t->b58 = NULL;
    t->b70 = NULL;
    t->b78 = NULL;
    t->b90 = NULL;
    t->ldmf = NULL;
    t->built = 0;
}

/* ------------------------------------------------------------------------- */
/* rolz (match class 11), only for streams with rt=1                         */
/* ------------------------------------------------------------------------- */

/* The original keeps, for each value of the previous byte, a ring of the last
   (rd+1)*0x800 dictionary positions produced after that byte.  Literals, all
   matches (class 11 included), raw chunks and special tokens of states 0..4
   add to it, one entry per byte.  Predictor tokens (states 5..8) and ldmf
   copies do not.  A token names an entry by its age.  Rings are never reset
   during the life of a stream state. */

typedef struct rolz_ring {
    uint32_t *pos;
    uint32_t cap;
    uint32_t next;
    uint32_t n;                 /* valid entries, at most `size' */
} rolz_ring;

struct lolz_rolz {
    uint32_t size;              /* entries per ring */
    uint32_t base[16];          /* first index of each of the 16 codes */
    uint8_t bits[16];
    uint16_t *model;
    rolz_ring ring[256];        /* grown on demand */
};

static void rolz_free(lolz_rolz *z)
{
    int i;
    if (z == NULL) {
        return;
    }
    for (i = 0; i < 256; i++) {
        free(z->ring[i].pos);
    }
    free(z->model);
    free(z);
}

/* Code 0 is index 0; then `count' codes of each width, one fewer per wider
   step until the widest one. */
void lolz_rolz_codes(int rd, uint32_t code_base[16], uint8_t code_bits[16])
{
    uint32_t b = lolz_rolz_code_params[rd & 0xFF];
    uint32_t count = b & 0x1Fu;
    uint32_t max_bits = (b >> 5) + 8u;
    uint32_t bits = 1u;
    uint32_t step = 2u;
    uint32_t base = 1u;
    uint32_t idx = 1u;
    uint32_t i;
    code_base[0] = 0u;
    code_bits[0] = 0u;
    while (idx < 16u) {
        for (i = 0; i < count && idx < 16u; i++) {
            code_base[idx] = base;
            code_bits[idx] = (uint8_t)bits;
            idx++;
            base += step;
        }
        if (bits < max_bits) {
            count = (count >= 2u) ? count - 1u : 1u;
            bits++;
            step *= 2u;
        }
    }
}

static lolz_rolz *rolz_create(int rd)
{
    lolz_rolz *z = (lolz_rolz *)calloc(1u, sizeof(*z));
    if (z == NULL) {
        return NULL;
    }
    z->model = (uint16_t *)calloc(ROLZ_BYTES / 2u, sizeof(uint16_t));
    if (z->model == NULL) {
        free(z);
        return NULL;
    }
    z->size = ((uint32_t)rd + 1u) * 0x800u;
    lolz_rolz_codes(rd, z->base, z->bits);
    fill_models16(z->model, 0u, 0x2480u * 2u);
    fill_models16(z->model, ROLZ_LEN_ESC, 0x24u * 2u + 1u);
    fill_models16(z->model, ROLZ_SLOT, 8u);
    fill_bin16(z->model, ROLZ_BITS, (ROLZ_BYTES - ROLZ_BITS) >> 5, 0x2000u);
    return z;
}

/* Record that the byte at dictionary position `pos' follows byte `key'. */
static int rolz_put(lolz_rolz *z, uint8_t key, uint64_t pos, lolz_ctx *c)
{
    rolz_ring *g = &z->ring[key];
    if (g->next == g->cap) {
        if (g->cap == z->size) {
            g->next = 0u;
        } else {
            uint32_t cap = g->cap ? g->cap * 2u : 64u;
            uint32_t *p;
            if (cap > z->size) {
                cap = z->size;
            }
            p = (uint32_t *)realloc(g->pos, (size_t)cap * sizeof(uint32_t));
            if (p == NULL) {
                return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            }
            g->pos = p;
            g->cap = cap;
        }
    }
    g->pos[g->next++] = (uint32_t)pos;
    if (g->n < z->size) {
        g->n++;
    }
    return 1;
}

/* rolz_put for `len' bytes taken from `data', written at position `pos';
   `key' is the byte before them. */
static int rolz_put_bytes(lolz_rolz *z, uint8_t key, uint64_t pos,
                          const uint8_t *data, uint64_t len,
                          uint64_t dict_bytes, lolz_ctx *c)
{
    uint64_t i;
    pos %= dict_bytes;
    for (i = 0; i < len; i++) {
        if (!rolz_put(z, key, pos, c)) {
            return 0;
        }
        key = data[i];
        if (++pos == dict_bytes) {
            pos = 0u;
        }
    }
    return 1;
}

/* Same, for bytes already copied into the ring. */
static int rolz_put_copied(lolz_rolz *z, uint8_t key, uint64_t pos,
                           lolz_ring *ring, uint32_t len,
                           uint64_t dict_bytes, lolz_ctx *c)
{
    uint32_t i;
    for (i = 0; i < len; i++) {
        if (!rolz_put(z, key, pos, c)) {
            return 0;
        }
        key = lolz_ring_get_u_fast(ring, pos);
        if (++pos == dict_bytes) {
            pos = 0u;
        }
    }
    return 1;
}

/* Position of the u-th most recent entry after byte `key'. */
static int rolz_get(const lolz_rolz *z, uint8_t key, uint32_t u,
                    uint32_t *pos)
{
    const rolz_ring *g = &z->ring[key];
    int64_t j;
    if (u >= g->n) {
        return 0;
    }
    j = (int64_t)g->next - 1 - (int64_t)u;
    if (j < 0) {
        j += (int64_t)z->size;
    }
    *pos = g->pos[j];
    return 1;
}

/* ------------------------------------------------------------------------- */
/* Decoder state                                                             */
/* ------------------------------------------------------------------------- */

int lolz_state_init(lolz_dec_state *st, const lolz_params *p,
                    const lolz_templates *tpl, lolz_ctx *c)
{
    uint64_t dict_bytes;
    memset(st, 0, sizeof(*st));
    st->p = p;
    st->tpl = tpl;
    st->ctx = c;
    dict_bytes = ((uint64_t)(p->dict & 0x7F)) << 24;
    if (dict_bytes == 0u) {
        return lolz_fail(c, LOLY_ERR_FILE, "zero dictionary");
    }
    st->dict_bytes = dict_bytes;
    st->block_count = (uint32_t)(dict_bytes >> 24);
    if (!lolz_ring_init(&st->ring, dict_bytes, c)) {
        return 0;
    }
    st->b50 = (uint16_t *)malloc((B50_BYTES / 2u) * sizeof(uint16_t));
    st->b58 = (uint16_t *)malloc((B58_BYTES / 2u) * sizeof(uint16_t));
    st->b70 = (uint16_t *)malloc((B70_BYTES / 2u) * sizeof(uint16_t));
    st->b78 = (uint16_t *)malloc((B78_BYTES / 2u) * sizeof(uint16_t));
    st->b90 = (uint16_t *)malloc((B90_BYTES / 2u) * sizeof(uint16_t));
    if (st->b50 == NULL || st->b58 == NULL || st->b70 == NULL ||
        st->b78 == NULL || st->b90 == NULL) {
        lolz_state_free(st);
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    memcpy(st->b50, tpl->b50, B50_BYTES);
    memcpy(st->b58, tpl->b58, B58_BYTES);
    memcpy(st->b70, tpl->b70, B70_BYTES);
    memcpy(st->b78, tpl->b78, B78_BYTES);
    memcpy(st->b90, tpl->b90, B90_BYTES);
    if (p->rt == 1) {
        st->rolz = rolz_create(p->rd);
        if (st->rolz == NULL) {
            lolz_state_free(st);
            return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        }
    }
    st->hdr_flagctx = 0;
    st->hdr_prev_type = 0;
    st->ldmf = NULL;
    memset(st->hist, 0, sizeof(st->hist));
    st->abs_pos = 0u;
    st->ppos = 0u;
    st->lit_state = 0;
    st->last_byte = 0u;
    st->produced_total = 0u;
    st->ctx_mask = (1u << (uint32_t)p->pc) - 1u;
    st->predictor_state[0] = st->b50[0xE5FE0u >> 1];
    st->predictor_state[1] = st->b50[0xE5FE2u >> 1];
    st->predictor_state[2] = st->b50[0xE5FE4u >> 1];
    memset(st->raw_last, 0, sizeof(st->raw_last));
    st->sh_bm = (uint32_t)((8 - p->bm) & 0x3F);
    st->sh_bc = (uint32_t)((8 - p->bc) & 0x3F);
    st->sh_bll = (uint32_t)((8 - p->bll) & 0x3F);
    st->sh_blo = (uint32_t)((8 - p->blo) & 0x3F);
    st->sh_blr = (uint32_t)((8 - p->blr) & 0x3F);
    return 1;
}

void lolz_state_free(lolz_dec_state *st)
{
    if (st == NULL) {
        return;
    }
    free(st->b50);
    free(st->b58);
    free(st->b70);
    free(st->b78);
    free(st->b90);
    st->b50 = NULL;
    st->b58 = NULL;
    st->b70 = NULL;
    st->b78 = NULL;
    st->b90 = NULL;
    rolz_free(st->rolz);
    st->rolz = NULL;
    lolz_ring_free(&st->ring);
    if (st->ldmf != NULL) {
        lolz_ldmf_state_free(st->ldmf);
        st->ldmf = NULL;
    }
}

int lolz_state_start_hdr(lolz_dec_state *st, const uint8_t *h, size_t hlen,
                         lolz_ctx *c)
{
    if (hlen < 4u) {
        return lolz_fail(c, LOLY_ERR_FILE, "H stream too short");
    }
    lolz_rans_init(&st->hdr_r, h, hlen);
    return 1;
}

int lolz_state_init_ldmf(lolz_dec_state *st, const uint8_t *blob, size_t len,
                         lolz_ctx *c)
{
    lolz_ldmf_state *ls = NULL;
    if (!lolz_ldmf_state_create(st->tpl->ldmf, blob, len, st->dict_bytes, c,
                                &ls)) {
        return 0;
    }
    st->ldmf = ls;
    return 1;
}

/* ------------------------------------------------------------------------- */
/* Chunk header decoder                                                      */
/* ------------------------------------------------------------------------- */

static uint32_t b90_getbyte(const lolz_dec_state *st, uint32_t byte_off)
{
    return (uint32_t)(st->b90[byte_off >> 1] & 0xFFu);
}

static void b90_setbyte(lolz_dec_state *st, uint32_t byte_off, uint32_t v)
{
    uint16_t *p = &st->b90[byte_off >> 1];
    *p = (uint16_t)(((uint32_t)*p & 0xFF00u) | (v & 0xFFu));
}

static void hdr_val(lolz_dec_state *st, uint32_t T, uint32_t *out)
{
    uint32_t state = b90_getbyte(st, T + 8u);
    int bit = lolz_rans_bin_fast(&st->hdr_r, st->b90, T + 0x0Cu + state * 2u, 15u,
                            4);
    int sym;
    int exp;
    uint32_t row;
    uint32_t node;
    uint32_t acc;
    uint32_t poff;
    int i;
    state = ((state << 1) | (uint32_t)bit) & 3u;
    b90_setbyte(st, T + 8u, state);
    if (bit == 0) {
        b90_setbyte(st, T + 10u, 0u);
        *out = 0u;
        return;
    }
    row = b90_getbyte(st, T + 10u);
    sym = lolz_rans_sym16_fast(&st->hdr_r, st->b90, T + 0x2Cu + row * 0x22u,
                          &lolz_targets_sym16_step2[0][0], 5);
    if (sym == 15) {
        int s2 = lolz_rans_sym16_fast(&st->hdr_r, st->b90,
                                 T + 0x46Cu + row * 0x22u,
                                 &lolz_targets_sym16_step2[0][0], 5);
        exp = 15 + s2;
    } else {
        exp = sym;
    }
    node = 1u;
    acc = 1u;
    poff = T + 0x8ACu + (uint32_t)exp * 0x80u;
    for (i = 0; i < exp; i++) {
        int b = lolz_rans_bin_fast(&st->hdr_r, st->b90, poff + node * 2u, 15u, 4);
        node = ((uint32_t)b + 2u * node) & 0x3Fu;
        acc = (uint32_t)b + 2u * acc;
    }
    b90_setbyte(st, T + 10u, (uint32_t)(exp + 1) & 0xFFu);
    *out = acc;
}

static int decode_chunk(lolz_dec_state *st, int *typ_out, uint32_t *A_out,
                        uint32_t *B_out, uint32_t *C_out)
{
    int bit = lolz_rans_bin_fast(&st->hdr_r, st->b90,
                            (uint32_t)st->hdr_flagctx * 2u, 15u, 5);
    int typ;
    uint32_t A = 0u;
    uint32_t B = 0u;
    uint32_t C = 0u;
    if (bit == 0) {
        int s1;
        st->hdr_flagctx = 0;
        s1 = lolz_rans_sym16_fast(&st->hdr_r, st->b90, 0x10u,
                             &lolz_targets_sym16_step2[0][0], 5);
        if (s1 < 15) {
            typ = (int)lolz_chunk_type_primary[s1];
        } else {
            int s2 = lolz_rans_sym16_fast(&st->hdr_r, st->b90, 0x32u,
                                     &lolz_targets_sym16_step2[0][0], 5);
            typ = (int)lolz_chunk_type_escape[s2 & 15];
        }
    } else {
        st->hdr_flagctx = 1;
        typ = st->hdr_prev_type;
    }
    st->hdr_prev_type = typ;
    hdr_val(st, 0x54u, &A);
    if (typ == 0x3F) {
        B = A;
        C = 0u;
    } else {
        hdr_val(st, 0x1900u, &B);
        if (typ < 0x10 && lolz_chunk_type_has_aux[typ] != 0u) {
            hdr_val(st, 0x31ACu, &C);
        }
    }
    *typ_out = typ;
    *A_out = A;
    *B_out = B;
    *C_out = C;
    return 1;
}

/* ------------------------------------------------------------------------- */
/* LZ helper decoders                                                        */
/* ------------------------------------------------------------------------- */

static const uint32_t len_code_bases[16] = {
    0u, 8u, 16u, 24u, 32u, 40u, 56u, 72u,
    88u, 120u, 152u, 216u, 344u, 600u, 1112u, 2136u
};
static const uint64_t dist_code_bases[31] = {
    0x0ULL, 0x20ULL, 0x40ULL, 0x60ULL, 0xA0ULL, 0x120ULL, 0x220ULL,
    0x420ULL, 0x820ULL, 0x1020ULL, 0x2020ULL, 0x4020ULL, 0x8020ULL,
    0x10020ULL, 0x20020ULL, 0x40020ULL, 0x80020ULL, 0x80040ULL,
    0x80080ULL, 0x80100ULL, 0x100100ULL, 0x200100ULL, 0x400100ULL,
    0x800100ULL, 0x1000100ULL, 0x2000100ULL, 0x4000100ULL,
    0x8000100ULL, 0x10000100ULL, 0x20000100ULL, 0x40000100ULL
};

static uint32_t len_code_base(int slot, uint32_t *bits_out)
{
    int s = slot & 15;
    *bits_out = (uint32_t)lolz_len_code_bits[s];
    return len_code_bases[s];
}

static uint64_t dist_code_base(int slot, uint32_t *bits_out)
{
    *bits_out = (uint32_t)lolz_dist_code_bits[slot];
    return dist_code_bases[slot];
}

static uint32_t decode_length(lolz_rans *r, uint16_t *m16, uint32_t off4,
                              uint32_t off5)
{
    int s1 = lolz_rans_sym16_fast(r, m16, off4, &lolz_targets_sym16_step4[0][0],
                             6);
    uint32_t res;
    int s2;
    uint32_t bits;
    uint32_t base;
    if (s1 < 8) {
        return (uint32_t)s1;
    }
    s2 = lolz_rans_sym16_fast(r, m16, off5, &lolz_targets_sym16_step4[0][0], 6);
    base = len_code_base(s2, &bits);
    res = (uint32_t)s1 + base;
    if (bits > 3u) {
        res += lolz_rans_low_bits_fast(r, (int)(bits - 3u)) * 8u;
    }
    return res;
}

static uint64_t decode_dist_tail(lolz_rans *r, uint16_t *m16,
                                 uint32_t base_off, int slot)
{
    uint64_t val;
    uint32_t bitlen;
    uint32_t extra = 0u;
    int s3;
    int bit;
    uint32_t sh;
    val = dist_code_base(slot, &bitlen);
    if (bitlen >= 6u) {
        extra = (uint32_t)lolz_rans_sym16_fast(r, m16,
                                          base_off + 0x4A4u +
                                              (uint32_t)slot * 0x22u,
                                          &lolz_targets_sym16_step4[0][0],
                                          6);
        sh = (bitlen < 9u) ? 5u : (bitlen - 4u);
        val += (uint64_t)extra << sh;
        if (bitlen >= 10u) {
            uint32_t raw = lolz_rans_low_bits_fast(r, (int)(bitlen - 9u));
            val += (uint64_t)raw << 5;
        }
    }
    s3 = lolz_rans_sym16_fast(r, m16,
                         base_off + 0x8E4u + extra * 0x440u +
                             (uint32_t)slot * 0x22u,
                         &lolz_targets_sym16_step8[0][0], 7);
    bit = lolz_rans_bin_fast(r, m16,
                        base_off + 0x4CE4u + extra * 0x40u +
                            (uint32_t)slot * 2u,
                        14, 5);
    return val + (uint64_t)s3 * 2u + (uint64_t)bit;
}

static uint64_t decode_dist_result(lolz_dec_state *st, lolz_rans *r,
                                   int is_dist3, int lit_state,
                                   uint64_t rep0_dist)
{
    uint16_t *m16 = st->b50;
    uint32_t base_off = is_dist3 ? 0x313E6u : 0x225C2u;
    uint32_t bl = lolz_bitlen64(rep0_dist);
    uint32_t a_off = base_off;
    uint32_t b_off = base_off + 0x44u + bl * 0x22u;
    uint32_t w_off = base_off + 0x484u + (uint32_t)lit_state * 2u;
    int slot;
    if (st->p->cm) {
        uint16_t w = m16[w_off >> 1];
        uint16_t neww = w;
        slot = lolz_rans_mixed16_fast(r, m16, a_off, m16, b_off, w,
                                      &lolz_targets_sym16_step2[0][0], 5,
                                      &neww);
        m16[w_off >> 1] = neww;
    } else {
        slot = lolz_rans_sym16_fast(r, m16, a_off,
                               &lolz_targets_sym16_step2[0][0], 5);
    }
    if (is_dist3 && slot == 15) {
        int s2 = lolz_rans_sym16_fast(r, m16, base_off + 0x22u,
                                 &lolz_targets_sym16_step2[0][0], 5);
        slot = 15 + s2;
    }
    if (slot < 0 || slot >= 31) {
        return 0u;
    }
    return decode_dist_tail(r, m16, base_off, slot);
}

static int decode_literal(lolz_dec_state *st, lolz_rans *r, uint32_t ctx,
                          int lit_state, uint8_t last, uint64_t cur,
                          uint8_t *out)
{
    uint16_t *m58 = st->b58;
    int64_t src_idx = (int64_t)cur - (int64_t)st->hist[0] - 1;
    uint32_t rep0s = (uint32_t)lolz_ring_read_fast(&st->ring, src_idx);
    uint32_t a_off = ctx * 0x880u +
                     ((uint32_t)((uint64_t)rep0s >> st->sh_blr)) * 0x22u;
    int hi;
    int lo;
    if (st->p->cm) {
        uint32_t b_off = 0x26C80u + ctx * 0x2200u +
                         ((uint32_t)((uint64_t)last >> st->sh_blo)) * 0x22u;
        uint32_t w_off = 0xC1E80u +
                         ((uint32_t)((uint64_t)last >> st->sh_bc)) * 0x920u +
                         ctx * 0x20u + (uint32_t)lit_state * 2u;
        uint16_t w = m58[w_off >> 1];
        uint16_t neww = w;
        hi = lolz_rans_mixed16_fast(r, m58, a_off, m58, b_off, w,
                                    &lolz_targets_sym16_step4[0][0], 6,
                                    &neww);
        m58[w_off >> 1] = neww;
    } else {
        hi = lolz_rans_sym16_fast(r, m58, a_off,
                             &lolz_targets_sym16_step4[0][0], 6);
    }
    if (r->error) {
        return 0;
    }
    {
        uint32_t lowctx = (hi != (int)(rep0s >> 4)) ? (uint32_t)hi
                                                     : (0x10u + (rep0s & 0xFu));
        uint32_t a2_off = 0xE6680u + ctx * 0x440u + lowctx * 0x22u;
        if (st->p->cm) {
            uint32_t b2_off = 0xF9CC0u + ctx * 0x2200u +
                              ((uint32_t)((uint64_t)last >> st->sh_bll)) *
                                  0x22u;
            uint32_t w2_off = 0x194EC0u +
                              ((uint32_t)((uint64_t)last >> st->sh_bc)) *
                                  0x920u +
                              ctx * 0x20u + (uint32_t)lit_state * 2u;
            uint16_t w2 = m58[w2_off >> 1];
            uint16_t neww2 = w2;
            lo = lolz_rans_mixed16_fast(r, m58, a2_off, m58, b2_off, w2,
                                        &lolz_targets_sym16_step8[0][0], 7,
                                        &neww2);
            m58[w2_off >> 1] = neww2;
        } else {
            lo = lolz_rans_sym16_fast(r, m58, a2_off,
                                 &lolz_targets_sym16_step8[0][0], 7);
        }
        if (r->error) {
            return 0;
        }
        *out = (uint8_t)(((uint32_t)hi << 4) | (uint32_t)lo);
        return 1;
    }
}

static void hist_shift_insert(lolz_dec_state *st, int count, uint64_t v)
{
    int i;
    for (i = count; i >= 1; i--) {
        st->hist[i] = st->hist[i - 1];
    }
    st->hist[0] = v;
}

static int decode_match(lolz_dec_state *st, lolz_rans *r, uint32_t ctx,
                        int lit_state, uint8_t last, uint32_t rep0s,
                        uint64_t rep0_dist, uint64_t cur,
                        uint32_t *length_out, uint64_t *dm1_out,
                        int *newst_out)
{
    uint16_t *m16 = st->b50;
    int cm = st->p->cm;
    uint32_t a_off = 0x1240u + ctx * 0x220u + (uint32_t)lit_state * 0x22u;
    int k;
    if (cm) {
        uint32_t b_off = 0xAD60u +
                         ((uint32_t)((uint64_t)rep0s >> st->sh_bm)) * 0x440u +
                         lolz_bitlen64(rep0_dist) * 0x22u;
        uint32_t w_off = 0x1BD60u +
                         ((uint32_t)((uint64_t)last >> st->sh_bc)) * 0x20u +
                         (uint32_t)lit_state * 2u;
        uint16_t w = m16[w_off >> 1];
        uint16_t neww = w;
        k = lolz_rans_mixed16_fast(r, m16, a_off, m16, b_off, w,
                                   &lolz_targets_sym16_step4[0][0], 6,
                                   &neww);
        m16[w_off >> 1] = neww;
    } else {
        k = lolz_rans_sym16_fast(r, m16, a_off,
                            &lolz_targets_sym16_step4[0][0], 6);
    }
    if (r->error) {
        return 0;
    }
    if (k == 0) {
        *length_out = 1u;
        *dm1_out = st->hist[0];
        *newst_out = (int)lolz_next_state_rep0_byte[lit_state];
        return 1;
    }
    if (k == 1) {
        int s1;
        int s2;
        uint64_t dm1;
        s1 = lolz_rans_sym8_fast(r, m16, 0x1C560u + ctx * 0x12u,
                            &lolz_targets_sym8_step8[0][0], 6);
        s2 = lolz_rans_sym8_fast(r, m16,
                            0x1CA82u + ctx * 0x120u +
                                (lit_state > 9 ? 0x90u : 0u) +
                                (uint32_t)s1 * 0x12u,
                            &lolz_targets_sym8_step16[0][0], 7);
        if (r->error) {
            return 0;
        }
        dm1 = (uint64_t)s2 + (uint64_t)s1 * 8u;
        st->hist[21] = st->hist[20];
        st->hist[20] = st->hist[19];
        st->hist[19] = st->hist[18];
        st->hist[18] = st->hist[17];
        st->hist[17] = dm1;
        *length_out = 2u;
        *dm1_out = dm1;
        *newst_out = (int)lolz_next_state_new_match[lit_state];
        return 1;
    }
    if (k == 2) {
        uint64_t dm1 = decode_dist_result(st, r, 0, lit_state, rep0_dist);
        uint32_t d32 = (uint32_t)(dm1 & 0xFFFFFFFFULL);
        uint32_t g = d32 ? (lolz_bitlen32(d32) & ~3u) : 0u;
        uint32_t p_off = 0x21CA2u + ctx * 0x20u +
                         (lit_state == 0 ? 2u : 0u) + g;
        int bit;
        if (r->error) {
            return 0;
        }
        bit = lolz_rans_bin_fast(r, m16, p_off, 14, 5);
        if (r->error) {
            return 0;
        }
        *length_out = (uint32_t)(3 + bit);
        *dm1_out = dm1;
        *newst_out = (int)lolz_next_state_new_match[lit_state];
        st->hist[21] = st->hist[20];
        st->hist[20] = st->hist[19];
        st->hist[19] = st->hist[18];
        st->hist[18] = st->hist[17];
        st->hist[17] = dm1;
        return 1;
    }
    if (k == 3) {
        uint64_t dm1 = decode_dist_result(st, r, 1, lit_state, rep0_dist);
        uint32_t d32 = (uint32_t)(dm1 & 0xFFFFFFFFULL);
        uint32_t g = d32 ? lolz_bitlen32(d32) : 0u;
        uint32_t q = (g >> 2) * 0x44u;
        uint32_t off4 = 0x276A6u + ctx * 0x220u +
                        (lit_state == 0 ? 0x22u : 0u) + q;
        uint32_t off5 = 0x311C6u + (g >> 2) * 0x22u;
        uint32_t len;
        if (r->error) {
            return 0;
        }
        len = decode_length(r, m16, off4, off5) + 5u;
        if (r->error) {
            return 0;
        }
        *length_out = len;
        *dm1_out = dm1;
        *newst_out = (int)lolz_next_state_new_match[lit_state];
        st->hist[21] = st->hist[20];
        st->hist[20] = st->hist[19];
        st->hist[19] = st->hist[18];
        st->hist[18] = st->hist[17];
        st->hist[17] = dm1;
        return 1;
    }
    if (k >= 4 && k <= 10) {
        int idx;
        uint32_t flag;
        uint64_t dm1;
        int s;
        uint32_t length;
        if (k == 10) {
            int sel = lolz_rans_sym16_fast(r, m16,
                                      0x364CAu + ctx * 0x220u +
                                          (uint32_t)lit_state * 0x22u,
                                      &lolz_targets_sym16_step4[0][0], 6);
            if (r->error) {
                return 0;
            }
            idx = (int)lolz_rep_slot_by_symbol[sel & 15];
        } else {
            idx = (int)lolz_rep_slot_by_class[k - 4];
        }
        flag = (idx != 0) ? 1u : 0u;
        dm1 = st->hist[idx];
        if (idx != 0) {
            if (idx < 17) {
                hist_shift_insert(st, idx, dm1);
            } else {
                int i;
                for (i = 16; i >= 1; i--) {
                    st->hist[i] = st->hist[i - 1];
                }
                for (i = idx; i < 21; i++) {
                    st->hist[i] = st->hist[i + 1];
                }
                st->hist[0] = dm1;
                st->hist[21] = (st->ctx_mask > 7u) ? (uint64_t)st->ctx_mask
                                                   : 7u;
            }
        }
        s = lolz_rans_sym8_fast(r, m16,
                           0x3FFEAu + ctx * 0x240u +
                               (uint32_t)lit_state * 0x24u + flag * 0x12u,
                           &lolz_targets_sym8_step16[0][0], 7);
        if (r->error) {
            return 0;
        }
        length = (uint32_t)s + 3u;
        if (s == 7) {
            uint32_t extra = decode_length(r, m16,
                                           0x4A42Au + ctx * 0x2200u +
                                               (uint32_t)lit_state * 0x22u +
                                               flag * 0x220u,
                                           0xE562Au + flag * 0x22u);
            if (r->error) {
                return 0;
            }
            length = 10u + extra;
        }
        *length_out = length;
        *dm1_out = dm1;
        *newst_out = (int)lolz_next_state_rep_match[lit_state];
        return 1;
    }
    if (k == 11) {
        lolz_rolz *z = st->rolz;
        uint32_t len;
        uint32_t row;
        uint32_t base;
        uint32_t nbits;
        uint32_t node = 1u;
        uint32_t src = 0u;
        uint32_t i;
        int slot;
        uint64_t dm1;
        if (z == NULL) {
            return lolz_fail(st->ctx, LOLY_ERR_FILE, (st->p->rt == 0)
                                 ? "rolz class 11 without rt"
                                 : "rolz-only mode (rt=2) is not supported");
        }
        len = decode_length(r, z->model,
                            ctx * 0x2200u + (uint32_t)lit_state * 0x22u,
                            ROLZ_LEN_ESC);
        if (r->error) {
            return 0;
        }
        row = lolz_bitlen32(len);
        if (row > 7u) {
            row = 7u;
        }
        slot = lolz_rans_sym16_fast(r, z->model, ROLZ_SLOT + row * 0x22u,
                                    &lolz_targets_sym16_step2[0][0], 5);
        base = z->base[slot & 15];
        nbits = z->bits[slot & 15];
        for (i = 0; i < nbits; i++) {
            int b = lolz_rans_bin_fast(r, z->model,
                                       ROLZ_BITS + base * 2u + node * 2u, 14,
                                       5);
            node = node * 2u + (uint32_t)b;
        }
        if (r->error) {
            return 0;
        }
        if (!rolz_get(z, last, base + (node & ((1u << nbits) - 1u)), &src)) {
            return lolz_fail(st->ctx, LOLY_ERR_FILE,
                             "rolz index past the history");
        }
        /* from here on an ordinary match at a distance not in the stream */
        dm1 = (cur > src) ? cur - src - 1u : cur + st->dict_bytes - src - 1u;
        st->hist[21] = st->hist[20];
        st->hist[20] = st->hist[19];
        st->hist[19] = st->hist[18];
        st->hist[18] = st->hist[17];
        st->hist[17] = dm1;
        *length_out = len + 2u;
        *dm1_out = dm1;
        *newst_out = (int)lolz_next_state_new_match[lit_state];
        return 1;
    }
    {
        int idx = k - 12;
        uint64_t dm1;
        if (idx < 0 || idx > 15) {
            return lolz_fail(st->ctx, LOLY_ERR_FILE, "invalid match class");
        }
        dm1 = st->hist[idx];
        if (idx != 0) {
            hist_shift_insert(st, idx, dm1);
        }
        *length_out = 2u;
        *dm1_out = dm1;
        *newst_out = (int)lolz_next_state_rep_match[lit_state];
        return 1;
    }
}

/* ------------------------------------------------------------------------- */
/* Chunk payload / block decode                                              */
/* ------------------------------------------------------------------------- */

/* Copy a match (length bytes from src to cur in the ring and output).
   Returns 0 on output failure/limit.  The fast path handles the common
   non-test, within-cap case in page-sized chunks straight into the output
   buffer; the slow path preserves exact per-byte limit/test_only behavior. */
static int copy_match_bytes(lolz_ring *ring, uint64_t dict_bytes,
                            uint64_t src, uint64_t *cur_io, uint32_t length,
                            uint8_t *last_out, lolz_ctx *c)
{
    uint64_t cur = *cur_io;
    uint64_t srcp = src;
    uint64_t curp = cur;
    uint64_t left = (uint64_t)length;
    uint8_t last = *last_out;
    if (c->failed) {
        return 0;
    }
    if (c->test_only ||
        (c->max_output != 0u &&
         (c->out_total > c->max_output ||
          left > c->max_output - c->out_total))) {
        while (left > 0u) {
            uint8_t b = lolz_ring_get_u_fast(ring, srcp);
            lolz_ring_set_u_fast(ring, curp, b);
            if (!lolz_out_byte(c, b)) {
                return 0;
            }
            srcp++;
            if (srcp == dict_bytes) {
                srcp = 0u;
            }
            curp++;
            if (curp == dict_bytes) {
                curp = 0u;
            }
            last = b;
            left--;
        }
        *cur_io = curp;
        *last_out = last;
        return 1;
    }
    while (left > 0u) {
        uint64_t spage = srcp >> 16;
        uint64_t dpage = curp >> 16;
        uint64_t soff = srcp & 0xFFFFu;
        uint64_t doff = curp & 0xFFFFu;
        uint64_t n = left;
        size_t space = (size_t)LOLZ_OBUF_SIZE - c->obuf_len;
        uint8_t *sp;
        uint8_t *dp;
        uint8_t *op;
        if (n > 0x10000u - soff) {
            n = 0x10000u - soff;
        }
        if (n > 0x10000u - doff) {
            n = 0x10000u - doff;
        }
        if (n > (uint64_t)space) {
            n = (uint64_t)space;
        }
        sp = ring->pages[spage];
        dp = ring->pages[dpage];
        if (dp == NULL) {
            dp = lolz_ring_page_ensure(ring, dpage);
        }
        op = c->obuf + c->obuf_len;
        if (sp != NULL && dp != NULL) {
            uint64_t k;
            if (sp == dp) {
                for (k = 0; k < n; k++) {
                    uint8_t b = sp[soff + k];
                    dp[doff + k] = b;
                    op[k] = b;
                }
            } else {
                memcpy(op, sp + soff, (size_t)n);
                memcpy(dp + doff, sp + soff, (size_t)n);
            }
        } else if (sp != NULL) {
            memcpy(op, sp + soff, (size_t)n);
        } else {
            memset(op, 0, (size_t)n);
            if (dp != NULL) {
                memset(dp + doff, 0, (size_t)n);
            }
        }
        last = op[n - 1u];
        c->obuf_len += (size_t)n;
        c->out_total += n;
        srcp += n;
        if (srcp == dict_bytes) {
            srcp = 0u;
        }
        curp += n;
        if (curp == dict_bytes) {
            curp = 0u;
        }
        left -= n;
        if (c->obuf_len == (size_t)LOLZ_OBUF_SIZE) {
            if (!lolz_out_flush(c)) {
                return 0;
            }
        }
    }
    *cur_io = curp;
    *last_out = last;
    return 1;
}

static uint64_t decode_chunk_main(lolz_dec_state *st, const uint8_t *payload,
                                  size_t payload_len, uint64_t nbytes,
                                  int typ, int64_t c50, lolz_ctx *c)
{
    lolz_rans r;
    uint16_t *m16 = st->b50;
    lolz_ring *ring = &st->ring;
    uint64_t dict_bytes = st->dict_bytes;
    uint32_t mask = st->ctx_mask;
    uint32_t row_off;
    int lit_state = st->lit_state;
    uint64_t ppos_start = st->ppos;
    uint64_t cur = ppos_start % dict_bytes;
    uint64_t rel = 0u;
    uint64_t total = nbytes;
    uint64_t abs_pos = st->abs_pos;
    int ldmf_on = (st->ldmf != NULL);
    uint32_t block_idx = (uint32_t)(ppos_start >> 24);
    uint64_t pos_start = ppos_start & 0xFFFFFFULL;
    uint8_t last;
    lolz_rolz *rolz = st->rolz;
    if (nbytes == 0u) {
        return 0u;
    }
    lolz_rans_init(&r, payload, payload_len);
    row_off = ((uint32_t)(typ == 0x3E ? 0x0F : (typ < 0x24 ? typ : 0x24))) * 16u;
    if (block_idx >= st->block_count) {
        block_idx = 0u;
    }
    if (pos_start == 0u) {
        /* previous byte of the ring: the last byte of the previous 16 MiB
           block, or of the dictionary for the first one */
        uint64_t idx = ((uint64_t)block_idx * 0x1000000ULL + dict_bytes - 1u) %
                       dict_bytes;
        last = lolz_ring_get_u_fast(ring, idx);
    } else {
        last = lolz_ring_read_fast(ring, (int64_t)cur - 1);
    }
    while (rel < total) {
        uint32_t phase;
        uint32_t ctx;
        uint32_t sid;
        uint32_t slot_off;
        int outcome;
        if (!lolz_tick_fast(c)) {
            return 0u;
        }
        if (ldmf_on) {
            if (st->ldmf->LD0 <= abs_pos &&
                !lolz_ldmf_advance(st->ldmf, ring, abs_pos, c)) {
                return 0u;
            }
            if (abs_pos >= st->ldmf->LD1) {
                uint8_t lastb = 0u;
                int has_last = 0;
                uint32_t nb = 0u;
                if (!lolz_ldmf_take_match(st->ldmf, ring, &cur, &abs_pos,
                                          &lastb, &has_last, &nb, c)) {
                    return 0u;
                }
                if (has_last) {
                    last = lastb;
                }
                rel += nb;
                lit_state = (int)lolz_next_state_ldmf[lit_state];
                continue;
            }
        }
        phase = (uint32_t)(rel & (uint64_t)mask);
        ctx = (uint32_t)(((const uint8_t *)lolz_ctx_class_rows)[row_off + phase]);
        sid = (uint32_t)lolz_ctx_special_model[ctx];
        slot_off = ctx * 0x40u + (uint32_t)lit_state * 4u;
        outcome = 0;
        if (lolz_rans_bin_fast(&r, m16, slot_off, 14, 5) != 0) {
            outcome = 1;
        } else {
            /* 9..13 (float chunk types 32..36, -dtf1) code the second bit too;
               they never select a special model */
            if (sid != 99u) {
                outcome = (lolz_rans_bin_fast(&r, m16, slot_off + 2u, 14, 5) != 0)
                              ? 2
                              : 0;
            } else {
                outcome = 0;
            }
        }
        if (r.error) {
            lolz_fail(c, LOLY_ERR_FILE, "rANS stream underrun");
            return 0u;
        }
        if (outcome == 0) {
            uint8_t byte = 0u;
            if (!decode_literal(st, &r, ctx, lit_state, last, cur, &byte)) {
                if (r.error) {
                    lolz_fail(c, LOLY_ERR_FILE, "rANS stream underrun");
                }
                return 0u;
            }
            lolz_ring_set_u_fast(ring, cur, byte);
            if (rolz != NULL && !rolz_put(rolz, last, cur, c)) {
                return 0u;
            }
            if (!lolz_out_byte_fast(c, byte)) {
                return 0u;
            }
            cur++;
            if (cur == dict_bytes) {
                cur = 0u;
            }
            rel++;
            abs_pos++;
            last = byte;
            lit_state = (int)lolz_next_state_literal[lit_state];
        } else if (outcome == 1) {
            int64_t rep_idx = (int64_t)cur - (int64_t)st->hist[0] - 1;
            uint32_t rep0s = (uint32_t)lolz_ring_read_fast(ring, rep_idx);
            uint32_t length = 0u;
            uint64_t dm1 = 0u;
            int newst = 0;
            uint64_t dist;
            uint64_t src;
            uint8_t junk[16];
            uint32_t njunk = 0u;
            uint64_t junk_at = 0u;
            if (!decode_match(st, &r, ctx, lit_state, last, rep0s,
                              st->hist[0], cur, &length, &dm1, &newst)) {
                if (r.error) {
                    lolz_fail(c, LOLY_ERR_FILE, "rANS stream underrun");
                }
                return 0u;
            }
            if ((uint64_t)length > total - rel) {
                lolz_fail(c, LOLY_ERR_FILE, "token exceeds chunk");
                return 0u;
            }
            dist = dm1 + 1u;
            {
                uint64_t dm = dist % dict_bytes;
                src = (cur >= dm) ? (cur - dm) : (cur + dict_bytes - dm);
            }
            /* A source that starts in an earlier 16 MiB block and runs past
               its end is copied by the original in 16-byte steps, which
               leaves up to 15 bytes of junk ahead of the match (visible to
               distances close to the dictionary size).  With rt set it
               copies byte by byte and leaves none. */
            if (st->p->rt == 0 && dm1 >= (cur & 0xFFFFFFu) &&
                (src & 0xFFFFFFu) + length > 0x1000000u) {
                uint32_t k = 0x1000000u - (uint32_t)(src & 0xFFFFFFu);
                uint32_t w = (k + 15u) & ~15u;
                uint64_t end = (src | 0xFFFFFFu) + 1u;
                uint32_t j;
                for (j = length; j < w; j++) {
                    uint64_t rp = end + (j - k);
                    junk[njunk++] = (rp < dict_bytes)
                        ? lolz_ring_get_u_fast(ring, rp) : 0u;
                }
                junk_at = cur + length;
            }
            {
                uint64_t start = cur;
                uint8_t before = last;
                if (dist == 1u) {
                    uint8_t b = lolz_ring_get_u_fast(ring, src);
                    lolz_ring_fill(ring, (int64_t)cur, (uint64_t)length, b);
                    if (!lolz_out_fill(c, b, (uint64_t)length)) {
                        return 0u;
                    }
                    last = b;
                    cur = (cur + (uint64_t)length) % dict_bytes;
                } else if (!copy_match_bytes(ring, dict_bytes, src, &cur,
                                            length, &last, c)) {
                    return 0u;
                }
                if (rolz != NULL &&
                    !rolz_put_copied(rolz, before, start, ring, length,
                                     dict_bytes, c)) {
                    return 0u;
                }
            }
            if (njunk != 0u) {
                uint32_t j;
                for (j = 0u; j < njunk && junk_at + j < dict_bytes; j++) {
                    lolz_ring_set_u_fast(ring, junk_at + j, junk[j]);
                }
            }
            rel += (uint64_t)length;
            abs_pos += (uint64_t)length;
            lit_state = newst;
        } else {
            uint32_t block_pos =
                (uint32_t)(((ppos_start & 0xFFFFFFULL) + rel) & 0xFFFFFFULL);
            uint8_t wbytes[16];
            int nb = 0;
            uint8_t last_new = 0u;
            int i;
            if (!lolz_special_decode(st, &r, (int)sid, (int64_t)cur,
                                     block_pos, c50, wbytes, &nb,
                                     &last_new)) {
                if (r.error) {
                    lolz_fail(c, LOLY_ERR_FILE, "rANS stream underrun");
                }
                return 0u;
            }
            if (r.error) {
                lolz_fail(c, LOLY_ERR_FILE, "rANS stream underrun");
                return 0u;
            }
            /* A special token that runs past the chunk end makes the
               original decoder loop forever: no packer emits one. */
            if ((uint64_t)nb > total - rel) {
                lolz_fail(c, LOLY_ERR_FILE, "token exceeds chunk");
                return 0u;
            }
            for (i = 0; i < nb; i++) {
                lolz_ring_set_u_fast(ring, cur + (uint64_t)i, wbytes[i]);
            }
            lolz_ring_special_tail(ring, cur, (int)sid);
            if (rolz != NULL && sid <= 4u &&
                !rolz_put_bytes(rolz, last, cur, wbytes, (uint64_t)nb,
                                dict_bytes, c)) {
                return 0u;
            }
            if (nb > 0 && !lolz_out_bytes(c, wbytes, (size_t)nb)) {
                return 0u;
            }
            cur = (cur + (uint64_t)nb) % dict_bytes;
            rel += (uint64_t)nb;
            abs_pos += (uint64_t)nb;
            last = last_new;
            lit_state = (int)lolz_next_state_data[lit_state];
        }
    }
    st->lit_state = lit_state;
    st->ppos = cur;
    st->abs_pos = abs_pos;
    st->last_byte = last;
    return rel;
}

static int decode_record(lolz_dec_state *st, const uint8_t *record,
                         size_t record_len, uint64_t block_size, lolz_ctx *c)
{
    size_t rec_pos = 0;
    uint64_t produced_total = 0u;
    while (produced_total < block_size) {
        int typ = 0;
        uint32_t A = 0u;
        uint32_t B = 0u;
        uint32_t C = 0u;
        uint32_t unit;
        int64_t c50;
        decode_chunk(st, &typ, &A, &B, &C);
        if (st->hdr_r.error) {
            return lolz_fail(c, LOLY_ERR_FILE, "rANS stream underrun");
        }
        if (typ >= 1 && typ <= 4) {
            unit = (uint32_t)typ;
        } else if (typ >= 5 && typ <= 7) {
            unit = (typ == 5) ? 2u : 4u;
        } else {
            unit = 1u;
        }
        c50 = -((int64_t)C * (int64_t)unit);
        if (typ < 0x25) {
            st->ctx_mask = (uint32_t)lolz_chunk_pos_mask[typ];
        }
        if (typ == 0x3F) {
            uint64_t b64 = (uint64_t)B;
            if (B == 0u) {
                st->ended = 1;
                break;
            }
            if (b64 > (uint64_t)(record_len - rec_pos)) {
                return lolz_fail(c, LOLY_ERR_FILE,
                                 "raw chunk exceeds record");
            }
            {
                const uint8_t *src = record + rec_pos;
                lolz_ring_write_bytes(&st->ring, st->ppos, src, b64);
                if (!lolz_out_bytes(c, src, (size_t)b64)) {
                    return 0;
                }
                /* B > 0 here, so the chunk has a last byte */
                if (st->rolz != NULL &&
                    !rolz_put_bytes(st->rolz, st->last_byte, st->ppos, src,
                                    b64, st->dict_bytes, c)) {
                    return 0;
                }
                st->last_byte = src[b64 - 1u];
                rec_pos += (size_t)b64;
                st->ppos = (st->ppos + b64) % st->dict_bytes;
                st->abs_pos += b64;
                produced_total += b64;
            }
        } else {
            uint64_t b64 = (uint64_t)B;
            uint64_t produced;
            if (b64 > (uint64_t)(record_len - rec_pos)) {
                return lolz_fail(c, LOLY_ERR_FILE,
                                 "chunk payload exceeds record");
            }
            if (B < 4u) {
                return lolz_fail(c, LOLY_ERR_FILE,
                                 "chunk payload too short");
            }
            if ((uint64_t)A > block_size) {
                return lolz_fail(c, LOLY_ERR_FILE,
                                 "chunk size exceeds block");
            }
            {
                const uint8_t *payload = record + rec_pos;
                rec_pos += (size_t)b64;
                produced = decode_chunk_main(st, payload, (size_t)b64,
                                             (uint64_t)A, typ, c50, c);
                if (c->failed) {
                    return 0;
                }
                produced_total += produced;
            }
        }
        if (st->ring.oom) {
            return 0;
        }
    }
    c->blocks++;
    return 1;
}

int lolz_state_check_end(lolz_dec_state *st, lolz_ctx *c)
{
    int typ = 0;
    uint32_t A = 0u;
    uint32_t B = 0u;
    uint32_t C = 0u;
    /* A stream whose last block is short has read its mark already; after a
       full last block it is the next chunk header.  Without this a file cut
       at a record boundary and padded with zeros would pass as complete. */
    if (st->ended) {
        return 1;
    }
    decode_chunk(st, &typ, &A, &B, &C);
    if (st->hdr_r.error || typ != 0x3F || B != 0u) {
        return lolz_fail(c, LOLY_ERR_FILE,
                         "truncated stream: data records are missing");
    }
    st->ended = 1;
    return 1;
}

int lolz_decode_block(lolz_dec_state *st, const uint8_t *record,
                      size_t record_len, uint64_t block_size, lolz_ctx *c)
{
    int ok = decode_record(st, record, record_len, block_size, c);
    /* A dictionary page that could not be allocated lost bytes.  Whatever
       happened after that, a data error included, comes from it. */
    if (st->ring.oom && !(c->failed && c->status == LOLY_ERR_CANCELLED)) {
        c->failed = 0;
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    return ok;
}
