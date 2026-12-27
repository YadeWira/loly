/* SPDX-License-Identifier: MIT */
/* Block texture tokens (format sections 10 - 15). */
#include "state.h"

void tex_model_init(tex_model *m)
{
    unsigned i, j;

    INIT_SYM(m->nb0, 7);
    INIT_SYM(m->nb1, 7);
    INIT_SYM(m->pl0, 8);
    INIT_SYM(m->pl1, 8);
    INIT_SYM(m->bf_b0, 32);
    INIT_SYM(m->bf_b1, 32);
    INIT_SYM(m->bf_r0, 32);
    INIT_SYM(m->bf_r1, 32);
    INIT_SYM(m->bf_h0, 8);
    INIT_SYM(m->bf_h1, 8);
    INIT_SYM(m->bf_l0, 8);
    INIT_SYM(m->bf_l1, 8);
    INIT_SYM(m->rf_r0, 32);
    INIT_SYM(m->rf_r1, 32);
    INIT_SYM(m->rf_b0, 32);
    INIT_SYM(m->rf_b1, 32);
    INIT_SYM(m->rf_h0, 8);
    INIT_SYM(m->rf_h1, 8);
    INIT_SYM(m->rf_l0, 8);
    INIT_SYM(m->rf_l1, 8);
    for (i = 0; i < 8; i++)
        for (j = 0; j < 2; j++)
            INIT_SYM(m->ci[i][j], 4);
    INIT_SYM(m->nib, 16);
    INIT_SYM(m->v0n, 9);
    INIT_CELLS(m->v0b, 8192);
    INIT_CELLS(m->v1g, 16384);
    INIT_CELLS(m->v2g, 16384);
    INIT_SYM(m->v1a, 16);
    INIT_SYM(m->v1b, 16);
    INIT_SYM(m->v1c, 16);
    INIT_SYM(m->v1d, 16);
    INIT_SYM(m->v2a, 16);
    INIT_SYM(m->v2b, 16);
    INIT_SYM(m->v2c, 16);
    INIT_SYM(m->v2d, 16);
    INIT_SYM(m->v3a, 16);
    INIT_SYM(m->v3b, 16);
    INIT_SYM(m->v3c, 16);
    INIT_SYM(m->v3d, 16);
    for (i = 0; i < 8; i++)
        INIT_SYM(m->ai[i], 8);
}

void selector_update(selector *sel, const uint32_t *price, unsigned count,
                     unsigned lim)
{
    unsigned best = 0, i, w;

    for (i = 1; i < count; i++)
        if (price[i] < price[best])
            best = i;
    if (best == sel->v) {
        sel->w >>= 2;
        return;
    }
    w = sel->w + ((price[sel->v] - price[best]) >> 1);
    if (w > 8191)
        w = 8191;
    if (w >= lim) {
        sel->v = best;
        sel->w = w >> 3;
    } else {
        sel->w = w;
    }
}

/* ---- colour endpoints ---------------------------------------------------- */

typedef struct {
    unsigned b, g, r;
} rgb;

typedef struct {
    rgb L0, L1, emax, emin;
} colour_ctx;

static unsigned word_at(const stream_state *st, int64_t pos)
{
    return ring_at(st, pos) | ring_at(st, pos + 1) << 8;
}

static uint32_t dword_at(const stream_state *st, int64_t pos)
{
    return word_at(st, pos) | (uint32_t)word_at(st, pos + 2) << 16;
}

static uint32_t expand(unsigned w)
{
    return (w & 31) | (uint32_t)((w >> 5) & 63) << 8 | (uint32_t)(w >> 11) << 16;
}

static rgb fields(uint32_t e)
{
    rgb c = {e & 255, (e >> 8) & 255, (e >> 16) & 255};

    return c;
}

static uint32_t third(uint32_t v)
{
    uint32_t out = 0;
    unsigned i;

    for (i = 0; i < 24; i += 8)
        out |= ((86 * ((v >> i) & 255)) >> 8) << i;
    return out;
}

