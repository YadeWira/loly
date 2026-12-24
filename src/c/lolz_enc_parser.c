/*
 * lolz_enc_parser.c -- exact pre-update price model and greedy / lazy /
 * receding-horizon optimal token parser for the encoder.
 *
 * The price formulas and DP geometry mirror tools/ref/lolz_refenc_opt.py.
 * Context offsets are generalised for the chunk types handled by the LZ
 * token loop (type 0, o1 types 12..15 and the detect-off pseudo type 0x3e):
 * the encoder passes a per-position ctx byte and these helpers apply the
 * same ctx terms as lolz_enc_lz.c (for type 0 ctx == 0).
 */
#include "lolz_enc_parser.h"
#include "lolz_lz.h"
#include "lolz_tables.h"

#include <stdlib.h>
#include <string.h>

#define ENC_PARSER_INF (1ULL << 60)
#define ENC_PRICE_INF 0xFFFFFFFFu
#define ENC_PARSER_ROWS_BUDGET (1u << 20)
#define ENC_PARSER_NODE_MAX (1u << 19)
#define ENC_PARSER_WORK_MAX 20000000ULL
#define ENC_PARSER_LCP_CACHE 64u

#define ENC_LEN_MAX_VALUE 4191u
#define ENC_NEW_LEN_MAX   4196u
#define ENC_REP_LEN_MAX   4201u

/* Length code table derived from lolz_code_len_a6d7 (base cumulative). */
static const uint32_t enc_len_bases[16] = {
    0u, 8u, 16u, 24u, 32u, 40u, 56u, 72u,
    88u, 120u, 152u, 216u, 344u, 600u, 1112u, 2136u
};
static const uint8_t enc_len_bits[16] = {
    3u, 3u, 3u, 3u, 3u, 4u, 4u, 4u,
    5u, 5u, 6u, 7u, 8u, 9u, 10u, 11u
};

/* Distance code table derived from lolz_code_dist_a6e7. */
static const uint32_t enc_dist_bases[31] = {
    0u, 32u, 64u, 96u, 160u, 288u, 544u, 1056u,
    2080u, 4128u, 8224u, 16416u, 32800u, 65568u, 131104u, 262176u,
    524320u, 524352u, 524416u, 524544u, 1048832u, 2097408u,
    4194560u, 8388864u, 16777472u, 33554688u, 67109120u,
    134217984u, 268435712u, 536871168u, 1073742080u
};
static const uint8_t enc_dist_bits[31] = {
    5u, 5u, 5u, 6u, 7u, 8u, 9u, 10u,
    11u, 12u, 13u, 14u, 15u, 16u, 17u, 18u,
    5u, 6u, 7u, 19u, 20u, 21u, 22u, 23u,
    24u, 25u, 26u, 27u, 28u, 29u, 30u
};

static const uint8_t enc_rep_slots[22] = {
    0u, 1u, 2u, 3u, 17u, 18u, 4u, 5u, 6u, 7u, 8u, 9u, 10u, 11u,
    12u, 13u, 14u, 15u, 16u, 19u, 20u, 21u
};

/* ------------------------------------------------------------------------- */
/* Exact pre-update price model                                              */
/* ------------------------------------------------------------------------- */

static uint32_t price_bin(const uint16_t *mv, uint32_t off, unsigned bits,
                          int bit)
{
    uint32_t p = (uint32_t)mv[off >> 1];
    int64_t freq;
    uint32_t ti;

    if (bit == 0) {
        freq = (int64_t)p;
    } else {
        freq = ((int64_t)1 << bits) - (int64_t)p;
    }
    if (freq <= 0) {
        return 65535u;
    }
    ti = (uint32_t)((uint64_t)freq >> (bits - 13u));
    if (ti < 1u) {
        ti = 1u;
    } else if (ti > 8191u) {
        ti = 8191u;
    }
    return (uint32_t)lolz_price_table_5e60[ti];
}

static uint32_t price_width(uint32_t width)
{
    uint32_t ti = ((width & 0xFFFFu) >> 2);
    if (ti > 8191u) {
        ti = 8191u;
    }
    return (uint32_t)lolz_price_table_5e60[ti];
}

static uint32_t price_sym_cdf(const uint16_t *mv, uint32_t off, int sym)
{
    size_t wi = (size_t)(off >> 1);
    uint32_t lo = (uint32_t)mv[wi + (size_t)sym];
    uint32_t hi = (uint32_t)mv[wi + (size_t)sym + 1u];
    return price_width((hi - lo) & 0xFFFFu);
}

static uint32_t price_code_sym16(const lolz_enc_state *st, const uint16_t *mv,
                                 uint32_t a_off, uint32_t b_off,
                                 uint32_t w_off, int sym)
{
    size_t aw;
    size_t bw;
    uint32_t w;
    uint32_t wneg;
    uint64_t a;
    uint64_t b;
    uint64_t t1;
    uint64_t t2;
    uint32_t lo;
    uint32_t hi;
    uint32_t ti;

    if (!st->cm) {
        return price_sym_cdf(mv, a_off, sym);
    }
    aw = (size_t)(a_off >> 1);
    bw = (size_t)(b_off >> 1);
    w = (uint32_t)mv[w_off >> 1];
    wneg = (0u - w) & 0xFFFFu;
    a = (uint64_t)mv[aw + (size_t)sym];
    b = (uint64_t)mv[bw + (size_t)sym];
    t1 = ((((uint64_t)w * a) >> 16) & 0xFFFFu);
    t2 = ((((uint64_t)wneg * b) >> 16) & 0xFFFFu);
    lo = (uint32_t)((t1 + t2) & 0xFFFFu);
    if (sym == 15) {
        hi = 0x8000u;
    } else {
        a = (uint64_t)mv[aw + (size_t)sym + 1u];
        b = (uint64_t)mv[bw + (size_t)sym + 1u];
        t1 = ((((uint64_t)w * a) >> 16) & 0xFFFFu);
        t2 = ((((uint64_t)wneg * b) >> 16) & 0xFFFFu);
        hi = (uint32_t)((t1 + t2) & 0xFFFFu);
    }
    ti = ((hi - lo) & 0xFFFFu) >> 2;
    if (ti > 8191u) {
        ti = 8191u;
    }
    return (uint32_t)lolz_price_table_5e60[ti];
}

static uint32_t price_length(const uint16_t *m16, uint32_t off4,
                             uint32_t off5, uint32_t length)
{
    int lo;
    int hi;
    int s2;
    uint32_t base;
    uint32_t bits;
    uint32_t off;
    uint32_t s1;
    uint32_t low;
    uint32_t p;

    if (length < 8u) {
        return price_sym_cdf(m16, off4, (int)length);
    }
    if (length > ENC_LEN_MAX_VALUE) {
        return ENC_PRICE_INF;
    }
    lo = 0;
    hi = 15;
    while (lo < hi) {
        int mid = (lo + hi + 1) / 2;
        if (length >= enc_len_bases[mid] + 8u) {
            lo = mid;
        } else {
            hi = mid - 1;
        }
    }
    s2 = lo;
    base = enc_len_bases[s2];
    bits = (uint32_t)enc_len_bits[s2];
    off = length - base;
    s1 = 8u + (off & 7u);
    low = (off - s1) >> 3;
    p = price_sym_cdf(m16, off4, (int)s1);
    p += price_sym_cdf(m16, off5, s2);
    if (bits > 3u) {
        if (low >= (1u << (bits - 3u))) {
            return ENC_PRICE_INF;
        }
        p += (bits - 3u) << 12;
    }
    return p;
}

