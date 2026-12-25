/* lolz_enc_rans.c -- inverse adaptive rANS primitives and chunk-header encoder. */
#include "lolz_enc_rans.h"
#include "lolz_common.h"
#include "lolz_tables.h"

#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------------------- */
/* Event vector and backward rANS encoder                                    */
/* ------------------------------------------------------------------------- */

void lolz_enc_evvec_init(lolz_enc_evvec *v)
{
    v->ev = NULL;
    v->count = 0u;
    v->cap = 0u;
    v->failed = 0;
}

void lolz_enc_evvec_free(lolz_enc_evvec *v)
{
    free(v->ev);
    v->ev = NULL;
    v->count = 0u;
    v->cap = 0u;
    v->failed = 0;
}

void lolz_enc_evvec_reset(lolz_enc_evvec *v)
{
    v->count = 0u;
    v->failed = 0;
}

void lolz_enc_ev_push(lolz_enc_evvec *v, uint32_t start, uint32_t freq,
                      unsigned bits)
{
    lolz_enc_event *e;
    size_t ncap;
    lolz_enc_event *nev;

    if (v->failed) {
        return;
    }
    if (freq == 0u || freq > 0xFFFFu || bits == 0u || bits > 31u ||
        (uint64_t)start + (uint64_t)freq > (1ULL << bits)) {
        v->failed = 1;
        return;
    }
    if (v->count == v->cap) {
        ncap = (v->cap == 0u) ? 1024u : v->cap * 2u;
        if (ncap < v->cap ||
            ncap > (size_t)((~(size_t)0) / sizeof(lolz_enc_event))) {
            v->failed = 1;
            return;
        }
        nev = (lolz_enc_event *)realloc(v->ev,
                                        ncap * sizeof(lolz_enc_event));
        if (nev == NULL) {
            v->failed = 1;
            return;
        }
        v->ev = nev;
        v->cap = ncap;
    }
    e = &v->ev[v->count];
    e->start = start;
    e->freq = (uint16_t)freq;
    e->bits = (uint16_t)bits;
    v->count++;
}

size_t lolz_enc_rans_flush(const lolz_enc_evvec *v, uint8_t **out_buf)
{
    size_t bound;
    size_t i;
    size_t len;
    uint8_t *buf;
    uint8_t *end;
    uint8_t *p;
    uint32_t x = 0x800000u;

    *out_buf = NULL;
    if (v->failed) {
        return 0u;
    }
    /* For 15-bit-scale events an interval update stays below 2^31, so each
     * reverse step emits at most two bytes; 4 bytes/event is a safe bound. */
    if (v->count > (((~(size_t)0)) - 32u) / 4u) {
        return 0u;
    }
    bound = v->count * 4u + 32u;
    buf = (uint8_t *)malloc(bound);
    if (buf == NULL) {
        return 0u;
    }
    end = buf + bound;
    p = end;
    i = v->count;
    while (i > 0u) {
        const lolz_enc_event *e = &v->ev[--i];
        uint32_t xmax = ((uint32_t)e->freq) <<
                        (31u - (uint32_t)e->bits);
        uint64_t q;
        uint64_t r;

        while (x >= xmax) {
            if (p <= buf + 4u) {
                free(buf);
                return 0u;
            }
            p--;
            *p = (uint8_t)(x & 0xFFu);
            x >>= 8;
        }
        q = (uint64_t)x / (uint64_t)e->freq;
        r = (uint64_t)x % (uint64_t)e->freq;
        x = (uint32_t)((uint64_t)e->start +
                       (q << (uint32_t)e->bits) + r);
    }
    if (p < buf + 4u) {
        free(buf);
        return 0u;
    }
    p -= 4u;
    p[0] = (uint8_t)(x & 0xFFu);
    p[1] = (uint8_t)((x >> 8) & 0xFFu);
    p[2] = (uint8_t)((x >> 16) & 0xFFu);
    p[3] = (uint8_t)((x >> 24) & 0xFFu);
    len = (size_t)(end - p);
    memmove(buf, p, len);
    *out_buf = buf;
    return len;
}