static void palette(uint32_t e0, uint32_t e1, uint32_t *e)
{
    e[0] = e0;
    e[1] = e1;
    if (e0 > e1) {
        e[2] = third(2 * e0 + e1);
        e[3] = third(e0 + 2 * e1);
    } else {
        e[2] = ((e0 + e1) >> 1) & 0x1F3F1F;
        e[3] = 0;
    }
}

static void colour_neighbourhood(const stream_state *st, colour_ctx *cx)
{
    int64_t prev = (int64_t)st->t - st->mask - 1;
    uint32_t l0 = expand(word_at(st, prev)), l1 = expand(word_at(st, prev + 2));

    cx->L0 = fields(l0);
    cx->L1 = fields(l1);
    cx->emax = cx->L0;
    cx->emin = cx->L1;
    if (st->rho) {
        int64_t up = (int64_t)st->t - st->rm;
        uint32_t I = dword_at(st, prev + 4), J = dword_at(st, up + 4);
        uint32_t pl[4], pa[4], e[8], hi, lo;
        unsigned i;

        palette(l0, l1, pl);
        palette(expand(word_at(st, up)), expand(word_at(st, up + 2)), pa);
        for (i = 0; i < 4; i++) {
            e[i] = pl[(I >> (2 * (4 * i + 3))) & 3];
            e[4 + i] = pa[(J >> (2 * (12 + i))) & 3];
        }
        hi = lo = e[0];
        for (i = 1; i < 8; i++) {
            if ((e[i] & 0xffff) > (hi & 0xffff))
                hi = e[i];
            if ((e[i] & 0xffff) < (lo & 0xffff))
                lo = e[i];
        }
        cx->emax = fields(hi);
        cx->emin = fields(lo);
    }
}

static unsigned far_diff(unsigned x, unsigned y)
{
    unsigned q = (x - y) & 255;

    return q < 128 ? q : 255 - q;
}

/* zig code of value - pred wrapped to a field of "width" bits */
static unsigned field_zig(unsigned value, unsigned pred, unsigned width)
{
    int m = 1 << width;
    int d = (int)((value - pred) & (unsigned)(m - 1));

    if (d >= m / 2)
        d -= m;
    return zig8(d);
}

/* Variant 0: out[] is read when replaying and written when decoding. */
static void colour_diff(stream_state *st, coder *k, const colour_ctx *cx, rgb *out)
{
    tex_model *m = &st->tex;
    unsigned ka = bitlen(far_diff(cx->L0.b, cx->L1.b) |
                         far_diff(cx->L0.g, cx->L1.g) |
                         far_diff(cx->L0.r, cx->L1.r));
    unsigned kb = bitlen(far_diff(cx->emax.g, cx->emin.g));
    unsigned kg = bitlen((cx->emax.g + cx->emin.g) >> 1);
    unsigned first = 0, e;

    for (e = 0; e < 2; e++) {
        const rgb *pred = e ? &cx->emin : &cx->emax;
        unsigned nb = 0, nr = 0, ng = 0, len, j, prev = 0;
        uint16_t *cnt = e ? m->nb1[first][kg][ka][kb] : m->nb0[kg][ka][kb];

        if (k->replay) {
            nb = field_zig(out[e].b, pred->b, 5);
            ng = field_zig(out[e].g, pred->g, 6);
            nr = field_zig(out[e].r, pred->r, 5);
        }
        len = co_sym(k, cnt, 7, 9, 6, bitlen(nb | ng | nr));
        if (!e)
            first = len;
        if (!k->replay)
            nb = ng = nr = 0;
        for (j = 0; j < len; j++) {
            unsigned sh = len - 1 - j, y;

            y = ((nb >> sh) & 1) << 2 | ((ng >> sh) & 1) << 1 | ((nr >> sh) & 1);
            y = co_sym(k, e ? m->pl1[len - 1][j][prev] : m->pl0[len - 1][j][prev],
                       8, 8, 6, y);
            prev = y;
            if (!k->replay) {
                nb = 2 * nb + (y >> 2);
                ng = 2 * ng + ((y >> 1) & 1);
                nr = 2 * nr + (y & 1);
            }
        }
        if (!k->replay) {
            out[e].b = (unsigned)((int)pred->b + unzig(nb)) & 31;
            out[e].g = (unsigned)((int)pred->g + unzig(ng)) & 63;
            out[e].r = (unsigned)((int)pred->r + unzig(nr)) & 31;
        }
    }
}

