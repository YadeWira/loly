/* lolz_rans.h -- adaptive byte-renormalised rANS primitives for lolz v22c4b. */
#ifndef LOLZ_RANS_H
#define LOLZ_RANS_H

#include <stddef.h>
#include <stdint.h>

#include "lolz_common.h"

#if defined(__SSE2__) && (__SSE2__) && (defined(__GNUC__) || defined(__clang__) || defined(_MSC_VER))
#include <emmintrin.h>
#define LOLZ_HAVE_SSE2 1
#endif

typedef struct lolz_rans {
    uint32_t x;
    const uint8_t *buf;
    size_t pos;
    size_t end;
    int error;
} lolz_rans;

void lolz_rans_init(lolz_rans *r, const uint8_t *buf, size_t len);
void lolz_rans_renorm(lolz_rans *r);

/* Early-out wrapper: most decodes leave x >= 0x800000 and need no refill.
   The common byte-refill loop is inlined; underrun/error still goes through
   lolz_rans_renorm for identical error-and-position semantics. */
static inline void lolz_rans_renorm_fast(lolz_rans *r)
{
    uint32_t x = r->x;
    size_t p;
    if (x >= 0x800000u || r->error) {
        return;
    }
    p = r->pos;
    while (x < 0x800000u) {
        if (p >= r->end) {
            lolz_rans_renorm(r);
            return;
        }
        x = (x << 8) | (uint32_t)r->buf[p];
        p++;
    }
    r->x = x;
    r->pos = p;
}
int lolz_rans_bin(lolz_rans *r, uint16_t *mv, uint32_t off, int k, int shift);
int lolz_rans_bin_price(lolz_rans *r, uint16_t *mv, uint32_t off, int bits,
                        int shift, int pshift, uint32_t *price);
uint32_t lolz_rans_low_bits(lolz_rans *r, int k);

int lolz_rans_sym7_lo_hi(lolz_rans *r, uint16_t *mv, uint32_t off,
                         uint32_t *lo, uint32_t *hi);
int lolz_rans_sym8(lolz_rans *r, uint16_t *mv, uint32_t off,
                       const uint16_t *tgt8, int shift, int *ctz_out);
int lolz_rans_sym8_lo_hi(lolz_rans *r, uint16_t *mv, uint32_t off,
                         const uint16_t *tgt8, int shift,
                         uint32_t *lo, uint32_t *hi);
int lolz_rans_sym16(lolz_rans *r, uint16_t *mv, uint32_t off,
                        const uint16_t *tgt16, int shift, int *ctz_out);
int lolz_rans_sym16_lo_hi(lolz_rans *r, uint16_t *mv, uint32_t off,
                          const uint16_t *tgt16, int shift,
                          uint32_t *lo, uint32_t *hi);
int lolz_rans_sym32_lo_hi(lolz_rans *r, uint16_t *mv, uint32_t off,
                          const uint16_t *tgt32, int shift,
                          uint32_t *lo, uint32_t *hi);

int lolz_rans_sym9_price(lolz_rans *r, uint16_t *mv, uint32_t off,
                         int *ctz_out, uint32_t *price);
int lolz_rans_sym8_price(lolz_rans *r, uint16_t *mv, uint32_t off,
                         const uint16_t *tgt8, int shift,
                         int *ctz_out, uint32_t *price);
int lolz_rans_sym16_price(lolz_rans *r, uint16_t *mv, uint32_t off,
                          const uint16_t *tgt16, int shift,
                          int raw_price, int *ctz_out, uint32_t *price);
int lolz_rans_mixed16(lolz_rans *r, uint16_t *A, uint32_t aoff,
                      uint16_t *B, uint32_t boff, uint16_t w,
                      const uint16_t *tgt16, int shift,
                      int *ctz_out, uint16_t *neww);

/* Threshold comparison helpers: mask bit k is set iff signed16(p[k]) >
   signed16(slot), slot in 0..0x7fff.  SSE2 path is exact two's-complement
   signed compare; portable scalar fallback. */