static int price_dist_slot(uint64_t dm1)
{
    int lo = 0;
    int hi = 30;
    int slot;
    uint64_t base;
    uint32_t bits;

    if (dm1 >= ((uint64_t)1u << 31)) {
        return -1;
    }
    while (lo < hi) {
        int mid = (lo + hi + 1) / 2;
        if (dm1 >= (uint64_t)enc_dist_bases[mid]) {
            lo = mid;
        } else {
            hi = mid - 1;
        }
    }
    slot = lo;
    base = (uint64_t)enc_dist_bases[slot];
    bits = (uint32_t)enc_dist_bits[slot];
    if (dm1 < base || dm1 - base >= ((uint64_t)1u << bits)) {
        return -1;
    }
    return slot;
}

static uint32_t price_dist_tail(const uint16_t *m16, uint32_t base_off,
                                int slot, uint64_t dm1)
{
    uint64_t base_val;
    uint32_t bitlen;
    uint64_t off;
    uint32_t low5;
    uint32_t extra = 0u;
    uint32_t s3;
    int bit;
    uint32_t p = 0u;

    if (slot < 0 || slot >= 31) {
        return ENC_PRICE_INF;
    }
    base_val = (uint64_t)enc_dist_bases[slot];
    bitlen = (uint32_t)enc_dist_bits[slot];
    if (dm1 < base_val) {
        return ENC_PRICE_INF;
    }
    off = dm1 - base_val;
    if (off >= ((uint64_t)1u << bitlen)) {
        return ENC_PRICE_INF;
    }
    low5 = (uint32_t)(off & 31u);
    if (bitlen >= 6u) {
        if (bitlen >= 10u) {
            unsigned sh = bitlen - 4u;
            extra = (uint32_t)(off >> sh);
        } else {
            extra = (uint32_t)(off >> 5);
        }
        if (extra > 15u) {
            return ENC_PRICE_INF;
        }
        p += price_sym_cdf(m16, base_off + 0x4A4u +
                                (uint32_t)slot * 0x22u, (int)extra);
        if (bitlen >= 10u) {
            p += (bitlen - 9u) << 12;
        }
    }
    s3 = low5 >> 1;
    bit = (int)(low5 & 1u);
    p += price_sym_cdf(m16, base_off + 0x8E4u + extra * 0x440u +
                            (uint32_t)slot * 0x22u, (int)s3);
    p += price_bin(m16, base_off + 0x4CE4u + extra * 0x40u +
                        (uint32_t)slot * 2u, 14u, bit);
    return p;
}

static uint32_t price_match_class(const lolz_enc_state *st,
                                  const uint16_t *m16, uint32_t ctx,
                                  int st_i, uint8_t last, uint32_t rep0s,
                                  uint64_t rep0_dist, int k)
{
    uint32_t a_off = 0x1240u + ctx * 0x220u + (uint32_t)st_i * 0x22u;
    uint32_t b_off = 0xAD60u +
                     ((rep0s >> st->sh_bm) * 0x440u) +
                     lolz_bitlen64(rep0_dist) * 0x22u;
    uint32_t w_off = 0x1BD60u +
                     (((uint32_t)last >> st->sh_bc) * 0x20u) +
                     (uint32_t)st_i * 2u;
    return price_code_sym16(st, m16, a_off, b_off, w_off, k);
}

static int rep_selector_index(int idx)
{
    int i;
    for (i = 0; i < 16; i++) {
        if ((int)lolz_rep_select_a697[i] == idx) {
            return i;
        }
    }
    return -1;
}

/* price_match_class depends only on the node being expanded, so the caller
 * keeps one memo per node: mc[k], 0 = not computed yet. */
static uint32_t price_match_class_memo(uint32_t *mc,
                                       const lolz_enc_state *st,
                                       const uint16_t *m16, uint32_t ctx,
                                       int st_i, uint8_t last, uint32_t rep0s,
                                       uint64_t rep0_dist, int k)
{
    if (mc[k] == 0u) {
        mc[k] = price_match_class(st, m16, ctx, st_i, last, rep0s,
                                  rep0_dist, k) + 1u;
    }
    return mc[k] - 1u;
}

uint32_t lolz_enc_price_literal(const lolz_enc_state *st, uint32_t ctx,
                                int st_i, uint8_t last, uint32_t rep0s,
                                uint8_t byte)
{
    const uint16_t *m16 = st->b50;
    const uint16_t *m58 = st->b58;
    uint32_t hi = (uint32_t)byte >> 4;
    uint32_t lo = (uint32_t)byte & 0xFu;
    uint32_t p;
    uint32_t lowctx;
    uint32_t a_off;
    uint32_t b_off;
    uint32_t w_off;
    uint32_t a2_off;
    uint32_t b2_off;
    uint32_t w2_off;

    p = price_bin(m16, ctx * 0x40u + (uint32_t)st_i * 4u, 14u, 0);
    a_off = ctx * 0x880u +
            ((rep0s >> st->sh_blr) * 0x22u);
    b_off = 0x26C80u + ctx * 0x2200u +
            (((uint32_t)last >> st->sh_blo) * 0x22u);
    w_off = 0xC1E80u +
            (((uint32_t)last >> st->sh_bc) * 0x920u) +
            ctx * 0x20u + (uint32_t)st_i * 2u;
    p += price_code_sym16(st, m58, a_off, b_off, w_off, (int)hi);
    lowctx = (hi != (rep0s >> 4)) ? hi : (0x10u + (rep0s & 0xFu));
    a2_off = 0xE6680u + ctx * 0x440u + lowctx * 0x22u;
    b2_off = 0xF9CC0u + ctx * 0x2200u +
             (((uint32_t)last >> st->sh_bll) * 0x22u);
    w2_off = 0x194EC0u +
             (((uint32_t)last >> st->sh_bc) * 0x920u) +
             ctx * 0x20u + (uint32_t)st_i * 2u;
    p += price_code_sym16(st, m58, a2_off, b2_off, w2_off, (int)lo);
    return p;
}

