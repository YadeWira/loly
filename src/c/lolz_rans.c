/* lolz_rans.c -- adaptive rANS primitives, models and price helpers. */
#include "lolz_rans.h"
#include "lolz_common.h"
#include "lolz_tables.h"

#define LOLZ_PRICE_TABLE (lolz_price_table_5e60)

void lolz_rans_init(lolz_rans *r, const uint8_t *buf, size_t len)
{
    r->x = (len >= 4u) ? lolz_le32(buf) : 0u;
    r->buf = buf;
    r->pos = (len >= 4u) ? 4u : len;
    r->end = len;
    r->error = 0;
}

void lolz_rans_renorm(lolz_rans *r)
{
    uint32_t x = r->x;
    size_t p = r->pos;
    if (r->error) {
        return;
    }
    while (x < 0x800000u) {
        if (p >= r->end) {
            r->error = 1;
            r->pos = p;
            return;
        }
        x = (x << 8) | (uint32_t)r->buf[p];
        p++;
    }
    r->x = x;
    r->pos = p;
}

int lolz_rans_bin(lolz_rans *r, uint16_t *mv, uint32_t off, int k, int shift)
{
    uint32_t x = r->x;
    uint32_t m = 1u << k;
    uint32_t mask = m - 1u;
    uint16_t *cell = mv + (off >> 1);
    uint32_t p = *cell;
    uint32_t slot = x & mask;
    int bit;
    if (slot < p) {
        x = slot + (x >> k) * p;
        *cell = (uint16_t)(p + ((m - p) >> shift));
        bit = 0;
    } else {
        x = x - (x >> k) * p - p;
        *cell = (uint16_t)(p - (p >> shift));
        bit = 1;
    }
    r->x = x;
    lolz_rans_renorm(r);
    return bit;
}

int lolz_rans_bin_price(lolz_rans *r, uint16_t *mv, uint32_t off, int bits,
                        int shift, int pshift, uint32_t *price)
{
    uint32_t x = r->x;
    uint32_t m = 1u << bits;
    uint32_t mask = m - 1u;
    uint16_t *cell = mv + (off >> 1);
    uint32_t p = *cell;
    uint32_t slot = x & mask;
    uint32_t high = x >> bits;
    int bit;
    if (slot < p) {
        if (price != NULL) {
            *price = lolz_alpha_price(p >> pshift);
        }
        x = slot + high * p;
        *cell = (uint16_t)(p + ((m - p) >> shift));
        bit = 0;
    } else {
        if (price != NULL) {
            *price = lolz_alpha_price((m - p) >> pshift);
        }
        x = x - high * p - p;
        *cell = (uint16_t)(p - (p >> shift));
        bit = 1;
    }
    r->x = x;
    lolz_rans_renorm(r);
    return bit;
}

uint32_t lolz_rans_low_bits(lolz_rans *r, int k)
{
    uint32_t v;
    uint32_t x = r->x;
    if (k <= 0) {
        return 0u;
    }
    if (k >= 32) {
        v = x;
        r->x = 0u;
    } else {
        v = x & ((1u << k) - 1u);
        r->x = x >> k;
    }
    lolz_rans_renorm(r);
    return v;
}

void lolz_model_update(uint16_t *mv, uint32_t off, int sym,
                       const uint16_t *tgt, int nwords, int shift)
{
    size_t wi = (size_t)(off >> 1);
    const uint16_t *row;
    int k;
    if (sym < 0) {
        sym = 0;
    }
    row = tgt + (size_t)sym * (size_t)nwords;
    for (k = 0; k < nwords; k++) {
        uint16_t old = mv[wi + (size_t)k];
        uint16_t diff = (uint16_t)(row[k] - old);
        int32_t d = lolz_s16(diff);
        mv[wi + (size_t)k] = (uint16_t)(old + (d >> shift));
    }
}

uint32_t lolz_price_diff(uint32_t lo, uint32_t hi)
{
    uint32_t diff = hi - lo;
    uint32_t idx = diff >> 2;
    if (idx >= 8192u) {
        return 0u;
    }
    return LOLZ_PRICE_TABLE[idx];
}

uint32_t lolz_price_at(uint16_t *mv, uint32_t off, int sym)
{
    size_t wi = (size_t)(off >> 1);
    uint32_t lo = mv[wi + (size_t)sym];
    uint32_t hi = mv[wi + (size_t)sym + 1u];
    return lolz_price_diff(lo, hi);
}

