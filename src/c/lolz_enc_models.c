/* lolz_enc_models.c -- encoder-side detection special models (port of WP20
 * tools/ref/lolz_refenc_models.py special encoders). */
#include "lolz_enc_models.h"
#include "lolz_lz.h"
#include "lolz_tables.h"

#include <stdlib.h>
#include <string.h>

#define TGT7_10E0 (&lolz_target7_step9_10e0[0][0])
#define TGT8_11A0 (&lolz_target8_step8_11a0[0][0])
#define TGT16_1C00 (&lolz_target16_step8_1c00[0][0])
#define TGT16_1F00 (&lolz_target16_step4_1f00[0][0])
#define TGT8_1E40 (&lolz_target8_step32_1e40[0][0])
#define TGT32_1260 (&lolz_target32_step4_1260[0][0])
#define TGT9_1AA0 (&lolz_target9_step7_1aa0[0][0])
#define TGT4_2D40 (&lolz_target4_step32_2d40[0][0])
#define TGT8_2F20 (&lolz_target8_step16_2f20[0][0])

/* ------------------------------------------------------------------------- */
/* Decoder-identical cost helpers (extracted from lolz_models.c, static)     */
/* ------------------------------------------------------------------------- */

typedef struct dxt_color_ctx {
    uint32_t prev0;
    uint32_t prev1;
    uint32_t row0;
    uint32_t row1;
    uint32_t sel_max;
    uint32_t sel_min;
    uint32_t out0;
    uint32_t out1;
} dxt_color_ctx;

typedef struct alpha_ds {
    uint32_t A;
    uint32_t B;
    uint32_t C;
    uint32_t D;
    uint32_t E;
    uint32_t F;
    int64_t c50;
} alpha_ds;

static inline int64_t mask8(int64_t x)
{
    return (int64_t)((uint64_t)x & 0xFFULL);
}

static inline int64_t mask32(int64_t x)
{
    return (int64_t)((uint64_t)x & 0xFFFFFFFFULL);
}

static uint32_t ror2(uint32_t x)
{
    return (x >> 2) | (x << 30);
}

static inline uint8_t rr(lolz_dec_state *st, int64_t idx)
{
    return lolz_ring_read(&st->ring, idx);
}

static inline uint16_t rdw(const uint16_t *m, uint32_t byte_off)
{
    return m[byte_off >> 1];
}

static inline void wrw(uint16_t *m, uint32_t byte_off, uint32_t v)
{
    m[byte_off >> 1] = (uint16_t)(v & 0xFFFFu);
}

static void cdf16_upd(uint16_t *m, uint32_t off, int sym, int shift,
                      const uint16_t *tgt)
{
    lolz_model_update(m, off, sym, tgt, 16, shift);
}

static uint32_t cdf16_cost_sym(uint16_t *m, uint32_t off, int sym, int shift,
                               const uint16_t *tgt)
{
    uint32_t lo = rdw(m, off + (uint32_t)(2 * sym));
    uint32_t hi = rdw(m, off + (uint32_t)(2 * (sym + 1)));
    uint32_t price = lolz_price_diff(lo, hi);
    cdf16_upd(m, off, sym, shift, tgt);
    return price;
}

static uint32_t cdf9_cost_sym(uint16_t *m, uint32_t cell, int sym)
{
    uint32_t lo = rdw(m, cell + (uint32_t)(2 * sym));
    uint32_t hi = rdw(m, cell + (uint32_t)(2 * (sym + 1)));
    uint32_t price = lolz_price_diff(lo, hi);
    const uint16_t *row = lolz_target9_step7_1aa0[sym];
    int k;
    for (k = 0; k < 16; k++) {
        uint16_t old = rdw(m, cell + (uint32_t)(2 * k));
        int32_t d = lolz_s16((uint16_t)(row[k] - old)) >> 6;
        wrw(m, cell + (uint32_t)(2 * k), (uint32_t)(uint16_t)(old + d));
    }
    return price;
}

static uint32_t expand565(uint32_t v)
{
    return (((v & 0xF800u) << 5) | ((v * 8u) & 0x3F00u) | (v & 0x1Fu));
}

static uint32_t interp_pack(uint32_t v)
{
    uint32_t r = 0;
    int i;
    for (i = 0; i < 4; i++) {
        uint32_t b = (((v >> (8 * i)) & 0xFFu) * 0x56u) >> 8;
        r |= (b & 0xFFu) << (8 * i);
    }
    return r;
}

static uint32_t colors_fe0(uint32_t w0, uint32_t w1, uint32_t cand[4],
                           uint32_t order[4], uint32_t *diff_out)
{
    uint32_t g0 = (w0 >> 5) & 0x3Fu;
    uint32_t g1 = (w1 >> 5) & 0x3Fu;
    uint32_t ord;
    cand[0] = g0;
    cand[1] = g1;
    if (w1 < w0) {
        cand[2] = (((g1 + g0 * 2u) * 0x56u) >> 8) & 0xFFu;
        cand[3] = (((g0 + g1 * 2u) * 0x56u) >> 8) & 0xFFu;
        ord = (g0 >= g1) ? 0x01020003u : 0x02010300u;
    } else {
        cand[3] = 0u;
        cand[2] = (g0 + g1) >> 1;
        ord = (g0 >= g1) ? 0x00020103u : 0x00020301u;
    }
    order[0] = ord & 0xFFu;
    order[1] = (ord >> 8) & 0xFFu;
    order[2] = (ord >> 16) & 0xFFu;
    order[3] = (ord >> 24) & 0xFFu;
    *diff_out = (g0 >= g1) ? (g0 - g1) : (g1 - g0);
    return ord;
}

static void colors_f90(uint32_t w0, uint32_t w1, uint32_t cand[4])
{
    uint32_t g0 = (w0 >> 5) & 0x3Fu;
    uint32_t g1 = (w1 >> 5) & 0x3Fu;
    cand[0] = g0;
    cand[1] = g1;
    if (w1 < w0) {
        cand[2] = (((g1 + g0 * 2u) * 0x56u) >> 8) & 0xFFu;
        cand[3] = (((g0 + g1 * 2u) * 0x56u) >> 8) & 0xFFu;
    } else {
        cand[2] = (g0 + g1) >> 1;
        cand[3] = 0u;
    }
}

static uint32_t nearest4(const uint32_t cand[4], uint32_t target)
{
    uint32_t best = (cand[0] >= target) ? (cand[0] - target)
                                        : (target - cand[0]);
    uint32_t idx = 0u;
    uint32_t d;
    int i;
    for (i = 1; i < 4; i++) {
        d = (cand[i] >= target) ? (cand[i] - target) : (target - cand[i]);
        if (d < best) {
            idx = (uint32_t)i;
            best = d;
        }
    }
    return idx;
}

static uint32_t zz_code(uint32_t out_byte, uint32_t sel_byte, int bits)
{
    int64_t mod = (int64_t)1 << bits;
    int64_t d = ((int64_t)out_byte - (int64_t)sel_byte) % mod;
    int64_t code;
    if (d < 0) {
        d += mod;
    }
    if (d >= mod / 2) {
        d -= mod;
    }
    code = (d >= 0) ? (2 * d) : (-2 * d - 1);
    return (uint32_t)(code & 0xFF);
}

static void rec0_features(const dxt_color_ctx *ctx, uint32_t *A_out,
                          uint32_t *B_out, uint32_t *C_out)
{
    uint64_t q1 = ((uint64_t)ctx->sel_max << 32) | ctx->prev0;
    uint64_t q2 = ((uint64_t)ctx->sel_min << 32) | ctx->prev1;
    uint32_t tb[8];
    int i;
    for (i = 0; i < 8; i++) {
        uint32_t d = (uint32_t)(((q1 >> (8 * i)) - (q2 >> (8 * i))) & 0xFFu);
        tb[i] = (d >= 128u) ? (255u - d) : d;
    }
    *A_out = lolz_bitlen32(tb[0] | tb[1] | tb[2] | tb[3]);
    *B_out = lolz_bitlen32(tb[5]);
    *C_out = lolz_bitlen32((((ctx->sel_max + ctx->sel_min) & 0xFFFFFFFFu) >>
                            9) & 0x3Fu);
}

static uint32_t rec0_cost(const dxt_color_ctx *ctx, uint16_t *m70)
{
    uint32_t A;
    uint32_t B;
    uint32_t C;
    uint32_t sel_max = ctx->sel_max;
    uint32_t sel_min = ctx->sel_min;
    uint32_t out0 = ctx->out0;
    uint32_t out1 = ctx->out1;
    uint32_t code0;
    uint32_t code1;
    uint32_t D;
    uint32_t E;
    uint32_t base1;
    uint32_t base2;
    uint32_t total;
    rec0_features(ctx, &A, &B, &C);
    code0 = zz_code(out0 & 0xFFu, sel_max & 0xFFu, 5) |
            (zz_code((out0 >> 8) & 0xFFu, (sel_max >> 8) & 0xFFu, 6) << 8) |
            (zz_code((out0 >> 16) & 0xFFu, (sel_max >> 16) & 0xFFu, 5) << 16);
    code1 = zz_code(out1 & 0xFFu, sel_min & 0xFFu, 5) |
            (zz_code((out1 >> 8) & 0xFFu, (sel_min >> 8) & 0xFFu, 6) << 8) |
            (zz_code((out1 >> 16) & 0xFFu, (sel_min >> 16) & 0xFFu, 5) << 16);
    D = lolz_bitlen32((code0 & 0xFFu) | ((code0 >> 8) & 0xFFu) |
                      ((code0 >> 16) & 0xFFu));
    E = lolz_bitlen32((code1 & 0xFFu) | ((code1 >> 8) & 0xFFu) |
                      ((code1 >> 16) & 0xFFu));
    base1 = A * 0x80u + B * 0x10u + C * 0x400u;
    total = lolz_price_at(m70, base1, (int)D);
    lolz_model_update(m70, base1, (int)D, TGT7_10E0, 8, 6);
    if (D != 0u) {
        uint32_t base = 0x1C00u + (D - 1u) * 0x480u;
        uint32_t prev = 0u;
        uint32_t j;
        for (j = 0; j < D; j++) {
            uint32_t bitpos = D - 1u - j;
            uint32_t idx = 4u * ((code0 >> bitpos) & 1u) +
                           2u * ((code0 >> (bitpos + 8u)) & 1u) +
                           ((code0 >> (bitpos + 16u)) & 1u);
            uint32_t off = base + j * 0x90u + prev * 0x12u;
            total += lolz_price_at(m70, off, (int)idx);
            lolz_model_update(m70, off, (int)idx, TGT8_11A0, 8, 6);
            prev = idx;
        }
    }
    base2 = base1 + D * 0x2000u + 0x3700u;
    total += lolz_price_at(m70, base2, (int)E);
    lolz_model_update(m70, base2, (int)E, TGT7_10E0, 8, 6);
    if (E != 0u) {
        uint32_t base = 0x11700u + (E - 1u) * 0x480u;
        uint32_t prev = 0u;
        uint32_t j;
        for (j = 0; j < E; j++) {
            uint32_t bitpos = E - 1u - j;
            uint32_t idx = 4u * ((code1 >> bitpos) & 1u) +
                           2u * ((code1 >> (bitpos + 8u)) & 1u) +
                           ((code1 >> (bitpos + 16u)) & 1u);
            uint32_t off = base + j * 0x90u + prev * 0x12u;
            total += lolz_price_at(m70, off, (int)idx);
            lolz_model_update(m70, off, (int)idx, TGT8_11A0, 8, 6);
            prev = idx;
        }
    }
    return total;
}

static uint32_t rec1_cost(const dxt_color_ctx *ctx, uint16_t *m70)
{
    uint32_t sel_max = ctx->sel_max;
    uint32_t sel_min = ctx->sel_min;
    uint32_t out0 = ctx->out0;
    uint32_t out1 = ctx->out1;
    uint32_t A = lolz_bitlen32(((sel_max + sel_min) & 0xFFFFFFFFu) >> 17);
    uint32_t B = lolz_bitlen32(ctx->prev0 & 0xFFu);
    uint32_t base;
    uint32_t blue;
    uint32_t total;
    uint32_t off;
    uint32_t off2;
    uint32_t green;
    uint32_t base1;
    uint32_t blue1;
    uint32_t green1;
    base = 0x13200u + A * 0x42u + B * 0x210u;
    blue = out0 & 0xFFu;
    total = lolz_price_at(m70, base, (int)blue);
    lolz_model_update(m70, base, (int)blue, TGT32_1260, 32, 7);
    off = 0x15480u + blue * 0x12u;
    {
        uint32_t gh = (out0 >> 11) & 7u;
        total += lolz_price_at(m70, off, (int)gh);
        lolz_model_update(m70, off, (int)gh, TGT8_11A0, 8, 6);
        off2 = 0x14280u + blue * 0x12u + gh * 0x240u;
        {
            uint32_t gl = (out0 >> 8) & 7u;
            total += lolz_price_at(m70, off2, (int)gl);
            lolz_model_update(m70, off2, (int)gl, TGT8_11A0, 8, 6);
            green = gl + gh * 8u;
        }
    }
    off = 0x156C0u + blue * 0x1080u + green * 0x42u;
    {
        uint32_t red = (out0 >> 16) & 0xFFu;
        total += lolz_price_at(m70, off, (int)red);
        lolz_model_update(m70, off, (int)red, TGT32_1260, 32, 7);
    }
    base1 = 0x366C0u + (ctx->prev1 & 0xFFu) * 0x42u;
    blue1 = out1 & 0xFFu;
    total += lolz_price_at(m70, base1, (int)blue1);
    lolz_model_update(m70, base1, (int)blue1, TGT32_1260, 32, 7);
    off = 0x38100u + blue1 * 0x12u;
    {
        uint32_t gh1 = (out1 >> 11) & 7u;
        total += lolz_price_at(m70, off, (int)gh1);
        lolz_model_update(m70, off, (int)gh1, TGT8_11A0, 8, 6);
        off2 = 0x36F00u + blue1 * 0x12u + gh1 * 0x240u;
        {
            uint32_t gl1 = (out1 >> 8) & 7u;
            total += lolz_price_at(m70, off2, (int)gl1);
            lolz_model_update(m70, off2, (int)gl1, TGT8_11A0, 8, 6);
            green1 = gl1 + gh1 * 8u;
        }
    }
    off = 0x38340u + blue1 * 0x1080u + green1 * 0x42u;
    {
        uint32_t red1 = (out1 >> 16) & 0xFFu;
        total += lolz_price_at(m70, off, (int)red1);
        lolz_model_update(m70, off, (int)red1, TGT32_1260, 32, 7);
    }
    return total;
}

static uint32_t rec2_cost(const dxt_color_ctx *ctx, uint16_t *m70)
{
    uint32_t sel_max = ctx->sel_max;
    uint32_t sel_min = ctx->sel_min;
    uint32_t out0 = ctx->out0;
    uint32_t out1 = ctx->out1;
    uint32_t red_feat0 = (ctx->prev0 >> 16) & 0xFFFFu;
    uint32_t sum_feat = ((sel_max + sel_min) & 0xFFFFFFFFu) >> 18;
    uint32_t base;
    uint32_t total;
    uint32_t off;
    uint32_t off2;
    uint32_t green;
    uint32_t red;
    uint32_t red1;
    uint32_t base1;
    uint32_t green1;
    base = 0x59340u + sum_feat * 0x42u + red_feat0 * 0x420u;
    red = (out0 >> 16) & 0xFFu;
    total = lolz_price_at(m70, base, (int)red);
    lolz_model_update(m70, base, (int)red, TGT32_1260, 32, 7);
    off = 0x62940u + red * 0x12u;
    {
        uint32_t gh = (out0 >> 11) & 7u;
        total += lolz_price_at(m70, off, (int)gh);
        lolz_model_update(m70, off, (int)gh, TGT8_11A0, 8, 6);
        off2 = 0x61740u + red * 0x12u + gh * 0x240u;
        {
            uint32_t gl = (out0 >> 8) & 7u;
            total += lolz_price_at(m70, off2, (int)gl);
            lolz_model_update(m70, off2, (int)gl, TGT8_11A0, 8, 6);
            green = gl + gh * 8u;
        }
    }
    off = 0x62B80u + red * 0x1080u + green * 0x42u;
    {
        uint32_t blue = out0 & 0xFFu;
        total += lolz_price_at(m70, off, (int)blue);
        lolz_model_update(m70, off, (int)blue, TGT32_1260, 32, 7);
    }
    base1 = 0x83B80u + ((ctx->prev1 >> 16) & 0xFFFFu) * 0x42u;
    red1 = (out1 >> 16) & 0xFFu;
    total += lolz_price_at(m70, base1, (int)red1);
    lolz_model_update(m70, base1, (int)red1, TGT32_1260, 32, 7);
    off = 0x855C0u + red1 * 0x12u;
    {
        uint32_t gh1 = (out1 >> 11) & 7u;
        total += lolz_price_at(m70, off, (int)gh1);
        lolz_model_update(m70, off, (int)gh1, TGT8_11A0, 8, 6);
        off2 = 0x843C0u + red1 * 0x12u + gh1 * 0x240u;
        {
            uint32_t gl1 = (out1 >> 8) & 7u;
            total += lolz_price_at(m70, off2, (int)gl1);
            lolz_model_update(m70, off2, (int)gl1, TGT8_11A0, 8, 6);
            green1 = gl1 + gh1 * 8u;
        }
    }
    off = 0x85800u + red1 * 0x1080u + green1 * 0x42u;
    {
        uint32_t blue1 = out1 & 0xFFu;
        total += lolz_price_at(m70, off, (int)blue1);
        lolz_model_update(m70, off, (int)blue1, TGT32_1260, 32, 7);
    }
    return total;
}

static int64_t alpha_zig_fwd(int64_t d)
{
    /* byte-wise zigzag: the delta wraps to int8 first, as in the decoder */
    int64_t w = (int64_t)((((uint64_t)d & 0xFFu) ^ 0x80u)) - 128;
    int64_t v = (w >= 0) ? (w << 1) : ((-w << 1) - 1);
    return v & 0xFF;
}

static int abs_i32(int v)
{
    return v < 0 ? -v : v;
}