uint32_t lolz_enc_price_new_match(const lolz_enc_state *st, uint32_t ctx,
                                  int st_i, uint8_t last, uint32_t rep0s,
                                  uint64_t rep0_dist, uint32_t length,
                                  uint64_t dm1, uint32_t *mc)
{
    const uint16_t *m16 = st->b50;
    uint32_t p;
    int slot;
    uint32_t bl;

    p = price_bin(m16, ctx * 0x40u + (uint32_t)st_i * 4u, 14u, 1);
    if (length == 2u) {
        uint32_t s1;
        uint32_t s2;
        if (dm1 >= 64u) {
            return ENC_PRICE_INF;
        }
        p += price_match_class_memo(mc, st, m16, ctx, st_i, last, rep0s,
                               rep0_dist, 1);
        s1 = (uint32_t)(dm1 >> 3);
        s2 = (uint32_t)(dm1 & 7u);
        p += price_sym_cdf(m16, 0x1C560u + ctx * 0x12u, (int)s1);
        p += price_sym_cdf(m16,
                           0x1CA82u + ctx * 0x120u +
                               ((st_i > 9) ? 0x90u : 0u) +
                               s1 * 0x12u, (int)s2);
        return p;
    }
    slot = price_dist_slot(dm1);
    if (slot < 0) {
        return ENC_PRICE_INF;
    }
    bl = lolz_bitlen64(rep0_dist);
    if (length == 3u || length == 4u) {
        uint32_t base = 0x225C2u;
        uint32_t g;
        uint32_t p_off;
        int bit;
        if (slot > 15) {
            return ENC_PRICE_INF;
        }
        p += price_match_class_memo(mc, st, m16, ctx, st_i, last, rep0s,
                               rep0_dist, 2);
        p += price_code_sym16(st, m16, base,
                              base + 0x44u + bl * 0x22u,
                              base + 0x484u + (uint32_t)st_i * 2u, slot);
        p += price_dist_tail(m16, base, slot, dm1);
        g = (dm1 != 0u) ? (lolz_bitlen64(dm1) & ~3u) : 0u;
        p_off = 0x21CA2u + ctx * 0x20u +
                ((st_i == 0) ? 2u : 0u) + g;
        bit = (int)(length - 3u);
        p += price_bin(m16, p_off, 14u, bit);
        return p;
    }
    if (length > ENC_NEW_LEN_MAX) {
        return ENC_PRICE_INF;
    }
    p += price_match_class_memo(mc, st, m16, ctx, st_i, last, rep0s, rep0_dist, 3);
    {
        uint32_t base = 0x313E6u;
        if (slot < 15) {
            p += price_code_sym16(st, m16, base,
                                  base + 0x44u + bl * 0x22u,
                                  base + 0x484u + (uint32_t)st_i * 2u,
                                  slot);
        } else {
            p += price_code_sym16(st, m16, base,
                                  base + 0x44u + bl * 0x22u,
                                  base + 0x484u + (uint32_t)st_i * 2u,
                                  15);
            p += price_sym_cdf(m16, base + 0x22u, slot - 15);
        }
        p += price_dist_tail(m16, base, slot, dm1);
    }
    {
        uint32_t g = (dm1 != 0u) ? lolz_bitlen64(dm1) : 0u;
        uint32_t q = (g >> 2) * 0x44u;
        uint32_t off4 = 0x276A6u + ctx * 0x220u +
                        ((st_i == 0) ? 0x22u : 0u) + q;
        uint32_t off5 = 0x311C6u + (g >> 2) * 0x22u;
        p += price_length(m16, off4, off5, length - 5u);
    }
    return p;
}

uint32_t lolz_enc_price_rep_match(const lolz_enc_state *st, uint32_t ctx,
                                  int st_i, uint8_t last, uint32_t rep0s,
                                  uint64_t rep0_dist, uint32_t length,
                                  int idx, uint64_t dm1, uint32_t *mc)
{
    const uint16_t *m16 = st->b50;
    uint32_t p;
    int k;
    uint32_t flag;
    uint32_t loff;
    (void)dm1;

    p = price_bin(m16, ctx * 0x40u + (uint32_t)st_i * 4u, 14u, 1);
    if (length == 1u) {
        /* class 0: one byte from the rep0 distance, history unchanged */
        if (idx != 0) {
            return ENC_PRICE_INF;
        }
        p += price_match_class_memo(mc, st, m16, ctx, st_i, last, rep0s,
                               rep0_dist, 0);
        return p;
    }
    if (length == 2u) {
        if (idx > 3) {
            return ENC_PRICE_INF;
        }
        p += price_match_class_memo(mc, st, m16, ctx, st_i, last, rep0s,
                               rep0_dist, 12 + idx);
        return p;
    }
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
        return ENC_PRICE_INF;
    }
    if (length < 3u || length > ENC_REP_LEN_MAX) {
        return ENC_PRICE_INF;
    }
    p += price_match_class_memo(mc, st, m16, ctx, st_i, last, rep0s, rep0_dist, k);
    flag = (idx != 0) ? 1u : 0u;
    if (k == 10) {
        int sel = rep_selector_index(idx);
        if (sel < 0) {
            return ENC_PRICE_INF;
        }
        p += price_sym_cdf(m16,
                           0x364CAu + ctx * 0x220u +
                               (uint32_t)st_i * 0x22u, sel);
    }
    loff = 0x3FFEAu + ctx * 0x240u +
           (uint32_t)st_i * 0x24u + flag * 0x12u;
    if (length <= 9u) {
        p += price_sym_cdf(m16, loff, (int)(length - 3u));
    } else {
        uint32_t off4 = 0x4A42Au + ctx * 0x2200u +
                        (uint32_t)st_i * 0x22u + flag * 0x220u;
        uint32_t off5 = 0xE562Au + flag * 0x22u;
        p += price_sym_cdf(m16, loff, 7);
        p += price_length(m16, off4, off5, length - 10u);
    }
    return p;
}

/* Class 11 price in its parts: flag and class (per node), length, and age
 * (per candidate; the slot model row depends on the length). */
static uint32_t price_rolz_class(const lolz_enc_state *st, uint32_t ctx,
                                 int st_i, uint8_t last, uint32_t rep0s,
                                 uint64_t rep0_dist, uint32_t *mc)
{
    uint32_t p = price_bin(st->b50, ctx * 0x40u + (uint32_t)st_i * 4u, 14u,
                           1);
    return p + price_match_class_memo(mc, st, st->b50, ctx, st_i, last, rep0s,
                                      rep0_dist, 11);
}

static uint32_t price_rolz_row(uint32_t length)
{
    uint32_t len = length - 2u;
    uint32_t row = (len != 0u) ? lolz_bitlen64((uint64_t)len) : 0u;

    return (row > 7u) ? 7u : row;
}

static uint32_t price_rolz_len(const lolz_enc_state *st, uint32_t ctx,
                               int st_i, uint32_t length)
{
    return price_length(st->b68, ctx * 0x2200u + (uint32_t)st_i * 0x22u,
                        ROLZ_LEN_ESC, length - 2u);
}