static void colour_blue_first(stream_state *st, coder *k, const colour_ctx *cx,
                              rgb *out)
{
    tex_model *m = &st->tex;
    unsigned xa = bitlen((cx->emax.r + cx->emin.r) >> 1), xb = bitlen(cx->L0.b);
    unsigned e;

    for (e = 0; e < 2; e++) {
        rgb *c = &out[e];
        unsigned b, gh, gl, g, r;

        b = co_sym(k, e ? m->bf_b1[cx->L1.b] : m->bf_b0[xb][xa], 32, 4, 7, c->b);
        gh = co_sym(k, e ? m->bf_h1[b] : m->bf_h0[b], 8, 8, 6, c->g >> 3);
        gl = co_sym(k, e ? m->bf_l1[gh][b] : m->bf_l0[gh][b], 8, 8, 6, c->g & 7);
        g = 8 * gh + gl;
        r = co_sym(k, e ? m->bf_r1[b][g] : m->bf_r0[b][g], 32, 4, 7, c->r);
        c->b = b;
        c->g = g;
        c->r = r;
    }
}

static void colour_red_first(stream_state *st, coder *k, const colour_ctx *cx,
                             rgb *out)
{
    tex_model *m = &st->tex;
    unsigned e;

    for (e = 0; e < 2; e++) {
        rgb *c = &out[e];
        unsigned b, gh, gl, g, r;
        uint16_t *rd = e ? m->rf_r1[cx->L1.r]
                         : m->rf_r0[cx->L0.r][(cx->emax.r + cx->emin.r) >> 2];

        r = co_sym(k, rd, 32, 4, 7, c->r);
        gh = co_sym(k, e ? m->rf_h1[r] : m->rf_h0[r], 8, 8, 6, c->g >> 3);
        gl = co_sym(k, e ? m->rf_l1[gh][r] : m->rf_l0[gh][r], 8, 8, 6, c->g & 7);
        g = 8 * gh + gl;
        b = co_sym(k, e ? m->rf_b1[r][g] : m->rf_b0[r][g], 32, 4, 7, c->b);
        c->b = b;
        c->g = g;
        c->r = r;
    }
}

static void colour_variant(stream_state *st, coder *k, unsigned v,
                           const colour_ctx *cx, rgb *out)
{
    if (v == 0)
        colour_diff(st, k, cx, out);
    else if (v == 1)
        colour_blue_first(st, k, cx, out);
    else
        colour_red_first(st, k, cx, out);
}

unsigned tok_colour_ends(stream_state *st, rans *rc)
{
    colour_ctx cx;
    rgb out[2] = {{0, 0, 0}, {0, 0, 0}};
    coder k = {rc, 0, 0, st->rx->qtab};
    unsigned adaptive = st->hd->cev == 3;
    unsigned v = adaptive ? st->sel_colour.v : st->hd->cev, i;
    uint32_t price[3];

    colour_neighbourhood(st, &cx);
    colour_variant(st, &k, v, &cx, out);
    if (adaptive) {
        price[v] = k.price;
        k.replay = 1;
        for (i = 0; i < 3; i++) {
            if (i == v)
                continue;
            k.price = 0;
            colour_variant(st, &k, i, &cx, out);
            price[i] = k.price;
        }
        selector_update(&st->sel_colour, price, 3, 3500);
    }
    for (i = 0; i < 2; i++) {
        unsigned w = out[i].r << 11 | out[i].g << 5 | out[i].b;

        put_byte(st, w & 255, 1);
        put_byte(st, w >> 8, 1);
    }
    return 4;
}

/* ---- colour indices ------------------------------------------------------ */