/* ------------------------------------------------------------------------- */
/* Generic forward probability encoders (token + header models)              */
/* ------------------------------------------------------------------------- */

/* Arithmetic floor shift, matching x86 psraw / Python >> on signed values. */
static int32_t enc_sfloor_shift(int32_t v, unsigned s)
{
    if (v >= 0) {
        return v >> s;
    }
    return ~((~v) >> s);
}

void lolz_enc_ev_bin(lolz_enc_evvec *v, uint16_t *mv, uint32_t off,
                     unsigned bits, unsigned shift, int bit)
{
    uint16_t *cell;
    uint32_t p;
    uint32_t m;

    if (v->failed) {
        return;
    }
    if (bits == 0u || bits > 16u || off >= (1u << 31) || (off & 1u) != 0u) {
        v->failed = 1;
        return;
    }
    if (bit != 0 && bit != 1) {
        v->failed = 1;
        return;
    }
    cell = &mv[off >> 1];
    p = (uint32_t)*cell;
    m = 1u << bits;
    if (p >= m) {
        v->failed = 1;
        return;
    }
    if (bit == 0) {
        lolz_enc_ev_push(v, 0u, p, bits);
        *cell = (uint16_t)(p + ((m - p) >> shift));
    } else {
        lolz_enc_ev_push(v, p, m - p, bits);
        *cell = (uint16_t)(p - (p >> shift));
    }
}

void lolz_enc_ev_sym16(lolz_enc_evvec *v, uint16_t *mv, uint32_t off,
                       const uint16_t *tgt, unsigned shift, int sym)
{
    size_t wi;
    const uint16_t *row;
    uint32_t lo;
    uint32_t hi;
    uint32_t width;
    int k;

    if (v->failed) {
        return;
    }
    if (sym < 0 || sym > 15 || (off & 1u) != 0u) {
        v->failed = 1;
        return;
    }
    wi = (size_t)(off >> 1);
    lo = (uint32_t)mv[wi + (size_t)sym];
    hi = (uint32_t)mv[wi + (size_t)sym + 1u];
    width = (hi - lo) & 0xFFFFu;
    if (width == 0u || width > 0x8000u) {
        v->failed = 1;
        return;
    }
    lolz_enc_ev_push(v, lo, width, 15u);
    row = tgt + (size_t)sym * 16u;
    for (k = 0; k < 16; k++) {
        uint16_t old = mv[wi + (size_t)k];
        int32_t d = lolz_s16((uint16_t)(row[k] - old));
        mv[wi + (size_t)k] = (uint16_t)(old + enc_sfloor_shift(d, shift));
    }
}

void lolz_enc_ev_sym8(lolz_enc_evvec *v, uint16_t *mv, uint32_t off,
                      const uint16_t *tgt, unsigned shift, int sym)
{
    size_t wi;
    const uint16_t *row;
    uint32_t lo;
    uint32_t hi;
    uint32_t width;
    int k;

    if (v->failed) {
        return;
    }
    if (sym < 0 || sym > 7 || (off & 1u) != 0u) {
        v->failed = 1;
        return;
    }
    wi = (size_t)(off >> 1);
    lo = (uint32_t)mv[wi + (size_t)sym];
    hi = (uint32_t)mv[wi + (size_t)sym + 1u];
    width = (hi - lo) & 0xFFFFu;
    if (width == 0u || width > 0x8000u) {
        v->failed = 1;
        return;
    }
    lolz_enc_ev_push(v, lo, width, 15u);
    row = tgt + (size_t)sym * 8u;
    for (k = 0; k < 8; k++) {
        uint16_t old = mv[wi + (size_t)k];
        int32_t d = lolz_s16((uint16_t)(row[k] - old));
        mv[wi + (size_t)k] = (uint16_t)(old + enc_sfloor_shift(d, shift));
    }
}

