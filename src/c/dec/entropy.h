/* SPDX-License-Identifier: MIT */
/* rANS reader and the adaptive primitives (format sections 3.1 - 3.6). */
#ifndef LZ_ENTROPY_H
#define LZ_ENTROPY_H

#include <stddef.h>
#include <stdint.h>

/* 32-bit x86 callers may give the stack 4-byte alignment only. */
#if defined(__GNUC__) && defined(__i386__)
#define LZ_ENTRY __attribute__((force_align_arg_pointer))
#else
#define LZ_ENTRY
#endif

#ifdef __GNUC__
#define LZ_NORETURN __attribute__((noreturn))
#define LZ_INLINE inline __attribute__((always_inline))
#else
#define LZ_NORETURN
#define LZ_INLINE inline
#endif

/* Adaptive boundaries rely on >> of a negative int rounding downwards. */
typedef char lz_needs_arithmetic_shift[(-3 >> 1) == -2 ? 1 : -1];

typedef struct {
    const uint8_t *p, *end;
    uint32_t x;
    int err;            /* sticky: a byte was needed that is not there */
} rans;

static inline void rans_refill(rans *r)
{
    while (r->x < (1u << 23)) {
        if (r->p == r->end) {
            r->err = 1;
            return;
        }
        r->x = r->x * 256u + *r->p++;
    }
}

/* Returns 0, or -1 for a string shorter than 4 bytes. */
static inline int rans_init(rans *r, const uint8_t *buf, size_t len)
{
    r->err = 0;
    if (len < 4) {
        r->p = r->end = buf;
        r->x = 0;
        r->err = 1;
        return -1;
    }
    r->x = (uint32_t)buf[0] | (uint32_t)buf[1] << 8 |
           (uint32_t)buf[2] << 16 | (uint32_t)buf[3] << 24;
    r->p = buf + 4;
    r->end = buf + len;
    return 0;
}

static inline unsigned rc_bit(rans *r, uint16_t *cell, unsigned n, unsigned rate)
{
    uint32_t p = *cell, x = r->x, v = x & ((1u << n) - 1);
    unsigned bit = v >= p;

    if (!bit) {
        r->x = p * (x >> n) + v;
        *cell = (uint16_t)(p + (((1u << n) - p) >> rate));
    } else {
        r->x = x - p * (x >> n) - p;
        *cell = (uint16_t)(p - (p >> rate));
    }
    rans_refill(r);
    return bit;
}

static inline uint32_t rc_plain(rans *r, unsigned k)
{
    uint32_t v;

    if (!k)
        return 0;
    v = r->x & ((1u << k) - 1);
    r->x >>= k;
    rans_refill(r);
    return v;
}

/*
 * A distribution of N symbols is uint16_t[N + 1] holding c_0 .. c_N.
 *
 * The loops below run over all N entries without early exits so that the
 * compiler turns them into vector code once N is a constant.  Two facts make
 * 16-bit arithmetic enough.  The boundaries stay in order (adapting is monotone
 * in both the boundary and its goal), and every difference goal - boundary fits
 * in int16_t: st * k <= c_k <= 32767 + st * k holds from the start and is kept
 * by every step, as st * N is far below 32768.
 */
static LZ_INLINE void sym_adapt(uint16_t *c, unsigned n, unsigned s,
                                unsigned st, unsigned rate)
{
    /* above[k] = k > s ? 32767 : 0; a test of k would make gcc split the loop */
    static const uint16_t step[64] = {
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
#define H8 32767, 32767, 32767, 32767, 32767, 32767, 32767, 32767
        H8, H8, H8, H8
#undef H8
    };
    const uint16_t *above = step + 31 - s;
    uint16_t lin = 0, inc = (uint16_t)st;
    unsigned k;

    for (k = 0; k < n; k++, lin = (uint16_t)(lin + inc)) {
        uint16_t goal = (uint16_t)(lin + above[k]);
        int16_t d = (int16_t)(uint16_t)(goal - c[k]);

        c[k] = (uint16_t)(c[k] + (d >> rate));
    }
}

/* Picks the symbol from the boundaries and consumes it; no adaptation. */
static LZ_INLINE unsigned rc_pick(rans *r, const uint16_t *c, unsigned n)
{
    uint32_t x = r->x;
    uint16_t v = (uint16_t)(x & 32767), count = 0;
    unsigned s, k;

    /* c_0 = 0, so the number of boundaries up to v is the symbol plus one */
    for (k = 0; k < n; k++)
        count = (uint16_t)(count + (c[k] <= v));
    s = count - 1u;
    r->x = v - c[s] + (uint32_t)(c[s + 1] - c[s]) * (x >> 15);
    rans_refill(r);
    return s;
}

static LZ_INLINE unsigned rc_sym(rans *r, uint16_t *c, unsigned n,
                              unsigned st, unsigned rate)
{
    unsigned s = rc_pick(r, c, n);

    sym_adapt(c, n, s, st, rate);
    return s;
}

static LZ_INLINE unsigned rc_mix(rans *r, uint16_t *p, uint16_t *q, uint16_t *wcell,
                              unsigned st, unsigned rate)
{
    uint16_t m[17];
    uint16_t pw = *wcell, qw = (uint16_t)(65536u - pw);
    uint32_t w = pw;
    unsigned k, s, a, b;

    for (k = 0; k < 16; k++)
        m[k] = (uint16_t)((uint16_t)((uint32_t)p[k] * pw >> 16) +
                          (uint16_t)((uint32_t)q[k] * qw >> 16));
    m[16] = 32768;
    s = rc_pick(r, m, 16);
    a = (unsigned)(p[s + 1] - p[s]);
    b = (unsigned)(q[s + 1] - q[s]);
    w -= w >> 4;
    if (b <= a)
        w += 4095;
    *wcell = (uint16_t)w;
    sym_adapt(p, 16, s, st, rate);
    sym_adapt(q, 16, s, st, rate);
    return s;
}

/*
 * A priced coder: either decodes from rc, or (replay) takes the symbols that
 * the caller supplies. Both adapt identically and add up the price.
 */
typedef struct {
    rans *rc;
    int replay;
    uint32_t price;             /* units of 1/4096 bit */
    const uint16_t *qtab;       /* 8192 entries */
} coder;

static inline uint32_t price_of(const coder *k, unsigned idx)
{
    return idx < 8192 ? k->qtab[idx] : 0;
}

static inline unsigned co_bit(coder *k, uint16_t *cell, unsigned n,
                              unsigned rate, unsigned given)
{
    uint32_t p = *cell;
    unsigned bit;

    if (k->replay) {
        bit = given & 1;
        *cell = (uint16_t)(bit ? p - (p >> rate) : p + (((1u << n) - p) >> rate));
    } else {
        bit = rc_bit(k->rc, cell, n, rate);
    }
    k->price += price_of(k, (bit ? (1u << n) - p : p) >> (n - 13));
    return bit;
}

static inline unsigned co_sym(coder *k, uint16_t *c, unsigned n, unsigned st,
                              unsigned rate, unsigned given)
{
    unsigned s = k->replay ? given : rc_pick(k->rc, c, n);

    k->price += price_of(k, (unsigned)(c[s + 1] - c[s]) >> 2);
    sym_adapt(c, n, s, st, rate);
    return s;
}

static inline uint32_t co_plain(coder *k, unsigned bits, uint32_t given)
{
    k->price += 4096u * bits;
    return k->replay ? given & ((1u << bits) - 1) : rc_plain(k->rc, bits);
}

#endif