static void green_palette(unsigned c0, unsigned c1, int *G)
{
    int g0 = (int)((c0 >> 5) & 63), g1 = (int)((c1 >> 5) & 63);

    G[0] = g0;
    G[1] = g1;
    if (c1 < c0) {
        G[2] = (86 * (2 * g0 + g1)) >> 8;
        G[3] = (86 * (g0 + 2 * g1)) >> 8;
    } else {
        G[2] = (g0 + g1) >> 1;
        G[3] = 0;
    }
}

static unsigned nearest(const int *V, unsigned count, int v)
{
    unsigned i, best = 0;

    for (i = 1; i < count; i++)
        if (iabs(V[i] - v) < iabs(V[best] - v))
            best = i;
    return best;
}

unsigned tok_colour_indices(stream_state *st, rans *rc)
{
    static const uint8_t ranks[2][2][4] = {
        /* c1 >= c0 */ {{3, 1, 2, 0}, {1, 3, 2, 0}},
        /* c1 < c0  */ {{3, 0, 2, 1}, {0, 3, 1, 2}},
    };
    int64_t t = st->t, left = t - st->mask - 5, up = t - 4 - (int64_t)st->rm;
    unsigned c0 = word_at(st, t - 4), c1 = word_at(st, t - 2);
    unsigned kf = c1 < c0, i, x[16];
    int G[4], LG[4], UG[4], l[4], u[4] = {0, 0, 0, 0};
    const uint8_t *rank;
    uint32_t I, out = 0;

    green_palette(c0, c1, G);
    green_palette(word_at(st, left), word_at(st, left + 2), LG);
    I = dword_at(st, left + 4);
    for (i = 0; i < 4; i++)
        l[i] = LG[(I >> (2 * (4 * i + 3))) & 3];
    if (st->rho) {
        green_palette(word_at(st, up), word_at(st, up + 2), UG);
        I = dword_at(st, up + 4);
        for (i = 0; i < 4; i++)
            u[i] = UG[(I >> (2 * (12 + i))) & 3];
    }
    rank = ranks[kf][G[0] < G[1]];

    for (i = 0; i < 16; i++) {
        unsigned ctx, col = i & 3, row = i >> 2;
        uint16_t *obj;
#define COLL st->tex.ci[bitlen((unsigned)iabs(G[0] - G[1]))][kf]

        if (i == 0) {
            obj = COLL.px0[nearest(G, 4, l[0])];
        } else if (row == 0) {
            ctx = nearest(G, 4, med(G[x[i - 1]], u[col], u[col - 1]));
            obj = COLL.top[x[i - 1]][ctx];
        } else if (col == 0) {
            ctx = nearest(G, 4, med(l[row], G[x[i - 4]], l[row - 1]));
            obj = COLL.edge[x[i - 4]][ctx];
        } else {
            ctx = (unsigned)med(rank[x[i - 1]], rank[x[i - 4]], rank[x[i - 5]]);
            obj = COLL.inner[ctx][x[i - 5]][x[i - 4]][x[i - 1]];
        }
#undef COLL
        x[i] = rc_sym(rc, obj, 4, 32, 7);
        out |= (uint32_t)x[i] << (2 * i);
    }
    for (i = 0; i < 4; i++)
        put_byte(st, (out >> (8 * i)) & 255, 1);
    return 4;
}

/* ---- 4-bit alpha --------------------------------------------------------- */

unsigned tok_alpha4(stream_state *st, rans *rc)
{
    int64_t prev = (int64_t)st->t - 16, up = (int64_t)st->t - st->rm;
    unsigned left[4], above[4] = {0, 0, 0, 0}, a[16], i;

    for (i = 0; i < 4; i++)
        left[i] = ring_at(st, prev + ((4 * i + 3) >> 1)) >> 4;
    if (st->rho)
        for (i = 0; i < 4; i++)
            above[i] = (ring_at(st, up + 6 + (i >> 1)) >> (4 * (i & 1))) & 15;

    for (i = 0; i < 16; i++) {
        unsigned col = i & 3, row = i >> 2;
        unsigned l = col ? a[i - 1] : left[row];
        unsigned u = row ? a[i - 4] : above[col];
        unsigned ul;

        if (i == 0)
            ul = l;
        else if (col == 0)
            ul = left[row - 1];
        else if (row == 0)
            ul = above[col - 1];
        else
            ul = a[i - 5];
        a[i] = rc_sym(rc, st->tex.nib[l][u][ul], 16, 4, 6);
    }
    for (i = 0; i < 8; i++)
        put_byte(st, a[2 * i] | a[2 * i + 1] << 4, 1);
    return 8;
}