static inline uint32_t lolz_thr_gt_mask16(const uint16_t *p, uint32_t slot)
{
#ifdef LOLZ_HAVE_SSE2
    __m128i s = _mm_set1_epi16((short)(uint16_t)slot);
    __m128i c0 = _mm_cmpgt_epi16(
        _mm_loadu_si128((const __m128i *)(const void *)p), s);
    __m128i c1 = _mm_cmpgt_epi16(
        _mm_loadu_si128((const __m128i *)(const void *)(p + 8)), s);
    return (uint32_t)(uint16_t)_mm_movemask_epi8(_mm_packs_epi16(c0, c1));
#else
    uint32_t mask = 0;
    int k;
    for (k = 0; k < 16; k++) {
        if ((uint32_t)(p[k] ^ 0x8000u) > slot + 0x8000u) {
            mask |= 1u << k;
        }
    }
    return mask;
#endif
}

static inline uint32_t lolz_thr_gt_mask8(const uint16_t *p, uint32_t slot)
{
#ifdef LOLZ_HAVE_SSE2
    __m128i s = _mm_set1_epi16((short)(uint16_t)slot);
    __m128i c0 = _mm_cmpgt_epi16(
        _mm_loadu_si128((const __m128i *)(const void *)p), s);
    __m128i z = _mm_setzero_si128();
    return ((uint32_t)_mm_movemask_epi8(_mm_packs_epi16(c0, z))) & 0xFFu;
#else
    uint32_t mask = 0;
    int k;
    for (k = 0; k < 8; k++) {
        if ((uint32_t)(p[k] ^ 0x8000u) > slot + 0x8000u) {
            mask |= 1u << k;
        }
    }
    return mask;
#endif
}

static inline uint32_t lolz_thr_gt_mask32(const uint16_t *p, uint32_t slot)
{
#ifdef LOLZ_HAVE_SSE2
    __m128i s = _mm_set1_epi16((short)(uint16_t)slot);
    __m128i c0 = _mm_cmpgt_epi16(
        _mm_loadu_si128((const __m128i *)(const void *)p), s);
    __m128i c1 = _mm_cmpgt_epi16(
        _mm_loadu_si128((const __m128i *)(const void *)(p + 8)), s);
    __m128i c2 = _mm_cmpgt_epi16(
        _mm_loadu_si128((const __m128i *)(const void *)(p + 16)), s);
    __m128i c3 = _mm_cmpgt_epi16(
        _mm_loadu_si128((const __m128i *)(const void *)(p + 24)), s);
    uint32_t lo = (uint32_t)(uint16_t)_mm_movemask_epi8(
        _mm_packs_epi16(c0, c1));
    uint32_t hi = (uint32_t)(uint16_t)_mm_movemask_epi8(
        _mm_packs_epi16(c2, c3));
    return lo | (hi << 16);
#else
    uint32_t mask = 0;
    int k;
    for (k = 0; k < 32; k++) {
        if ((uint32_t)(p[k] ^ 0x8000u) > slot + 0x8000u) {
            mask |= 1u << k;
        }
    }
    return mask;
#endif
}

/* Threshold adaptation: p[k] = p[k] + ((int16_t)(tgt[k]-p[k]) >> shift). */
static inline void lolz_thr_update8(uint16_t *p, const uint16_t *tgt,
                                    int shift)
{
#ifdef LOLZ_HAVE_SSE2
    __m128i cnt = _mm_cvtsi32_si128(shift);
    __m128i o = _mm_loadu_si128((const __m128i *)(const void *)p);
    __m128i t = _mm_loadu_si128((const __m128i *)(const void *)tgt);
    __m128i d = _mm_sra_epi16(_mm_sub_epi16(t, o), cnt);
    _mm_storeu_si128((__m128i *)(void *)p, _mm_add_epi16(o, d));
#else
    int k;
    for (k = 0; k < 8; k++) {
        uint16_t old = p[k];
        int32_t d = (int16_t)(uint16_t)(tgt[k] - old);
        p[k] = (uint16_t)(old + (d >> shift));
    }
#endif
}

static inline void lolz_thr_update16(uint16_t *p, const uint16_t *tgt,
                                     int shift)
{
    lolz_thr_update8(p, tgt, shift);
    lolz_thr_update8(p + 8, tgt + 8, shift);
}