static uint32_t state0_cost(lolz_dec_state *st, int rec, const alpha_ds *DS,
                            int64_t out0, int64_t out1)
{
    uint16_t *m70 = st->b70;
    uint32_t A = DS->A;
    uint32_t B = DS->B;
    uint32_t C = DS->C;
    uint32_t D = DS->D;
    uint32_t E = DS->E;
    uint32_t F = DS->F;
    if (rec == 0) {
        uint32_t feat = (uint32_t)(((abs_i32((int)A - (int)B) +
                                     abs_i32((int)C - (int)D)) >> 1) & 0xFF);
        uint32_t h1 = lolz_bitlen32(feat);
        uint32_t h2 = lolz_bitlen32((uint32_t)(abs_i32((int)E - (int)F) &
                                               0xFF));
        int64_t yA = alpha_zig_fwd(out0 - (int64_t)E);
        int64_t yB = alpha_zig_fwd(out1 - (int64_t)F);
        uint32_t sym = lolz_bitlen32((uint32_t)(yA | yB));
        uint32_t cell = 0xB8C00u + h1 * 0x120u + h2 * 0x20u;
        uint32_t price = cdf9_cost_sym(m70, cell, (int)sym);
        if (sym != 0u) {
            uint32_t tbase = 0xB9620u + h2 * 0x800u + (sym - 1u) * 0x100u;
            uint32_t node = 0u;
            uint32_t lev;
            for (lev = 0; lev < sym; lev++) {
                uint32_t bitpos = sym - 1u - lev;
                uint32_t ba = (uint32_t)((yA >> bitpos) & 1);
                uint32_t bb = (uint32_t)((yB >> bitpos) & 1);
                uint32_t po = tbase + lev * 0x20u + node * 8u;
                uint32_t p = rdw(m70, po);
                if (ba) {
                    price += lolz_alpha_price((0x4000u - p) >> 1);
                    p = (p - (p >> 4)) & 0xFFFFu;
                } else {
                    price += lolz_alpha_price(p >> 1);
                    p = (p + ((0x4000u - p) >> 4)) & 0xFFFFu;
                }
                wrw(m70, po, p);
                {
                    uint32_t po2 = po + 2u + 2u * ba;
                    uint32_t p2 = rdw(m70, po2);
                    if (bb) {
                        price += lolz_alpha_price((0x4000u - p2) >> 1);
                        p2 = (p2 - (p2 >> 4)) & 0xFFFFu;
                    } else {
                        price += lolz_alpha_price(p2 >> 1);
                        p2 = (p2 + ((0x4000u - p2) >> 4)) & 0xFFFFu;
                    }
                    wrw(m70, po2, p2);
                }
                node = bb + 2u * ba;
            }
        }
        return price;
    }
    if (rec == 1) {
        uint32_t S = (uint32_t)(abs_i32((int)C - (int)D) +
                                abs_i32((int)A - (int)B));
        uint32_t base = (S >> 7) * 0x22u + ((E + F) >> 3) * 0x88u;
        int64_t Bsum = out0 + out1;
        int64_t v = out0 - out1;
        uint32_t symA = (uint32_t)((Bsum >> 5) & 0xF);
        uint32_t symB = (uint32_t)((Bsum >> 1) & 0xF);
        uint32_t b = (v < 1) ? 1u : 0u;
        int64_t av = (v >= 0) ? v : -v;
        uint32_t symD = (uint32_t)(av >> 4);
        uint32_t symE = (uint32_t)(av & 0xF);
        uint32_t comb = (symA << 4) | symB;
        uint32_t price;
        uint32_t bl;
        uint32_t boff;
        uint32_t p;
        price = cdf16_cost_sym(m70, base + 0xDFE20u, (int)symA, 7,
                               TGT16_1C00);
        price += cdf16_cost_sym(m70, base + symA * 0x2200u + 0xBDE20u,
                                (int)symB, 7, TGT16_1C00);
        bl = lolz_bitlen32(S >> 2);
        boff = 0xE2020u + bl * 4u + (C <= D ? 2u : 0u);
        p = rdw(m70, boff);
        if (b) {
            price += lolz_alpha_price((0x8000u - p) >> 2);
            p = (p - (p >> 6)) & 0xFFFFu;
        } else {
            price += lolz_alpha_price(p >> 2);
            p = (p + ((0x8000u - p) >> 6)) & 0xFFFFu;
        }
        wrw(m70, boff, p);
        price += cdf16_cost_sym(m70,
                                0x126040u + comb * 0x44u + b * 0x22u,
                                (int)symD, 7, TGT16_1C00);
        price += cdf16_cost_sym(m70,
                                0xE2040u + comb * 0x44u +
                                    symD * 0x4400u + b * 0x22u,
                                (int)symE, 7, TGT16_1C00);
        return price;
    }
    if (rec == 2) {
        int absCD = abs_i32((int)C - (int)D);
        uint32_t bl1 = lolz_bitlen32((uint32_t)absCD);
        int64_t Bsum = out0 + out1;
        int64_t v = out0 - out1;
        uint32_t b = (v < 1) ? 1u : 0u;
        int64_t av = (v >= 0) ? v : -v;
        uint32_t flag = (C <= D) ? 1u : 0u;
        uint32_t boff = 0x12A440u + bl1 * 4u + flag * 2u;
        uint32_t price;
        uint32_t p = rdw(m70, boff);
        uint32_t h;
        uint32_t base0;
        uint32_t sym1;
        uint32_t sym2;
        uint32_t cap;
        uint32_t base1;
        uint32_t sym3;
        uint32_t sym4;
        if (b) {
            price = lolz_alpha_price((0x8000u - p) >> 2);
            p = (p - (p >> 6)) & 0xFFFFu;
        } else {
            price = lolz_alpha_price(p >> 2);
            p = (p + ((0x8000u - p) >> 6)) & 0xFFFFu;
        }
        wrw(m70, boff, p);
        h = lolz_bitlen32((A + B) >> 2);
        base0 = bl1 * 0x220u + b * 0x22u + h * 0x44u;
        sym1 = (uint32_t)(av >> 4);
        sym2 = (uint32_t)(av & 0xF);
        price += cdf16_cost_sym(m70, 0x14C480u + base0, (int)sym1, 7,
                                TGT16_1C00);
        price += cdf16_cost_sym(m70,
                                0x12A480u + base0 + sym1 * 0x2200u,
                                (int)sym2, 7, TGT16_1C00);
        cap = lolz_bitlen32(sym1);
        if (cap > 7u) {
            cap = 7u;
        }
        base1 = ((E + F) >> 5) * 0x110u + cap * 0x22u;
        sym3 = (uint32_t)((Bsum >> 5) & 0xF);
        sym4 = (uint32_t)((Bsum >> 1) & 0xF);
        price += cdf16_cost_sym(m70, 0x15F680u + base1, (int)sym3, 7,
                                TGT16_1C00);
        price += cdf16_cost_sym(m70,
                                0x14E680u + base1 + sym3 * 0x1100u,
                                (int)sym4, 7, TGT16_1C00);
        return price;
    }
    if (rec == 3) {
        uint32_t B1 = (uint32_t)(out0 & 0xFFFFFFFF);
        uint32_t B2 = (uint32_t)(out1 & 0xFFFFFFFF);
        uint32_t sym1 = (B1 >> 4) & 0xFu;
        uint32_t sym2 = B1 & 0xFu;
        uint32_t sym3 = (B2 >> 4) & 0xFu;
        uint32_t sym4 = B2 & 0xFu;
        uint32_t capF = lolz_bitlen32(F);
        uint32_t baseE;
        uint32_t price;
        uint32_t capB1;
        uint32_t baseF;
        if (capF > 7u) {
            capF = 7u;
        }
        baseE = (E >> 2) * 0x110u;
        price = cdf16_cost_sym(m70, 0x1A4780u + baseE + capF * 0x22u,
                               (int)sym1, 7, TGT16_1C00);
        price += cdf16_cost_sym(m70,
                                0x160780u + baseE + sym1 * 0x4400u +
                                    capF * 0x22u,
                                (int)sym2, 7, TGT16_1C00);
        capB1 = lolz_bitlen32(B1);
        if (capB1 > 7u) {
            capB1 = 7u;
        }
        baseF = (F >> 2) * 0x110u;
        price += cdf16_cost_sym(m70, 0x1ECB80u + baseF + capB1 * 0x22u,
                                (int)sym3, 7, TGT16_1C00);
        price += cdf16_cost_sym(m70,
                                0x1A8B80u + baseF + sym3 * 0x4400u +
                                    capB1 * 0x22u,
                                (int)sym4, 7, TGT16_1C00);
        return price;
    }
    lolz_fail(st->ctx, LOLY_ERR_FILE, "dxt5 alpha bad record");
    return 0u;
}

static void pal8(uint32_t a, uint32_t b, uint32_t outpal[8])
{
    static const uint32_t A0[8] = { 7u, 0u, 6u, 5u, 4u, 3u, 2u, 1u };
    static const uint32_t B0[8] = { 0u, 7u, 1u, 2u, 3u, 4u, 5u, 6u };
    static const uint32_t A1[8] = { 5u, 0u, 4u, 3u, 2u, 1u, 0u, 0u };
    static const uint32_t B1[8] = { 0u, 5u, 1u, 2u, 3u, 4u, 0u, 0u };
    const uint32_t *A;
    const uint32_t *B;
    uint32_t sc;
    int j;
    if (b < a) {
        A = A0;
        B = B0;
        sc = 36u;
    } else {
        A = A1;
        B = B1;
        sc = 51u;
    }
    for (j = 0; j < 8; j++) {
        outpal[j] = (((a * A[j] + b * B[j]) * sc) >> 8) & 0xFFu;
    }
    outpal[0] = a & 0xFFu;
    outpal[1] = b & 0xFFu;
    if (b >= a) {
        outpal[6] = 0u;
        outpal[7] = 0xFFu;
    }
}

static void perm_ab(uint32_t a, uint32_t b, uint32_t perm[8])
{
    static const uint32_t P0[8] = { 7u, 0u, 6u, 5u, 4u, 3u, 2u, 1u };
    static const uint32_t P1[8] = { 1u, 6u, 2u, 3u, 4u, 5u, 0u, 7u };
    const uint32_t *P = (b < a) ? P0 : P1;
    int j;
    for (j = 0; j < 8; j++) {
        perm[j] = P[j];
    }
}

static uint32_t refl(uint32_t x, uint32_t a, uint32_t b)
{
    uint32_t lo = (a < b) ? a : b;
    uint32_t hi = (a < b) ? b : a;
    if (x >= hi) {
        return lo;
    }
    if (x > lo) {
        return a + b - x;
    }
    return hi;
}

static uint32_t nearest8(const uint32_t pal[8], uint32_t target)
{
    uint32_t best = 0u;
    uint32_t bestd = 0x7FFFFFFFu;
    int i;
    for (i = 0; i < 8; i++) {
        int64_t d = (int64_t)pal[i] - (int64_t)target;
        if (d < 0) {
            d = -d;
        }
        if ((uint64_t)d < (uint64_t)bestd) {
            bestd = (uint32_t)d;
            best = (uint32_t)i;
        }
    }
    return best;
}

static uint32_t gauge_i(int64_t v)
{
    uint32_t x;
    uint32_t bl;
    if (v < 0) {
        x = ((uint32_t)v) ^ 0xFFFFFFFFu;
    } else {
        x = (uint32_t)v;
    }
    bl = lolz_bitlen32(x);
    if (bl > 7u) {
        bl = 7u;
    }
    return (v < 0 ? 8u : 0u) + bl;
}

static int64_t s32wrap(int64_t x)
{
    uint32_t u = (uint32_t)x;
    if (u >= 0x80000000u) {
        return (int64_t)u - 0x100000000LL;
    }
    return (int64_t)u;
}

static int64_t dot_w(const int32_t *fld, int n, uint16_t *m78,
                     uint32_t byte_off)
{
    size_t wi = (size_t)(byte_off >> 1);
    int64_t total = 0;
    int i;
    for (i = 0; i < n; i++) {
        total += (int64_t)fld[i] * (int64_t)lolz_s16(m78[wi + (size_t)i]);
    }
    return total;
}

static void weight_upd(uint16_t *m78, uint32_t byte_off, int i, int32_t f,
                       int32_t res)
{
    int fs;
    int rs;
    int32_t nv;
    if (f == 0) {
        return;
    }
    fs = (f < 0) ? 1 : 0;
    rs = (res < 0) ? 1 : 0;
    nv = (int32_t)m78[(byte_off >> 1) + (uint32_t)i] +
         ((fs == rs) ? 1 : -1);
    m78[(byte_off >> 1) + (uint32_t)i] = (uint16_t)nv;
}

static uint32_t cdf8_cost_sym(uint16_t *m, uint32_t off, int sym,
                              const uint16_t *tgt8, int shift)
{
    uint32_t pr = lolz_model_price(m, off, sym, 0);
    lolz_model_update(m, off, sym, tgt8, 8, shift);
    return pr;
}

static uint32_t cdf16_cost_sym_g(uint16_t *m, uint32_t off, int sym, int shift,
                                 const uint16_t *tgt16)
{
    uint32_t pr = lolz_model_price(m, off, sym, 0);
    lolz_model_update(m, off, sym, tgt16, 16, shift);
    return pr;
}

static uint32_t raw8_rec0_cost(lolz_dec_state *st, int64_t stride, int64_t cur)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0u;
    uint8_t b[8];
    int32_t fc[8];
    int32_t fr[8];
    uint32_t w1off = (model_off + 8u) >> 1;
    uint32_t w2off = (model_off + 0x18u) >> 1;
    int64_t total = 0;
    int64_t pred;
    uint32_t cell;
    uint32_t actual;
    uint8_t diff;
    int32_t res;
    uint8_t code;
    int sym;
    uint32_t price;
    int i;
    if (stride == 0) {
        b[0] = rr(st, cur - 3);
        b[1] = rr(st, cur - 2);
        b[2] = rr(st, cur - 1);
        b[3] = b[4] = b[5] = b[6] = b[7] = 0;
    } else {
        for (i = 0; i < 8; i++) {
            b[i] = rr(st, cur - 3 + i);
        }
    }
    memset(fc, 0, sizeof(fc));
    memset(fr, 0, sizeof(fr));
    fc[0] = lolz_s16((uint16_t)((int)b[1] - (int)b[0]));
    fc[1] = lolz_s16((uint16_t)((int)b[2] - (int)b[1]));
    if (stride != 0) {
        uint8_t R[8];
        uint32_t r2_0 = rr(st, cur + 2 * stride);
        uint32_t r2_1 = rr(st, cur + 2 * stride + 1);
        uint32_t p_m1 = rr(st, cur - 1);
        for (i = 0; i < 8; i++) {
            R[i] = rr(st, cur + stride - 2 + i);
        }
        fr[0] = lolz_s16((uint16_t)((int)R[0] - (int)R[1]));
        fr[1] = lolz_s16((uint16_t)((int)R[1] - (int)R[2]));
        fr[2] = lolz_s16((uint16_t)((int)R[2] - (int)R[3]));
        fr[3] = lolz_s16((uint16_t)((int)R[3] - (int)R[4]));
        fr[4] = 0;
        fr[5] = lolz_s16((uint16_t)((int)R[1] - (int)p_m1));
        fr[6] = lolz_s16((uint16_t)((int)R[2] - (int)r2_0));
        fr[7] = lolz_s16((uint16_t)((int)R[3] - (int)r2_1));
    }
    for (i = 0; i < 8; i++) {
        total += (int64_t)fc[i] * (int64_t)lolz_s16(m78[w1off + (uint32_t)i]);
        total += (int64_t)fr[i] * (int64_t)lolz_s16(m78[w2off + (uint32_t)i]);
    }
    pred = s32wrap((int64_t)(total + 0x800)) >> 12;
    cell = model_off + 0x38u + gauge_i(pred) * 0x2200u +
           gauge_i(fc[1]) * 0x220u + gauge_i(fr[5]) * 0x22u;
    actual = rr(st, cur);
    diff = (uint8_t)(((int64_t)actual - (int64_t)b[2] - pred) & 0xFF);
    res = lolz_s8((uint32_t)diff);
    code = lolz_zigzag_s8((uint32_t)res);
    sym = lolz_code_to_raw_sym(code);
    price = lolz_model_price(m78, cell, sym, (int)lolz_raw_bits(sym));
    lolz_model_update(m78, cell, sym, TGT16_1C00, 16, 7);
    if (res != 0) {
        int rs = (res < 0) ? 1 : 0;
        for (i = 0; i < 2; i++) {
            if (fc[i] != 0) {
                int fs = (fc[i] < 0) ? 1 : 0;
                int delta = (fs == rs) ? 1 : -1;
                m78[w1off + (uint32_t)i] =
                    (uint16_t)(m78[w1off + (uint32_t)i] + delta);
            }
        }
        if (stride != 0) {
            for (i = 0; i < 8; i++) {
                if (fr[i] != 0) {
                    int fs = (fr[i] < 0) ? 1 : 0;
                    int delta = (fs == rs) ? 1 : -1;
                    m78[w2off + (uint32_t)i] =
                        (uint16_t)(m78[w2off + (uint32_t)i] + delta);
                }
            }
        }
    }
    return price;
}

static uint32_t raw8_rec1_cost(lolz_dec_state *st, int64_t stride, int64_t cur)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0u;
    uint8_t b0 = rr(st, cur - 2);
    uint8_t b1 = rr(st, cur - 1);
    uint8_t x0;
    uint8_t x1;
    uint8_t f0;
    uint8_t z0;
    uint32_t prev_bl;
    uint32_t bsr;
    uint32_t top;
    uint32_t cell;
    uint32_t actual;
    uint8_t a;
    uint8_t r;
    int sym;
    uint32_t price;
    if (stride != 0) {
        x0 = rr(st, cur + stride - 1);
        x1 = rr(st, cur + stride);
    } else {
        x0 = b0;
        x1 = b1;
    }
    f0 = (uint8_t)((((uint32_t)2u * b1 - b0 - x0) & 0xFFFFu) >> 1 & 0xFFu);
    z0 = lolz_zigzag_s8(f0);
    prev_bl = lolz_bitlen32(b1);
    if (z0 == 0) {
        bsr = 0u;
        top = 0u;
    } else {
        bsr = lolz_bitlen32(z0) - 1u;
        top = (z0 >> bsr) & 1u;
    }
    cell = model_off + 0x22038u + prev_bl * 0x200u + bsr * 0x40u +
           top * 0x20u;
    actual = rr(st, cur);
    a = (uint8_t)(((uint32_t)b1 + (uint32_t)x1 + 1u) >> 1);
    r = lolz_zigzag_s8((uint32_t)((int)(actual - a) & 0xFF));
    sym = (int)lolz_bitlen32(r);
    price = lolz_model_price(m78, cell, sym, 0);
    lolz_model_update(m78, cell, sym, TGT9_1AA0, 16, 6);
    if (sym > 0) {
        uint32_t tree_base = model_off + 0x23238u + bsr * 0x100u;
        uint32_t p_off = tree_base + (uint32_t)(sym - 1) * 0x10u + top * 4u;
        uint32_t pr = 0u;
        int bit0 = (r >> (sym - 1)) & 1;
        (void)lolz_rans_bin16_cost(m78, p_off, bit0, &pr);
        price += pr;
        if (sym >= 2) {
            uint32_t node = model_off + 0x23238u + bsr * 0x100u +
                            (uint32_t)(sym - 2) * 0x10u +
                            (uint32_t)bit0 * 0x80u;
            int prev_bit = bit0;
            int lvl;
            for (lvl = sym - 2; lvl >= 0; lvl--) {
                int bit = (r >> lvl) & 1;
                uint32_t off = node + (uint32_t)prev_bit * 4u;
                (void)lolz_rans_bin16_cost(m78, off, bit, &pr);
                price += pr;
                if (lvl & 3) {
                    node -= 0x10u;
                }
                prev_bit = bit;
            }
        }
    }
    return price;
}

static uint32_t raw16_rec0_cost(lolz_dec_state *st, int64_t stride, int64_t cur)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0x23A38u;
    int32_t fc[8];
    int32_t frA[8];
    int32_t frB[8];
    int32_t v2[8];
    int64_t total;
    int64_t pred1;
    int64_t pred2;
    uint32_t cell1;
    uint32_t cell2;
    uint32_t out0;
    uint32_t out1;
    uint32_t prev0;
    uint32_t prev1;
    uint8_t delta1b;
    int32_t d1s;
    int32_t res;
    uint8_t code;
    int sym;
    uint32_t total_price = 0u;
    uint8_t delta2b;
    int32_t res2;
    uint8_t code2;
    int sym2;
    int i;
    for (i = 0; i < 8; i++) {
        fc[i] = (int32_t)rr(st, cur - 4 + i) - (int32_t)rr(st, cur - 6 + i);
    }
    memset(frA, 0, sizeof(frA));
    memset(frB, 0, sizeof(frB));
    if (stride != 0) {
        int32_t row0[8];
        int32_t q[8];
        for (i = 0; i < 8; i++) {
            row0[i] = (int32_t)rr(st, cur + stride - 4 + i);
            frB[i] = row0[i] - (int32_t)rr(st, cur + stride - 2 + i);
        }
        for (i = 0; i < 4; i++) {
            q[i] = (int32_t)rr(st, cur - 4 + i);
            q[i + 4] = (int32_t)rr(st, cur + 2 * stride + i);
        }
        for (i = 0; i < 8; i++) {
            frA[i] = row0[i] - q[i];
        }
    }
    total = dot_w(fc, 4, m78, model_off + 8u);
    if (stride != 0) {
        total += dot_w(frA, 8, m78, model_off + 0x18u);
        total += dot_w(frB, 8, m78, model_off + 0x28u);
    }
    pred1 = s32wrap(total + 0x800) >> 12;
    cell1 = model_off + 0x38u + gauge_i(pred1) * 0x2200u +
            gauge_i(fc[2]) * 0x220u + gauge_i(frA[2]) * 0x22u;
    out0 = rr(st, cur);
    out1 = rr(st, cur + 1);
    prev0 = rr(st, cur - 2);
    prev1 = rr(st, cur - 1);
    delta1b = (uint8_t)((out0 - prev0) & 0xFF);
    d1s = (int32_t)lolz_s8(delta1b);
    res = lolz_s8((uint32_t)((int)delta1b - (int)pred1));
    code = lolz_zigzag_s8((uint32_t)res);
    sym = lolz_code_to_raw_sym(code);
    total_price += lolz_model_price(m78, cell1, sym,
                                    (int)lolz_raw_bits(sym));
    lolz_model_update(m78, cell1, sym, TGT16_1C00, 16, 7);
    if (res != 0) {
        for (i = 0; i < 4; i++) {
            weight_upd(m78, model_off + 8u, i, fc[i], res);
        }
        if (stride != 0) {
            for (i = 0; i < 8; i++) {
                weight_upd(m78, model_off + 0x18u, i, frA[i], res);
                weight_upd(m78, model_off + 0x28u, i, frB[i], res);
            }
        }
    }
    for (i = 0; i < 4; i++) {
        v2[i] = fc[i];
    }
    v2[4] = d1s;
    total = dot_w(v2, 5, m78, model_off + 0x22038u);
    if (stride != 0) {
        total += dot_w(frA, 8, m78, model_off + 0x22048u);
        total += dot_w(frB, 8, m78, model_off + 0x22058u);
    }
    pred2 = s32wrap(total + 0x800) >> 12;
    cell2 = model_off + 0x22068u + gauge_i(pred2) * 0x2200u +
            gauge_i(fc[3]) * 0x220u + gauge_i(frA[3]) * 0x22u;
    delta2b = (uint8_t)((out1 - prev1) & 0xFF);
    res2 = lolz_s8((uint32_t)((int)delta2b - (int)pred2));
    code2 = lolz_zigzag_s8((uint32_t)res2);
    sym2 = lolz_code_to_raw_sym(code2);
    total_price += lolz_model_price(m78, cell2, sym2,
                                    (int)lolz_raw_bits(sym2));
    lolz_model_update(m78, cell2, sym2, TGT16_1C00, 16, 7);
    if (res2 != 0) {
        int feats[5];
        for (i = 0; i < 4; i++) {
            feats[i] = fc[i];
        }
        feats[4] = d1s;
        for (i = 0; i < 5; i++) {
            weight_upd(m78, model_off + 0x22038u, i, feats[i], res2);
        }
        if (stride != 0) {
            for (i = 0; i < 8; i++) {
                weight_upd(m78, model_off + 0x22048u, i, frA[i], res2);
                weight_upd(m78, model_off + 0x22058u, i, frB[i], res2);
            }
        }
    }
    return total_price;
}

