/* SPDX-License-Identifier: MIT */
/* Literals, matches and reduced-offset matches (format sections 7 - 9). */
#include "state.h"

static const uint8_t len_extra[16] = {3,3,3,3,3,4,4,4,5,5,6,7,8,9,10,11};
static const uint16_t len_base[16] =
    {0,8,16,24,32,40,56,72,88,120,152,216,344,600,1112,2136};
static const uint8_t slot_extra[31] = {5,5,5,6,7,8,9,10,11,12,13,14,15,16,17,18,
    5,6,7,19,20,21,22,23,24,25,26,27,28,29,30};

/* the sum of 2^slot_extra[i] over the slots before this one */
static const uint32_t slot_base[31] = {
    0x00000000, 0x00000020, 0x00000040, 0x00000060, 0x000000a0, 0x00000120,
    0x00000220, 0x00000420, 0x00000820, 0x00001020, 0x00002020, 0x00004020,
    0x00008020, 0x00010020, 0x00020020, 0x00040020, 0x00080020, 0x00080040,
    0x00080080, 0x00080100, 0x00100100, 0x00200100, 0x00400100, 0x00800100,
    0x01000100, 0x02000100, 0x04000100, 0x08000100, 0x10000100, 0x20000100,
    0x40000100
};

static const uint8_t age_byte[256] = {
#include "agebyte.inc"
};

void lz_model_init(lz_model *m)
{
    unsigned i;

    INIT_CELLS(m->is_match, 8192);
    INIT_CELLS(m->is_struct, 8192);
    INIT_SYM(m->hi_a, 16);
    INIT_SYM(m->hi_b, 16);
    INIT_SYM(m->lo_a, 16);
    INIT_SYM(m->lo_b, 16);
    INIT_CELLS(m->w_hi, 32768);
    INIT_CELLS(m->w_lo, 32768);
    INIT_SYM(m->kind_a, 16);
    INIT_SYM(m->kind_b, 16);
    INIT_CELLS(m->kind_w, 32768);
    INIT_SYM(m->short_hi, 8);
    INIT_SYM(m->short_lo, 8);
    for (i = 0; i < 2; i++) {
        INIT_SYM(m->dist[i].slot, 16);
        INIT_SYM(m->dist[i].slot_b, 16);
        INIT_SYM(m->dist[i].slot_ext, 16);
        INIT_SYM(m->dist[i].mid, 16);
        INIT_SYM(m->dist[i].low, 16);
        INIT_CELLS(m->dist[i].slot_w, 32768);
        INIT_CELLS(m->dist[i].par, 8192);
    }
    INIT_CELLS(m->len23, 8192);
    INIT_SYM(m->far_len1, 16);
    INIT_SYM(m->far_len2, 16);
    INIT_SYM(m->older, 16);
    INIT_SYM(m->re_len, 8);
    INIT_SYM(m->re_len1, 16);
    INIT_SYM(m->re_len2, 16);
    INIT_SYM(m->ro_len1, 16);
    INIT_SYM(m->ro_len2, 16);
    INIT_SYM(m->ro_slot, 16);
    INIT_CELLS(m->ro_bits, 8192);
}

static inline uint32_t dist_back(const stream_state *st, uint32_t d)
{
    /* ring position d + 1 bytes before t */
    /* d is nearly always inside the ring: spare the division then */
    uint32_t k = d < st->dsize - 1 ? d + 1 :
                 (uint32_t)(((uint64_t)d + 1) % st->dsize);

    return st->t >= k ? st->t - k : st->t + st->dsize - k;
}

unsigned lz_literal(stream_state *st, rans *rc, unsigned c)
{
    lz_model *m = &st->lz;
    const header *hd = st->hd;
    unsigned ref = win_at(st, dist_back(st, st->H[0]));
    unsigned h, l, j, wsel = st->p >> (8 - hd->wsb);
    uint16_t *a = m->hi_a[c][ref >> (8 - hd->hrb)];

    if (hd->mix)
        h = rc_mix(rc, a, m->hi_b[c][st->p >> (8 - hd->hpb)],
                   &m->w_hi[wsel][c][st->s], 4, 6);
    else
        h = rc_sym(rc, a, 16, 4, 6);
    j = h != ref >> 4 ? h : 16 + (ref & 15);
    if (hd->mix)
        l = rc_mix(rc, m->lo_a[c][j], m->lo_b[c][st->p >> (8 - hd->llb)],
                   &m->w_lo[wsel][c][st->s], 8, 7);
    else
        l = rc_sym(rc, m->lo_a[c][j], 16, 8, 7);
    return 16 * h + l;
}