void lolz_enc_ev_sym16_mixed(lolz_enc_evvec *v, uint16_t *mv,
                             uint32_t a_off, uint32_t b_off, uint32_t w_off,
                             const uint16_t *tgt, unsigned shift, int sym)
{
    size_t aw;
    size_t bw;
    uint16_t w;
    uint16_t wneg;
    uint16_t th[17];
    uint32_t lo;
    uint32_t hi;
    uint32_t width;
    uint32_t wa;
    uint32_t wb;
    uint32_t nw;
    const uint16_t *row;
    int k;

    if (v->failed) {
        return;
    }
    if (sym < 0 || sym > 15 || (a_off & 1u) != 0u ||
        (b_off & 1u) != 0u || (w_off & 1u) != 0u) {
        v->failed = 1;
        return;
    }
    aw = (size_t)(a_off >> 1);
    bw = (size_t)(b_off >> 1);
    w = mv[w_off >> 1];
    wneg = (uint16_t)(0u - (uint32_t)w);
    for (k = 0; k < 16; k++) {
        uint32_t a = (uint32_t)mv[aw + (size_t)k];
        uint32_t b = (uint32_t)mv[bw + (size_t)k];
        uint32_t t1 = (((uint32_t)w * a) >> 16) & 0xFFFFu;
        uint32_t t2 = (((uint32_t)wneg * b) >> 16) & 0xFFFFu;
        th[k] = (uint16_t)((t1 + t2) & 0xFFFFu);
    }
    th[16] = 0x8000u;
    lo = (uint32_t)th[sym];
    hi = (uint32_t)th[sym + 1];
    width = (hi - lo) & 0xFFFFu;
    if (width == 0u || width > 0x8000u) {
        v->failed = 1;
        return;
    }
    lolz_enc_ev_push(v, lo, width, 15u);
    {
        unsigned ctz = (unsigned)sym + 1u;
        wa = ((uint32_t)mv[aw + (size_t)ctz] -
              (uint32_t)mv[aw + (size_t)ctz - 1u]) & 0xFFFFu;
        wb = ((uint32_t)mv[bw + (size_t)ctz] -
              (uint32_t)mv[bw + (size_t)ctz - 1u]) & 0xFFFFu;
    }
    nw = ((uint32_t)w - ((uint32_t)w >> 4)) & 0xFFFFu;
    if (wb <= wa) {
        nw = (nw + 0xFFFu) & 0xFFFFu;
    }
    row = tgt + (size_t)sym * 16u;
    for (k = 0; k < 16; k++) {
        uint16_t oa = mv[aw + (size_t)k];
        uint16_t ob = mv[bw + (size_t)k];
        int32_t da = lolz_s16((uint16_t)(row[k] - oa));
        int32_t db = lolz_s16((uint16_t)(row[k] - ob));
        mv[aw + (size_t)k] = (uint16_t)(oa + enc_sfloor_shift(da, shift));
        mv[bw + (size_t)k] = (uint16_t)(ob + enc_sfloor_shift(db, shift));
    }
    mv[w_off >> 1] = (uint16_t)nw;
}

void lolz_enc_ev_low_bits(lolz_enc_evvec *v, unsigned bits, uint32_t value)
{
    uint32_t mask;
    if (v->failed || bits == 0u) {
        return;
    }
    if (bits >= 32u) {
        v->failed = 1;
        return;
    }
    mask = (1u << bits) - 1u;
    lolz_enc_ev_push(v, value & mask, 1u, bits);
}

/* ------------------------------------------------------------------------- */
/* Model template and forward probability encoders                           */
/* ------------------------------------------------------------------------- */

static void fill_bin16(uint16_t *d, size_t byte_off, size_t count,
                       uint16_t val)
{
    size_t w = byte_off >> 1;
    size_t i;
    for (i = 0u; i < count * 16u; i++) {
        d[w + i] = val;
    }
}