static void raw16_rec1_ctx(lolz_dec_state *st, int64_t stride, int64_t cur,
                           uint32_t *prev_bl_out, uint32_t *bsr_out,
                           uint32_t *E_out, uint8_t arr[8])
{
    int32_t m[2];
    uint8_t z[2];
    uint32_t prev_or;
    uint32_t z_or;
    uint32_t bsr;
    uint32_t E;
    int i;
    for (i = 0; i < 8; i++) {
        arr[i] = rr(st, cur - 4 + i);
    }
    if (stride != 0) {
        m[0] = (int32_t)rr(st, cur + stride - 2);
        m[1] = (int32_t)rr(st, cur + stride - 1);
    } else {
        m[0] = (int32_t)arr[0];
        m[1] = (int32_t)arr[1];
    }
    for (i = 0; i < 2; i++) {
        uint32_t f = (uint32_t)(((((int32_t)2 * (int32_t)arr[i + 2] -
                                   (int32_t)arr[i] - m[i]) &
                                  0xFFFF) >> 1) &
                                0xFF);
        z[i] = lolz_zigzag_s8(f);
    }
    prev_or = (uint32_t)arr[2] | (uint32_t)arr[3];
    z_or = ((uint32_t)z[0] | (uint32_t)z[1]) & 0xFFu;
    if (z_or == 0u) {
        bsr = 0u;
        E = 0u;
    } else {
        bsr = lolz_bitlen32(z_or) - 1u;
        E = (((uint32_t)z[0] >> bsr) & 1u) |
            ((((uint32_t)z[1] >> bsr) & 1u) << 1);
    }
    *prev_bl_out = lolz_bitlen32(prev_or);
    *bsr_out = bsr;
    *E_out = E;
}

static uint32_t raw16_rec1_tree_cost(uint16_t *m78, uint32_t model_off,
                                     uint32_t bsr, uint32_t E, int sym,
                                     uint32_t r0, uint32_t r1)
{
    uint32_t tb;
    uint32_t base1;
    uint32_t node;
    int P2;
    int ebp;
    uint32_t r14 = 0u;
    int P2prev;
    uint32_t price = 0u;
    int j;
    int g;
    if (sym == 0) {
        return 0u;
    }
    tb = model_off + 0x46468u + bsr * 0x1000u;
    base1 = tb + E * 8u + (uint32_t)(sym - 1) * 0x80u;
    node = 1u;
    {
        uint32_t pos0 = (uint32_t)(sym - 1);
        for (j = 0; j < 2; j++) {
            uint32_t bit = (((j == 0 ? r1 : r0) >> pos0) & 1u);
            uint32_t pr = 0u;
            uint32_t off = base1 + node * 2u;
            (void)lolz_rans_bin16_cost(m78, off, (int)bit, &pr);
            price += pr;
            node = node * 2u + bit;
        }
    }
    P2 = (int)(node & 3u);
    ebp = sym - 2;
    if (ebp >= 0) {
        r14 = tb + (uint32_t)ebp * 0x80u + (uint32_t)P2 * 0x400u;
        P2prev = P2;
        for (g = ebp; g >= 0; g--) {
            uint32_t r13 = r14 + (uint32_t)P2prev * 8u;
            uint32_t n2 = 1u;
            uint32_t posg = (uint32_t)g;
            int P2new;
            for (j = 0; j < 2; j++) {
                uint32_t bit = (((j == 0 ? r1 : r0) >> posg) & 1u);
                uint32_t pr = 0u;
                uint32_t off = r13 + n2 * 2u;
                (void)lolz_rans_bin16_cost(m78, off, (int)bit, &pr);
                price += pr;
                n2 = n2 * 2u + bit;
            }
            P2new = (int)(n2 & 3u);
            if (g & 3) {
                r14 -= 0x80u;
            }
            P2prev = P2new;
        }
    }
    return price;
}

static uint32_t raw16_rec1_cost(lolz_dec_state *st, int64_t stride, int64_t cur)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0x23A38u;
    uint32_t prev_bl;
    uint32_t bsr;
    uint32_t E;
    uint8_t arr[8];
    uint32_t cell;
    uint32_t out0;
    uint32_t out1;
    uint32_t prev0;
    uint32_t prev1;
    uint32_t above0;
    uint32_t above1;
    uint32_t a0;
    uint32_t a1;
    uint8_t r0;
    uint8_t r1;
    int sym;
    uint32_t total_price;
    raw16_rec1_ctx(st, stride, cur, &prev_bl, &bsr, &E, arr);
    cell = model_off + 0x44068u + prev_bl * 0x400u + bsr * 0x80u + E * 0x20u;
    out0 = rr(st, cur);
    out1 = rr(st, cur + 1);
    prev0 = arr[2];
    prev1 = arr[3];
    if (stride != 0) {
        above0 = rr(st, cur + stride);
        above1 = rr(st, cur + stride + 1);
    } else {
        above0 = prev0;
        above1 = prev1;
    }
    a0 = (prev0 + above0 + 1u) >> 1;
    a1 = (prev1 + above1 + 1u) >> 1;
    r0 = lolz_zigzag_s8((uint32_t)((int)out0 - (int)a0) & 0xFFu);
    r1 = lolz_zigzag_s8((uint32_t)((int)out1 - (int)a1) & 0xFFu);
    {
        uint32_t b0 = lolz_bitlen32(r0);
        uint32_t b1 = lolz_bitlen32(r1);
        sym = (int)(b0 > b1 ? b0 : b1);
    }
    total_price = lolz_model_price(m78, cell, sym, 0);
    lolz_model_update(m78, cell, sym, TGT9_1AA0, 16, 6);
    total_price += raw16_rec1_tree_cost(m78, model_off, bsr, E, sym, r0, r1);
    return total_price;
}

static uint32_t raw24_rec0_cost(lolz_dec_state *st, int64_t stride, int64_t cur)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0x71EA0u;
    int32_t fc[8];
    int32_t frA[8];
    int32_t frB[8];
    uint32_t bases[3];
    uint32_t outs[3];
    uint32_t prev[3];
    int32_t d1s = 0;
    int32_t d2s = 0;
    uint32_t total_price = 0u;
    int stg;
    int i;
    for (i = 0; i < 8; i++) {
        fc[i] = (int32_t)rr(st, cur - 3 + i) - (int32_t)rr(st, cur - 6 + i);
    }
    for (i = 3; i < 8; i++) {
        fc[i] = 0;
    }
    memset(frA, 0, sizeof(frA));
    memset(frB, 0, sizeof(frB));
    if (stride != 0) {
        int32_t rowb[8];
        int32_t qb[6];
        for (i = 0; i < 8; i++) {
            rowb[i] = (int32_t)rr(st, cur + stride - 3 + i);
            frB[i] = rowb[i] - (int32_t)rr(st, cur + stride + i);
        }
        frB[6] = 0;
        frB[7] = 0;
        for (i = 0; i < 3; i++) {
            qb[i] = (int32_t)rr(st, cur - 3 + i);
            qb[i + 3] = (int32_t)rr(st, cur + 2 * stride + i);
        }
        for (i = 0; i < 6; i++) {
            frA[i] = rowb[i] - qb[i];
        }
        frA[6] = 0;
        frA[7] = 0;
    }
    bases[0] = model_off;
    bases[1] = model_off + 0x22030u;
    bases[2] = model_off + 0x44060u;
    for (i = 0; i < 3; i++) {
        outs[i] = rr(st, cur + i);
        prev[i] = rr(st, cur - 3 + i);
    }
    for (stg = 0; stg < 3; stg++) {
        int32_t vec[8];
        int64_t total;
        int64_t pv;
        uint32_t cell;
        uint8_t delta;
        int32_t res;
        uint8_t code;
        int sym;
        uint32_t pr;
        for (i = 0; i < 8; i++) {
            vec[i] = fc[i];
        }
        if (stg >= 1) {
            vec[4] = d1s;
        }
        if (stg >= 2) {
            vec[5] = d2s;
        }
        total = dot_w(vec, 8, m78, bases[stg] + 8u);
        if (stride != 0) {
            total += dot_w(frA, 8, m78, bases[stg] + 0x18u);
            total += dot_w(frB, 8, m78, bases[stg] + 0x28u);
        }
        pv = s32wrap(total + 0x800) >> 12;
        cell = bases[stg] + 0x38u + gauge_i(pv) * 0x2200u +
               gauge_i(fc[stg]) * 0x220u + gauge_i(frA[stg]) * 0x22u;
        delta = (uint8_t)((outs[stg] - prev[stg]) & 0xFF);
        res = lolz_s8((uint32_t)((int)delta - (int)pv));
        code = lolz_zigzag_s8((uint32_t)res);
        sym = lolz_code_to_raw_sym(code);
        pr = lolz_model_price(m78, cell, sym, (int)lolz_raw_bits(sym));
        total_price += pr;
        lolz_model_update(m78, cell, sym, TGT16_1C00, 16, 7);
        if (res != 0) {
            for (i = 0; i < 8; i++) {
                weight_upd(m78, bases[stg] + 8u, i, vec[i], res);
            }
            if (stride != 0) {
                for (i = 0; i < 8; i++) {
                    weight_upd(m78, bases[stg] + 0x18u, i, frA[i], res);
                    weight_upd(m78, bases[stg] + 0x28u, i, frB[i], res);
                }
            }
        }
        {
            int32_t dsv = (int32_t)lolz_s8(delta);
            if (stg == 0) {
                d1s = dsv;
            } else if (stg == 1) {
                d2s = dsv;
            }
        }
    }
    return total_price;
}

static void raw24_rec1_ctx(lolz_dec_state *st, int64_t stride, int64_t cur,
                           uint32_t *prev_bl_out, uint32_t *bsr_out,
                           uint32_t *E_out, uint8_t arr[11])
{
    uint8_t row[8];
    uint8_t z[3];
    uint32_t prev_or;
    uint32_t z_or;
    uint32_t bsr;
    uint32_t E;
    int i;
    for (i = 0; i < 11; i++) {
        arr[i] = rr(st, cur - 6 + i);
    }
    if (stride != 0) {
        for (i = 0; i < 8; i++) {
            row[i] = rr(st, cur + stride - 3 + i);
        }
    } else {
        for (i = 0; i < 8; i++) {
            row[i] = arr[i];
        }
    }
    for (i = 0; i < 3; i++) {
        uint32_t f = (uint32_t)(((((int32_t)2 * (int32_t)arr[i + 3] -
                                   (int32_t)arr[i] - (int32_t)row[i]) &
                                  0xFFFF) >> 1) &
                                0xFF);
        z[i] = lolz_zigzag_s8(f);
    }
    prev_or = (uint32_t)arr[3] | (uint32_t)arr[4] | (uint32_t)arr[5];
    z_or = ((uint32_t)z[0] | (uint32_t)z[1] | (uint32_t)z[2]) & 0xFFu;
    if (z_or == 0u) {
        bsr = 0u;
        E = 0u;
    } else {
        bsr = lolz_bitlen32(z_or) - 1u;
        E = (((uint32_t)z[0] >> bsr) & 1u) |
            ((((uint32_t)z[1] >> bsr) & 1u) << 1) |
            ((((uint32_t)z[2] >> bsr) & 1u) << 2);
    }
    *prev_bl_out = lolz_bitlen32(prev_or);
    *bsr_out = bsr;
    *E_out = E;
}

static uint32_t raw24_rec1_cost(lolz_dec_state *st, int64_t stride, int64_t cur)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0x71EA0u;
    uint32_t prev_bl;
    uint32_t bsr;
    uint32_t E;
    uint8_t arr[11];
    uint32_t cell;
    uint32_t outs[3];
    uint32_t above[3];
    uint8_t rs[3];
    uint32_t bs[3];
    int sym;
    uint32_t total_price;
    int i;
    raw24_rec1_ctx(st, stride, cur, &prev_bl, &bsr, &E, arr);
    cell = model_off + 0x66098u + prev_bl * 0x800u + bsr * 0x100u + E * 0x20u;
    for (i = 0; i < 3; i++) {
        outs[i] = rr(st, cur + i);
    }
    if (stride != 0) {
        for (i = 0; i < 3; i++) {
            above[i] = rr(st, cur + stride + i);
        }
    } else {
        above[0] = arr[3];
        above[1] = arr[4];
        above[2] = arr[5];
    }
    for (i = 0; i < 3; i++) {
        uint32_t prevb = arr[3 + i];
        uint32_t ab = above[i];
        uint32_t a = (prevb + ab + 1u) >> 1;
        rs[i] = lolz_zigzag_s8((uint32_t)((int)outs[i] - (int)a) & 0xFFu);
        bs[i] = lolz_bitlen32(rs[i]);
    }
    sym = (int)(bs[0] > bs[1] ? (bs[0] > bs[2] ? bs[0] : bs[2])
                              : (bs[1] > bs[2] ? bs[1] : bs[2]));
    total_price = lolz_model_price(m78, cell, sym, 0);
    lolz_model_update(m78, cell, sym, TGT9_1AA0, 16, 6);
    if (sym > 0) {
        uint32_t tb = model_off + 0x6A898u + bsr * 0x2400u;
        uint32_t sg0;
        uint32_t ORp;
        uint32_t r14;
        uint32_t slot;
        int g;
        uint32_t pos = (uint32_t)(sym - 1);
        sg0 = (((uint32_t)rs[0] >> pos) & 1u) |
              ((((uint32_t)rs[1] >> pos) & 1u) << 1) |
              ((((uint32_t)rs[2] >> pos) & 1u) << 2);
        slot = tb + E * 0x12u + (uint32_t)(sym - 1) * 0x90u;
        total_price += cdf8_cost_sym(m78, slot, (int)sg0, TGT8_1E40, 8);
        ORp = sg0;
        r14 = tb + sg0 * 0x480u + (uint32_t)(sym - 2) * 0x90u;
        for (g = sym - 2; g >= 0; g--) {
            uint32_t sg;
            uint32_t pg = (uint32_t)g;
            sg = (((uint32_t)rs[0] >> pg) & 1u) |
                 ((((uint32_t)rs[1] >> pg) & 1u) << 1) |
                 ((((uint32_t)rs[2] >> pg) & 1u) << 2);
            slot = r14 + ORp * 0x12u;
            total_price += cdf8_cost_sym(m78, slot, (int)sg, TGT8_1E40, 8);
            ORp |= sg;
            r14 -= 0x90u;
        }
    }
    return total_price;
}

static uint32_t raw32_rec0_cost(lolz_dec_state *st, int64_t stride, int64_t cur)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0xEE738u;
    int32_t fc[8];
    int32_t frA[8];
    int32_t frB[8];
    uint32_t bases[4];
    uint32_t outs[4];
    uint32_t prev[4];
    int32_t d1s = 0;
    int32_t d2s = 0;
    int32_t d3s = 0;
    uint32_t total_price = 0u;
    int stg;
    int i;
    for (i = 0; i < 8; i++) {
        fc[i] = (int32_t)rr(st, cur - 4 + i) - (int32_t)rr(st, cur - 8 + i);
    }
    memset(frA, 0, sizeof(frA));
    memset(frB, 0, sizeof(frB));
    if (stride != 0) {
        int32_t rowb[8];
        int32_t qb[8];
        for (i = 0; i < 8; i++) {
            rowb[i] = (int32_t)rr(st, cur + stride - 4 + i);
            frB[i] = rowb[i] - (int32_t)rr(st, cur + stride + i);
        }
        for (i = 0; i < 4; i++) {
            qb[i] = (int32_t)rr(st, cur - 4 + i);
            qb[i + 4] = (int32_t)rr(st, cur + 2 * stride + i);
        }
        for (i = 0; i < 8; i++) {
            frA[i] = rowb[i] - qb[i];
        }
    }
    bases[0] = model_off;
    bases[1] = model_off + 0x22030u;
    bases[2] = model_off + 0x44060u;
    bases[3] = model_off + 0x66090u;
    for (i = 0; i < 4; i++) {
        outs[i] = rr(st, cur + i);
        prev[i] = rr(st, cur - 4 + i);
    }
    for (stg = 0; stg < 4; stg++) {
        int32_t vec[8];
        int64_t total;
        int64_t pv;
        uint32_t cell;
        uint8_t delta;
        int32_t res;
        uint8_t code;
        int sym;
        uint32_t pr;
        for (i = 0; i < 8; i++) {
            vec[i] = 0;
        }
        for (i = 0; i < 4; i++) {
            vec[i] = fc[i];
        }
        if (stg >= 1) {
            vec[4] = d1s;
        }
        if (stg >= 2) {
            vec[5] = d2s;
        }
        if (stg >= 3) {
            vec[6] = d3s;
        }
        total = dot_w(vec, 8, m78, bases[stg] + 8u);
        if (stride != 0) {
            total += dot_w(frA, 8, m78, bases[stg] + 0x18u);
            total += dot_w(frB, 8, m78, bases[stg] + 0x28u);
        }
        pv = s32wrap(total + 0x800) >> 12;
        cell = bases[stg] + 0x38u + gauge_i(pv) * 0x2200u +
               gauge_i(fc[stg]) * 0x220u + gauge_i(frA[stg]) * 0x22u;
        delta = (uint8_t)((outs[stg] - prev[stg]) & 0xFF);
        res = lolz_s8((uint32_t)((int)delta - (int)pv));
        code = lolz_zigzag_s8((uint32_t)res);
        sym = lolz_code_to_raw_sym(code);
        pr = lolz_model_price(m78, cell, sym, (int)lolz_raw_bits(sym));
        total_price += pr;
        lolz_model_update(m78, cell, sym, TGT16_1C00, 16, 7);
        if (res != 0) {
            for (i = 0; i < 8; i++) {
                weight_upd(m78, bases[stg] + 8u, i, vec[i], res);
            }
            if (stride != 0) {
                for (i = 0; i < 8; i++) {
                    weight_upd(m78, bases[stg] + 0x18u, i, frA[i], res);
                    weight_upd(m78, bases[stg] + 0x28u, i, frB[i], res);
                }
            }
        }
        {
            int32_t dsv = (int32_t)lolz_s8(delta);
            if (stg == 0) {
                d1s = dsv;
            } else if (stg == 1) {
                d2s = dsv;
            } else if (stg == 2) {
                d3s = dsv;
            }
        }
    }
    return total_price;
}