uint32_t lolz_model_price(uint16_t *mv, uint32_t off, int sym, int bits)
{
    size_t wi = (size_t)(off >> 1);
    uint32_t lo = mv[wi + (size_t)sym];
    uint32_t hi = mv[wi + (size_t)sym + 1u];
    uint32_t width = (hi - lo) & 0xFFFFu;
    uint32_t idx = width >> 2;
    uint32_t pr = (idx < 8192u) ? LOLZ_PRICE_TABLE[idx] : 0u;
    if (bits > 0) {
        pr += (uint32_t)bits << 12;
    }
    return pr;
}

uint32_t lolz_alpha_price(uint32_t idx)
{
    if (idx < 8192u) {
        return LOLZ_PRICE_TABLE[idx];
    }
    return 0u;
}

int lolz_rans_bin16_cost(uint16_t *mv, uint32_t off, int bit, uint32_t *price)
{
    uint16_t *cell = mv + (off >> 1);
    uint32_t p = *cell;
    uint32_t sel;
    if (bit == 0) {
        *cell = (uint16_t)(p + ((0x10000u - p) >> 5));
        sel = p;
    } else {
        *cell = (uint16_t)(p - (p >> 5));
        sel = (0x10000u - p) & 0xFFFFu;
    }
    if (price != NULL) {
        *price = LOLZ_PRICE_TABLE[(sel >> 3) & 0x1FFFu];
    }
    return bit;
}

/* ------------------------------------------------------------------------- */
/* Symbol decoders                                                           */
/* ------------------------------------------------------------------------- */

static int sym7_core(lolz_rans *r, uint16_t *mv, uint32_t off,
                     uint32_t *lo_out, uint32_t *hi_out)
{
    uint32_t x = r->x;
    uint32_t slot = x & 0x7FFFu;
    size_t wi = (size_t)(off >> 1);
    uint32_t mask = 0;
    uint32_t m;
    uint32_t ctz;
    int sym;
    uint32_t lo;
    uint32_t hi;
    uint32_t width;
    const uint16_t *row;
    int k;
    for (k = 0; k < 8; k++) {
        if (lolz_s16(mv[wi + (size_t)k]) > (int32_t)slot) {
            mask |= 1u << k;
        }
    }
    m = (mask | (mask << 8)) + 0x80u;
    ctz = lolz_ctz32(m);
    sym = (int)ctz - 1;
    lo = (sym >= 0) ? mv[wi + (size_t)sym] : 0u;
    hi = mv[wi + ctz];
    width = (hi - lo) & 0xFFFFu;
    x = (slot - lo) + width * (x >> 15);
    r->x = x;
    lolz_rans_renorm(r);
    row = lolz_target7_step9_10e0[sym >= 0 ? sym : 7];
    for (k = 0; k < 8; k++) {
        uint16_t old = mv[wi + (size_t)k];
        int32_t d = lolz_s16((uint16_t)(row[k] - old));
        mv[wi + (size_t)k] = (uint16_t)(old + (d >> 6));
    }
    if (lo_out != NULL) {
        *lo_out = lo;
    }
    if (hi_out != NULL) {
        *hi_out = hi;
    }
    return sym;
}

int lolz_rans_sym7_lo_hi(lolz_rans *r, uint16_t *mv, uint32_t off,
                         uint32_t *lo, uint32_t *hi)
{
    return sym7_core(r, mv, off, lo, hi);
}