static inline void lolz_thr_update16_pair(uint16_t *pa, uint16_t *pb,
                                          const uint16_t *tgt, int shift)
{
#ifdef LOLZ_HAVE_SSE2
    __m128i cnt = _mm_cvtsi32_si128(shift);
    int w;
    for (w = 0; w < 16; w += 8) {
        __m128i t = _mm_loadu_si128(
            (const __m128i *)(const void *)(tgt + w));
        __m128i oa = _mm_loadu_si128(
            (const __m128i *)(const void *)(pa + w));
        __m128i ob = _mm_loadu_si128(
            (const __m128i *)(const void *)(pb + w));
        __m128i da = _mm_sra_epi16(_mm_sub_epi16(t, oa), cnt);
        __m128i db = _mm_sra_epi16(_mm_sub_epi16(t, ob), cnt);
        _mm_storeu_si128((__m128i *)(void *)(pa + w),
                         _mm_add_epi16(oa, da));
        _mm_storeu_si128((__m128i *)(void *)(pb + w),
                         _mm_add_epi16(ob, db));
    }
#else
    int k;
    for (k = 0; k < 16; k++) {
        uint16_t oa = pa[k];
        uint16_t ob = pb[k];
        int32_t da = (int16_t)(uint16_t)(tgt[k] - oa);
        int32_t db = (int16_t)(uint16_t)(tgt[k] - ob);
        pa[k] = (uint16_t)(oa + (da >> shift));
        pb[k] = (uint16_t)(ob + (db >> shift));
    }
#endif
}

/* Inline hot decoder primitives used by the LZ core and models. */
static inline int lolz_rans_bin_fast(lolz_rans *r, uint16_t *mv,
                                     uint32_t off, int k, int shift)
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
    lolz_rans_renorm_fast(r);
    return bit;
}

static inline uint32_t lolz_rans_low_bits_fast(lolz_rans *r, int k)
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
    lolz_rans_renorm_fast(r);
    return v;
}

static inline int lolz_rans_sym8_fast(lolz_rans *r, uint16_t *mv,
                                      uint32_t off, const uint16_t *tgt8,
                                      int shift)
{
    uint32_t x = r->x;
    uint32_t slot = x & 0x7FFFu;
    size_t wi = (size_t)(off >> 1);
    uint32_t mask;
    uint32_t ctz;
    int sym;
    uint32_t lo;
    uint32_t hi;
    uint32_t width;
    const uint16_t *row;
    mask = lolz_thr_gt_mask8(mv + wi, slot) | 0x100u;
    ctz = lolz_ctz32(mask);
    sym = (int)ctz - 1;
    lo = (sym >= 0) ? mv[wi + (size_t)sym] : 0u;
    hi = mv[wi + ctz];
    width = (hi - lo) & 0xFFFFu;
    x = (slot - lo) + width * (x >> 15);
    r->x = x;
    lolz_rans_renorm_fast(r);
    row = tgt8 + (size_t)(sym >= 0 ? sym : 7) * 8u;
    lolz_thr_update8(mv + wi, row, shift);
    return sym;
}

static inline int lolz_rans_sym16_fast(lolz_rans *r, uint16_t *mv,
                                       uint32_t off, const uint16_t *tgt16,
                                       int shift)
{
    uint32_t x = r->x;
    uint32_t slot = x & 0x7FFFu;
    size_t wi = (size_t)(off >> 1);
    uint32_t mask;
    uint32_t ctz;
    int sym;
    uint32_t lo;
    uint32_t hi;
    uint32_t width;
    const uint16_t *row;
    mask = lolz_thr_gt_mask16(mv + wi, slot) | 0x10000u;
    ctz = lolz_ctz32(mask);
    sym = (int)ctz - 1;
    lo = (sym >= 0) ? mv[wi + (size_t)sym] : 0u;
    hi = mv[wi + ctz];
    width = (hi - lo) & 0xFFFFu;
    x = (slot - lo) + width * (x >> 15);
    r->x = x;
    lolz_rans_renorm_fast(r);
    row = tgt16 + (size_t)(sym >= 0 ? sym : 15) * 16u;
    lolz_thr_update16(mv + wi, row, shift);
    return sym;
}