static void raw32_rec1_ctx(lolz_dec_state *st, int64_t stride, int64_t cur,
                           uint32_t *prev_bl_out, uint32_t *bsr_out,
                           uint32_t *E_out, uint8_t arr[12])
{
    uint8_t row[8];
    uint8_t z[4];
    uint32_t prev_or;
    uint32_t z_or;
    uint32_t bsr;
    uint32_t E;
    int i;
    for (i = 0; i < 12; i++) {
        arr[i] = rr(st, cur - 8 + i);
    }
    if (stride != 0) {
        for (i = 0; i < 8; i++) {
            row[i] = rr(st, cur + stride - 4 + i);
        }
    } else {
        for (i = 0; i < 8; i++) {
            row[i] = arr[i];
        }
    }
    for (i = 0; i < 4; i++) {
        uint32_t f = (uint32_t)(((((int32_t)2 * (int32_t)arr[i + 4] -
                                   (int32_t)arr[i] - (int32_t)row[i]) &
                                  0xFFFF) >> 1) &
                                0xFF);
        z[i] = lolz_zigzag_s8(f);
    }
    prev_or = (uint32_t)arr[4] | (uint32_t)arr[5] | (uint32_t)arr[6] |
              (uint32_t)arr[7];
    z_or = ((uint32_t)z[0] | (uint32_t)z[1] | (uint32_t)z[2] |
            (uint32_t)z[3]) &
           0xFFu;
    if (z_or == 0u) {
        bsr = 0u;
        E = 0u;
    } else {
        bsr = lolz_bitlen32(z_or) - 1u;
        E = (((uint32_t)z[0] >> bsr) & 1u) |
            ((((uint32_t)z[1] >> bsr) & 1u) << 1) |
            ((((uint32_t)z[2] >> bsr) & 1u) << 2) |
            ((((uint32_t)z[3] >> bsr) & 1u) << 3);
    }
    *prev_bl_out = lolz_bitlen32(prev_or);
    *bsr_out = bsr;
    *E_out = E;
}

static uint32_t raw32_rec1_cost(lolz_dec_state *st, int64_t stride, int64_t cur)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0xEE738u;
    uint32_t prev_bl;
    uint32_t bsr;
    uint32_t E;
    uint8_t arr[12];
    uint32_t cell;
    uint32_t outs[4];
    uint32_t above[4];
    uint8_t rs[4];
    uint32_t bs[4];
    int sym;
    uint32_t total_price;
    int i;
    raw32_rec1_ctx(st, stride, cur, &prev_bl, &bsr, &E, arr);
    cell = model_off + 0x880C8u + prev_bl * 0x1000u + bsr * 0x200u +
           E * 0x20u;
    for (i = 0; i < 4; i++) {
        outs[i] = rr(st, cur + i);
    }
    if (stride != 0) {
        for (i = 0; i < 4; i++) {
            above[i] = rr(st, cur + stride + i);
        }
    } else {
        for (i = 0; i < 4; i++) {
            above[i] = arr[4 + i];
        }
    }
    for (i = 0; i < 4; i++) {
        uint32_t prevb = arr[4 + i];
        uint32_t ab = above[i];
        uint32_t a = (prevb + ab + 1u) >> 1;
        rs[i] = lolz_zigzag_s8((uint32_t)((int)outs[i] - (int)a) & 0xFFu);
        bs[i] = lolz_bitlen32(rs[i]);
    }
    sym = 0;
    for (i = 0; i < 4; i++) {
        if ((int)bs[i] > sym) {
            sym = (int)bs[i];
        }
    }
    total_price = lolz_model_price(m78, cell, sym, 0);
    lolz_model_update(m78, cell, sym, TGT9_1AA0, 16, 6);
    if (sym > 0) {
        uint32_t tb = model_off + 0x910C8u + bsr * 0x11000u;
        uint32_t sg0;
        uint32_t ORp;
        uint32_t r14;
        uint32_t slot;
        int g;
        uint32_t pos = (uint32_t)(sym - 1);
        sg0 = (((uint32_t)rs[0] >> pos) & 1u) |
              ((((uint32_t)rs[1] >> pos) & 1u) << 1) |
              ((((uint32_t)rs[2] >> pos) & 1u) << 2) |
              ((((uint32_t)rs[3] >> pos) & 1u) << 3);
        slot = tb + E * 0x22u + (uint32_t)(sym - 1) * 0x220u;
        total_price += cdf16_cost_sym_g(m78, slot, (int)sg0, 7, TGT16_1C00);
        ORp = sg0;
        r14 = tb + sg0 * 0x1100u + (uint32_t)(sym - 2) * 0x220u;
        for (g = sym - 2; g >= 0; g--) {
            uint32_t sg;
            uint32_t pg = (uint32_t)g;
            sg = (((uint32_t)rs[0] >> pg) & 1u) |
                 ((((uint32_t)rs[1] >> pg) & 1u) << 1) |
                 ((((uint32_t)rs[2] >> pg) & 1u) << 2) |
                 ((((uint32_t)rs[3] >> pg) & 1u) << 3);
            slot = r14 + ORp * 0x22u;
            total_price += cdf16_cost_sym_g(m78, slot, (int)sg, 7,
                                            TGT16_1C00);
            ORp |= sg;
            r14 -= 0x220u;
        }
    }
    return total_price;
}

static uint32_t raw_cost_rec(lolz_dec_state *st, int sid, int rec,
                             int64_t stride, int64_t p_ring)
{
    if (sid == 5 && rec == 0) {
        return raw8_rec0_cost(st, stride, p_ring);
    }
    if (sid == 5 && rec == 1) {
        return raw8_rec1_cost(st, stride, p_ring);
    }
    if (sid == 6 && rec == 0) {
        return raw16_rec0_cost(st, stride, p_ring);
    }
    if (sid == 6 && rec == 1) {
        return raw16_rec1_cost(st, stride, p_ring);
    }
    if (sid == 7 && rec == 0) {
        return raw24_rec0_cost(st, stride, p_ring);
    }
    if (sid == 7 && rec == 1) {
        uint32_t rv = raw24_rec1_cost(st, stride, p_ring);
        return rv;
    }
    if (sid == 8 && rec == 0) {
        return raw32_rec0_cost(st, stride, p_ring);
    }
    if (sid == 8 && rec == 1) {
        return raw32_rec1_cost(st, stride, p_ring);
    }
    lolz_fail(st->ctx, LOLY_ERR_FILE, "raw%x rec%d cost not implemented",
              sid - 5, rec);
    return 0u;
}

/* ------------------------------------------------------------------------- */
/* Forward special-model encoder primitives and helpers                      */
/* ------------------------------------------------------------------------- */

static int64_t em_sfloor2(int64_t v)
{
    if (v >= 0) {
        return v >> 1;
    }
    return ~((~v) >> 1);
}

static int64_t em_sfloor_shift(int64_t v, unsigned s)
{
    if (v >= 0) {
        return v >> s;
    }
    return ~((~v) >> s);
}

static inline uint8_t em_r(lolz_enc_state *st, int64_t idx)
{
    return lolz_ring_read(&st->ring, idx);
}

static uint32_t em_u16(lolz_enc_state *st, int64_t idx)
{
    return (uint32_t)em_r(st, idx) | ((uint32_t)em_r(st, idx + 1) << 8);
}

static uint32_t em_u32(lolz_enc_state *st, int64_t idx)
{
    return (uint32_t)em_r(st, idx) |
           ((uint32_t)em_r(st, idx + 1) << 8) |
           ((uint32_t)em_r(st, idx + 2) << 16) |
           ((uint32_t)em_r(st, idx + 3) << 24);
}

static void em_mkds(lolz_dec_state *ds, lolz_enc_state *st, lolz_ctx *c)
{
    memset(ds, 0, sizeof(*ds));
    ds->ring = st->ring;
    ds->b70 = st->b70;
    ds->b78 = st->b78;
    ds->ctx_mask = st->ctx_mask;
    ds->ctx = c;
}

static uint32_t em_price(uint16_t *m, uint32_t off, int sym)
{
    uint32_t lo = rdw(m, off + (uint32_t)(2 * sym));
    uint32_t hi = rdw(m, off + (uint32_t)(2 * (sym + 1)));
    return lolz_price_diff(lo, hi);
}

static uint32_t em_sym9(lolz_enc_evvec *ev, uint16_t *m, uint32_t off,
                        int sym)
{
    uint32_t price = em_price(m, off, sym);
    lolz_enc_ev_sym16(ev, m, off, TGT9_1AA0, 6u, sym);
    return price;
}

static uint32_t em_sym16_c00(lolz_enc_evvec *ev, uint16_t *m, uint32_t off,
                             int sym)
{
    uint32_t price = em_price(m, off, sym);
    lolz_enc_ev_sym16(ev, m, off, TGT16_1C00, 7u, sym);
    return price;
}

static uint32_t em_sym16_f00(lolz_enc_evvec *ev, uint16_t *m, uint32_t off,
                             int sym)
{
    uint32_t price = em_price(m, off, sym);
    lolz_enc_ev_sym16(ev, m, off, TGT16_1F00, 6u, sym);
    return price;
}

static uint32_t em_sym8_11a0(lolz_enc_evvec *ev, uint16_t *m, uint32_t off,
                             int sym)
{
    uint32_t price = em_price(m, off, sym);
    lolz_enc_ev_sym8(ev, m, off, TGT8_11A0, 6u, sym);
    return price;
}

static uint32_t em_sym8_1e40(lolz_enc_evvec *ev, uint16_t *m, uint32_t off,
                             int sym)
{
    uint32_t price = em_price(m, off, sym);
    lolz_enc_ev_sym8(ev, m, off, TGT8_1E40, 8u, sym);
    return price;
}

static uint32_t em_sym7(lolz_enc_evvec *ev, uint16_t *m, uint32_t off,
                        int sym)
{
    size_t wi = (size_t)(off >> 1);
    uint32_t lo = m[wi + (size_t)sym];
    uint32_t hi = m[wi + (size_t)sym + 1u];
    uint32_t width = (hi - lo) & 0xFFFFu;
    uint32_t price = lolz_price_diff(lo, hi);
    const uint16_t *row = lolz_target7_step9_10e0[sym];
    int k;
    lolz_enc_ev_push(ev, lo, width, 15u);
    for (k = 0; k < 8; k++) {
        uint16_t old = m[wi + (size_t)k];
        int32_t d = lolz_s16((uint16_t)(row[k] - old));
        m[wi + (size_t)k] = (uint16_t)(old + em_sfloor_shift(d, 6u));
    }
    return price;
}

static uint32_t em_sym32(lolz_enc_evvec *ev, uint16_t *m, uint32_t off,
                         int sym)
{
    size_t wi = (size_t)(off >> 1);
    uint32_t lo = m[wi + (size_t)sym];
    uint32_t hi = m[wi + (size_t)sym + 1u];
    uint32_t width = (hi - lo) & 0xFFFFu;
    uint32_t price = lolz_price_diff(lo, hi);
    const uint16_t *row = lolz_target32_step4_1260[sym];
    int k;
    lolz_enc_ev_push(ev, lo, width, 15u);
    for (k = 0; k < 32; k++) {
        uint16_t old = m[wi + (size_t)k];
        int32_t d = lolz_s16((uint16_t)(row[k] - old));
        m[wi + (size_t)k] = (uint16_t)(old + em_sfloor_shift(d, 7u));
    }
    return price;
}

static uint32_t em_sym4(lolz_enc_evvec *ev, uint16_t *m, uint32_t off,
                        int sym)
{
    size_t wi = (size_t)(off >> 1);
    uint32_t lo = m[wi + (size_t)sym];
    uint32_t hi = m[wi + (size_t)sym + 1u];
    uint32_t width = (hi - lo) & 0xFFFFu;
    uint32_t price = lolz_price_diff(lo, hi);
    const uint16_t *row = lolz_target4_step32_2d40[sym];
    int k;
    lolz_enc_ev_push(ev, lo, width, 15u);
    for (k = 0; k < 8; k++) {
        uint16_t old = m[wi + (size_t)k];
        int32_t d = lolz_s16((uint16_t)(row[k] - old));
        m[wi + (size_t)k] = (uint16_t)(old + em_sfloor_shift(d, 7u));
    }
    return price;
}

static uint32_t em_bin14_alpha(lolz_enc_evvec *ev, uint16_t *m, uint32_t off,
                               int bit)
{
    size_t wi = (size_t)(off >> 1);
    uint32_t p = m[wi];
    uint32_t mscale = 0x4000u;
    uint32_t sel = (bit == 0) ? p : (mscale - p);
    uint32_t price = lolz_alpha_price(sel >> 1);
    lolz_enc_ev_bin(ev, m, off, 14u, 4u, bit);
    return price;
}

static uint32_t em_bin15_alpha2(lolz_enc_evvec *ev, uint16_t *m,
                                uint32_t off, int bit)
{
    size_t wi = (size_t)(off >> 1);
    uint32_t p = m[wi];
    uint32_t mscale = 0x8000u;
    uint32_t sel = (bit == 0) ? p : (mscale - p);
    uint32_t price = lolz_alpha_price(sel >> 2);
    lolz_enc_ev_bin(ev, m, off, 15u, 6u, bit);
    return price;
}

static uint32_t em_bin16_raw(lolz_enc_evvec *ev, uint16_t *m, uint32_t off,
                             int bit)
{
    size_t wi = (size_t)(off >> 1);
    uint32_t p = m[wi];
    uint32_t mscale = 0x10000u;
    uint32_t sel = (bit == 0) ? p : (mscale - p);
    uint32_t price = (uint32_t)lolz_price_table_5e60[(sel >> 3) & 0x1FFFu];
    if (bit == 0) {
        lolz_enc_ev_push(ev, 0u, p, 16u);
        m[wi] = (uint16_t)(p + ((mscale - p) >> 5));
    } else {
        lolz_enc_ev_push(ev, p, mscale - p, 16u);
        m[wi] = (uint16_t)(p - (p >> 5));
    }
    return price;
}

static uint32_t em_raw_res(lolz_enc_evvec *ev, uint16_t *m78, uint32_t cell,
                           int32_t res)
{
    uint8_t code = lolz_zigzag_s8((uint32_t)res);
    int sym = lolz_code_to_raw_sym((uint32_t)code);
    uint32_t price = em_sym16_c00(ev, m78, cell, sym);
    uint32_t bits = lolz_raw_bits(sym);
    if (bits > 0u) {
        uint32_t base = lolz_raw_base(sym);
        lolz_enc_ev_low_bits(ev, bits, (uint32_t)code - base);
        price += bits << 12;
    }
    return price;
}

static void em_upd_w(uint16_t *m78, uint32_t byte_off, const int32_t *fld,
                     int n, int32_t res)
{
    int i;
    if (res == 0) {
        return;
    }
    for (i = 0; i < n; i++) {
        weight_upd(m78, byte_off, i, fld[i], res);
    }
}

/* ------------------------------------------------------------------------- */
/* DXT5 alpha endpoints (state 0)                                            */
/* ------------------------------------------------------------------------- */

static uint32_t em_state0_rec(lolz_enc_state *st, lolz_enc_evvec *ev,
                              int rec, const alpha_ds *DS,
                              const uint8_t outbytes[2])
{
    uint16_t *m70 = st->b70;
    uint32_t A = DS->A;
    uint32_t B = DS->B;
    uint32_t C = DS->C;
    uint32_t D = DS->D;
    uint32_t E = DS->E;
    uint32_t F = DS->F;
    uint32_t u0 = outbytes[0];
    uint32_t u1 = outbytes[1];
    uint32_t price = 0u;

    if (rec == 0) {
        uint32_t feat = (uint32_t)(((abs_i32((int)A - (int)B) +
                                     abs_i32((int)C - (int)D)) >> 1) & 0xFF);
        uint32_t h1 = lolz_bitlen32(feat);
        uint32_t h2 = lolz_bitlen32((uint32_t)(abs_i32((int)E - (int)F) &
                                               0xFF));
        uint32_t cell = 0xB8C00u + h1 * 0x120u + h2 * 0x20u;
        int64_t yA = lolz_s8((u0 - E) & 0xFFu);
        int64_t yB = lolz_s8((u1 - F) & 0xFFu);
        uint32_t sym;
        yA = (yA >= 0) ? (yA << 1) : ((-yA << 1) - 1);
        yB = (yB >= 0) ? (yB << 1) : ((-yB << 1) - 1);
        yA &= 0xFF;
        yB &= 0xFF;
        sym = lolz_bitlen32((uint32_t)(yA | yB));
        price += em_sym9(ev, m70, cell, (int)sym);
        if (sym != 0u) {
            uint32_t tbase = 0xB9620u + h2 * 0x800u +
                             (sym - 1u) * 0x100u;
            uint32_t node = 0u;
            uint32_t lev;
            for (lev = 0u; lev < sym; lev++) {
                uint32_t bitpos = sym - 1u - lev;
                uint32_t ba = (uint32_t)((yA >> bitpos) & 1);
                uint32_t bb = (uint32_t)((yB >> bitpos) & 1);
                uint32_t po = tbase + lev * 0x20u + node * 8u;
                price += em_bin14_alpha(ev, m70, po, (int)ba);
                price += em_bin14_alpha(ev, m70, po + 2u + 2u * ba,
                                        (int)bb);
                node = bb + 2u * ba;
            }
        }
        return price;
    }
    if (rec == 1) {
        uint32_t S = (uint32_t)(abs_i32((int)C - (int)D) +
                                abs_i32((int)A - (int)B));
        uint32_t base = (S >> 7) * 0x22u + ((E + F) >> 3) * 0x88u;
        int64_t v;
        uint32_t b;
        int64_t comb2;
        uint32_t comb;
        uint32_t symA;
        uint32_t symB;
        uint32_t symD;
        uint32_t symE;
        uint32_t bl;
        uint32_t boff;
        int64_t ceilv;
        /* The true difference, -255..255, so that the decoder rebuilds both
         * endpoints inside 0..255.  A difference wrapped to a byte rebuilds
         * them outside that range, and the original decoder then drives its
         * adaptive selector differently from ours. */
        v = (int64_t)u0 - (int64_t)u1;
        b = (v < 0) ? 1u : 0u;
        comb2 = (v >= 0) ? v : -v;
        ceilv = em_sfloor2(v) + (v & 1);
        comb = (uint32_t)(u0 - (uint32_t)ceilv) & 0xFFu;
        symA = comb >> 4;
        symB = comb & 0xFu;
        price += em_sym16_c00(ev, m70, base + 0xDFE20u, (int)symA);
        price += em_sym16_c00(ev, m70,
                              base + symA * 0x2200u + 0xBDE20u,
                              (int)symB);
        bl = lolz_bitlen32(S >> 2);
        boff = 0xE2020u + bl * 4u + (C <= D ? 2u : 0u);
        price += em_bin15_alpha2(ev, m70, boff, (int)b);
        symD = (uint32_t)(comb2 >> 4);
        symE = (uint32_t)(comb2 & 0xF);
        price += em_sym16_c00(ev, m70,
                              0x126040u + comb * 0x44u + b * 0x22u,
                              (int)symD);
        price += em_sym16_c00(ev, m70,
                              0xE2040u + comb * 0x44u + symD * 0x4400u +
                                  b * 0x22u,
                              (int)symE);
        return price;
    }
    if (rec == 2) {
        uint32_t absCD = (uint32_t)abs_i32((int)C - (int)D);
        uint32_t bl1 = lolz_bitlen32(absCD);
        uint32_t flag = (C <= D) ? 1u : 0u;
        int64_t v;
        uint32_t b;
        uint32_t comb;
        uint32_t baseB;
        uint32_t sym1;
        uint32_t sym2;
        uint32_t sym3;
        uint32_t sym4;
        uint32_t h;
        uint32_t base0;
        uint32_t cap;
        uint32_t base1;
        int64_t ceilv;
        v = (int64_t)u0 - (int64_t)u1; /* as in record 1 */
        b = (v < 0) ? 1u : 0u;
        comb = (uint32_t)((v >= 0) ? v : -v);
        ceilv = em_sfloor2(v) + (v & 1);
        baseB = (uint32_t)(u0 - (uint32_t)ceilv) & 0xFFu;
        sym1 = comb >> 4;
        sym2 = comb & 0xFu;
        sym3 = baseB >> 4;
        sym4 = baseB & 0xFu;
        price += em_bin15_alpha2(ev, m70,
                                 0x12A440u + bl1 * 4u + flag * 2u,
                                 (int)b);
        h = lolz_bitlen32((A + B) >> 2);
        base0 = bl1 * 0x220u + b * 0x22u + h * 0x44u;
        price += em_sym16_c00(ev, m70, 0x14C480u + base0, (int)sym1);
        price += em_sym16_c00(ev, m70,
                              0x12A480u + base0 + sym1 * 0x2200u,
                              (int)sym2);
        cap = lolz_bitlen32(sym1);
        if (cap > 7u) {
            cap = 7u;
        }
        base1 = ((E + F) >> 5) * 0x110u + cap * 0x22u;
        price += em_sym16_c00(ev, m70, 0x15F680u + base1, (int)sym3);
        price += em_sym16_c00(ev, m70,
                              0x14E680u + base1 + sym3 * 0x1100u,
                              (int)sym4);
        return price;
    }
    if (rec == 3) {
        uint32_t sym1 = u0 >> 4;
        uint32_t sym2 = u0 & 0xFu;
        uint32_t sym3 = u1 >> 4;
        uint32_t sym4 = u1 & 0xFu;
        uint32_t capF = lolz_bitlen32(F);
        uint32_t baseE;
        uint32_t B1 = u0;
        uint32_t capB1;
        uint32_t baseF;
        if (capF > 7u) {
            capF = 7u;
        }
        baseE = (E >> 2) * 0x110u;
        price += em_sym16_c00(ev, m70,
                              0x1A4780u + baseE + capF * 0x22u,
                              (int)sym1);
        price += em_sym16_c00(ev, m70,
                              0x160780u + baseE + sym1 * 0x4400u +
                                  capF * 0x22u,
                              (int)sym2);
        capB1 = lolz_bitlen32(B1);
        if (capB1 > 7u) {
            capB1 = 7u;
        }
        baseF = (F >> 2) * 0x110u;
        price += em_sym16_c00(ev, m70,
                              0x1ECB80u + baseF + capB1 * 0x22u,
                              (int)sym3);
        price += em_sym16_c00(ev, m70,
                              0x1A8B80u + baseF + sym3 * 0x4400u +
                                  capB1 * 0x22u,
                              (int)sym4);
        return price;
    }
    ev->failed = 1;
    return 0u;
}