static int sym8_core(lolz_rans *r, uint16_t *mv, uint32_t off,
                     const uint16_t *tgt8, int shift,
                     int *ctz_out, uint32_t *lo_out, uint32_t *hi_out,
                     uint32_t *width_out)
{
    uint32_t x = r->x;
    uint32_t slot = x & 0x7FFFu;
    size_t wi = (size_t)(off >> 1);
    uint32_t mask = 0;
    uint32_t ctz;
    int sym;
    uint32_t lo;
    uint32_t hi;
    uint32_t width;
    const uint16_t *row;
    int k;
    for (k = 0; k < 8; k++) {
        if (lolz_s16(mv[wi + (size_t)k]) > (int32_t)slot) {
            mask |= 1u << k;
        }
    }
    mask |= 0x100u;
    ctz = lolz_ctz32(mask);
    sym = (int)ctz - 1;
    lo = (sym >= 0) ? mv[wi + (size_t)sym] : 0u;
    hi = mv[wi + ctz];
    width = (hi - lo) & 0xFFFFu;
    x = (slot - lo) + width * (x >> 15);
    r->x = x;
    lolz_rans_renorm(r);
    row = tgt8 + (size_t)(sym >= 0 ? sym : 7) * 8u;
    for (k = 0; k < 8; k++) {
        uint16_t old = mv[wi + (size_t)k];
        int32_t d = lolz_s16((uint16_t)(row[k] - old));
        mv[wi + (size_t)k] = (uint16_t)(old + (d >> shift));
    }
    if (ctz_out != NULL) {
        *ctz_out = (int)ctz;
    }
    if (lo_out != NULL) {
        *lo_out = lo;
    }
    if (hi_out != NULL) {
        *hi_out = hi;
    }
    if (width_out != NULL) {
        *width_out = width;
    }
    return sym;
}

int lolz_rans_sym8(lolz_rans *r, uint16_t *mv, uint32_t off,
                       const uint16_t *tgt8, int shift, int *ctz_out)
{
    return sym8_core(r, mv, off, tgt8, shift, ctz_out, NULL, NULL, NULL);
}

int lolz_rans_sym8_lo_hi(lolz_rans *r, uint16_t *mv, uint32_t off,
                         const uint16_t *tgt8, int shift,
                         uint32_t *lo, uint32_t *hi)
{
    return sym8_core(r, mv, off, tgt8, shift, NULL, lo, hi, NULL);
}

int lolz_rans_sym8_price(lolz_rans *r, uint16_t *mv, uint32_t off,
                         const uint16_t *tgt8, int shift,
                         int *ctz_out, uint32_t *price)
{
    uint32_t width = 0;
    int sym = sym8_core(r, mv, off, tgt8, shift, ctz_out, NULL, NULL, &width);
    if (price != NULL) {
        uint32_t idx = width >> 2;
        *price = (idx < 8192u) ? LOLZ_PRICE_TABLE[idx] : 0u;
    }
    return sym;
}

static int sym16_core(lolz_rans *r, uint16_t *mv, uint32_t off,
                      const uint16_t *tgt16, int shift,
                      int *ctz_out, uint32_t *lo_out, uint32_t *hi_out,
                      uint32_t *width_out)
{
    uint32_t x = r->x;
    uint32_t slot = x & 0x7FFFu;
    size_t wi = (size_t)(off >> 1);
    uint32_t mask = 0;
    uint32_t ctz;
    int sym;
    uint32_t lo;
    uint32_t hi;
    uint32_t width;
    const uint16_t *row;
    int k;
    for (k = 0; k < 16; k++) {
        if (lolz_s16(mv[wi + (size_t)k]) > (int32_t)slot) {
            mask |= 1u << k;
        }
    }
    mask |= 0x10000u;
    ctz = lolz_ctz32(mask);
    sym = (int)ctz - 1;
    lo = (sym >= 0) ? mv[wi + (size_t)sym] : 0u;
    hi = mv[wi + ctz];
    width = (hi - lo) & 0xFFFFu;
    x = (slot - lo) + width * (x >> 15);
    r->x = x;
    lolz_rans_renorm(r);
    row = tgt16 + (size_t)(sym >= 0 ? sym : 15) * 16u;
    for (k = 0; k < 16; k++) {
        uint16_t old = mv[wi + (size_t)k];
        int32_t d = lolz_s16((uint16_t)(row[k] - old));
        mv[wi + (size_t)k] = (uint16_t)(old + (d >> shift));
    }
    if (ctz_out != NULL) {
        *ctz_out = (int)ctz;
    }
    if (lo_out != NULL) {
        *lo_out = lo;
    }
    if (hi_out != NULL) {
        *hi_out = hi;
    }
    if (width_out != NULL) {
        *width_out = width;
    }
    return sym;
}

int lolz_rans_sym16(lolz_rans *r, uint16_t *mv, uint32_t off,
                        const uint16_t *tgt16, int shift, int *ctz_out)
{
    return sym16_core(r, mv, off, tgt16, shift, ctz_out, NULL, NULL, NULL);
}

int lolz_rans_sym16_lo_hi(lolz_rans *r, uint16_t *mv, uint32_t off,
                          const uint16_t *tgt16, int shift,
                          uint32_t *lo, uint32_t *hi)
{
    return sym16_core(r, mv, off, tgt16, shift, NULL, lo, hi, NULL);
}