/* The age part depends on the length only through its row. */
static uint32_t price_rolz_age(const lolz_enc_state *st, uint32_t row,
                               uint32_t u)
{
    const lolz_enc_rolz_codes *k = &st->rolz_codes;
    const uint16_t *m68 = st->b68;
    int slot = lolz_enc_rolz_slot(k, u);
    uint32_t v = u - k->base[slot];
    uint32_t node = 1u;
    uint32_t b;
    uint32_t p;

    p = price_sym_cdf(m68, ROLZ_SLOT + row * 0x22u, slot);
    for (b = k->bits[slot]; b-- > 0u;) {
        int bit = (int)((v >> b) & 1u);
        p += price_bin(m68, ROLZ_BITS + k->base[slot] * 2u + node * 2u, 14u,
                       bit);
        node = node * 2u + (uint32_t)bit;
    }
    return p;
}

static uint32_t price_rolz_tail(const lolz_enc_state *st, uint32_t ctx,
                                int st_i, uint32_t length, uint32_t u)
{
    return price_rolz_len(st, ctx, st_i, length) +
           price_rolz_age(st, price_rolz_row(length), u);
}

/* ------------------------------------------------------------------------- */
/* Optimal DP workspace and nodes                                            */
/* ------------------------------------------------------------------------- */

typedef struct opt_node {
    uint64_t price;
    uint32_t hist[22];
    uint32_t arg;
    uint32_t pred;
    uint16_t len;
    uint8_t kind;
    uint8_t st;
} opt_node;

struct lolz_enc_parser {
    uint32_t *rows;       /* (hard + 1) * eff_paths node ids               */
    size_t rows_cap;
    uint32_t *rowcnt;     /* hard + 1 row counts                           */
    size_t rowcnt_cap;
    opt_node *nodes;      /* node arena                                    */
    uint32_t node_cap;
    uint32_t node_count;
    lolz_enc_tok *toks;   /* planned token queue                           */
    size_t tok_cap;
    uint32_t tok_count;
    uint32_t tok_pos;
};

typedef struct plan_ctx {
    struct lolz_enc_parser *ps;
    uint32_t eff_paths;
    uint32_t hard;
    uint32_t horizon;
    int aborted;
    int nomem;
} plan_ctx;

static int opt_ensure_nodes(struct lolz_enc_parser *ps, uint32_t need)
{
    uint32_t ncap;
    opt_node *nn;

    if (need <= ps->node_cap) {
        return 1;
    }
    ncap = (ps->node_cap == 0u) ? 4096u : ps->node_cap;
    while (ncap < need) {
        if (ncap > ENC_PARSER_NODE_MAX / 2u) {
            ncap = ENC_PARSER_NODE_MAX;
            break;
        }
        ncap *= 2u;
    }
    if (ncap > ENC_PARSER_NODE_MAX) {
        ncap = ENC_PARSER_NODE_MAX;
    }
    if (need > ncap) {
        return 0;
    }
    nn = (opt_node *)realloc(ps->nodes, (size_t)ncap * sizeof(opt_node));
    if (nn == NULL) {
        return 0;
    }
    ps->nodes = nn;
    ps->node_cap = ncap;
    return 1;
}

static int opt_relax(plan_ctx *pc, uint32_t dest, uint64_t price,
                     uint8_t kind, uint16_t len, uint32_t arg,
                     uint32_t pred, uint8_t st_after,
                     const uint32_t hist[22])
{
    struct lolz_enc_parser *ps = pc->ps;
    uint32_t eff = pc->eff_paths;
    uint32_t *row;
    uint32_t rc;
    uint32_t i;
    uint32_t id;
    opt_node *nd;

    if (pc->aborted || dest > pc->hard) {
        return 0;
    }
    row = &ps->rows[(size_t)dest * eff];
    rc = ps->rowcnt[dest];
    if (rc >= eff && price >= ps->nodes[row[rc - 1u]].price) {
        return 0;
    }
    if (ps->node_count >= ENC_PARSER_NODE_MAX ||
        (ps->node_count == ps->node_cap &&
         !opt_ensure_nodes(ps, ps->node_cap + 1u))) {
        pc->aborted = 1;
        if (ps->node_count < ENC_PARSER_NODE_MAX) {
            pc->nomem = 1;
        }
        return 0;
    }
    id = ps->node_count++;
    nd = &ps->nodes[id];
    nd->price = price;
    memcpy(nd->hist, hist, sizeof(nd->hist));
    nd->arg = arg;
    nd->pred = pred;
    nd->len = len;
    nd->kind = kind;
    nd->st = st_after;

    i = rc;
    while (i > 0u && ps->nodes[row[i - 1u]].price > price) {
        i--;
    }
    if (rc < eff) {
        uint32_t j = rc;
        while (j > i) {
            row[j] = row[j - 1u];
            j--;
        }
        row[i] = id;
        ps->rowcnt[dest] = rc + 1u;
    } else {
        uint32_t j = rc - 1u;
        while (j > i) {
            row[j] = row[j - 1u];
            j--;
        }
        row[i] = id;
    }
    if (dest > pc->horizon) {
        pc->horizon = dest;
    }
    return 1;
}

/* 1 when opt_relax(dest, price) would return without storing */
static inline int opt_rejects(const plan_ctx *pc, uint32_t dest,
                              uint64_t price)
{
    const struct lolz_enc_parser *ps = pc->ps;
    uint32_t rc;
    if (dest > pc->hard) {
        return 1;
    }
    rc = ps->rowcnt[dest];
    return rc >= pc->eff_paths &&
           price >= ps->nodes[ps->rows[(size_t)dest * pc->eff_paths +
                                       rc - 1u]].price;
}

static uint32_t parser_ctx_at(const lolz_enc_state *st, int typ,
                              size_t rel)
{
    const uint8_t *rows = (const uint8_t *)lolz_ctx_rows_5b40;
    uint32_t row_off;
    uint32_t phase;

    if (typ == 0x3E) {
        row_off = 0x0Fu * 16u;
    } else if (typ < 0x24) {
        row_off = (uint32_t)typ * 16u;
    } else {
        row_off = 0x24u * 16u;
    }
    phase = (uint32_t)((uint64_t)rel & (uint64_t)st->ctx_mask);
    return (uint32_t)rows[row_off + phase];
}