static int em_state0(lolz_enc_state *st, lolz_enc_evvec *ev, int64_t cur,
                     int64_t stride, const uint8_t *outbytes)
{
    uint32_t C = em_r(st, cur - 16);
    uint32_t D = em_r(st, cur - 15);
    uint32_t D1 = (em_r(st, cur - 13) << 8) | (em_r(st, cur - 12) << 16);
    uint32_t D2 = (em_r(st, cur - 10) << 8) | (em_r(st, cur - 9) << 16);
    uint32_t candC[8];
    uint32_t A;
    uint32_t B;
    uint32_t E;
    uint32_t F;
    alpha_ds DS;

    pal8(C, D, candC);
    if (stride != 0) {
        uint32_t candR[8];
        uint32_t vals[8];
        uint32_t D3;
        int i;
        A = em_r(st, cur + stride);
        B = em_r(st, cur + stride + 1);
        D3 = (em_r(st, cur + stride + 6) << 8) |
             (em_r(st, cur + stride + 7) << 16);
        pal8(A, B, candR);
        vals[0] = candC[(D2 >> 21) & 7u];
        vals[1] = candC[(D1 >> 9) & 7u];
        vals[2] = candC[(D1 >> 21) & 7u];
        vals[3] = candC[(D2 >> 9) & 7u];
        vals[4] = candR[(D3 >> 12) & 7u];
        vals[5] = candR[(D3 >> 15) & 7u];
        vals[6] = candR[(D3 >> 18) & 7u];
        vals[7] = candR[(D3 >> 21) & 7u];
        E = vals[0];
        F = vals[0];
        for (i = 1; i < 8; i++) {
            if (vals[i] > E) {
                E = vals[i];
            }
            if (vals[i] < F) {
                F = vals[i];
            }
        }
    } else {
        A = C;
        B = D;
        E = C;
        F = D;
    }
    DS.A = A;
    DS.B = B;
    DS.C = C;
    DS.D = D;
    DS.E = E;
    DS.F = F;
    DS.c50 = stride;
    if (st->dmY >= 4) {
        uint32_t v = st->predictor_state[1] & 0xFFFFu;
        uint32_t sel = (v >> 13) & 3u;
        uint32_t weight = v & 0x1FFFu;
        uint32_t costs[4];
        uint32_t best = 0u;
        uint32_t bestc;
        uint32_t nsel;
        uint32_t wnew;
        int i;
        lolz_dec_state ds;
        em_mkds(&ds, st, NULL);
        costs[0] = 0u;
        costs[1] = 0u;
        costs[2] = 0u;
        costs[3] = 0u;
        costs[sel] = em_state0_rec(st, ev, (int)sel, &DS, outbytes);
        for (i = 0; i < 4; i++) {
            if ((uint32_t)i != sel) {
                costs[i] = state0_cost(&ds, i, &DS, (int64_t)outbytes[0],
                                       (int64_t)outbytes[1]);
            }
        }
        bestc = costs[0];
        for (i = 1; i < 4; i++) {
            if (costs[i] < bestc) {
                bestc = costs[i];
                best = (uint32_t)i;
            }
        }
        if (best == sel) {
            nsel = sel;
            wnew = weight >> 2;
        } else {
            uint32_t diff = ((costs[sel] - bestc) & 0xFFFFFFFFu) >> 1;
            uint32_t wv = (weight + diff) & 0xFFFFFFFFu;
            if (wv > 0x1FFFu) {
                wv = 0x1FFFu;
            }
            if (wv >= 0xFA0u) {
                nsel = best;
                wnew = wv >> 3;
            } else {
                nsel = sel;
                wnew = wv;
            }
        }
        st->predictor_state[1] = ((nsel << 13) + wnew) & 0xFFFFu;
        return 1;
    }
    em_state0_rec(st, ev, st->dmY, &DS, outbytes);
    return 1;
}

/* ------------------------------------------------------------------------- */
/* DXT5 alpha index bits (state 1)                                           */
/* ------------------------------------------------------------------------- */

static void em_state1_emit(lolz_enc_evvec *ev, uint16_t *m70,
                           uint32_t addr, uint32_t sym, uint32_t s[17],
                           uint32_t c[17], int idx)
{
    lolz_enc_ev_sym8(ev, m70, addr, TGT8_11A0, 6u, (int)sym);
    s[idx] = sym;
    c[idx] = sym + 1u;
}

static int em_state1(lolz_enc_state *st, lolz_enc_evvec *ev, int64_t cur,
                     int64_t stride, const uint8_t *outbytes)
{
    uint32_t a = em_r(st, cur - 2);
    uint32_t b = em_r(st, cur - 1);
    uint32_t c0 = em_r(st, cur - 18);
    uint32_t d0 = em_r(st, cur - 17);
    uint32_t D1 = (em_r(st, cur - 15) << 8) | (em_r(st, cur - 14) << 16);
    uint32_t D2 = (em_r(st, cur - 12) << 8) | (em_r(st, cur - 11) << 16);
    uint32_t curpal[8];
    uint32_t perm[8];
    uint32_t pc[8];
    uint32_t val0;
    uint32_t val1;
    uint32_t val2;
    uint32_t val3;
    uint32_t r0 = 0u;
    uint32_t r1 = 0u;
    uint32_t r2 = 0u;
    uint32_t r3 = 0u;
    uint32_t base;
    int diff = (int)a - (int)b;
    uint32_t bucket;
    int bl;
    int k;
    uint32_t s[17];
    uint32_t c[17];
    uint32_t q[17];
    uint32_t syms[17];
    uint64_t word;
    uint16_t *m70 = st->b70;

    word = 0u;
    for (k = 0; k < 6; k++) {
        word |= (uint64_t)outbytes[k] << (8 * k);
    }
    for (k = 1; k <= 16; k++) {
        syms[k] = (uint32_t)((word >> (3 * (k - 1))) & 7u);
    }
    pal8(a, b, curpal);
    perm_ab(a, b, perm);
    if (diff < 0) {
        diff = -diff;
    }
    if (diff == 0) {
        bucket = 0u;
    } else {
        bl = (int)lolz_bitlen32((uint32_t)diff);
        bucket = (uint32_t)((bl < 5) ? bl : (bl - 1));
    }
    base = 0x1F0F80u + bucket * 0x12990u;
    pal8(c0, d0, pc);
    val0 = pc[(D1 >> 9) & 7u];
    val1 = pc[(D1 >> 21) & 7u];
    val2 = pc[(D2 >> 9) & 7u];
    val3 = pc[(D2 >> 21) & 7u];
    if (stride != 0) {
        uint32_t rc[8];
        uint32_t D3;
        pal8(em_r(st, cur + stride - 2), em_r(st, cur + stride - 1), rc);
        D3 = (em_r(st, cur + stride + 4) << 8) |
             (em_r(st, cur + stride + 5) << 16);
        r0 = rc[(D3 >> 12) & 7u];
        r1 = rc[(D3 >> 15) & 7u];
        r2 = rc[(D3 >> 18) & 7u];
        r3 = rc[(D3 >> 21) & 7u];
    }
    memset(s, 0, sizeof(s));
    memset(c, 0, sizeof(c));
    memset(q, 0, sizeof(q));
#define EM_R(idx_, row_, target_) do {                                         \
        uint32_t jj_ = nearest8(curpal, (target_));                            \
        uint32_t ad_ = base + 0x12000u + (uint32_t)(row_) * 0x90u +           \
                       jj_ * 0x12u;                                           \
        em_state1_emit(ev, m70, ad_, syms[(idx_)], s, c, (idx_));             \
    } while (0)
#define EM_P(idx_, plane_, ix_) do {                                           \
        uint32_t ad_ = base + (uint32_t)(plane_) * 0x2400u +                  \
                       (uint32_t)(ix_) * 0x12u;                               \
        em_state1_emit(ev, m70, ad_, syms[(idx_)], s, c, (idx_));             \
    } while (0)

    EM_R(1, 0u, r0);
    EM_R(2, c[1], refl(r0, r1, curpal[s[1]]));
    EM_R(3, c[2], refl(r1, r2, curpal[s[2]]));
    EM_R(4, c[3], refl(r2, r3, curpal[s[3]]));
    EM_R(5, c[1] + 8u, refl(val0, val1, curpal[s[1]]));
    for (k = 1; k <= 5; k++) {
        q[k] = perm[s[k]];
    }
    EM_P(6, refl(q[1], q[2], q[5]), (s[1] << 6) | (s[2] << 3) | s[5]);
    q[6] = perm[s[6]];
    EM_P(7, refl(q[2], q[3], q[6]), (s[2] << 6) | (s[3] << 3) | s[6]);
    q[7] = perm[s[7]];
    EM_P(8, refl(q[3], q[4], q[7]), (s[3] << 6) | (s[4] << 3) | s[7]);
    q[8] = perm[s[8]];
    EM_R(9, c[5] + 8u, refl(val1, val2, curpal[s[5]]));
    q[9] = perm[s[9]];
    EM_P(10, refl(q[5], q[6], q[9]), (s[5] << 6) | (s[6] << 3) | s[9]);
    q[10] = perm[s[10]];
    EM_P(11, refl(q[6], q[7], q[10]), (s[6] << 6) | (s[7] << 3) | s[10]);
    q[11] = perm[s[11]];
    EM_P(12, refl(q[7], q[8], q[11]), (s[7] << 6) | (s[8] << 3) | s[11]);
    q[12] = perm[s[12]];
    EM_R(13, c[9] + 8u, refl(val2, val3, curpal[s[9]]));
    q[13] = perm[s[13]];
    EM_P(14, refl(q[9], q[10], q[13]), (s[9] << 6) | (s[10] << 3) | s[13]);
    q[14] = perm[s[14]];
    EM_P(15, refl(q[10], q[11], q[14]),
         (s[10] << 6) | (s[11] << 3) | s[14]);
    q[15] = perm[s[15]];
    EM_P(16, refl(q[11], q[12], q[15]),
         (s[11] << 6) | (s[12] << 3) | s[15]);
#undef EM_R
#undef EM_P
    return 1;
}

/* ------------------------------------------------------------------------- */
/* DXT color endpoints (state 2)                                             */
/* ------------------------------------------------------------------------- */

static uint32_t em_rec0_encode(lolz_enc_evvec *ev, const dxt_color_ctx *ctx,
                               uint32_t out0, uint32_t out1, uint16_t *m70)
{
    uint32_t A;
    uint32_t B;
    uint32_t C;
    uint32_t base1;
    uint32_t sel_max = ctx->sel_max;
    uint32_t sel_min = ctx->sel_min;
    uint32_t code0;
    uint32_t code1;
    uint32_t D;
    uint32_t E;
    uint32_t price = 0u;
    rec0_features(ctx, &A, &B, &C);
    base1 = A * 0x80u + B * 0x10u + C * 0x400u;
    code0 = zz_code(out0 & 0xFFu, sel_max & 0xFFu, 5) |
            (zz_code((out0 >> 8) & 0xFFu, (sel_max >> 8) & 0xFFu, 6) << 8) |
            (zz_code((out0 >> 16) & 0xFFu, (sel_max >> 16) & 0xFFu, 5) << 16);
    code1 = zz_code(out1 & 0xFFu, sel_min & 0xFFu, 5) |
            (zz_code((out1 >> 8) & 0xFFu, (sel_min >> 8) & 0xFFu, 6) << 8) |
            (zz_code((out1 >> 16) & 0xFFu, (sel_min >> 16) & 0xFFu, 5) << 16);
    D = lolz_bitlen32((code0 & 0xFFu) | ((code0 >> 8) & 0xFFu) |
                      ((code0 >> 16) & 0xFFu));
    E = lolz_bitlen32((code1 & 0xFFu) | ((code1 >> 8) & 0xFFu) |
                      ((code1 >> 16) & 0xFFu));
    price += em_sym7(ev, m70, base1, (int)D);
    if (D != 0u) {
        uint32_t base = 0x1C00u + (D - 1u) * 0x480u;
        uint32_t prev = 0u;
        uint32_t j;
        for (j = 0u; j < D; j++) {
            uint32_t bitpos = D - 1u - j;
            uint32_t idx = 4u * ((code0 >> bitpos) & 1u) +
                           2u * ((code0 >> (bitpos + 8u)) & 1u) +
                           ((code0 >> (bitpos + 16u)) & 1u);
            uint32_t off = base + j * 0x90u + prev * 0x12u;
            price += em_sym8_11a0(ev, m70, off, (int)idx);
            prev = idx;
        }
    }
    {
        uint32_t base2 = base1 + D * 0x2000u + 0x3700u;
        price += em_sym7(ev, m70, base2, (int)E);
    }
    if (E != 0u) {
        uint32_t base = 0x11700u + (E - 1u) * 0x480u;
        uint32_t prev = 0u;
        uint32_t j;
        for (j = 0u; j < E; j++) {
            uint32_t bitpos = E - 1u - j;
            uint32_t idx = 4u * ((code1 >> bitpos) & 1u) +
                           2u * ((code1 >> (bitpos + 8u)) & 1u) +
                           ((code1 >> (bitpos + 16u)) & 1u);
            uint32_t off = base + j * 0x90u + prev * 0x12u;
            price += em_sym8_11a0(ev, m70, off, (int)idx);
            prev = idx;
        }
    }
    return price;
}

static uint32_t em_rec1_encode(lolz_enc_evvec *ev, dxt_color_ctx *ctx,
                               uint32_t out0, uint32_t out1, uint16_t *m70)
{
    uint32_t A = lolz_bitlen32(((ctx->sel_max + ctx->sel_min) & 0xFFFFFFFFu) >>
                               17);
    uint32_t B = lolz_bitlen32(ctx->prev0 & 0xFFu);
    uint32_t blue = out0 & 0xFFu;
    uint32_t green = (out0 >> 8) & 0xFFu;
    uint32_t red = (out0 >> 16) & 0xFFu;
    uint32_t price = 0u;
    uint32_t gh = green >> 3;
    uint32_t gl = green & 7u;
    uint32_t off;
    uint32_t blue1;
    uint32_t green1;
    uint32_t red1;
    uint32_t gh1;
    uint32_t gl1;
    off = 0x13200u + A * 0x42u + B * 0x210u;
    price += em_sym32(ev, m70, off, (int)blue);
    off = 0x15480u + blue * 0x12u;
    price += em_sym8_11a0(ev, m70, off, (int)gh);
    off = 0x14280u + blue * 0x12u + gh * 0x240u;
    price += em_sym8_11a0(ev, m70, off, (int)gl);
    off = 0x156C0u + blue * 0x1080u + green * 0x42u;
    price += em_sym32(ev, m70, off, (int)red);
    blue1 = out1 & 0xFFu;
    green1 = (out1 >> 8) & 0xFFu;
    red1 = (out1 >> 16) & 0xFFu;
    off = 0x366C0u + (ctx->prev1 & 0xFFu) * 0x42u;
    price += em_sym32(ev, m70, off, (int)blue1);
    gh1 = green1 >> 3;
    gl1 = green1 & 7u;
    off = 0x38100u + blue1 * 0x12u;
    price += em_sym8_11a0(ev, m70, off, (int)gh1);
    off = 0x36F00u + blue1 * 0x12u + gh1 * 0x240u;
    price += em_sym8_11a0(ev, m70, off, (int)gl1);
    off = 0x38340u + blue1 * 0x1080u + green1 * 0x42u;
    price += em_sym32(ev, m70, off, (int)red1);
    ctx->out0 = out0;
    ctx->out1 = out1;
    return price;
}

static uint32_t em_rec2_encode(lolz_enc_evvec *ev, dxt_color_ctx *ctx,
                               uint32_t out0, uint32_t out1, uint16_t *m70)
{
    uint32_t red_feat0 = (ctx->prev0 >> 16) & 0xFFFFu;
    uint32_t sum_feat = ((ctx->sel_max + ctx->sel_min) & 0xFFFFFFFFu) >> 18;
    uint32_t red = (out0 >> 16) & 0xFFu;
    uint32_t green = (out0 >> 8) & 0xFFu;
    uint32_t blue = out0 & 0xFFu;
    uint32_t price = 0u;
    uint32_t gh = green >> 3;
    uint32_t gl = green & 7u;
    uint32_t off;
    uint32_t red1;
    uint32_t green1;
    uint32_t blue1;
    uint32_t red_feat1;
    uint32_t gh1;
    uint32_t gl1;
    off = 0x59340u + sum_feat * 0x42u + red_feat0 * 0x420u;
    price += em_sym32(ev, m70, off, (int)red);
    off = 0x62940u + red * 0x12u;
    price += em_sym8_11a0(ev, m70, off, (int)gh);
    off = 0x61740u + red * 0x12u + gh * 0x240u;
    price += em_sym8_11a0(ev, m70, off, (int)gl);
    off = 0x62B80u + red * 0x1080u + green * 0x42u;
    price += em_sym32(ev, m70, off, (int)blue);
    red1 = (out1 >> 16) & 0xFFu;
    green1 = (out1 >> 8) & 0xFFu;
    blue1 = out1 & 0xFFu;
    red_feat1 = (ctx->prev1 >> 16) & 0xFFFFu;
    off = 0x83B80u + red_feat1 * 0x42u;
    price += em_sym32(ev, m70, off, (int)red1);
    gh1 = green1 >> 3;
    gl1 = green1 & 7u;
    off = 0x855C0u + red1 * 0x12u;
    price += em_sym8_11a0(ev, m70, off, (int)gh1);
    off = 0x843C0u + red1 * 0x12u + gh1 * 0x240u;
    price += em_sym8_11a0(ev, m70, off, (int)gl1);
    off = 0x85800u + red1 * 0x1080u + green1 * 0x42u;
    price += em_sym32(ev, m70, off, (int)blue1);
    ctx->out0 = out0;
    ctx->out1 = out1;
    return price;
}