static void fill_models16(uint16_t *d, size_t byte_off, size_t nmodels)
{
    size_t w = byte_off >> 1;
    size_t m;
    size_t i;
    for (m = 0u; m < nmodels; m++) {
        size_t b = w + m * 17u;
        for (i = 0u; i < 16u; i++) {
            d[b + i] = (uint16_t)(0x800u * i);
        }
        d[b + 16u] = 0x8000u;
    }
}

void lolz_enc_hdr_model_init(uint16_t *m16)
{
    static const size_t Ts[3] = { 0x54u, 0x1900u, 0x31ACu };
    size_t i;
    size_t t;

    memset(m16, 0, (size_t)LOLZ_ENC_HDR_MODEL_WORDS * sizeof(uint16_t));
    for (i = 0u; i < 8u; i++) {
        m16[i] = 0x4000u;
    }
    for (i = 0u; i < 16u; i++) {
        m16[(0x10u >> 1) + i] = (uint16_t)(0x800u * i);
    }
    m16[(0x30u >> 1)] = 0x8000u;
    for (i = 0u; i < 16u; i++) {
        m16[(0x32u >> 1) + i] = (uint16_t)(0x800u * i);
    }
    m16[(0x52u >> 1)] = 0x8000u;
    for (t = 0u; t < 3u; t++) {
        size_t T = Ts[t];
        fill_bin16(m16, T + 0x0Cu, 1u, 0x4000u);
        fill_models16(m16, T + 0x2Cu, 32u);
        fill_models16(m16, T + 0x46Cu, 32u);
        fill_bin16(m16, T + 0x8ACu, 128u, 0x4000u);
    }
}

static uint32_t hdr_getbyte(const uint16_t *m16, uint32_t off)
{
    return (uint32_t)(m16[off >> 1] & 0xFFu);
}

static void hdr_setbyte(uint16_t *m16, uint32_t off, uint32_t v)
{
    uint16_t *cell = &m16[off >> 1];
    *cell = (uint16_t)(((uint32_t)*cell & 0xFF00u) | (v & 0xFFu));
}

static void enc_bin15(lolz_enc_evvec *v, uint16_t *m16, uint32_t off,
                      int bit, unsigned shift)
{
    uint16_t *cell = &m16[off >> 1];
    uint32_t p = (uint32_t)*cell;

    if (bit == 0) {
        lolz_enc_ev_push(v, 0u, p, 15u);
        *cell = (uint16_t)(p + ((0x8000u - p) >> shift));
    } else {
        lolz_enc_ev_push(v, p, 0x8000u - p, 15u);
        *cell = (uint16_t)(p - (p >> shift));
    }
}

static void adapt16_16x2(uint16_t *m16, uint32_t off, int sym,
                         unsigned shift)
{
    size_t wi = (size_t)(off >> 1);
    const uint16_t *row = &lolz_targets_sym16_step2[sym][0];
    int k;

    for (k = 0; k < 16; k++) {
        uint16_t old = m16[wi + (size_t)k];
        uint16_t diff = (uint16_t)(row[k] - old);
        int32_t d = lolz_s16((uint32_t)diff);
        m16[wi + (size_t)k] = (uint16_t)(old + enc_sfloor_shift(d, shift));
    }
}

static void enc_sym16_16x2(lolz_enc_evvec *v, uint16_t *m16, uint32_t off,
                           int sym, unsigned shift)
{
    size_t wi = (size_t)(off >> 1);
    uint32_t lo;
    uint32_t hi;
    uint32_t width;

    if (sym < 0 || sym > 15) {
        v->failed = 1;
        return;
    }
    lo = (uint32_t)m16[wi + (size_t)sym];
    hi = (uint32_t)m16[wi + (size_t)sym + 1u];
    width = (hi - lo) & 0xFFFFu;
    if (width == 0u || width > 0x8000u) {
        v->failed = 1;
        return;
    }
    lolz_enc_ev_push(v, lo, width, 15u);
    adapt16_16x2(m16, off, sym, shift);
}