static size_t parser_lcp(const uint8_t *data, size_t pos, size_t src,
                         size_t maxlen, size_t start)
{
    size_t l = start;
    while (l + 64u <= maxlen) {
        if (memcmp(data + pos + l, data + src + l, 64u) != 0u) {
            break;
        }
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

static void hist_new_match(const uint32_t old[22], uint32_t out[22],
                           uint32_t dm1)
{
    uint32_t i;
    for (i = 0u; i < 17u; i++) {
        out[i] = old[i];
    }
    out[17] = dm1;
    out[18] = old[17];
    out[19] = old[18];
    out[20] = old[19];
    out[21] = old[20];
}

static void hist_rep_match(const uint32_t old[22], uint32_t out[22],
                           int idx, uint32_t dm1, uint32_t ctx_mask)
{
    uint32_t i;
    for (i = 0u; i < 22u; i++) {
        out[i] = old[i];
    }
    if (idx == 0) {
        return;
    }
    if (idx < 17) {
        for (i = (uint32_t)idx; i >= 1u; i--) {
            out[i] = old[i - 1u];
        }
        out[0] = dm1;
    } else {
        for (i = 1u; i <= 16u; i++) {
            out[i] = old[i - 1u];
        }
        if (idx < 21) {
            for (i = (uint32_t)idx; i <= 20u; i++) {
                out[i] = old[i + 1u];
            }
        }
        out[0] = dm1;
        out[21] = (ctx_mask > 7u) ? ctx_mask : 7u;
    }
}

static int parser_plan(lolz_enc_state *st, lolz_enc_matcher *m, int typ,
                       size_t rel, int lit_state, lolz_ctx *c)
{
    struct lolz_enc_parser *ps = m->parser;
    const uint8_t *data = m->data;
    size_t n = m->n;
    uint64_t pos0;
    size_t remaining;
    uint64_t hard64;
    uint64_t soft64;
    uint32_t hard;
    uint32_t soft;
    uint32_t req_paths;
    uint32_t eff;
    uint64_t need_rows;
    uint32_t horizon;
    uint32_t p;
    plan_ctx pc;
    uint64_t work = 0u;
    uint32_t endpoint;
    uint32_t nid;
    uint32_t cnt = 0u;
    uint32_t total = 0u;
    uint32_t rep_cache_key[ENC_PARSER_LCP_CACHE];
    uint32_t rep_cache_val[ENC_PARSER_LCP_CACHE];
    uint8_t rep_cache_used[ENC_PARSER_LCP_CACHE];
    lolz_enc_cand cands[LOLZ_ENC_MAX_CANDS];
    int ncand;
    uint32_t long_skip = m->parser_long_skip;
    int short_lens = m->parser_short_lens ? 1 : 0;
    uint32_t ctx_mask = st->ctx_mask;
    lolz_enc_rcand rcands[LOLZ_ENC_ROLZ_MAX_CANDS];
    int nrolz = 0;

    ps->tok_count = 0u;
    ps->tok_pos = 0u;
    if (rel >= (size_t)(m->chunk_end - m->chunk_start)) {
        return 0;
    }
    pos0 = (uint64_t)m->chunk_start + (uint64_t)rel;
    remaining = (size_t)((uint64_t)m->chunk_end - pos0);
    hard64 = (uint64_t)1u << (m->parser_oh & 31u);
    if (hard64 > (uint64_t)remaining) {
        hard64 = (uint64_t)remaining;
    }
    hard = (uint32_t)hard64;
    soft64 = (uint64_t)1u << (m->parser_os & 31u);
    if (soft64 > (uint64_t)hard) {
        soft64 = (uint64_t)hard;
    }
    soft = (uint32_t)soft64;
    if (soft == 0u) {
        soft = 1u;
    }
    req_paths = m->parser_paths;
    if (req_paths < 1u) {
        req_paths = 1u;
    }
    if (req_paths > 256u) {
        req_paths = 256u;
    }
    eff = req_paths;
    if ((uint64_t)(hard + 1u) * (uint64_t)eff >
        (uint64_t)ENC_PARSER_ROWS_BUDGET) {
        eff = (uint32_t)(ENC_PARSER_ROWS_BUDGET / (uint64_t)(hard + 1u));
        if (eff < 1u) {
            eff = 1u;
        }
    }
    need_rows = (uint64_t)(hard + 1u) * (uint64_t)eff;
    if (need_rows > ((~(size_t)0)) / sizeof(uint32_t)) {
        lolz_fail(c, LOLY_ERR_INTERNAL,
                         "parser row allocation overflow");
        return -1;
    }
    if (ps->rows_cap < (size_t)need_rows) {
        uint32_t *nr = (uint32_t *)realloc(
            ps->rows, (size_t)need_rows * sizeof(uint32_t));
        if (nr == NULL) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            return -1;
        }
        ps->rows = nr;
        ps->rows_cap = (size_t)need_rows;
    }
    if (ps->rowcnt_cap < (size_t)hard + 1u) {
        uint32_t *nc = (uint32_t *)realloc(
            ps->rowcnt, ((size_t)hard + 1u) * sizeof(uint32_t));
        if (nc == NULL) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            return -1;
        }
        ps->rowcnt = nc;
        ps->rowcnt_cap = (size_t)hard + 1u;
    }
    if (ps->tok_cap < (size_t)hard + 1u) {
        lolz_enc_tok *nt = (lolz_enc_tok *)realloc(
            ps->toks, ((size_t)hard + 1u) * sizeof(lolz_enc_tok));
        if (nt == NULL) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            return -1;
        }
        ps->toks = nt;
        ps->tok_cap = (size_t)hard + 1u;
    }
    if (!opt_ensure_nodes(ps, 1u)) {
        lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            return -1;
    }
    memset(ps->rowcnt, 0, ((size_t)hard + 1u) * sizeof(uint32_t));
    ps->node_count = 1u;
    {
        opt_node *nd = &ps->nodes[0];
        uint32_t i;
        nd->price = 0u;
        for (i = 0u; i < 22u; i++) {
            nd->hist[i] = (uint32_t)st->hist[i];
        }
        nd->arg = 0u;
        nd->pred = 0xFFFFFFFFu;
        nd->len = 0u;
        nd->kind = 0xFFu;
        nd->st = (uint8_t)lit_state;
    }
    ps->rows[0] = 0u;
    ps->rowcnt[0] = 1u;
    horizon = soft;
    p = 0u;
    pc.ps = ps;
    pc.eff_paths = eff;
    pc.hard = hard;
    pc.horizon = horizon;
    pc.aborted = 0;
    pc.nomem = 0;
    {
        while (p < pc.horizon && !pc.aborted) {
            uint32_t rc = ps->rowcnt[p];
            size_t pos;
            uint8_t last;
            uint8_t byte;
            uint32_t ctx;
            uint32_t rem_window;
            uint32_t max_new_cap;
            uint32_t rep_cap;
            uint8_t row_d0;
            int row_d1;
            int row_d2;
            int32_t jump_to = -1;
            uint32_t nodes_in_row;
            uint32_t ni;
            uint32_t *rowp;

            if (work > ENC_PARSER_WORK_MAX) {
                pc.aborted = 1;
                break;
            }
            if (rc == 0u) {
                p++;
                continue;
            }
            pos = (size_t)pos0 + (size_t)p;
            last = (pos > 0u) ? data[pos - 1u] : 0u;
            byte = data[pos];
            ctx = parser_ctx_at(st, typ, rel + (size_t)p);
            rem_window = hard - p;
            max_new_cap = (rem_window < ENC_NEW_LEN_MAX) ?
                              rem_window : (uint32_t)ENC_NEW_LEN_MAX;
            ncand = lolz_enc_matcher_candidates(m, pos, max_new_cap,
                                                cands, LOLZ_ENC_MAX_CANDS);
            rep_cap = (rem_window < ENC_REP_LEN_MAX) ?
                          rem_window : (uint32_t)ENC_REP_LEN_MAX;
            row_d0 = data[pos];
            row_d1 = ((pos + 1u < n) ? (int)data[pos + 1u] : -1);
            row_d2 = ((pos + 2u < n) ? (int)data[pos + 2u] : -1);
            if (m->rolz != NULL && !m->no_lz) {
                nrolz = lolz_enc_rolz_candidates(
                    m->rolz, &st->rolz_codes, data, pos,
                    (size_t)rem_window, (uint64_t)m->dict_bytes, rcands);
            }
            memset(rep_cache_used, 0, sizeof(rep_cache_used));
            nodes_in_row = rc;
            rowp = &ps->rows[(size_t)p * eff];
            for (ni = 0u; ni < nodes_in_row && !pc.aborted; ni++) {
                uint32_t node_id = rowp[ni];
                opt_node local_node = ps->nodes[node_id];
                opt_node *node = &local_node;
                uint8_t st_i;
                uint32_t h0;
                int64_t ridx;
                uint32_t rep0s;
                uint32_t lp;
                uint64_t nprice;
                uint32_t chist[22];
                uint32_t mc[16];

                if (node->price >= ENC_PARSER_INF) {
                    continue;
                }
                st_i = node->st;
                h0 = node->hist[0];
                memset(mc, 0, sizeof(mc));
                ridx = (int64_t)pos - (int64_t)h0 - 1;
                rep0s = (ridx >= 0 && (size_t)ridx < n) ?
                            (uint32_t)data[ridx] : 0u;
                lp = lolz_enc_price_literal(st, ctx, (int)st_i, last,
                                            rep0s, byte);
                nprice = node->price + (uint64_t)lp;
                if (nprice > ENC_PARSER_INF) {
                    nprice = ENC_PARSER_INF;
                }
                work++;
                opt_relax(&pc, p + 1u, nprice, 0u, 1u, (uint32_t)byte,
                          node_id,
                          (uint8_t)lolz_state_literal_a260[st_i],
                          node->hist);
                if (m->no_lz) {
                    continue;
                }
                /* Short rep (class 0). */
                if (m->parser_short_rep &&
                    (uint64_t)h0 + 1u <= (uint64_t)pos &&
                    (uint64_t)h0 + 1u <= (uint64_t)m->dict_bytes &&
                    data[pos - (size_t)h0 - 1u] == byte) {
                    uint32_t sp = lolz_enc_price_rep_match(
                        st, ctx, (int)st_i, last, rep0s, (uint64_t)h0, 1u,
                        0, (uint64_t)h0, mc);
                    if (sp < ENC_PRICE_INF) {
                        uint64_t pr = node->price + (uint64_t)sp;
                        if (pr > ENC_PARSER_INF) {
                            pr = ENC_PARSER_INF;
                        }
                        work++;
                        opt_relax(&pc, p + 1u, pr, 2u, 1u, 0u, node_id,
                                  (uint8_t)lolz_state_rep0_a290[st_i],
                                  node->hist);
                    }
                }
                /* New matches. */
                {
                    int ci;
                    for (ci = 0; ci < ncand; ci++) {
                        uint32_t L = cands[ci].len;
                        uint32_t dm1 = cands[ci].dm1;
                        uint32_t np;
                        uint64_t dprice;
                        int did;
                        if (L == 2u) {
                            if (dm1 >= 64u) {
                                continue;
                            }
                        } else if (L > ENC_NEW_LEN_MAX) {
                            continue;
                        }
                        work += 1u + (uint64_t)(L >> 5);
                        if (opt_rejects(&pc, p + L, node->price)) {
                            continue;
                        }
                        np = lolz_enc_price_new_match(
                            st, ctx, (int)st_i, last, rep0s,
                            (uint64_t)h0, L, (uint64_t)dm1, mc);
                        if (np >= ENC_PRICE_INF) {
                            continue;
                        }
                        dprice = node->price + (uint64_t)np;
                        if (dprice > ENC_PARSER_INF) {
                            dprice = ENC_PARSER_INF;
                        }
                        if (opt_rejects(&pc, p + L, dprice)) {
                            continue;
                        }
                        hist_new_match(node->hist, chist, dm1);
                        did = opt_relax(&pc, p + L, dprice, 1u,
                                        (uint16_t)L, dm1, node_id,
                                        (uint8_t)lolz_state_match_123_11_a270[st_i],
                                        chist);
                        if (did && long_skip > 0u && L >= long_skip &&
                            p + L > p + 1u) {
                            jump_to = (int32_t)(p + L);
                            break;
                        }
                    }
                }
                if (jump_to > 0) {
                    break;
                }
                /* rolz matches (class 11): every length, each with the
                 * newest entry that reaches it. */
                if (nrolz > 0) {
                    uint32_t cp = price_rolz_class(st, ctx, (int)st_i, last,
                                                   rep0s, (uint64_t)h0, mc);
                    uint32_t ll = 2u;
                    int ri;
                    for (ri = 0; ri < nrolz && jump_to <= 0; ri++) {
                        uint32_t L = rcands[ri].len;
                        uint32_t age_row = UINT32_MAX;
                        uint32_t age_price = 0u;
                        for (; ll <= L; ll++) {
                            uint64_t dprice;
                            int did;
                            /* past 64 only the full length is worth it */
                            if (ll > 64u && ll < L) {
                                ll = L;
                            }
                            work++;
                            if (opt_rejects(&pc, p + ll, node->price + cp)) {
                                continue;
                            }
                            if (price_rolz_row(ll) != age_row) {
                                age_row = price_rolz_row(ll);
                                age_price = price_rolz_age(st, age_row,
                                                           rcands[ri].u);
                            }
                            dprice = node->price + (uint64_t)cp + age_price +
                                     price_rolz_len(st, ctx, (int)st_i, ll);
                            if (dprice > ENC_PARSER_INF) {
                                dprice = ENC_PARSER_INF;
                            }
                            if (opt_rejects(&pc, p + ll, dprice)) {
                                continue;
                            }
                            hist_new_match(node->hist, chist,
                                           rcands[ri].dm1);
                            did = opt_relax(&pc, p + ll, dprice,
                                            LOLZ_ENC_TOKEN_ROLZ,
                                            (uint16_t)ll, rcands[ri].u,
                                            node_id,
                                            (uint8_t)lolz_state_match_123_11_a270[st_i],
                                            chist);
                            if (did && long_skip > 0u && ll >= long_skip &&
                                p + ll > p + 1u) {
                                jump_to = (int32_t)(p + ll);
                            }
                        }
                    }
                }
                if (jump_to > 0) {
                    break;
                }
                /* Rep matches. */
                {
                    int si;
                    for (si = 0; si < 22; si++) {
                        int idx = (int)enc_rep_slots[si];
                        uint32_t dm1 = node->hist[idx];
                        uint64_t dist = (uint64_t)dm1 + 1u;
                        size_t src;
                        uint32_t minl;
                        uint32_t l;
                        uint32_t ci;
                        uint32_t hp;
                        uint32_t rp;
                        uint64_t rprice;
                        int did;
                        if (dist > (uint64_t)pos ||
                            dist > (uint64_t)m->dict_bytes) {
                            continue;
                        }
                        src = pos - (size_t)dist;
                        minl = (idx <= 3) ? 2u : 3u;
                        if (rep_cap < minl) {
                            continue;
                        }
                        if ((int)row_d0 != (int)data[src] ||
                            row_d1 != (int)data[src + 1u]) {
                            continue;
                        }
                        if (minl == 3u &&
                            row_d2 != (int)data[src + 2u]) {
                            continue;
                        }
                        ci = (dm1 ^ (dm1 >> 7)) &
                             (ENC_PARSER_LCP_CACHE - 1u);
                        if (rep_cache_used[ci] &&
                            rep_cache_key[ci] == dm1) {
                            l = rep_cache_val[ci];
                        } else {
                            l = (uint32_t)parser_lcp(data, pos, src,
                                                     (size_t)rep_cap,
                                                     (size_t)minl);
                            rep_cache_used[ci] = 1u;
                            rep_cache_key[ci] = dm1;
                            rep_cache_val[ci] = l;
                            work += 1u + (uint64_t)(l >> 6);
                        }
                        if (l < minl) {
                            continue;
                        }
                        hp = (uint32_t)h0;
                        if (!short_lens &&
                            opt_rejects(&pc, p + l, node->price)) {
                            continue;
                        }
                        rp = lolz_enc_price_rep_match(
                            st, ctx, (int)st_i, last, rep0s,
                            (uint64_t)hp, l, idx, (uint64_t)dm1, mc);
                        if (rp >= ENC_PRICE_INF) {
                            continue;
                        }
                        rprice = node->price + (uint64_t)rp;
                        if (rprice > ENC_PARSER_INF) {
                            rprice = ENC_PARSER_INF;
                        }
                        if (!short_lens &&
                            opt_rejects(&pc, p + l, rprice)) {
                            continue;
                        }
                        hist_rep_match(node->hist, chist, idx, dm1,
                                       ctx_mask);
                        did = opt_relax(&pc, p + l, rprice, 2u,
                                        (uint16_t)l, (uint32_t)idx,
                                        node_id,
                                        (uint8_t)lolz_state_match_other_a280[st_i],
                                        chist);
                        if (did && long_skip > 0u && l >= long_skip &&
                            p + l > p + 1u) {
                            jump_to = (int32_t)(p + l);
                            break;
                        }
                        if (short_lens && l > 2u) {
                            uint32_t ll;
                            uint32_t lim = (l < 10u) ? l : 10u;
                            for (ll = minl; ll < lim; ll++) {
                                uint32_t rp2 = lolz_enc_price_rep_match(
                                    st, ctx, (int)st_i, last, rep0s,
                                    (uint64_t)hp, ll, idx,
                                    (uint64_t)dm1, mc);
                                if (rp2 < ENC_PRICE_INF) {
                                    uint64_t pr2 = node->price +
                                                   (uint64_t)rp2;
                                    if (pr2 > ENC_PARSER_INF) {
                                        pr2 = ENC_PARSER_INF;
                                    }
                                    work++;
                                    opt_relax(&pc, p + ll, pr2, 2u,
                                              (uint16_t)ll,
                                              (uint32_t)idx, node_id,
                                              (uint8_t)lolz_state_match_other_a280[st_i],
                                              chist);
                                }
                            }
                        }
                    }
                }
                if (short_lens && jump_to <= 0) {
                    int ci;
                    for (ci = 0; ci < ncand; ci++) {
                        uint32_t L = cands[ci].len;
                        uint32_t dm1 = cands[ci].dm1;
                        uint32_t lim;
                        uint32_t ll;
                        if (L <= 5u) {
                            continue;
                        }
                        lim = (L < 10u) ? L : 10u;
                        for (ll = 3u; ll < lim; ll++) {
                            if ((ll == 3u || ll == 4u) &&
                                dm1 >= 524320u) {
                                continue;
                            }
                            {
                                uint32_t np2 = lolz_enc_price_new_match(
                                    st, ctx, (int)st_i, last, rep0s,
                                    (uint64_t)h0, ll, (uint64_t)dm1, mc);
                                if (np2 < ENC_PRICE_INF) {
                                    uint64_t pr2 = node->price +
                                                   (uint64_t)np2;
                                    if (pr2 > ENC_PARSER_INF) {
                                        pr2 = ENC_PARSER_INF;
                                    }
                                    hist_new_match(node->hist, chist,
                                                   dm1);
                                    work++;
                                    opt_relax(&pc, p + ll, pr2, 1u,
                                              (uint16_t)ll, dm1,
                                              node_id,
                                              (uint8_t)lolz_state_match_123_11_a270[st_i],
                                              chist);
                                }
                            }
                        }
                    }
                }
            }
            if (pc.aborted) {
                break;
            }
            if (jump_to > 0) {
                p = (uint32_t)jump_to - 1u;
            }
            p++;
        }
        horizon = pc.horizon;
    }

    if (pc.aborted) {
        endpoint = p;
    } else {
        if (horizon > hard) {
            horizon = hard;
        }
        endpoint = horizon;
    }
    while (endpoint > 0u && ps->rowcnt[endpoint] == 0u) {
        endpoint--;
    }
    if (pc.nomem) {
        c->degraded = 1;
    }
    if (endpoint == 0u) {
        /* Degenerate abort/lookahead: emit one literal directly. */
        ps->toks[0].kind = LOLZ_ENC_TOKEN_LITERAL;
        ps->toks[0].len = 1u;
        ps->toks[0].arg = (uint32_t)data[pos0];
        ps->toks[0].age = 0u;
        ps->tok_count = 1u;
        ps->tok_pos = 0u;
        return 1;
    }
    nid = ps->rows[(size_t)endpoint * eff];
    while (nid != 0xFFFFFFFFu) {
        opt_node *node = &ps->nodes[nid];
        if (node->pred == 0xFFFFFFFFu) {
            break;
        }
        if (cnt >= ps->tok_cap) {
            lolz_fail(c, LOLY_ERR_INTERNAL,
                             "parser token overflow");
            return -1;
        }
        ps->toks[cnt].kind = node->kind;
        ps->toks[cnt].len = node->len;
        ps->toks[cnt].arg = node->arg;
        ps->toks[cnt].age = 0u;
        if (node->kind == LOLZ_ENC_TOKEN_ROLZ) {
            ps->toks[cnt].age = (uint8_t)node->arg;
            ps->toks[cnt].arg = node->hist[17];
        }
        total += (uint32_t)node->len;
        cnt++;
        nid = node->pred;
    }
    if (total != endpoint) {
        lolz_fail(c, LOLY_ERR_INTERNAL,
                         "parser path length mismatch");
        return -1;
    }
    {
        uint32_t a = 0u;
        uint32_t b = cnt;
        while (a < b) {
            lolz_enc_tok t;
            b--;
            t = ps->toks[a];
            ps->toks[a] = ps->toks[b];
            ps->toks[b] = t;
            a++;
        }
    }
    ps->tok_count = cnt;
    ps->tok_pos = 0u;
    return 1;
}