static int em_state2(lolz_enc_state *st, lolz_enc_evvec *ev, int64_t cur,
                     int64_t stride, const uint8_t *outbytes)
{
    uint16_t *m70 = st->b70;
    int64_t prev = cur - (int64_t)st->ctx_mask - 1;
    uint32_t pw0 = em_u16(st, prev);
    uint32_t pw1 = em_u16(st, prev + 2);
    uint32_t pidx = em_u32(st, prev + 4);
    uint32_t prev0 = expand565(pw0);
    uint32_t prev1 = expand565(pw1);
    dxt_color_ctx ctx;
    uint32_t w0 = (uint32_t)outbytes[0] | ((uint32_t)outbytes[1] << 8);
    uint32_t w1 = (uint32_t)outbytes[2] | ((uint32_t)outbytes[3] << 8);
    uint32_t out0 = expand565(w0);
    uint32_t out1 = expand565(w1);
    int dmx = st->dmX;

    ctx.prev0 = prev0;
    ctx.prev1 = prev1;
    ctx.row0 = prev0;
    ctx.row1 = prev1;
    ctx.sel_max = prev0;
    ctx.sel_min = prev1;
    ctx.out0 = out0;
    ctx.out1 = out1;
    if (stride != 0) {
        int64_t row = cur + stride;
        uint32_t rw0 = em_u16(st, row);
        uint32_t rw1 = em_u16(st, row + 2);
        uint32_t ridx = em_u32(st, row + 4);
        uint32_t row0 = expand565(rw0);
        uint32_t row1 = expand565(rw1);
        uint32_t prevcand[4];
        uint32_t rowcand[4];
        uint32_t vals[4];
        uint32_t rvals[4];
        uint32_t A;
        uint32_t B;
        uint32_t max_full;
        uint32_t min_full;
        uint32_t max_key;
        uint32_t min_key;
        int i;
        ctx.row0 = row0;
        ctx.row1 = row1;
        prevcand[0] = prev0;
        prevcand[1] = prev1;
        if (prev0 > prev1) {
            prevcand[2] = interp_pack(prev0 * 2u + prev1);
            prevcand[3] = interp_pack(prev0 + prev1 * 2u);
        } else {
            prevcand[2] = ((prev0 + prev1) >> 1) & 0x1F3F1Fu;
            prevcand[3] = 0u;
        }
        rowcand[0] = row0;
        rowcand[1] = row1;
        if (row0 > row1) {
            rowcand[2] = interp_pack(row0 * 2u + row1);
            rowcand[3] = interp_pack(row0 + row1 * 2u);
        } else {
            rowcand[2] = ((row0 + row1) >> 1) & 0x1F3F1Fu;
            rowcand[3] = 0u;
        }
        vals[0] = prevcand[(pidx >> 6) & 3u];
        vals[1] = prevcand[(pidx >> 14) & 3u];
        vals[2] = prevcand[(pidx >> 22) & 3u];
        vals[3] = prevcand[(pidx >> 30) & 3u];
        A = vals[0];
        B = vals[1];
        max_full = A;
        min_full = A;
        max_key = A & 0xFFFFu;
        min_key = A & 0xFFFFu;
        {
            uint32_t ka = A & 0xFFFFu;
            uint32_t kb = B & 0xFFFFu;
            if (kb > ka) {
                max_full = B;
                max_key = kb;
            }
            if (kb < ka) {
                min_full = B;
                min_key = kb;
            }
        }
        for (i = 2; i < 4; i++) {
            uint32_t k = vals[i] & 0xFFFFu;
            if (k > max_key) {
                max_full = vals[i];
                max_key = k;
            }
            if (k < min_key) {
                min_full = vals[i];
                min_key = k;
            }
        }
        rvals[0] = rowcand[(ridx >> 24) & 3u];
        rvals[1] = rowcand[(ridx >> 26) & 3u];
        rvals[2] = rowcand[(ridx >> 28) & 3u];
        rvals[3] = rowcand[(ridx >> 30) & 3u];
        for (i = 0; i < 4; i++) {
            uint32_t k = rvals[i] & 0xFFFFu;
            if (k > max_key) {
                max_full = rvals[i];
                max_key = k;
            }
            if (k < min_key) {
                min_full = rvals[i];
                min_key = k;
            }
        }
        ctx.sel_max = max_full;
        ctx.sel_min = min_full;
    }
    if (dmx < 0 || dmx > 3) {
        dmx = 0;
    }
    if (dmx < 3) {
        if (dmx == 0) {
            (void)em_rec0_encode(ev, &ctx, out0, out1, m70);
        } else if (dmx == 1) {
            (void)em_rec1_encode(ev, &ctx, out0, out1, m70);
        } else {
            (void)em_rec2_encode(ev, &ctx, out0, out1, m70);
        }
    } else {
        uint32_t v = st->predictor_state[0] & 0xFFFFu;
        uint32_t sel = (v >> 13) & 3u;
        uint32_t weight = v & 0x1FFFu;
        uint32_t costs[3];
        uint32_t min01;
        uint32_t best01;
        uint32_t minall;
        uint32_t best;
        uint32_t nsel;
        uint32_t wnew;
        int i;
        if (sel > 2u) {
            sel = 2u;
        }
        costs[0] = 0u;
        costs[1] = 0u;
        costs[2] = 0u;
        if (sel == 0u) {
            costs[0] = em_rec0_encode(ev, &ctx, out0, out1, m70);
        } else if (sel == 1u) {
            costs[1] = em_rec1_encode(ev, &ctx, out0, out1, m70);
        } else {
            costs[2] = em_rec2_encode(ev, &ctx, out0, out1, m70);
        }
        for (i = 0; i < 3; i++) {
            if ((uint32_t)i != sel) {
                if (i == 0) {
                    costs[0] = rec0_cost(&ctx, m70);
                } else if (i == 1) {
                    costs[1] = rec1_cost(&ctx, m70);
                } else {
                    costs[2] = rec2_cost(&ctx, m70);
                }
            }
        }
        if (costs[1] < costs[0]) {
            min01 = costs[1];
            best01 = 1u;
        } else {
            min01 = costs[0];
            best01 = 0u;
        }
        if (costs[2] < min01) {
            minall = costs[2];
            best = 2u;
        } else {
            minall = min01;
            best = best01;
        }
        if (best == sel) {
            wnew = weight >> 2;
            nsel = sel;
        } else {
            uint32_t diff = ((costs[sel] - minall) & 0xFFFFFFFFu) >> 1;
            uint32_t wv = (weight + diff) & 0xFFFFFFFFu;
            if (wv >= 0x1FFFu) {
                wv = 0x1FFFu;
            }
            if (wv >= 0xDACu) {
                nsel = best;
                wnew = wv >> 3;
            } else {
                nsel = sel;
                wnew = wv;
            }
        }
        st->predictor_state[0] = ((nsel << 13) + wnew) & 0xFFFFu;
    }
    return 1;
}

/* ------------------------------------------------------------------------- */
/* DXT3 explicit alpha (state 4)                                             */
/* ------------------------------------------------------------------------- */

static int em_state4(lolz_enc_state *st, lolz_enc_evvec *ev, int64_t cur,
                     int64_t stride, const uint8_t *outbytes)
{
    uint16_t *m70 = st->b70;
    uint32_t X = em_u32(st, cur - 16);
    uint32_t Y = em_u32(st, cur - 12);
    uint32_t Z = 0u;
    uint32_t z16 = 0u;
    uint32_t z20 = 0u;
    uint32_t z24 = 0u;
    uint32_t z28 = 0u;
    uint32_t x12;
    uint32_t x28;
    uint32_t y12;
    uint32_t y28;
    uint32_t n[16];
    int i;
    if (stride != 0) {
        Z = em_u32(st, cur + stride + 4);
        z16 = (Z >> 16) & 0xFu;
        z20 = (Z >> 20) & 0xFu;
        z24 = (Z >> 24) & 0xFu;
        z28 = (Z >> 28) & 0xFu;
    }
    x12 = (X >> 12) & 0xFu;
    x28 = X >> 28;
    y12 = (Y >> 12) & 0xFu;
    y28 = Y >> 28;
    memset(n, 0, sizeof(n));
    for (i = 0; i < 16; i++) {
        uint32_t A;
        uint32_t B;
        uint32_t C;
        uint32_t cell;
        uint32_t sym;
        if (i == 0) {
            A = x12; B = z16; C = x12;
        } else if (i == 1) {
            A = n[0]; B = z20; C = z16;
        } else if (i == 2) {
            A = n[1]; B = z24; C = z20;
        } else if (i == 3) {
            A = n[2]; B = z28; C = z24;
        } else if (i == 4) {
            A = x28; B = n[0]; C = x12;
        } else if (i == 5) {
            A = n[4]; B = n[1]; C = n[0];
        } else if (i == 6) {
            A = n[5]; B = n[2]; C = n[1];
        } else if (i == 7) {
            A = n[6]; B = n[3]; C = n[2];
        } else if (i == 8) {
            A = y12; B = n[4]; C = x28;
        } else if (i == 9) {
            A = n[8]; B = n[5]; C = n[4];
        } else if (i == 10) {
            A = n[9]; B = n[6]; C = n[5];
        } else if (i == 11) {
            A = n[10]; B = n[7]; C = n[6];
        } else if (i == 12) {
            A = y28; B = n[8]; C = y12;
        } else if (i == 13) {
            A = n[12]; B = n[9]; C = n[8];
        } else if (i == 14) {
            A = n[13]; B = n[10]; C = n[9];
        } else {
            A = n[14]; B = n[11]; C = n[10];
        }
        cell = 0x285C00u + A * 0x2200u + B * 0x220u + C * 0x22u;
        sym = (uint32_t)((outbytes[i >> 1] >> (4 * (i & 1))) & 0xFu);
        (void)em_sym16_f00(ev, m70, cell, (int)sym);
        n[i] = sym;
    }
    return 1;
}

/* ------------------------------------------------------------------------- */
/* Raw graphic models (states 5..8)                                          */
/* ------------------------------------------------------------------------- */

static uint32_t em_raw8_rec0(lolz_enc_state *st, lolz_enc_evvec *ev,
                             int64_t stride, int64_t cur, uint8_t outbyte)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0u;
    uint8_t b[8];
    int32_t fc[8];
    int32_t fr[8];
    int64_t total;
    int64_t pred;
    uint32_t cell;
    int32_t res;
    uint32_t price;
    int i;
    if (stride == 0) {
        b[0] = em_r(st, cur - 3);
        b[1] = em_r(st, cur - 2);
        b[2] = em_r(st, cur - 1);
        b[3] = b[4] = b[5] = b[6] = b[7] = 0;
    } else {
        for (i = 0; i < 8; i++) {
            b[i] = em_r(st, cur - 3 + i);
        }
    }
    memset(fc, 0, sizeof(fc));
    memset(fr, 0, sizeof(fr));
    fc[0] = (int32_t)lolz_s16((uint16_t)((int)b[1] - (int)b[0]));
    fc[1] = (int32_t)lolz_s16((uint16_t)((int)b[2] - (int)b[1]));
    if (stride != 0) {
        uint8_t R[8];
        uint32_t r2_0 = em_r(st, cur + 2 * stride);
        uint32_t r2_1 = em_r(st, cur + 2 * stride + 1);
        uint32_t p_m1 = em_r(st, cur - 1);
        for (i = 0; i < 8; i++) {
            R[i] = em_r(st, cur + stride - 2 + i);
        }
        fr[0] = (int32_t)lolz_s16((uint16_t)((int)R[0] - (int)R[1]));
        fr[1] = (int32_t)lolz_s16((uint16_t)((int)R[1] - (int)R[2]));
        fr[2] = (int32_t)lolz_s16((uint16_t)((int)R[2] - (int)R[3]));
        fr[3] = (int32_t)lolz_s16((uint16_t)((int)R[3] - (int)R[4]));
        fr[4] = 0;
        fr[5] = (int32_t)lolz_s16((uint16_t)((int)R[1] - (int)p_m1));
        fr[6] = (int32_t)lolz_s16((uint16_t)((int)R[2] - (int)r2_0));
        fr[7] = (int32_t)lolz_s16((uint16_t)((int)R[3] - (int)r2_1));
    }
    total = dot_w(fc, 8, m78, model_off + 8u) +
            dot_w(fr, 8, m78, model_off + 0x18u);
    {
        int64_t s = s32wrap((int64_t)((uint32_t)total + 0x800u));
        pred = s >> 12;
    }
    cell = model_off + 0x38u + gauge_i(pred) * 0x2200u +
           gauge_i(fc[1]) * 0x220u + gauge_i(fr[5]) * 0x22u;
    res = (int32_t)lolz_s8((uint32_t)((int)outbyte - (int)b[2] - (int)pred));
    price = em_raw_res(ev, m78, cell, res);
    if (res != 0) {
        em_upd_w(m78, model_off + 8u, fc, 2, res);
        if (stride != 0) {
            em_upd_w(m78, model_off + 0x18u, fr, 8, res);
        }
    }
    return price;
}

static uint32_t em_raw8_rec1(lolz_enc_state *st, lolz_enc_evvec *ev,
                             int64_t stride, int64_t cur, uint8_t outbyte)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0u;
    uint8_t b0 = em_r(st, cur - 2);
    uint8_t b1 = em_r(st, cur - 1);
    uint8_t x0;
    uint8_t x1;
    uint8_t f0;
    uint8_t z0;
    uint32_t prev_bl;
    uint32_t bsr;
    uint32_t top;
    uint32_t cell;
    uint32_t a;
    uint8_t r;
    int sym;
    uint32_t price;
    if (stride != 0) {
        x0 = em_r(st, cur + stride - 1);
        x1 = em_r(st, cur + stride);
    } else {
        x0 = b0;
        x1 = b1;
    }
    {
        int32_t tmp = 2 * (int32_t)b1 - (int32_t)b0 - (int32_t)x0;
        f0 = (uint8_t)(((((uint32_t)tmp & 0xFFFFu) >> 1)) & 0xFFu);
    }
    z0 = lolz_zigzag_s8((uint32_t)f0);
    prev_bl = lolz_bitlen32(b1);
    if (z0 == 0) {
        bsr = 0u;
        top = 0u;
    } else {
        bsr = lolz_bitlen32(z0) - 1u;
        top = ((uint32_t)z0 >> bsr) & 1u;
    }
    cell = model_off + 0x22038u + prev_bl * 0x200u + bsr * 0x40u +
           top * 0x20u;
    a = ((uint32_t)b1 + (uint32_t)x1 + 1u) >> 1;
    r = lolz_zigzag_s8((uint32_t)((int)outbyte - (int)a) & 0xFFu);
    sym = (int)lolz_bitlen32((uint32_t)r);
    price = em_sym9(ev, m78, cell, sym);
    if (sym > 0) {
        uint32_t tree_base = model_off + 0x23238u + bsr * 0x100u;
        uint32_t p_off = tree_base + (uint32_t)(sym - 1) * 0x10u + top * 4u;
        int bit0 = (int)(((uint32_t)r >> (uint32_t)(sym - 1)) & 1u);
        price += em_bin16_raw(ev, m78, p_off, bit0);
        if (sym >= 2) {
            uint32_t node = model_off + 0x23238u + bsr * 0x100u +
                            (uint32_t)(sym - 2) * 0x10u +
                            (uint32_t)bit0 * 0x80u;
            int prev_bit = bit0;
            int lvl;
            for (lvl = sym - 2; lvl >= 0; lvl--) {
                int bit = (int)(((uint32_t)r >> (uint32_t)lvl) & 1u);
                uint32_t off = node + (uint32_t)prev_bit * 4u;
                price += em_bin16_raw(ev, m78, off, bit);
                if (lvl & 3) {
                    node -= 0x10u;
                }
                prev_bit = bit;
            }
        }
    }
    return price;
}

static void em_raw16_rec0_pre(lolz_enc_state *st, int64_t stride, int64_t cur,
                              int32_t fc[8], int32_t frA[8], int32_t frB[8])
{
    int i;
    for (i = 0; i < 8; i++) {
        fc[i] = (int32_t)em_r(st, cur - 4 + i) -
                (int32_t)em_r(st, cur - 6 + i);
    }
    memset(frA, 0, 8 * sizeof(int32_t));
    memset(frB, 0, 8 * sizeof(int32_t));
    if (stride != 0) {
        int32_t row0[8];
        int32_t q[8];
        for (i = 0; i < 8; i++) {
            row0[i] = (int32_t)em_r(st, cur + stride - 4 + i);
            frB[i] = row0[i] - (int32_t)em_r(st, cur + stride - 2 + i);
        }
        for (i = 0; i < 4; i++) {
            q[i] = (int32_t)em_r(st, cur - 4 + i);
            q[i + 4] = (int32_t)em_r(st, cur + 2 * stride + i);
        }
        for (i = 0; i < 8; i++) {
            frA[i] = row0[i] - q[i];
        }
    }
}

static uint32_t em_raw16_rec0(lolz_enc_state *st, lolz_enc_evvec *ev,
                              int64_t stride, int64_t cur,
                              const uint8_t *outbytes)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0x23A38u;
    int32_t fc[8];
    int32_t frA[8];
    int32_t frB[8];
    int32_t v2[8];
    int64_t total;
    int64_t pred1;
    int64_t pred2;
    uint32_t cell1;
    uint32_t cell2;
    uint32_t prev0;
    uint32_t prev1;
    uint8_t delta1b;
    uint8_t delta2b;
    int32_t d1s;
    int32_t res;
    int32_t res2;
    uint32_t price = 0u;
    int i;
    em_raw16_rec0_pre(st, stride, cur, fc, frA, frB);
    total = dot_w(fc, 4, m78, model_off + 8u);
    if (stride != 0) {
        total += dot_w(frA, 8, m78, model_off + 0x18u);
        total += dot_w(frB, 8, m78, model_off + 0x28u);
    }
    pred1 = s32wrap(total + 0x800) >> 12;
    cell1 = model_off + 0x38u + gauge_i(pred1) * 0x2200u +
            gauge_i(fc[2]) * 0x220u + gauge_i(frA[2]) * 0x22u;
    prev0 = em_r(st, cur - 2);
    prev1 = em_r(st, cur - 1);
    delta1b = (uint8_t)((outbytes[0] - prev0) & 0xFFu);
    res = (int32_t)lolz_s8((uint32_t)((int)delta1b - (int)pred1));
    price += em_raw_res(ev, m78, cell1, res);
    if (res != 0) {
        em_upd_w(m78, model_off + 8u, fc, 4, res);
        if (stride != 0) {
            em_upd_w(m78, model_off + 0x18u, frA, 8, res);
            em_upd_w(m78, model_off + 0x28u, frB, 8, res);
        }
    }
    d1s = (int32_t)lolz_s8((uint32_t)delta1b);
    for (i = 0; i < 8; i++) {
        v2[i] = 0;
    }
    for (i = 0; i < 4; i++) {
        v2[i] = fc[i];
    }
    v2[4] = d1s;
    {
        uint32_t base2 = model_off + 0x22030u;
        total = dot_w(v2, 5, m78, base2 + 8u);
        if (stride != 0) {
            total += dot_w(frA, 8, m78, base2 + 0x18u);
            total += dot_w(frB, 8, m78, base2 + 0x28u);
        }
        pred2 = s32wrap(total + 0x800) >> 12;
        cell2 = base2 + 0x38u + gauge_i(pred2) * 0x2200u +
                gauge_i(fc[3]) * 0x220u + gauge_i(frA[3]) * 0x22u;
        delta2b = (uint8_t)((outbytes[1] - prev1) & 0xFFu);
        res2 = (int32_t)lolz_s8((uint32_t)((int)delta2b - (int)pred2));
        price += em_raw_res(ev, m78, cell2, res2);
        if (res2 != 0) {
            em_upd_w(m78, base2 + 8u, v2, 5, res2);
            if (stride != 0) {
                em_upd_w(m78, base2 + 0x18u, frA, 8, res2);
                em_upd_w(m78, base2 + 0x28u, frB, 8, res2);
            }
        }
    }
    return price;
}

static uint32_t em_raw16_rec1_tree(lolz_enc_evvec *ev, uint16_t *m78,
                                   uint32_t model_off, uint32_t bsr,
                                   uint32_t E, int sym, uint32_t r0,
                                   uint32_t r1)
{
    uint32_t tb;
    uint32_t base1;
    uint32_t node;
    int P2;
    int ebp;
    uint32_t r14 = 0u;
    int P2prev;
    uint32_t price = 0u;
    int j;
    int g;
    if (sym == 0) {
        return 0u;
    }
    tb = model_off + 0x46468u + bsr * 0x1000u;
    base1 = tb + E * 8u + (uint32_t)(sym - 1) * 0x80u;
    node = 1u;
    {
        uint32_t pos0 = (uint32_t)(sym - 1);
        for (j = 0; j < 2; j++) {
            uint32_t bit = (((j == 0 ? r1 : r0) >> pos0) & 1u);
            price += em_bin16_raw(ev, m78, base1 + node * 2u, (int)bit);
            node = node * 2u + bit;
        }
    }
    P2 = (int)(node & 3u);
    ebp = sym - 2;
    if (ebp >= 0) {
        r14 = tb + (uint32_t)ebp * 0x80u + (uint32_t)P2 * 0x400u;
        P2prev = P2;
        for (g = ebp; g >= 0; g--) {
            uint32_t r13 = r14 + (uint32_t)P2prev * 8u;
            uint32_t n2 = 1u;
            uint32_t posg = (uint32_t)g;
            int P2new;
            for (j = 0; j < 2; j++) {
                uint32_t bit = (((j == 0 ? r1 : r0) >> posg) & 1u);
                price += em_bin16_raw(ev, m78, r13 + n2 * 2u, (int)bit);
                n2 = n2 * 2u + bit;
            }
            P2new = (int)(n2 & 3u);
            if (g & 3) {
                r14 -= 0x80u;
            }
            P2prev = P2new;
        }
    }
    return price;
}