static unsigned len_code(rans *rc, uint16_t *g1, uint16_t *g2)
{
    unsigned a, b, e, v;

    a = rc_sym(rc, g1, 16, 4, 6);
    if (a < 8)
        return a;
    b = rc_sym(rc, g2, 16, 4, 6);
    e = len_extra[b];
    v = a + len_base[b];
    if (e > 3)
        v += 8 * rc_plain(rc, e - 3);
    return v;
}

static uint32_t coded_distance(stream_state *st, rans *rc, unsigned set)
{
    lz_model *mo = &st->lz;
    unsigned slot, e, m = 0, q, b;
    uint32_t d;

    if (st->hd->mix)
        slot = rc_mix(rc, mo->dist[set].slot,
                      mo->dist[set].slot_b[bitlen(st->H[0])],
                      &mo->dist[set].slot_w[st->s], 2, 5);
    else
        slot = rc_sym(rc, mo->dist[set].slot, 16, 2, 5);
    if (set == 1 && slot == 15)
        slot = 15 + rc_sym(rc, mo->dist[set].slot_ext, 16, 2, 5);
    e = slot_extra[slot];
    d = slot_base[slot];
    if (e >= 6) {
        m = rc_sym(rc, mo->dist[set].mid[slot], 16, 4, 6);
        d += (uint32_t)m << (e < 9 ? 5 : e - 4);
        if (e >= 10)
            d += rc_plain(rc, e - 9) << 5;
    }
    q = rc_sym(rc, mo->dist[set].low[m][slot], 16, 8, 7);
    b = rc_bit(rc, &mo->dist[set].par[m][slot], 14, 5);
    return d + 2 * q + b;
}

static void dist_insert(stream_state *st, uint32_t d)
{
    memmove(st->H + 18, st->H + 17, 4 * sizeof(st->H[0]));
    st->H[17] = d;
}

static uint32_t dist_raise(stream_state *st, unsigned i)
{
    uint32_t *H = st->H, d = H[i];

    if (i == 0)
        return d;
    if (i <= 16) {
        memmove(H + 1, H, i * sizeof(H[0]));
    } else {
        memmove(H + 1, H, 16 * sizeof(H[0]));
        memmove(H + i, H + i + 1, (21 - i) * sizeof(H[0]));
        H[21] = st->mask > 7 ? st->mask : 7;
    }
    H[0] = d;
    return d;
}

/*
 * The same as len >= 1 times "output W[src], advance src", when neither range
 * crosses the end of the ring and there are no reduced-offset lists to feed.
 */
static void copy_within(stream_state *st, uint32_t src, uint32_t len)
{
    uint8_t *to = st->win + st->t;
    const uint8_t *from = st->win + src;

    if (src >= st->t) {
        memmove(to, from, len);     /* the source stays ahead */
    } else {
        /* a source that runs into the output repeats with that period */
        size_t left = len, step = st->t - src;
        uint8_t *q = to;

        while (left > step) {
            memcpy(q, from, step);
            q += step;
            left -= step;
            step = (size_t)(q - from);
        }
        memcpy(q, from, left);
    }
    st->p = to[len - 1];
    st->t += len;
    if (st->t == st->dsize)
        st->t = 0;
    st->T += len;
}

/* Copy "len" bytes from distance d + 1, with the extra stored bytes of 8.7. */
static void copy_match(stream_state *st, uint32_t d, unsigned len)
{
    uint32_t src = dist_back(st, d), t0 = st->t;
    uint8_t extra[16];
    unsigned i, j, w = 0;

    if ((uint64_t)len > st->A - st->n)
        lz_fail(st->rx, LZDEC_E_CORRUPT, "match runs past the chunk");
    if (!st->hd->rz) {
        uint32_t tl = t0 & 0xffffff, sl = src & 0xffffff;

        if (d >= tl && (uint64_t)sl + len > 0x1000000) {
            uint32_t k = 0x1000000 - sl;

            w = (k + 15) / 16 * 16;
            if (w <= len || w - len > sizeof(extra))
                w = 0;
            for (j = len; j < w; j++)
                extra[j - len] = (uint64_t)src + j < st->dsize ?
                                 win_at(st, src + j) : 0;
        }
    }
    win_reserve(st, (uint64_t)t0 + (w > len ? w : len));
    if (!st->ro_buf && len <= st->dsize - t0 && src < st->cap &&
        len <= st->cap - src) {
        copy_within(st, src, len);
    } else {
        for (i = 0; i < len; i++) {
            unsigned b = win_at(st, src);

            if (++src == st->dsize)
                src = 0;
            put_byte(st, b, 1);
        }
    }
    for (j = len; j < w; j++)
        if ((uint64_t)t0 + j < st->dsize)
            st->win[t0 + j] = extra[j - len];
    st->n += len;
}