/* ------------------------------------------------------------------------- */
/* Public parser API                                                         */
/* ------------------------------------------------------------------------- */

int lolz_enc_parser_init(lolz_enc_matcher *m, int mode, uint32_t paths,
                         uint32_t oh, uint32_t os_exp, uint32_t long_skip,
                         int match_lens_short)
{
    if (m == NULL) {
        return 0;
    }
    m->parser_mode = mode;
    m->parser_paths = paths;
    m->parser_oh = oh;
    m->parser_os = os_exp;
    m->parser_long_skip = long_skip;
    m->parser_short_lens = match_lens_short ? 1 : 0;
    if (m->parser != NULL) {
        m->parser->tok_count = 0u;
        m->parser->tok_pos = 0u;
    }
    return 1;
}

void lolz_enc_parser_reset(lolz_enc_matcher *m)
{
    if (m != NULL && m->parser != NULL) {
        m->parser->tok_count = 0u;
        m->parser->tok_pos = 0u;
    }
}

void lolz_enc_parser_free(lolz_enc_matcher *m)
{
    struct lolz_enc_parser *ps;
    if (m == NULL) {
        return;
    }
    ps = m->parser;
    if (ps == NULL) {
        return;
    }
    free(ps->rows);
    free(ps->rowcnt);
    free(ps->nodes);
    free(ps->toks);
    free(ps);
    m->parser = NULL;
}