int lolz_rans_sym16_price(lolz_rans *r, uint16_t *mv, uint32_t off,
                          const uint16_t *tgt16, int shift,
                          int raw_price, int *ctz_out, uint32_t *price)
{
    uint32_t width = 0;
    int sym = sym16_core(r, mv, off, tgt16, shift, ctz_out, NULL, NULL, &width);
    if (price != NULL) {
        uint32_t idx = width >> 2;
        uint32_t pr = (idx < 8192u) ? LOLZ_PRICE_TABLE[idx] : 0u;
        if (raw_price) {
            uint32_t bits = lolz_code_residual_a706[sym & 15];
            if (bits != 0u) {
                pr += bits << 12;
            }
        }
        *price = pr;
    }
    return sym;
}

int lolz_rans_sym9_price(lolz_rans *r, uint16_t *mv, uint32_t off,
                         int *ctz_out, uint32_t *price)
{
    uint32_t x = r->x;
    uint32_t slot = x & 0x7FFFu;
    size_t wi = (size_t)(off >> 1);
    uint32_t mask = 0x200u;
    uint32_t ctz;
    int sym;
    uint32_t lo;
    uint32_t hi;
    uint32_t width;
    const uint16_t *row;
    int k;
    for (k = 0; k < 9; k++) {
        if (lolz_s16(mv[wi + (size_t)k]) > (int32_t)slot) {
            mask |= 1u << k;
        }
    }
    ctz = lolz_ctz32(mask);
    sym = (int)ctz - 1;
    lo = (sym >= 0) ? mv[wi + (size_t)sym] : 0u;
    hi = mv[wi + ctz];
    width = (hi - lo) & 0xFFFFu;
    x = (slot - lo) + width * (x >> 15);
    r->x = x;
    lolz_rans_renorm(r);
    row = lolz_target9_step7_1aa0[sym >= 0 ? sym : 8];
    for (k = 0; k < 16; k++) {
        uint16_t old = mv[wi + (size_t)k];
        int32_t d = lolz_s16((uint16_t)(row[k] - old));
        mv[wi + (size_t)k] = (uint16_t)(old + (d >> 6));
    }
    if (ctz_out != NULL) {
        *ctz_out = (int)ctz;
    }
    if (price != NULL) {
        uint32_t idx = width >> 2;
        *price = (idx < 8192u) ? LOLZ_PRICE_TABLE[idx] : 0u;
    }
    return sym;
}

static int sym32_core(lolz_rans *r, uint16_t *mv, uint32_t off,
                      const uint16_t *tgt32, int shift,
                      uint32_t *lo_out, uint32_t *hi_out, uint32_t *width_out)
{
    uint32_t x = r->x;
    uint32_t slot = x & 0x7FFFu;
    size_t wi = (size_t)(off >> 1);
    uint32_t mask = 0;
    uint32_t ctz;
    int sym;
    uint32_t lo;
    uint32_t hi;
    uint32_t width;
    const uint16_t *row;
    int k;
    for (k = 0; k < 32; k++) {
        if (lolz_s16(mv[wi + (size_t)k]) > (int32_t)slot) {
            mask |= 1u << k;
        }
    }
    if (mask == 0u) {
        sym = 31;
        ctz = 32u;
        lo = mv[wi + 31u];
        hi = mv[wi + 32u];
    } else {
        ctz = lolz_ctz32(mask);
        sym = (int)ctz - 1;
        if (sym >= 0) {
            lo = mv[wi + (size_t)sym];
            hi = mv[wi + (size_t)sym + 1u];
        } else {
            lo = 0u;
            hi = mv[wi];
        }
    }
    width = (hi - lo) & 0xFFFFu;
    x = (slot - lo) + width * (x >> 15);
    r->x = x;
    lolz_rans_renorm(r);
    row = tgt32 + (size_t)(sym >= 0 ? sym : 31) * 32u;
    for (k = 0; k < 32; k++) {
        uint16_t old = mv[wi + (size_t)k];
        int32_t d = lolz_s16((uint16_t)(row[k] - old));
        mv[wi + (size_t)k] = (uint16_t)(old + (d >> shift));
    }
    if (lo_out != NULL) {
        *lo_out = lo;
    }
    if (hi_out != NULL) {
        *hi_out = hi;
    }
    if (width_out != NULL) {
        *width_out = width;
    }
    return sym;
}