static uint32_t em_raw16_rec1(lolz_enc_state *st, lolz_enc_evvec *ev,
                              int64_t stride, int64_t cur,
                              const uint8_t *outbytes)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0x23A38u;
    uint32_t prev_bl;
    uint32_t bsr;
    uint32_t E;
    uint8_t arr[8];
    uint32_t cell;
    uint32_t prev0;
    uint32_t prev1;
    uint32_t above0;
    uint32_t above1;
    uint8_t r0;
    uint8_t r1;
    int sym;
    uint32_t price;
    lolz_dec_state ds;
    em_mkds(&ds, st, NULL);
    raw16_rec1_ctx(&ds, stride, cur, &prev_bl, &bsr, &E, arr);
    prev0 = arr[2];
    prev1 = arr[3];
    if (stride != 0) {
        above0 = em_r(st, cur + stride);
        above1 = em_r(st, cur + stride + 1);
    } else {
        above0 = prev0;
        above1 = prev1;
    }
    r0 = lolz_zigzag_s8((uint32_t)((int)outbytes[0] -
                                   (int)((prev0 + above0 + 1u) >> 1)) &
                        0xFFu);
    r1 = lolz_zigzag_s8((uint32_t)((int)outbytes[1] -
                                   (int)((prev1 + above1 + 1u) >> 1)) &
                        0xFFu);
    {
        uint32_t b0 = lolz_bitlen32((uint32_t)r0);
        uint32_t b1 = lolz_bitlen32((uint32_t)r1);
        sym = (int)(b0 > b1 ? b0 : b1);
    }
    cell = model_off + 0x44068u + prev_bl * 0x400u + bsr * 0x80u + E * 0x20u;
    price = em_sym9(ev, m78, cell, sym);
    price += em_raw16_rec1_tree(ev, m78, model_off, bsr, E, sym, r0, r1);
    return price;
}

static void em_raw24_rec0_pre(lolz_enc_state *st, int64_t stride, int64_t cur,
                              int32_t fc[8], int32_t frA[8], int32_t frB[8])
{
    int i;
    for (i = 0; i < 8; i++) {
        fc[i] = (int32_t)em_r(st, cur - 3 + i) -
                (int32_t)em_r(st, cur - 6 + i);
    }
    for (i = 3; i < 8; i++) {
        fc[i] = 0;
    }
    memset(frA, 0, 8 * sizeof(int32_t));
    memset(frB, 0, 8 * sizeof(int32_t));
    if (stride != 0) {
        int32_t rowb[8];
        int32_t qb[6];
        for (i = 0; i < 8; i++) {
            rowb[i] = (int32_t)em_r(st, cur + stride - 3 + i);
            frB[i] = rowb[i] - (int32_t)em_r(st, cur + stride + i);
        }
        frB[6] = 0;
        frB[7] = 0;
        for (i = 0; i < 3; i++) {
            qb[i] = (int32_t)em_r(st, cur - 3 + i);
            qb[i + 3] = (int32_t)em_r(st, cur + 2 * stride + i);
        }
        for (i = 0; i < 6; i++) {
            frA[i] = rowb[i] - qb[i];
        }
        frA[6] = 0;
        frA[7] = 0;
    }
}

static uint32_t em_raw24_rec0(lolz_enc_state *st, lolz_enc_evvec *ev,
                              int64_t stride, int64_t cur,
                              const uint8_t *outbytes)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0x71EA0u;
    int32_t fc[8];
    int32_t frA[8];
    int32_t frB[8];
    uint32_t bases[3];
    uint32_t prev[3];
    int32_t d1s = 0;
    int32_t d2s = 0;
    uint32_t price = 0u;
    int stg;
    int i;
    em_raw24_rec0_pre(st, stride, cur, fc, frA, frB);
    bases[0] = model_off;
    bases[1] = model_off + 0x22030u;
    bases[2] = model_off + 0x44060u;
    for (i = 0; i < 3; i++) {
        prev[i] = em_r(st, cur - 3 + i);
    }
    for (stg = 0; stg < 3; stg++) {
        int32_t vec[8];
        int64_t total;
        int64_t pv;
        uint32_t cell;
        uint8_t delta;
        int32_t res;
        for (i = 0; i < 8; i++) {
            vec[i] = fc[i];
        }
        if (stg >= 1) {
            vec[4] = d1s;
        }
        if (stg >= 2) {
            vec[5] = d2s;
        }
        total = dot_w(vec, 8, m78, bases[stg] + 8u);
        if (stride != 0) {
            total += dot_w(frA, 8, m78, bases[stg] + 0x18u);
            total += dot_w(frB, 8, m78, bases[stg] + 0x28u);
        }
        pv = s32wrap(total + 0x800) >> 12;
        cell = bases[stg] + 0x38u + gauge_i(pv) * 0x2200u +
               gauge_i(fc[stg]) * 0x220u + gauge_i(frA[stg]) * 0x22u;
        delta = (uint8_t)((outbytes[stg] - prev[stg]) & 0xFFu);
        res = (int32_t)lolz_s8((uint32_t)((int)delta - (int)pv));
        price += em_raw_res(ev, m78, cell, res);
        if (res != 0) {
            em_upd_w(m78, bases[stg] + 8u, vec, 8, res);
            if (stride != 0) {
                em_upd_w(m78, bases[stg] + 0x18u, frA, 8, res);
                em_upd_w(m78, bases[stg] + 0x28u, frB, 8, res);
            }
        }
        {
            int32_t dsv = (int32_t)lolz_s8((uint32_t)delta);
            if (stg == 0) {
                d1s = dsv;
            } else if (stg == 1) {
                d2s = dsv;
            }
        }
    }
    return price;
}

static uint32_t em_raw24_rec1(lolz_enc_state *st, lolz_enc_evvec *ev,
                              int64_t stride, int64_t cur,
                              const uint8_t *outbytes)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0x71EA0u;
    uint32_t prev_bl;
    uint32_t bsr;
    uint32_t E;
    uint8_t arr[11];
    uint32_t cell;
    uint32_t above[3];
    uint8_t rs[3];
    int sym;
    uint32_t price;
    int i;
    lolz_dec_state ds;
    em_mkds(&ds, st, NULL);
    raw24_rec1_ctx(&ds, stride, cur, &prev_bl, &bsr, &E, arr);
    if (stride != 0) {
        for (i = 0; i < 3; i++) {
            above[i] = em_r(st, cur + stride + i);
        }
    } else {
        for (i = 0; i < 3; i++) {
            above[i] = arr[3 + i];
        }
    }
    for (i = 0; i < 3; i++) {
        uint32_t a = (arr[3 + i] + above[i] + 1u) >> 1;
        rs[i] = lolz_zigzag_s8((uint32_t)((int)outbytes[i] - (int)a) &
                               0xFFu);
    }
    {
        uint32_t b0 = lolz_bitlen32((uint32_t)rs[0]);
        uint32_t b1 = lolz_bitlen32((uint32_t)rs[1]);
        uint32_t b2 = lolz_bitlen32((uint32_t)rs[2]);
        uint32_t mx = b0 > b1 ? b0 : b1;
        sym = (int)(mx > b2 ? mx : b2);
    }
    cell = model_off + 0x66098u + prev_bl * 0x800u + bsr * 0x100u + E * 0x20u;
    price = em_sym9(ev, m78, cell, sym);
    if (sym > 0) {
        uint32_t tb = model_off + 0x6A898u + bsr * 0x2400u;
        uint32_t pos = (uint32_t)(sym - 1);
        uint32_t sg0;
        uint32_t ORp;
        uint32_t r14 = 0u;
        uint32_t slot;
        int g;
        sg0 = (((uint32_t)rs[0] >> pos) & 1u) |
              ((((uint32_t)rs[1] >> pos) & 1u) << 1) |
              ((((uint32_t)rs[2] >> pos) & 1u) << 2);
        slot = tb + E * 0x12u + (uint32_t)(sym - 1) * 0x90u;
        price += em_sym8_1e40(ev, m78, slot, (int)sg0);
        ORp = sg0;
        r14 = tb + sg0 * 0x480u + (uint32_t)(sym - 2) * 0x90u;
        for (g = sym - 2; g >= 0; g--) {
            uint32_t pg = (uint32_t)g;
            uint32_t sg = (((uint32_t)rs[0] >> pg) & 1u) |
                          ((((uint32_t)rs[1] >> pg) & 1u) << 1) |
                          ((((uint32_t)rs[2] >> pg) & 1u) << 2);
            slot = r14 + ORp * 0x12u;
            price += em_sym8_1e40(ev, m78, slot, (int)sg);
            ORp |= sg;
            r14 -= 0x90u;
        }
    }
    return price;
}

static void em_raw32_rec0_pre(lolz_enc_state *st, int64_t stride, int64_t cur,
                              int32_t fc[8], int32_t frA[8], int32_t frB[8])
{
    int i;
    for (i = 0; i < 8; i++) {
        fc[i] = (int32_t)em_r(st, cur - 4 + i) -
                (int32_t)em_r(st, cur - 8 + i);
    }
    memset(frA, 0, 8 * sizeof(int32_t));
    memset(frB, 0, 8 * sizeof(int32_t));
    if (stride != 0) {
        int32_t rowb[8];
        int32_t qb[8];
        for (i = 0; i < 8; i++) {
            rowb[i] = (int32_t)em_r(st, cur + stride - 4 + i);
            frB[i] = rowb[i] - (int32_t)em_r(st, cur + stride + i);
        }
        for (i = 0; i < 4; i++) {
            qb[i] = (int32_t)em_r(st, cur - 4 + i);
            qb[i + 4] = (int32_t)em_r(st, cur + 2 * stride + i);
        }
        for (i = 0; i < 8; i++) {
            frA[i] = rowb[i] - qb[i];
        }
    }
}

static uint32_t em_raw32_rec0(lolz_enc_state *st, lolz_enc_evvec *ev,
                              int64_t stride, int64_t cur,
                              const uint8_t *outbytes)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0xEE738u;
    int32_t fc[8];
    int32_t frA[8];
    int32_t frB[8];
    uint32_t bases[4];
    uint32_t prev[4];
    int32_t ds[4];
    uint32_t price = 0u;
    int stg;
    int i;
    em_raw32_rec0_pre(st, stride, cur, fc, frA, frB);
    bases[0] = model_off;
    bases[1] = model_off + 0x22030u;
    bases[2] = model_off + 0x44060u;
    bases[3] = model_off + 0x66090u;
    for (i = 0; i < 4; i++) {
        prev[i] = em_r(st, cur - 4 + i);
    }
    for (i = 0; i < 4; i++) {
        ds[i] = 0;
    }
    for (stg = 0; stg < 4; stg++) {
        int32_t vec[8];
        int64_t total;
        int64_t pv;
        uint32_t cell;
        uint8_t delta;
        int32_t res;
        for (i = 0; i < 8; i++) {
            vec[i] = 0;
        }
        for (i = 0; i < 4; i++) {
            vec[i] = fc[i];
        }
        if (stg >= 1) {
            vec[4] = ds[0];
        }
        if (stg >= 2) {
            vec[5] = ds[1];
        }
        if (stg >= 3) {
            vec[6] = ds[2];
        }
        total = dot_w(vec, 8, m78, bases[stg] + 8u);
        if (stride != 0) {
            total += dot_w(frA, 8, m78, bases[stg] + 0x18u);
            total += dot_w(frB, 8, m78, bases[stg] + 0x28u);
        }
        pv = s32wrap(total + 0x800) >> 12;
        cell = bases[stg] + 0x38u + gauge_i(pv) * 0x2200u +
               gauge_i(fc[stg]) * 0x220u + gauge_i(frA[stg]) * 0x22u;
        delta = (uint8_t)((outbytes[stg] - prev[stg]) & 0xFFu);
        res = (int32_t)lolz_s8((uint32_t)((int)delta - (int)pv));
        price += em_raw_res(ev, m78, cell, res);
        if (res != 0) {
            em_upd_w(m78, bases[stg] + 8u, vec, 8, res);
            if (stride != 0) {
                em_upd_w(m78, bases[stg] + 0x18u, frA, 8, res);
                em_upd_w(m78, bases[stg] + 0x28u, frB, 8, res);
            }
        }
        ds[stg] = (int32_t)lolz_s8((uint32_t)delta);
    }
    return price;
}

static uint32_t em_raw32_rec1(lolz_enc_state *st, lolz_enc_evvec *ev,
                              int64_t stride, int64_t cur,
                              const uint8_t *outbytes)
{
    uint16_t *m78 = st->b78;
    uint32_t model_off = 0xEE738u;
    uint32_t prev_bl;
    uint32_t bsr;
    uint32_t E;
    uint8_t arr[12];
    uint32_t cell;
    uint32_t above[4];
    uint8_t rs[4];
    int sym;
    uint32_t price;
    int i;
    lolz_dec_state ds;
    em_mkds(&ds, st, NULL);
    raw32_rec1_ctx(&ds, stride, cur, &prev_bl, &bsr, &E, arr);
    if (stride != 0) {
        for (i = 0; i < 4; i++) {
            above[i] = em_r(st, cur + stride + i);
        }
    } else {
        for (i = 0; i < 4; i++) {
            above[i] = arr[4 + i];
        }
    }
    for (i = 0; i < 4; i++) {
        uint32_t a = (arr[4 + i] + above[i] + 1u) >> 1;
        rs[i] = lolz_zigzag_s8((uint32_t)((int)outbytes[i] - (int)a) &
                               0xFFu);
    }
    sym = 0;
    for (i = 0; i < 4; i++) {
        uint32_t bi = lolz_bitlen32((uint32_t)rs[i]);
        if ((int)bi > sym) {
            sym = (int)bi;
        }
    }
    cell = model_off + 0x880C8u + prev_bl * 0x1000u + bsr * 0x200u +
           E * 0x20u;
    price = em_sym9(ev, m78, cell, sym);
    if (sym > 0) {
        uint32_t tb = model_off + 0x910C8u + bsr * 0x11000u;
        uint32_t pos = (uint32_t)(sym - 1);
        uint32_t sg0;
        uint32_t ORp;
        uint32_t r14 = 0u;
        uint32_t slot;
        int g;
        sg0 = (((uint32_t)rs[0] >> pos) & 1u) |
              ((((uint32_t)rs[1] >> pos) & 1u) << 1) |
              ((((uint32_t)rs[2] >> pos) & 1u) << 2) |
              ((((uint32_t)rs[3] >> pos) & 1u) << 3);
        slot = tb + E * 0x22u + (uint32_t)(sym - 1) * 0x220u;
        price += em_sym16_c00(ev, m78, slot, (int)sg0);
        ORp = sg0;
        r14 = tb + sg0 * 0x1100u + (uint32_t)(sym - 2) * 0x220u;
        for (g = sym - 2; g >= 0; g--) {
            uint32_t pg = (uint32_t)g;
            uint32_t sg = (((uint32_t)rs[0] >> pg) & 1u) |
                          ((((uint32_t)rs[1] >> pg) & 1u) << 1) |
                          ((((uint32_t)rs[2] >> pg) & 1u) << 2) |
                          ((((uint32_t)rs[3] >> pg) & 1u) << 3);
            slot = r14 + ORp * 0x22u;
            price += em_sym16_c00(ev, m78, slot, (int)sg);
            ORp |= sg;
            r14 -= 0x220u;
        }
    }
    return price;
}

static uint32_t em_raw_dispatch(lolz_enc_state *st, lolz_enc_evvec *ev,
                                int sid, int rec, int64_t stride, int64_t cur,
                                const uint8_t *outbytes)
{
    if (sid == 5) {
        return (rec == 0) ? em_raw8_rec0(st, ev, stride, cur, outbytes[0])
                          : em_raw8_rec1(st, ev, stride, cur, outbytes[0]);
    }
    if (sid == 6) {
        return (rec == 0) ? em_raw16_rec0(st, ev, stride, cur, outbytes)
                          : em_raw16_rec1(st, ev, stride, cur, outbytes);
    }
    if (sid == 7) {
        return (rec == 0) ? em_raw24_rec0(st, ev, stride, cur, outbytes)
                          : em_raw24_rec1(st, ev, stride, cur, outbytes);
    }
    if (sid == 8) {
        return (rec == 0) ? em_raw32_rec0(st, ev, stride, cur, outbytes)
                          : em_raw32_rec1(st, ev, stride, cur, outbytes);
    }
    ev->failed = 1;
    return 0u;
}

static int em_raw_special(lolz_enc_state *st, lolz_enc_evvec *ev,
                          lolz_ctx *c, int sid, int64_t cur,
                          uint32_t pos_block, int64_t stride,
                          const uint8_t *outbytes, uint32_t width)
{
    int X = st->gm >> 1;
    int Y = st->gm & 1;
    int cap = (sid == 5) ? 0x100 : (sid == 6) ? 0x200 :
              (sid == 7) ? 0x300 : 0x400;
    int64_t blkbase = cur - (cur & (int64_t)0xFFFFFF);
    int64_t abs_w = blkbase + (int64_t)pos_block;
    if (Y) {
        int64_t last_pos = (int64_t)st->raw_last[sid - 5];
        int64_t delta = abs_w - last_pos;
        if (delta < 0) {
            delta += (int64_t)st->dict_bytes;
        }
        st->raw_last[sid - 5] = (uint64_t)abs_w;
        if (delta >= (int64_t)(2 * (int)width)) {
            int64_t n;
            int64_t p_abs;
            if (width == 2u) {
                delta &= ~(int64_t)1;
            } else if (width == 4u) {
                delta &= ~(int64_t)3;
            }
            n = (delta < (int64_t)cap) ? delta : (int64_t)cap;
            p_abs = abs_w - n + (int64_t)width;
            while (p_abs < abs_w) {
                int64_t p_ring;
                lolz_dec_state ds;
                em_mkds(&ds, st, c);
                p_ring = (abs_w == cur) ?
                             (blkbase +
                              (int64_t)((uint64_t)p_abs & 0xFFFFFFULL)) :
                             p_abs;
                if (X < 2) {
                    (void)raw_cost_rec(&ds, sid, X, stride, p_ring);
                } else {
                    uint32_t sel = (st->predictor_state[2] >> 13) & 7u;
                    if (sel > 1u) {
                        sel = 1u;
                    }
                    (void)raw_cost_rec(&ds, sid, (int)sel, stride, p_ring);
                    (void)raw_cost_rec(&ds, sid, 1 - (int)sel, stride, p_ring);
                }
                p_abs += (int64_t)width;
            }
        }
    }
    if (X < 2) {
        (void)em_raw_dispatch(st, ev, sid, X, stride, cur, outbytes);
        return 1;
    }
    {
        uint32_t cell = st->predictor_state[2];
        uint32_t sel = (cell >> 13) & 7u;
        uint32_t weight = cell & 0x1FFFu;
        uint32_t price_sel;
        uint32_t price_other;
        uint32_t slot0;
        uint32_t slot1;
        int cheaper;
        uint32_t new_sel;
        uint32_t new_weight;
        uint32_t new_cell;
        lolz_dec_state ds;
        int i;
        if (sel > 1u) {
            ev->failed = 1;
            return 0;
        }
        price_sel = em_raw_dispatch(st, ev, sid, (int)sel, stride, cur,
                                    outbytes);
        for (i = 0; i < (int)width; i++) {
            lolz_ring_write_u(&st->ring, cur + (uint64_t)i, outbytes[i]);
        }
        em_mkds(&ds, st, c);
        price_other = raw_cost_rec(&ds, sid, 1 - (int)sel, stride, cur);
        if (sel == 0u) {
            slot0 = price_sel;
            slot1 = price_other;
        } else {
            slot0 = price_other;
            slot1 = price_sel;
        }
        cheaper = (slot1 < slot0) ? 1 : 0;
        if (cheaper == (int)sel) {
            new_weight = weight >> 2;
            new_sel = sel;
        } else {
            uint32_t minp = (slot0 < slot1) ? slot0 : slot1;
            int64_t diff = em_sfloor_shift((int64_t)price_sel - (int64_t)minp,
                                           1u);
            int64_t wt = (int64_t)weight + diff;
            if (wt > 0x1FFF) {
                wt = 0x1FFF;
            }
            new_sel = sel;
            new_weight = (uint32_t)wt;
            if (wt >= 0x1F40) {
                new_sel = (uint32_t)cheaper;
                new_weight = (uint32_t)(wt >> 3);
            }
        }
        new_cell = ((new_sel & 7u) << 13) + (new_weight & 0x1FFFu);
        st->predictor_state[2] = new_cell;
        st->b50[0xE5FE4u >> 1] = (uint16_t)new_cell;
        return 1;
    }
}
static int em4_at(lolz_enc_state *st, lolz_enc_evvec *ev, int64_t off,
                  uint32_t sym_in, uint32_t *sym_out)
{
    if (off < 0 || (off & 1) != 0 ||
        (uint64_t)off + 0x10u > (uint64_t)LOLZ_ENC_B70_BYTES) {
        ev->failed = 1;
        return 0;
    }
    (void)em_sym4(ev, st->b70, (uint32_t)off, (int)sym_in);
    *sym_out = sym_in;
    return 1;
}