static void ro_match(stream_state *st, rans *rc, unsigned c)
{
    lz_model *m = &st->lz;
    unsigned K = age_byte[st->hd->age], count = K % 32, widest = (K >> 5) + 8;
    unsigned len, slot, base = 0, nb = 0, width = 1, have = 1, node, i, age;
    unsigned bases[16], bits[16];
    uint32_t q, d, pos;

    len = len_code(rc, m->ro_len1[c][st->s], m->ro_len2);
    slot = rc_sym(rc, m->ro_slot[bitlen(len) < 7 ? bitlen(len) : 7], 16, 2, 5);
    bases[0] = 0;
    bits[0] = 0;
    while (have < 16) {
        for (i = 0; i < count && have < 16; i++, have++) {
            bases[have] = bases[have - 1] + (1u << bits[have - 1]);
            bits[have] = width;
        }
        if (width < widest) {
            count = count > 2 ? count - 1 : 1;
            width++;
        }
    }
    base = bases[slot];
    nb = bits[slot];
    node = 1;
    for (i = 0; i < nb; i++)
        node = 2 * node + rc_bit(rc, &m->ro_bits[(base + node) & 511], 14, 5);
    age = base + (node & ((1u << nb) - 1));
    if (age >= st->ro_count[st->p])
        lz_fail(st->rx, LZDEC_E_CORRUPT, "reduced-offset entry does not exist");
    pos = st->ro_head[st->p] + st->ro_cap - 1 - age;
    if (pos >= st->ro_cap)
        pos -= st->ro_cap;
    q = st->ro_buf[(size_t)st->p * st->ro_cap + pos];
    d = st->t > q ? st->t - q - 1 : st->t + st->dsize - q - 1;
    dist_insert(st, d);
    copy_match(st, d, len + 2);
}

void lz_match(stream_state *st, rans *rc, unsigned c)
{
    lz_model *m = &st->lz;
    const header *hd = st->hd;
    unsigned k, len, s = st->s;
    uint32_t d;

    if (hd->mix) {
        unsigned ref = win_at(st, dist_back(st, st->H[0]));
        unsigned flat = 32 * (ref >> (8 - hd->mkb)) + bitlen(st->H[0]);

        k = rc_mix(rc, m->kind_a[c][s], m->kind_b[flat],
                   &m->kind_w[st->p >> (8 - hd->wsb)][s], 4, 6);
    } else {
        k = rc_sym(rc, m->kind_a[c][s], 16, 4, 6);
    }

    if (k == 0) {
        copy_match(st, st->H[0], 1);
        st->s = s < 10 || s == 15 ? 12 : 14;
        return;
    }
    if (k == 1) {
        unsigned u = rc_sym(rc, m->short_hi[c], 8, 8, 6);
        unsigned v = rc_sym(rc, m->short_lo[c][s > 9][u], 8, 16, 7);

        d = 8 * u + v;
        dist_insert(st, d);
        copy_match(st, d, 2);
    } else if (k == 2 || k == 3) {
        unsigned g4, z = s == 0;

        d = coded_distance(st, rc, k - 2);
        g4 = bitlen(d) / 4;
        if (k == 2) {
            len = 3 + rc_bit(rc, &m->len23[16 * c + z + 2 * g4], 14, 5);
        } else {
            len = 5 + len_code(rc, m->far_len1[c][2 * g4 + z], m->far_len2[g4]);
        }
        dist_insert(st, d);
        copy_match(st, d, len);
    } else if (k <= 10) {
        static const uint8_t slot_of[6] = {0, 1, 2, 3, 17, 18};
        unsigned i, f, u;

        if (k < 10) {
            i = slot_of[k - 4];
        } else {
            u = rc_sym(rc, m->older[c][s], 16, 4, 6);
            i = u < 13 ? u + 4 : u + 6;
        }
        f = i != 0;
        d = dist_raise(st, i);
        u = rc_sym(rc, m->re_len[c][s][f], 8, 16, 7);
        len = u + 3;
        if (u == 7)
            len = 10 + len_code(rc, m->re_len1[c][s][f], m->re_len2[f]);
        copy_match(st, d, len);
    } else if (k == 11) {
        if (!hd->rz)
            lz_fail(st->rx, LZDEC_E_CORRUPT, "reduced-offset match with RZ = 0");
        ro_match(st, rc, c);
    } else {
        d = dist_raise(st, k - 12);
        copy_match(st, d, 2);
    }
    if (k <= 3 || k == 11)
        st->s = s < 10 || s == 15 ? 10 : 13;
    else
        st->s = s < 10 || s == 15 ? 11 : 14;
}