/* ---- alpha endpoints ----------------------------------------------------- */

static void alpha_palette(unsigned x, unsigned y, int *v)
{
    int a = (int)x, b = (int)y, j;

    v[0] = a;
    v[1] = b;
    if (a > b) {
        for (j = 2; j < 8; j++)
            v[j] = (36 * ((8 - j) * a + (j - 1) * b)) >> 8;
    } else {
        for (j = 2; j < 6; j++)
            v[j] = (51 * ((6 - j) * a + (j - 1) * b)) >> 8;
        v[6] = 0;
        v[7] = 255;
    }
}

/* Values of all 16 pixels of the alpha block at "pos" in its own palette. */
static void alpha_values(const stream_state *st, int64_t pos, int *out)
{
    int v[8];
    uint64_t bits = 0;
    unsigned i;

    alpha_palette(ring_at(st, pos), ring_at(st, pos + 1), v);
    for (i = 0; i < 6; i++)
        bits |= (uint64_t)ring_at(st, pos + 2 + i) << (8 * i);
    for (i = 0; i < 16; i++)
        out[i] = v[(bits >> (3 * i)) & 7];
}

typedef struct {
    int La, Lb, Ua, Ub, Hi, Lo;
} alpha_ctx;

static void alpha_neighbourhood(const stream_state *st, alpha_ctx *cx)
{
    int64_t prev = (int64_t)st->t - 16, up = (int64_t)st->t - st->rm;

    cx->La = (int)ring_at(st, prev);
    cx->Lb = (int)ring_at(st, prev + 1);
    cx->Ua = cx->La;
    cx->Ub = cx->Lb;
    cx->Hi = cx->La;
    cx->Lo = cx->Lb;
    if (st->rho) {
        int l[16], u[16], e[8];
        unsigned i;

        cx->Ua = (int)ring_at(st, up);
        cx->Ub = (int)ring_at(st, up + 1);
        alpha_values(st, prev, l);
        alpha_values(st, up, u);
        e[0] = l[15];
        e[1] = l[3];
        e[2] = l[7];
        e[3] = l[11];
        for (i = 0; i < 4; i++)
            e[4 + i] = u[12 + i];
        cx->Hi = cx->Lo = e[0];
        for (i = 1; i < 8; i++) {
            if (e[i] > cx->Hi)
                cx->Hi = e[i];
            if (e[i] < cx->Lo)
                cx->Lo = e[i];
        }
    }
}

/* o[0], o[1] are read when replaying and written when decoding. */
static void alpha_v0(stream_state *st, coder *k, const alpha_ctx *cx, int *o)
{
    tex_model *m = &st->tex;
    unsigned j1 = bitlen((unsigned)((iabs(cx->Ua - cx->Ub) +
                                     iabs(cx->La - cx->Lb)) >> 1) & 255);
    unsigned j2 = bitlen((unsigned)iabs(cx->Hi - cx->Lo));
    unsigned ya = 0, yb = 0, len, level, node = 0;

    if (k->replay) {
        ya = zig8(int8_of(o[0] - cx->Hi));
        yb = zig8(int8_of(o[1] - cx->Lo));
    }
    len = co_sym(k, m->v0n[j1][j2], 9, 7, 6, bitlen(ya | yb));
    for (level = 0; level < len; level++) {
        uint16_t *cells = m->v0b[j2][len - 1][level][node];
        unsigned sh = len - 1 - level, a, b;

        a = co_bit(k, &cells[0], 14, 4, k->replay ? ya >> sh : 0);
        b = co_bit(k, &cells[1 + a], 14, 4, k->replay ? yb >> sh : 0);
        if (!k->replay) {
            ya = 2 * ya + a;
            yb = 2 * yb + b;
        }
        node = 2 * a + b;
    }
    if (!k->replay) {
        o[0] = (cx->Hi + unzig(ya)) & 255;
        o[1] = (cx->Lo + unzig(yb)) & 255;
    }
}