int lolz_rans_sym32_lo_hi(lolz_rans *r, uint16_t *mv, uint32_t off,
                          const uint16_t *tgt32, int shift,
                          uint32_t *lo, uint32_t *hi)
{
    return sym32_core(r, mv, off, tgt32, shift, lo, hi, NULL);
}

int lolz_rans_mixed16(lolz_rans *r, uint16_t *A, uint32_t aoff,
                      uint16_t *B, uint32_t boff, uint16_t w,
                      const uint16_t *tgt16, int shift,
                      int *ctz_out, uint16_t *neww)
{
    size_t aw = (size_t)(aoff >> 1);
    size_t bw = (size_t)(boff >> 1);
    uint16_t wneg = (uint16_t)(0u - (uint32_t)w);
    uint16_t th[17];
    uint32_t x = r->x;
    uint32_t slot = x & 0x7FFFu;
    uint32_t mask = 0;
    uint32_t ctz;
    int sym;
    uint32_t lo;
    uint32_t hi;
    uint32_t width;
    uint32_t wa;
    uint32_t wb;
    uint32_t nw;
    const uint16_t *row;
    int k;
    for (k = 0; k < 16; k++) {
        uint32_t a = A[aw + (size_t)k];
        uint32_t b = B[bw + (size_t)k];
        uint32_t t1 = (((uint32_t)w * a) >> 16) & 0xFFFFu;
        uint32_t t2 = (((uint32_t)wneg * b) >> 16) & 0xFFFFu;
        th[k] = (uint16_t)((t1 + t2) & 0xFFFFu);
    }
    th[16] = 0x8000u;
    for (k = 0; k < 16; k++) {
        if (lolz_s16(th[k]) > (int32_t)slot) {
            mask |= 1u << k;
        }
    }
    mask |= 0x10000u;
    ctz = lolz_ctz32(mask);
    sym = (int)ctz - 1;
    lo = (sym >= 0) ? th[sym] : 0u;
    hi = th[ctz];
    width = (hi - lo) & 0xFFFFu;
    x = (slot - lo) + width * (x >> 15);
    r->x = x;
    lolz_rans_renorm(r);
    wa = (uint32_t)(A[aw + ctz] - A[aw + ctz - 1u]) & 0xFFFFu;
    wb = (uint32_t)(B[bw + ctz] - B[bw + ctz - 1u]) & 0xFFFFu;
    nw = ((uint32_t)w - ((uint32_t)w >> 4)) & 0xFFFFu;
    if (wb <= wa) {
        nw = (nw + 0xFFFu) & 0xFFFFu;
    }
    row = tgt16 + (size_t)(sym >= 0 ? sym : 15) * 16u;
    for (k = 0; k < 16; k++) {
        uint16_t oa = A[aw + (size_t)k];
        uint16_t ob = B[bw + (size_t)k];
        int32_t da = lolz_s16((uint16_t)(row[k] - oa));
        int32_t db = lolz_s16((uint16_t)(row[k] - ob));
        A[aw + (size_t)k] = (uint16_t)(oa + (da >> shift));
        B[bw + (size_t)k] = (uint16_t)(ob + (db >> shift));
    }
    if (ctz_out != NULL) {
        *ctz_out = (int)ctz;
    }
    if (neww != NULL) {
        *neww = (uint16_t)nw;
    }
    return sym;
}

/* ------------------------------------------------------------------------- */
/* Raw code table helpers                                                    */
/* ------------------------------------------------------------------------- */

static const uint16_t raw_code_bases[16] = {
    0u, 1u, 2u, 3u, 5u, 7u, 9u, 13u, 17u, 25u, 33u, 49u, 65u, 97u, 129u, 193u
};

int lolz_code_to_raw_sym(uint32_t code)
{
    int idx = 0;
    int i;
    for (i = 0; i < 16; i++) {
        if (raw_code_bases[i] <= code) {
            idx = i;
        } else {
            break;
        }
    }
    return idx;
}

uint32_t lolz_raw_bits(int sym)
{
    return (uint32_t)lolz_code_residual_a706[sym & 15];
}

uint32_t lolz_raw_base(int sym)
{
    return (uint32_t)raw_code_bases[sym & 15];
}