/*
 * Greedy/lazy modes: replace their choice (kind, len, arg) by a rolz match
 * when that saves more, valuing each byte covered at what the current byte
 * would cost as a literal.
 */
static int greedy_rolz(const lolz_enc_state *st, lolz_enc_matcher *m,
                       int typ, size_t rel, int lit_state, int kind,
                       uint32_t *len_out, uint64_t *arg_out)
{
    lolz_enc_rcand rcands[LOLZ_ENC_ROLZ_MAX_CANDS];
    const uint8_t *data = m->data;
    size_t pos = m->chunk_start + rel;
    size_t remaining = (m->chunk_end > pos) ? (m->chunk_end - pos) : 0u;
    uint32_t mc[16];
    uint32_t ctx;
    uint32_t rep0s;
    uint32_t cp;
    uint8_t last;
    int64_t lit;
    int64_t best = 0;
    int64_t ridx;
    int n;
    int i;

    if (m->no_lz || remaining < 2u) {
        return kind;
    }
    n = lolz_enc_rolz_candidates(m->rolz, &st->rolz_codes, data, pos,
                                 remaining, (uint64_t)m->dict_bytes, rcands);
    if (n == 0) {
        return kind;
    }
    ctx = parser_ctx_at(st, typ, rel);
    last = (pos > 0u) ? data[pos - 1u] : 0u;
    ridx = (int64_t)pos - (int64_t)st->hist[0] - 1;
    rep0s = (ridx >= 0) ? (uint32_t)data[ridx] : 0u;
    memset(mc, 0, sizeof(mc));
    lit = (int64_t)lolz_enc_price_literal(st, ctx, lit_state, last, rep0s,
                                          data[pos]);
    if (kind == 1) {
        uint32_t pr = lolz_enc_price_new_match(st, ctx, lit_state, last,
                                               rep0s, st->hist[0], *len_out,
                                               *arg_out, mc);
        best = lit * (int64_t)*len_out - (int64_t)pr;
    } else if (kind == 2) {
        uint32_t pr = lolz_enc_price_rep_match(st, ctx, lit_state, last,
                                               rep0s, st->hist[0], *len_out,
                                               (int)*arg_out,
                                               st->hist[*arg_out], mc);
        best = lit * (int64_t)*len_out - (int64_t)pr;
    }
    cp = price_rolz_class(st, ctx, lit_state, last, rep0s, st->hist[0], mc);
    for (i = 0; i < n; i++) {
        int64_t gain = lit * (int64_t)rcands[i].len - (int64_t)cp -
                       (int64_t)price_rolz_tail(st, ctx, lit_state,
                                                rcands[i].len, rcands[i].u);
        if (gain > best) {
            best = gain;
            kind = LOLZ_ENC_TOKEN_ROLZ;
            *len_out = rcands[i].len;
            *arg_out = ((uint64_t)rcands[i].u << 32) | rcands[i].dm1;
        }
    }
    return kind;
}