#define SYM16(k, obj, given) co_sym((k), (obj), 16, 8, 7, (given))

static void alpha_v1(stream_state *st, coder *k, const alpha_ctx *cx, int *o)
{
    tex_model *m = &st->tex;
    unsigned S = (unsigned)(iabs(cx->La - cx->Lb) + iabs(cx->Ua - cx->Ub));
    unsigned kk = 4 * (unsigned)((cx->Hi + cx->Lo) >> 3) + (S >> 7);
    int sum = o[0] + o[1], delta = o[0] - o[1];
    unsigned ad = (unsigned)iabs(delta);
    unsigned s1, s2, s3, s4, g, M, N;

    s1 = SYM16(k, m->v1a[kk], (unsigned)(sum >> 5) & 15);
    s2 = SYM16(k, m->v1b[s1][kk], (unsigned)(sum >> 1) & 15);
    M = 16 * s1 + s2;
    g = co_bit(k, &m->v1g[bitlen(S >> 2)][cx->La <= cx->Lb], 15, 6, delta <= 0);
    s3 = SYM16(k, m->v1c[M][g], (ad >> 4) & 15);
    s4 = SYM16(k, m->v1d[s3][M][g], ad & 15);
    N = 16 * s3 + s4;
    if (!k->replay) {
        delta = g ? -(int)N : (int)N;
        o[0] = (int)M + ((delta + 1) >> 1);
        o[1] = o[0] - delta;
    }
}

static void alpha_v2(stream_state *st, coder *k, const alpha_ctx *cx, int *o)
{
    tex_model *m = &st->tex;
    unsigned e = bitlen((unsigned)iabs(cx->La - cx->Lb));
    unsigned f = cx->La <= cx->Lb;
    unsigned h = bitlen((unsigned)(cx->Ua + cx->Ub) >> 2);
    unsigned j = (unsigned)(cx->Hi + cx->Lo) >> 5;
    int sum = o[0] + o[1], delta = o[0] - o[1];
    unsigned ad = (unsigned)iabs(delta);
    unsigned g, s1, s2, s3, s4, N, kk;

    g = co_bit(k, &m->v2g[e][f], 15, 6, delta <= 0);
    s1 = SYM16(k, m->v2a[e][h][g], (ad >> 4) & 15);
    s2 = SYM16(k, m->v2b[s1][e][h][g], ad & 15);
    N = 16 * s1 + s2;
    kk = bitlen(s1);
    s3 = SYM16(k, m->v2c[j][kk], (unsigned)(sum >> 5) & 15);
    s4 = SYM16(k, m->v2d[s3][j][kk], (unsigned)(sum >> 1) & 15);
    if (!k->replay) {
        delta = g ? -(int)N : (int)N;
        o[0] = (int)(16 * s3 + s4) + ((delta + 1) >> 1);
        o[1] = o[0] - delta;
    }
}

static void alpha_v3(stream_state *st, coder *k, const alpha_ctx *cx, int *o)
{
    tex_model *m = &st->tex;
    unsigned kf = bitlen((unsigned)cx->Lo), je = (unsigned)cx->Hi >> 2;
    unsigned jf = (unsigned)cx->Lo >> 2, k0, s1, s2, s3, s4, o0;

    if (kf > 7)
        kf = 7;
    s1 = SYM16(k, m->v3a[je][kf], (unsigned)(o[0] >> 4) & 15);
    s2 = SYM16(k, m->v3b[s1][je][kf], (unsigned)o[0] & 15);
    o0 = 16 * s1 + s2;
    k0 = bitlen(o0);
    if (k0 > 7)
        k0 = 7;
    s3 = SYM16(k, m->v3c[jf][k0], (unsigned)(o[1] >> 4) & 15);
    s4 = SYM16(k, m->v3d[s3][jf][k0], (unsigned)o[1] & 15);
    if (!k->replay) {
        o[0] = (int)o0;
        o[1] = (int)(16 * s3 + s4);
    }
}