static inline int lolz_rans_mixed16_fast(lolz_rans *r, uint16_t *A,
                                         uint32_t aoff, uint16_t *B,
                                         uint32_t boff, uint16_t w,
                                         const uint16_t *tgt16, int shift,
                                         uint16_t *neww)
{
    size_t aw = (size_t)(aoff >> 1);
    size_t bw = (size_t)(boff >> 1);
    uint16_t wneg = (uint16_t)(0u - (uint32_t)w);
    uint16_t th[17];
    uint32_t x = r->x;
    uint32_t slot = x & 0x7FFFu;
    uint32_t mask;
    uint32_t ctz;
    int sym;
    uint32_t lo;
    uint32_t hi;
    uint32_t width;
    uint32_t wa;
    uint32_t wb;
    uint32_t nw;
    const uint16_t *row;
#ifdef LOLZ_HAVE_SSE2
    {
        __m128i wv = _mm_set1_epi16((short)w);
        __m128i wn = _mm_set1_epi16((short)wneg);
        __m128i sv = _mm_set1_epi16((short)(uint16_t)slot);
        __m128i a0 = _mm_loadu_si128(
            (const __m128i *)(const void *)(A + aw));
        __m128i a1 = _mm_loadu_si128(
            (const __m128i *)(const void *)(A + aw + 8));
        __m128i b0 = _mm_loadu_si128(
            (const __m128i *)(const void *)(B + bw));
        __m128i b1 = _mm_loadu_si128(
            (const __m128i *)(const void *)(B + bw + 8));
        __m128i t0 = _mm_add_epi16(_mm_mulhi_epu16(a0, wv),
                                   _mm_mulhi_epu16(b0, wn));
        __m128i t1 = _mm_add_epi16(_mm_mulhi_epu16(a1, wv),
                                   _mm_mulhi_epu16(b1, wn));
        __m128i c0 = _mm_cmpgt_epi16(t0, sv);
        __m128i c1 = _mm_cmpgt_epi16(t1, sv);
        mask = (uint32_t)(uint16_t)_mm_movemask_epi8(
                   _mm_packs_epi16(c0, c1)) | 0x10000u;
        _mm_storeu_si128((__m128i *)(void *)th, t0);
        _mm_storeu_si128((__m128i *)(void *)(th + 8), t1);
        th[16] = 0x8000u;
    }
#else
    {
        int k;
        for (k = 0; k < 16; k++) {
            uint32_t a = A[aw + (size_t)k];
            uint32_t b = B[bw + (size_t)k];
            uint32_t t1 = (((uint32_t)w * a) >> 16) & 0xFFFFu;
            uint32_t t2 = (((uint32_t)wneg * b) >> 16) & 0xFFFFu;
            th[k] = (uint16_t)((t1 + t2) & 0xFFFFu);
        }
    }
    th[16] = 0x8000u;
    mask = lolz_thr_gt_mask16(th, slot) | 0x10000u;
#endif
    ctz = lolz_ctz32(mask);
    sym = (int)ctz - 1;
    lo = (sym >= 0) ? th[sym] : 0u;
    hi = th[ctz];
    width = (hi - lo) & 0xFFFFu;
    x = (slot - lo) + width * (x >> 15);
    r->x = x;
    lolz_rans_renorm_fast(r);
    wa = (uint32_t)(A[aw + ctz] - A[aw + ctz - 1u]) & 0xFFFFu;
    wb = (uint32_t)(B[bw + ctz] - B[bw + ctz - 1u]) & 0xFFFFu;
    nw = ((uint32_t)w - ((uint32_t)w >> 4)) & 0xFFFFu;
    if (wb <= wa) {
        nw = (nw + 0xFFFu) & 0xFFFFu;
    }
    row = tgt16 + (size_t)(sym >= 0 ? sym : 15) * 16u;
    lolz_thr_update16_pair(A + aw, B + bw, row, shift);
    if (neww != NULL) {
        *neww = (uint16_t)nw;
    }
    return sym;
}

void lolz_model_update(uint16_t *mv, uint32_t off, int sym,
                       const uint16_t *tgt, int nwords, int shift);
uint32_t lolz_price_diff(uint32_t lo, uint32_t hi);
uint32_t lolz_price_at(uint16_t *mv, uint32_t off, int sym);
uint32_t lolz_model_price(uint16_t *mv, uint32_t off, int sym, int bits);
uint32_t lolz_alpha_price(uint32_t idx);
int lolz_code_to_raw_sym(uint32_t code);
uint32_t lolz_raw_bits(int sym);
uint32_t lolz_raw_base(int sym);
int lolz_rans_bin16_cost(uint16_t *mv, uint32_t off, int bit,
                         uint32_t *price);

#endif /* LOLZ_RANS_H */