int lolz_enc_parser_choose(lolz_enc_state *st, lolz_enc_matcher *m,
                           int typ, size_t rel, int lit_state,
                           uint32_t *len_out, uint64_t *arg_out,
                           lolz_ctx *c)
{
    uint32_t len = 0u;
    uint64_t arg = 0u;
    int kind;

    if (m == NULL) {
        return 0;
    }
    if (m->no_lz) {
        return 0;
    }
    if (m->parser_mode == LOLZ_ENC_PARSER_GREEDY) {
        kind = lolz_enc_matcher_choose(m, rel, &len, &arg);
        if (m->rolz != NULL) {
            kind = greedy_rolz(st, m, typ, rel, lit_state, kind, &len, &arg);
        }
        if (kind != 0) {
            *len_out = len;
            *arg_out = arg;
        }
        return kind;
    }
    if (m->parser_mode == LOLZ_ENC_PARSER_LAZY) {
        size_t total = (m->chunk_end > m->chunk_start) ?
                           (m->chunk_end - m->chunk_start) : 0u;
        kind = lolz_enc_matcher_choose(m, rel, &len, &arg);
        if (m->rolz != NULL) {
            kind = greedy_rolz(st, m, typ, rel, lit_state, kind, &len, &arg);
        }
        if (kind != 0 && rel + 1u < total) {
            uint32_t nlen = 0u;
            uint64_t narg = 0u;
            int nkind = lolz_enc_matcher_choose(m, rel + 1u, &nlen, &narg);
            if (nkind != 0 && nlen > len) {
                return 0;
            }
        }
        if (kind == 0) {
            return 0;
        }
        *len_out = len;
        *arg_out = arg;
        return kind;
    }
    /* Optimal parser (mode 2; AUTO is resolved at stream level). */
    if (m->parser == NULL) {
        m->parser = (struct lolz_enc_parser *)malloc(
            sizeof(struct lolz_enc_parser));
        if (m->parser == NULL) {
            (void)lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            return -1;
        }
        memset(m->parser, 0, sizeof(struct lolz_enc_parser));
    }
    if (m->parser->tok_pos >= m->parser->tok_count) {
        int r = parser_plan(st, m, typ, rel, lit_state, c);
        if (r < 0) {
            return -1;
        }
        if (r == 0 || m->parser->tok_count == 0u) {
            return 0;
        }
    }
    {
        lolz_enc_tok tok = m->parser->toks[m->parser->tok_pos++];
        if (tok.kind == LOLZ_ENC_TOKEN_LITERAL) {
            return 0;
        }
        *len_out = (uint32_t)tok.len;
        *arg_out = (uint64_t)tok.arg;
        if (tok.kind == LOLZ_ENC_TOKEN_ROLZ) {
            *arg_out |= (uint64_t)tok.age << 32;
        }
        return (int)tok.kind;
    }
}