static void alpha_variant(stream_state *st, coder *k, unsigned v,
                          const alpha_ctx *cx, int *o)
{
    if (v == 0)
        alpha_v0(st, k, cx, o);
    else if (v == 1)
        alpha_v1(st, k, cx, o);
    else if (v == 2)
        alpha_v2(st, k, cx, o);
    else
        alpha_v3(st, k, cx, o);
}

unsigned tok_alpha_ends(stream_state *st, rans *rc)
{
    alpha_ctx cx;
    int o[2] = {0, 0};
    coder k = {rc, 0, 0, st->rx->qtab};
    unsigned adaptive = st->hd->aev == 4;
    unsigned v = adaptive ? st->sel_alpha.v : st->hd->aev, i;
    uint32_t price[4];

    alpha_neighbourhood(st, &cx);
    alpha_variant(st, &k, v, &cx, o);
    if (adaptive) {
        price[v] = k.price;
        k.replay = 1;
        for (i = 0; i < 4; i++) {
            if (i == v)
                continue;
            k.price = 0;
            alpha_variant(st, &k, i, &cx, o);
            price[i] = k.price;
        }
        selector_update(&st->sel_alpha, price, 4, 4000);
    }
    put_byte(st, (unsigned)o[0] & 255, 1);
    put_byte(st, (unsigned)o[1] & 255, 1);
    return 2;
}

/* ---- alpha indices ------------------------------------------------------- */

unsigned tok_alpha_indices(stream_state *st, rans *rc)
{
    static const uint8_t ranks[2][8] = {
        {1, 6, 2, 3, 4, 5, 0, 7},       /* a <= b */
        {7, 0, 6, 5, 4, 3, 2, 1},       /* a > b */
    };
    uint32_t t0 = st->t;
    unsigned a = rd_R(st, t0, -2), b = rd_R(st, t0, -1);
    unsigned d = a > b ? a - b : b - a, q = bitlen(d), i, x[16];
    int V[8], vals[16], l[4], u[4] = {0, 0, 0, 0};
    const uint8_t *rank = ranks[a > b];
    uint64_t out = 0;

    if (q >= 5)
        q--;
    alpha_palette(a, b, V);
    alpha_values(st, (int64_t)t0 - 18, vals);
    for (i = 0; i < 4; i++)
        l[i] = vals[4 * i + 3];
    if (st->rho) {
        alpha_values(st, (int64_t)t0 - 2 - st->rm, vals);
        for (i = 0; i < 4; i++)
            u[i] = vals[12 + i];
    }

    for (i = 0; i < 16; i++) {
        unsigned col = i & 3, row = i >> 2, ctx;
        uint16_t *obj;

        if (i == 0) {
            obj = st->tex.ai[q].edge[0][nearest(V, 8, u[0])];
        } else if (row == 0) {
            ctx = nearest(V, 8, med(V[x[i - 1]], u[col], u[col - 1]));
            obj = st->tex.ai[q].edge[1 + x[i - 1]][ctx];
        } else if (col == 0) {
            ctx = nearest(V, 8, med(l[row], V[x[i - 4]], l[row - 1]));
            obj = st->tex.ai[q].edge[9 + x[i - 4]][ctx];
        } else {
            ctx = (unsigned)med(rank[x[i - 1]], rank[x[i - 4]], rank[x[i - 5]]);
            obj = st->tex.ai[q].inner[ctx][x[i - 5]][x[i - 4]][x[i - 1]];
        }
        x[i] = rc_sym(rc, obj, 8, 8, 6);
        out |= (uint64_t)x[i] << (3 * i);
    }
    for (i = 0; i < 6; i++)
        put_byte(st, (unsigned)(out >> (8 * i)) & 255, 1);
    for (i = 6; i < 8; i++)
        if ((uint64_t)t0 + i < st->cap)   /* beyond: zero already */
            st->win[t0 + i] = 0;
    return 6;
}