static int em_state3(lolz_enc_state *st, lolz_enc_evvec *ev, int64_t cur,
                     int64_t c50, const uint8_t *outbytes)
{
    uint32_t w0 = em_u16(st, cur - 4);
    uint32_t w1 = em_u16(st, cur - 2);
    uint32_t local_c4[4];
    uint32_t order[4];
    uint32_t diff0;
    int64_t local_50[4];
    int64_t uVar32;
    int64_t lVar1;
    int cond;
    int64_t prev;
    uint32_t local_4c[4];
    int64_t local_88;
    int64_t local_68;
    int64_t local_90;
    int64_t local_98;
    int64_t uVar18;
    int64_t local_78;
    int64_t local_a0;
    int64_t local_b8;
    int64_t local_b0;
    int64_t local_a8;
    int64_t local_80;
    int64_t local_70;
    int64_t local_60;
    int64_t local_58;
    int64_t bVar2;
    int64_t bVar3;
    int64_t bVar4;
    int64_t bVar5;
    int64_t bVar21;
    int64_t uVar22;
    int64_t uVar23;
    int64_t uVar24;
    int64_t uVar25;
    int64_t uVar26;
    int64_t uVar27;
    int64_t uVar28;
    int64_t uVar30;
    int64_t uVar31;
    int64_t uVar33;
    int64_t uVar36;
    int64_t uVar17;
    uint32_t sym;
    int64_t off;
    uint32_t iVar19;
    int i;
    uint64_t word = (uint64_t)outbytes[0] |
                    ((uint64_t)outbytes[1] << 8) |
                    ((uint64_t)outbytes[2] << 16) |
                    ((uint64_t)outbytes[3] << 24);
    uint32_t syms[16];
    uint32_t sym_emit_idx = 0u;
    int si;
    for (si = 0; si < 16; si++) {
        syms[si] = (uint32_t)((word >> (2 * (uint64_t)si)) & 3u);
    }

    local_b8 = local_b0 = local_a8 = local_80 = local_70 = 0;
    local_60 = local_58 = 0;
    bVar2 = bVar3 = bVar4 = bVar5 = bVar21 = 0;
    uVar22 = uVar23 = uVar24 = uVar25 = uVar26 = uVar27 = 0;
    uVar28 = uVar30 = uVar31 = uVar33 = uVar36 = uVar17 = 0;
    local_88 = local_68 = local_90 = local_98 = 0;
    uVar18 = local_78 = local_a0 = 0;
    colors_fe0(w0, w1, local_c4, order, &diff0);
    for (i = 0; i < 4; i++) {
        local_50[i] = (int64_t)(order[i] & 0xFFu);
    }
    uVar32 = (int64_t)lolz_bitlen32(diff0);
    cond = (w1 <= w0 && w0 != w1);
    lVar1 = (int64_t)0xA6800 + (cond ? 0x1240 : 0) +
            uVar32 * 0x2480;
    prev = cur - (int64_t)st->ctx_mask - 5;
    {
        uint32_t pw0 = em_u16(st, prev);
        uint32_t pw1 = em_u16(st, prev + 2);
        uint32_t prev_idx = em_u32(st, prev + 4);
        uint32_t v32;
        colors_f90(pw0, pw1, local_4c);
        v32 = prev_idx;
        local_88 = (int64_t)local_4c[(v32 >> 6) & 3u];
        local_68 = (int64_t)local_4c[(v32 >> 14) & 3u];
        local_90 = (int64_t)local_4c[(v32 >> 22) & 3u];
        local_98 = (int64_t)local_4c[v32 >> 30];
    }
    if (c50 != 0) {
        int64_t row8 = cur - 4 + c50;
        uint32_t rw0 = em_u16(st, row8);
        uint32_t rw1 = em_u16(st, row8 + 2);
        uint32_t row_idx = em_u32(st, row8 + 4);
        uint32_t bv2 = (row_idx >> 24) & 0xFFu;
        int64_t rc8[4];
        uint32_t c8u[4];
        colors_f90(rw0, rw1, c8u);
        for (i = 0; i < 4; i++) {
            rc8[i] = (int64_t)c8u[i];
        }
        uVar18 = rc8[bv2 & 3u];
        uVar32 = rc8[(bv2 >> 2) & 3u];
        local_78 = rc8[(bv2 >> 4) & 3u];
        local_a0 = rc8[bv2 >> 6];
    } else {
        uVar18 = 0;
        uVar32 = 0;
        local_78 = 0;
        local_a0 = 0;
    }

    /* decode 1 */
    uVar36 = uVar18;
    if (uVar18 < local_88) {
        uVar36 = local_88;
    }
    uVar23 = uVar18;
    if (local_88 < uVar18) {
        uVar23 = local_88;
    }
    uVar33 = uVar23;
    if (uVar18 < uVar36) {
        uVar33 = local_88;
        if (uVar18 <= uVar23) {
            uVar33 = uVar36;
        }
    }
    uVar28 = (int64_t)nearest4(local_c4, (uint32_t)uVar33);
    off = uVar28 * 0x10 + lVar1 + 0x1000;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    local_b8 = (int64_t)sym + 1;
    uVar28 = (int64_t)sym;
    uVar33 = (int64_t)local_c4[uVar28];
    local_80 = local_50[uVar28];

    /* decode 2 */
    uVar23 = uVar32;
    if (uVar32 < uVar33) {
        uVar23 = uVar33;
    }
    uVar22 = uVar32;
    if (uVar33 < uVar32) {
        uVar22 = uVar33;
    }
    uVar31 = uVar22;
    if (uVar18 < uVar23) {
        uVar31 = uVar23;
        if (uVar22 < uVar18) {
            uVar31 = mask8(uVar33 + uVar32 - uVar18);
        }
    }
    uVar31 = mask8(uVar31);
    uVar28 = (int64_t)nearest4(local_c4, (uint32_t)uVar31);
    off = local_b8 * 0x40 + lVar1 + uVar28 * 0x10 + 0x1000;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    uVar18 = (int64_t)sym + 1;
    local_b0 = uVar18;
    uVar28 = (int64_t)sym;
    bVar2 = (int64_t)local_c4[uVar28];
    bVar3 = local_50[uVar28];
    uVar28 = bVar3;

    /* decode 3 */
    uVar23 = local_78;
    if (local_78 < bVar2) {
        uVar23 = bVar2;
    }
    uVar22 = local_78;
    if (bVar2 < local_78) {
        uVar22 = bVar2;
    }
    bVar21 = uVar22;
    if (uVar32 < uVar23) {
        bVar21 = uVar23;
        if (uVar22 < uVar32) {
            bVar21 = mask8(bVar2 + local_78 - uVar32);
        }
    }
    uVar17 = (int64_t)nearest4(local_c4, (uint32_t)mask8(bVar21));
    off = uVar18 * 0x40 + lVar1 + uVar17 * 0x10 + 0x1000;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    uVar32 = (int64_t)sym + 1;
    local_a8 = uVar32;
    uVar27 = (int64_t)sym;

    /* decode 4 */
    bVar2 = (int64_t)local_c4[uVar27];
    uVar23 = bVar2;
    uVar36 = local_a0;
    if (local_a0 < bVar2) {
        uVar36 = uVar23;
    }
    uVar22 = local_a0;
    if (bVar2 < local_a0) {
        uVar22 = uVar23;
    }
    bVar2 = local_50[uVar27];
    uVar27 = bVar2;
    uVar31 = uVar22;
    if (local_78 < uVar36) {
        uVar31 = uVar36;
        if (uVar22 < local_78) {
            uVar31 = mask8(uVar23 + local_a0 - local_78);
        }
    }
    uVar17 = (int64_t)nearest4(local_c4, (uint32_t)mask8(uVar31));
    off = uVar32 * 0x40 + lVar1 + uVar17 * 0x10 + 0x1000;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    local_a0 = (int64_t)sym + 1;
    uVar36 = (int64_t)sym;

    /* decode 5 */
    uVar18 = uVar33;
    if (uVar33 < local_68) {
        uVar18 = local_68;
    }
    uVar23 = uVar33;
    if (local_68 < uVar33) {
        uVar23 = local_68;
    }
    uVar22 = uVar23;
    if (local_88 < uVar18) {
        uVar22 = uVar18;
        if (uVar23 < local_88) {
            uVar22 = mask8(uVar33 + local_68 - local_88);
        }
    }
    uVar17 = (int64_t)nearest4(local_c4, (uint32_t)mask8(uVar22));
    off = (local_b8 + 4) * 0x40 + lVar1 + uVar17 * 0x10 + 0x1000;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    local_88 = (int64_t)sym + 1;
    uVar26 = (int64_t)sym;

    /* decode 6 model selection */
    bVar21 = local_50[uVar26];
    uVar33 = bVar3;
    uVar23 = bVar21;
    uVar18 = uVar33;
    if (uVar33 < bVar21) {
        uVar18 = uVar23;
    }
    bVar4 = (int64_t)local_c4[uVar26];
    uVar22 = uVar33;
    if (bVar21 < uVar33) {
        uVar28 = uVar23;
    }
    uVar33 = bVar21;
    if (local_80 < uVar18) {
        uVar31 = uVar28;
        uVar28 = uVar18;
        if (uVar31 < local_80) {
            uVar28 = mask32(uVar22 - local_80 + uVar33);
        }
    }
    off = ((local_b8 * 0x10 + local_b0 * 4 - 0x15 + local_88) * 0x10) +
          lVar1 + uVar28 * 0x400;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    local_78 = (int64_t)sym + 1;
    uVar18 = (int64_t)sym;

    /* decode 7 */
    bVar21 = local_50[uVar18];
    uVar24 = bVar2;
    uVar30 = bVar2;
    uVar18 = bVar21;
    uVar31 = uVar24;
    if (uVar24 < bVar21) {
        uVar31 = uVar18;
    }
    if (bVar21 < uVar24) {
        uVar27 = uVar18;
    }
    uVar24 = bVar21;
    if (uVar22 < uVar31) {
        uVar25 = uVar27;
        uVar27 = uVar31;
        if (uVar25 < bVar3) {
            uVar27 = mask32(uVar30 - uVar22 + uVar24);
        }
    }
    off = ((local_b0 * 0x10 + local_a8 * 4 - 0x15 + local_78) * 0x10) +
          lVar1 + uVar27 * 0x400;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    local_70 = (int64_t)sym + 1;
    uVar22 = (int64_t)sym;

    /* decode 8 */
    bVar3 = local_50[uVar22];
    bVar21 = local_50[uVar36];
    uVar22 = bVar3;
    uVar36 = bVar3;
    bVar5 = bVar3;
    if (bVar3 < bVar21) {
        bVar5 = bVar21;
    }
    uVar31 = uVar36;
    if (bVar21 < bVar3) {
        uVar31 = bVar21;
    }
    uVar28 = uVar31;
    if (uVar30 < bVar5) {
        uVar28 = mask32(bVar5);
        if (uVar31 < bVar2) {
            uVar28 = mask32(bVar21 - uVar30 + uVar22);
        }
    }
    off = ((local_a8 * 0x10 + local_a0 * 4 - 0x15 + local_70) * 0x10) +
          lVar1 + uVar28 * 0x400;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    local_80 = (int64_t)sym + 1;
    local_60 = (int64_t)sym;

    /* decode 9 */
    uVar30 = bVar4;
    uVar31 = uVar30;
    if (uVar30 < local_90) {
        uVar31 = local_90;
    }
    uVar25 = bVar4;
    if (local_90 < uVar30) {
        uVar25 = local_90;
    }
    uVar30 = uVar25;
    if (local_68 < uVar31) {
        uVar30 = uVar31;
        if (uVar25 < local_68) {
            uVar30 = mask8(bVar4 + local_90 - local_68);
        }
    }
    uVar17 = (int64_t)nearest4(local_c4, (uint32_t)mask8(uVar30));
    off = (local_88 + 4) * 0x40 + lVar1 + uVar17 * 0x10 + 0x1000;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    uVar31 = (int64_t)sym + 1;
    uVar28 = (int64_t)sym;

    /* decode 10 */
    bVar2 = local_50[uVar28];
    uVar25 = bVar2;
    uVar30 = uVar18;
    if (uVar24 < bVar2) {
        uVar30 = uVar25;
    }
    bVar3 = (int64_t)local_c4[uVar28];
    if (bVar2 < uVar24) {
        uVar18 = uVar25;
    }
    uVar28 = uVar18;
    if (uVar33 < uVar30) {
        uVar28 = uVar30;
        if (uVar18 <= uVar23 && uVar33 != uVar18) {
            uVar28 = mask32(uVar24 - uVar23 + uVar25);
        }
    }
    off = ((local_88 * 0x10 + local_78 * 4 - 0x15 + uVar31) * 0x10) +
          lVar1 + uVar28 * 0x400;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    uVar18 = (int64_t)sym + 1;
    uVar23 = (int64_t)sym;

    /* decode 11 */
    bVar2 = local_50[uVar23];
    uVar23 = bVar2;
    uVar33 = uVar22;
    if (uVar22 < bVar2) {
        uVar33 = uVar23;
    }
    uVar30 = uVar36;
    if (bVar2 < uVar22) {
        uVar30 = uVar23;
    }
    uVar28 = uVar30;
    uVar22 = bVar2;
    if (uVar24 < uVar33) {
        uVar28 = uVar33;
        if (uVar30 < uVar24) {
            uVar28 = mask32(uVar36 - uVar24 + uVar22);
        }
    }
    off = ((local_78 * 0x10 + local_70 * 4 - 0x15 + uVar18) * 0x10) +
          lVar1 + uVar28 * 0x400;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    uVar33 = (int64_t)sym + 1;
    local_68 = (int64_t)sym;

    /* decode 12 */
    bVar2 = local_50[local_68];
    uVar24 = bVar2;
    bVar21 = local_50[local_60];
    {
        int64_t uVar20 = bVar21;
        uVar30 = bVar2;
        if (uVar24 < bVar21) {
            uVar30 = uVar20;
        }
        if (bVar21 < uVar24) {
            uVar24 = uVar20;
        }
        uVar28 = uVar24;
        if (uVar36 < uVar30) {
            uVar28 = uVar30;
            if (uVar24 < uVar36) {
                uVar28 = mask32(uVar20 - uVar36 + bVar2);
            }
        }
    }
    off = ((local_70 * 0x10 + local_80 * 4 - 0x15 + uVar33) * 0x10) +
          lVar1 + uVar28 * 0x400;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    uVar36 = (int64_t)sym + 1;
    local_60 = uVar36;
    local_58 = (int64_t)sym;

    /* decode 13 */
    uVar24 = bVar3;
    uVar36 = uVar24;
    if (uVar24 < local_98) {
        uVar36 = local_98;
    }
    uVar30 = bVar3;
    if (local_98 < uVar24) {
        uVar30 = local_98;
    }
    uVar24 = uVar30;
    if (local_90 < uVar36) {
        uVar24 = uVar36;
        if (uVar30 < local_90) {
            uVar24 = mask8(bVar3 + local_98 - local_90);
        }
    }
    local_98 = bVar2;
    local_90 = uVar25;
    uVar17 = (int64_t)nearest4(local_c4, (uint32_t)mask8(uVar24));
    off = (uVar31 + 4) * 0x40 + lVar1 + uVar17 * 0x10 + 0x1000;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    uVar36 = (int64_t)sym + 1;
    uVar30 = (int64_t)sym;
    bVar2 = local_50[uVar30];
    uVar30 = bVar2;
    uVar24 = uVar23;
    if (uVar22 < bVar2) {
        uVar24 = uVar30;
    }
    if (bVar2 < uVar22) {
        uVar23 = uVar30;
    }
    uVar28 = uVar23;
    if (local_90 < uVar24) {
        uVar28 = uVar24;
        if (uVar23 < local_90) {
            uVar28 = mask32(uVar22 - local_90 + uVar30);
        }
    }
    off = ((uVar31 * 0x10 + uVar18 * 4 - 0x15 + uVar36) * 0x10) +
          lVar1 + uVar28 * 0x400;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    uVar23 = (int64_t)sym + 1;
    uVar24 = (int64_t)sym;

    /* decode 14 */
    bVar2 = local_50[uVar24];
    uVar30 = bVar2;
    uVar24 = local_98;
    if (local_98 < bVar2) {
        uVar24 = uVar30;
    }
    uVar25 = local_98;
    if (bVar2 < local_98) {
        uVar25 = uVar30;
    }
    uVar28 = uVar25;
    if (uVar22 < uVar24) {
        uVar28 = uVar24;
        if (uVar25 < uVar22) {
            uVar28 = mask32(local_98 - uVar22 + uVar30);
        }
    }
    off = ((uVar18 * 0x10 + uVar33 * 4 - 0x15 + uVar23) * 0x10) +
          lVar1 + uVar28 * 0x400;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    uVar22 = (int64_t)sym + 1;
    uVar24 = (int64_t)sym;

    /* final symbol */
    bVar2 = local_50[local_58];
    uVar28 = bVar2;
    bVar3 = local_50[uVar24];
    uVar24 = bVar3;
    uVar32 = bVar2;
    if (bVar2 < bVar3) {
        uVar32 = uVar24;
    }
    if (bVar3 < bVar2) {
        uVar28 = uVar24;
    }
    if (local_98 < uVar32) {
        uVar30 = uVar28;
        uVar28 = uVar32;
        if (uVar30 < local_98) {
            uVar28 = mask32(bVar2 - local_98 + uVar24);
        }
    }
    local_98 = uVar36;
    off = lVar1 + (local_68 * 0x10 + mask32(local_60) * 4 - 5 + uVar22) * 0x10 +
          uVar28 * 0x400;
    if (sym_emit_idx >= 16u ||
        !em4_at(st, ev, off, syms[sym_emit_idx], &sym)) {
        return 0;
    }
    sym_emit_idx++;
    iVar19 = sym;

    local_b0 = mask32((int64_t)ror2((uint32_t)(local_b8 - 1)) - 1 + local_b0);
    local_a8 = mask32((int64_t)ror2((uint32_t)local_b0) - 1 + local_a8);
    local_a0 = mask32((int64_t)ror2((uint32_t)local_a8) - 1 + local_a0);
    local_88 = mask32((int64_t)ror2((uint32_t)local_a0) - 1 + local_88);
    local_78 = mask32((int64_t)ror2((uint32_t)local_88) - 1 + local_78);
    local_70 = mask32((int64_t)ror2((uint32_t)local_78) - 1 + local_70);
    local_80 = mask32((int64_t)ror2((uint32_t)local_70) - 1 + local_80);
    uVar31 = mask32((int64_t)ror2((uint32_t)local_80) - 1 + uVar31);
    uVar18 = mask32((int64_t)ror2((uint32_t)uVar31) - 1 + uVar18);
    uVar33 = mask32((int64_t)ror2((uint32_t)uVar18) - 1 + uVar33);
    uVar32 = mask32((int64_t)ror2((uint32_t)uVar33) - 1 + local_60);
    local_98 = mask32((int64_t)ror2((uint32_t)uVar32) - 1 + local_98);
    uVar23 = mask32((int64_t)ror2((uint32_t)local_98) - 1 + uVar23);
    uVar22 = mask32((int64_t)ror2((uint32_t)uVar23) - 1 + uVar22);
    uVar32 = mask32((int64_t)ror2((uint32_t)uVar22) + (int64_t)iVar19);
    {
        uint32_t res = ror2((uint32_t)uVar32);
        if ((uint64_t)res != word || sym_emit_idx != 16u) {
            ev->failed = 1;
            return 0;
        }
    }
    return 1;
}


/* ------------------------------------------------------------------------- */
/* Special-model dispatch                                                    */
/* ------------------------------------------------------------------------- */

int lolz_enc_models_encode_special(lolz_enc_state *st, lolz_enc_evvec *ev,
                                   lolz_ctx *c, int sid, int64_t cur,
                                   uint32_t pos_block, int64_t stride,
                                   const uint8_t *outbytes, uint32_t width)
{
    if (sid >= 5 && sid <= 8) {
        return em_raw_special(st, ev, c, sid, cur, pos_block, stride,
                              outbytes, width);
    }
    if (sid == 0) {
        return em_state0(st, ev, cur, stride, outbytes);
    }
    if (sid == 1) {
        return em_state1(st, ev, cur, stride, outbytes);
    }
    if (sid == 2) {
        return em_state2(st, ev, cur, stride, outbytes);
    }
    if (sid == 3) {
        return em_state3(st, ev, cur, stride, outbytes);
    }
    if (sid == 4) {
        return em_state4(st, ev, cur, stride, outbytes);
    }
    ev->failed = 1;
    return 0;
}