/* Inverse of the decoder value tree. */
static void enc_val(lolz_enc_evvec *v, uint16_t *m16, uint32_t T,
                    uint32_t value)
{
    uint32_t ctx = hdr_getbyte(m16, T + 8u);
    int bit = (value != 0u) ? 1 : 0;
    uint32_t tmp;
    uint32_t exp;
    uint32_t row;
    uint32_t sym;
    uint32_t poff;
    uint32_t node;
    int i;

    enc_bin15(v, m16, T + 0x0Cu + ctx * 2u, bit, 4u);
    ctx = ((ctx << 1) | (uint32_t)bit) & 3u;
    hdr_setbyte(m16, T + 8u, ctx);
    if (bit == 0) {
        hdr_setbyte(m16, T + 10u, 0u);
        return;
    }
    tmp = value;
    exp = 0u;
    while ((tmp >>= 1) != 0u) {
        exp++;
    }
    if (exp > 30u) {
        v->failed = 1;
        return;
    }
    row = hdr_getbyte(m16, T + 10u);
    if (row >= 32u) {
        v->failed = 1;
        return;
    }
    sym = (exp < 15u) ? exp : 15u;
    enc_sym16_16x2(v, m16, T + 0x2Cu + row * 0x22u, (int)sym, 5u);
    if (sym == 15u) {
        uint32_t s2 = exp - 15u;
        enc_sym16_16x2(v, m16, T + 0x46Cu + row * 0x22u, (int)s2, 5u);
    }
    node = 1u;
    poff = T + 0x8ACu + exp * 0x80u;
    for (i = (int)exp - 1; i >= 0; i--) {
        int b = (int)((value >> (unsigned)i) & 1u);
        enc_bin15(v, m16, poff + node * 2u, b, 4u);
        node = (((uint32_t)b + 2u * node) & 0x3Fu);
    }
    hdr_setbyte(m16, T + 10u, (exp + 1u) & 0xFFu);
}

void lolz_enc_hdr_state_init(lolz_enc_hdr_state *s, uint16_t *m16)
{
    s->m16 = m16;
    s->flagctx = 0u;
    s->prev_type = 0xFFFFFFFFu;
}

/* Map a chunk type to its primary/escape symbols (inverse of the two
   chunk type tables). */
static int type_to_symbol(uint8_t type, unsigned *sym1, unsigned *sym2)
{
    unsigned s;

    for (s = 0u; s < 15u; s++) {
        if (lolz_chunk_type_primary[s] == type) {
            *sym1 = s;
            *sym2 = 0u;
            return 1;
        }
    }
    for (s = 0u; s < 16u; s++) {
        if (lolz_chunk_type_escape[s] == type) {
            *sym1 = 15u;
            *sym2 = s;
            return 1;
        }
    }
    return 0;
}

void lolz_enc_hdr_chunk(lolz_enc_evvec *v, lolz_enc_hdr_state *s,
                        uint8_t type, uint32_t out_len,
                        uint32_t payload_len, uint32_t aux)
{
    int same = ((uint32_t)type == s->prev_type) ? 1 : 0;

    enc_bin15(v, s->m16, s->flagctx * 2u, same, 5u);
    if (!same) {
        unsigned sym1 = 0u;
        unsigned sym2 = 0u;
        if (!type_to_symbol(type, &sym1, &sym2)) {
            v->failed = 1;
            return;
        }
        if (sym1 < 15u) {
            enc_sym16_16x2(v, s->m16, 0x10u, (int)sym1, 5u);
        } else {
            enc_sym16_16x2(v, s->m16, 0x10u, 15, 5u);
            enc_sym16_16x2(v, s->m16, 0x32u, (int)sym2, 5u);
        }
    }
    s->flagctx = (uint32_t)(same ? 1 : 0);
    enc_val(v, s->m16, 0x54u, out_len);
    if (type != 0x3Fu) {
        enc_val(v, s->m16, 0x1900u, payload_len);
        if (type < 0x10u && lolz_chunk_type_has_aux[type] != 0u) {
            enc_val(v, s->m16, 0x31ACu, aux);
        }
    }
    s->prev_type = (uint32_t)type;
}
