/* SPDX-License-Identifier: MIT */
/* Sample tokens of width 1 to 4 (format section 16). */
#include "state.h"

static const uint8_t res_extra[16] = {0,0,0,1,1,1,2,2,3,3,4,4,5,5,6,6};
static const uint16_t res_base[16] =
    {0,1,2,3,5,7,9,13,17,25,33,49,65,97,129,193};

void smp_model_init(smp_model *m)
{
    memset(m->w, 0, sizeof(m->w));
    INIT_SYM(m->res, 16);
    INIT_SYM(m->cnt, 9);
    INIT_CELLS(m->bits1, 32768);
    INIT_CELLS(m->bits2, 32768);
    INIT_SYM(m->sym3, 8);
    INIT_SYM(m->sym4, 16);
}

static unsigned cls(int v)
{
    unsigned n = bitlen((unsigned)(v >= 0 ? v : -(v + 1)));

    return (v < 0 ? 8u : 0u) + (n < 7 ? n : 7);
}

static void train(int16_t *w, const int *in, int res)
{
    unsigned i;

    for (i = 0; i < 8; i++) {
        unsigned u;

        if (!in[i])
            continue;
        u = (uint16_t)w[i] + ((in[i] < 0) == (res < 0) ? 1u : 0xffffu);
        u &= 0xffff;
        w[i] = (int16_t)((int)(u ^ 0x8000) - 0x8000);
    }
}

/* Variant 0: adaptive linear prediction. out[] is input when replaying. */
static void predict_linear(stream_state *st, coder *k, unsigned S,
                           uint32_t base, unsigned *out)
{
    smp_model *m = &st->smp;
    int F[8] = {0}, P[8] = {0}, Q[8] = {0};
    unsigned ref[4], i, j, first = S * (S - 1) / 2;
    int rows = st->rho != 0;
    int R[16], U[12], V[4];              /* R[8 + k], U[4 + k] */

    for (j = 0; j < 8; j++)
        R[j] = (int)rd_R(st, base, (int)j - 8);
    if (rows) {
        for (j = 0; j < 12; j++)
            U[j] = (int)rd_U(st, base, (int)j - 4);
        for (j = 0; j < 4; j++)          /* V[k] = W[t - 2 rho + k] */
            V[j] = (int)ring_at(st, (int64_t)base - st->rm - st->rm + j);
    }
#define Rk(x) R[8 + (x)]
#define Uk(x) U[4 + (x)]
    if (S == 1) {
        F[0] = Rk(-2) - Rk(-3);
        F[1] = Rk(-1) - Rk(-2);
        if (rows) {
            P[0] = Uk(-2) - Uk(-1);
            P[1] = Uk(-1) - Uk(0);
            P[2] = Uk(0) - Uk(1);
            P[3] = Uk(1) - Uk(2);
            P[5] = Uk(-1) - Rk(-1);
            P[6] = Uk(0) - V[0];
            P[7] = Uk(1) - V[1];
        }
    } else if (S == 2) {
        for (j = 0; j < 4; j++)
            F[j] = Rk((int)j - 4) - Rk((int)j - 6);
        if (rows)
            for (j = 0; j < 8; j++) {
                Q[j] = Uk((int)j - 4) - Uk((int)j - 2);
                P[j] = Uk((int)j - 4) - (j < 4 ? Rk((int)j - 4) : V[j - 4]);
            }
    } else if (S == 3) {
        for (j = 0; j < 3; j++)
            F[j] = Rk((int)j - 3) - Rk((int)j - 6);
        if (rows)
            for (j = 0; j < 6; j++) {
                Q[j] = Uk((int)j - 3) - Uk((int)j);
                P[j] = Uk((int)j - 3) - (j < 3 ? Rk((int)j - 3) : V[j - 3]);
            }
    } else {
        for (j = 0; j < 4; j++)
            F[j] = Rk((int)j - 4) - Rk((int)j - 8);
        if (rows)
            for (j = 0; j < 8; j++) {
                Q[j] = Uk((int)j - 4) - Uk((int)j);
                P[j] = Uk((int)j - 4) - (j < 4 ? Rk((int)j - 4) : V[j - 4]);
            }
    }
    for (i = 0; i < S; i++)
        ref[i] = (unsigned)(S == 1 ? Rk(-1) : Rk((int)i - (int)S));
#undef Rk
#undef Uk

    for (i = 0; i < S; i++) {
        int16_t (*w)[8] = m->w[first + i];
        unsigned a = S == 1 ? 1 : S == 2 ? 2 + i : i;
        unsigned b = S == 1 ? 5 : S == 2 ? 2 + i : i;
        uint32_t acc = 2048, code = 0, y = 0, delta;
        int32_t sum;
        int pred, res;
        uint16_t *dist;

        for (j = 0; j < 8; j++) {
            acc += (uint32_t)(w[0][j] * F[j]);
            acc += (uint32_t)(w[1][j] * P[j]);
            acc += (uint32_t)(w[2][j] * Q[j]);
        }
        sum = (acc & 0x80000000u) ? -(int32_t)~acc - 1 : (int32_t)acc;
        pred = sum >> 12;
        dist = m->res[first + i][cls(pred)][cls(F[a])][cls(P[b])];
        if (k->replay) {
            delta = (out[i] - ref[i]) & 255;
            code = zig8(int8_of((int)delta - pred));
            for (y = 15; res_base[y] > code; y--)
                ;
        }
        y = co_sym(k, dist, 16, 8, 7, y);
        code = res_base[y] + co_plain(k, res_extra[y], code - res_base[y]);
        res = int8_of((code & 1) ? (int)~(code >> 1) : (int)(code >> 1));
        delta = (uint32_t)(pred + res) & 255;
        if (!k->replay)
            out[i] = (ref[i] + delta) & 255;
        if (res) {
            train(w[0], F, res);
            if (rows) {
                train(w[1], P, res);
                train(w[2], Q, res);
            }
        }
        /* the new difference becomes an input of the later bytes */
        if (i + 1 < S)
            F[4 + i] = int8_of((int)delta);
    }
}

/* Variant 1: averaged prediction with bit planes. */
static void predict_average(stream_state *st, coder *k, unsigned S,
                            uint32_t base, unsigned *out)
{
    smp_model *m = &st->smp;
    unsigned avg[4], r[4] = {0}, i, o = 0, any = 0, kk, E = 0, a, n, G, acc;
    unsigned prev, l;
    int j;

    for (i = 0; i < S; i++) {
        int p1 = (int)rd_R(st, base, (int)i - (int)S);
        int p2 = (int)rd_R(st, base, (int)i - 2 * (int)S);
        int up = st->rho ? (int)rd_U(st, base, (int)i) : p1;
        int X = st->rho ? (int)rd_U(st, base, (int)i - (int)S) : p2;
        unsigned z = zig8(int8_of((2 * p1 - p2 - X) >> 1));

        avg[i] = (unsigned)(p1 + up + 1) >> 1;
        o |= z;
        any |= (unsigned)p1;
        r[i] = z;       /* parked until k is known */
    }
    kk = o ? bitlen(o) - 1 : 0;
    if (o)
        for (i = 0; i < S; i++)
            E |= ((r[i] >> kk) & 1) << i;
    a = bitlen(any);
    o = 0;
    for (i = 0; i < S; i++) {
        r[i] = k->replay ? zig8(int8_of((int)out[i] - (int)avg[i])) : 0;
        o |= r[i];
    }

    n = co_sym(k, m->cnt[S - 1][a][kk][E], 9, 7, 6, bitlen(o));
    if (n) {
        G = 0;
        acc = 0;
        prev = 0;
        j = (int)n - 2;
        for (l = n; l-- > 0; ) {
            int top = l == n - 1;
            unsigned y = 0;

            if (k->replay)
                for (i = 0; i < S; i++)
                    y |= ((r[i] >> l) & 1) << i;
            if (S == 1) {
                unsigned cell = top ? 8 * (n - 1) + 2 * E
                                    : 8 * (unsigned)j + 64 * G + 2 * prev;

                y = co_bit(k, &m->bits1[kk][cell & 127], 16, 5, y);
            } else if (S == 2) {
                unsigned at = top ? 64 * (n - 1) + 4 * E
                                  : 64 * (unsigned)j + 512 * G + 4 * prev;
                unsigned node = 1;

                node = 2 * node + co_bit(k, &m->bits2[kk][(at + node) & 2047],
                                         16, 5, y >> 1);
                node = 2 * node + co_bit(k, &m->bits2[kk][(at + node) & 2047],
                                         16, 5, y);
                y = node & 3;
            } else if (S == 3) {
                unsigned at = top ? 8 * (n - 1) + E : 64 * G + 8 * l + acc;

                y = co_sym(k, m->sym3[kk][at & 511], 8, 32, 8, y);
            } else {
                unsigned at = top ? 16 * (n - 1) + E : 128 * G + 16 * l + acc;

                y = co_sym(k, m->sym4[kk][at & 2047], 16, 8, 7, y);
            }
            if (top)
                G = y;
            else if (l % 4 != 0)
                j--;
            prev = y;
            acc |= y;
            if (!k->replay)
                for (i = 0; i < S; i++)
                    r[i] |= ((y >> i) & 1) << l;
        }
    }
    if (!k->replay)
        for (i = 0; i < S; i++)
            out[i] = (unsigned)((int)avg[i] + unzig(r[i])) & 255;
}

static void sample_variant(stream_state *st, coder *k, unsigned v, unsigned S,
                           uint32_t base, unsigned *out)
{
    if (v == 0)
        predict_linear(st, k, S, base, out);
    else
        predict_average(st, k, S, base, out);
}

/* Train on the samples that were skipped since the last token (16.4). */
static void catch_up(stream_state *st, coder *k, unsigned S)
{
    unsigned X = st->hd->raw >> 1, i;
    int64_t t = st->t, gap = t - st->smp_last[S], q;

    if (gap < 0)
        gap += st->dsize;
    st->smp_last[S] = st->t;
    if (gap < 2 * (int64_t)S)
        return;
    if (S == 2 || S == 4)
        gap -= gap % S;
    if (gap > 256 * (int64_t)S)
        gap = 256 * (int64_t)S;
    k->replay = 1;
    for (q = t - gap + S; q < t; q += S) {
        uint32_t at = (uint32_t)(t - t % 0x1000000 + ((q % 0x1000000) +
                                 0x1000000) % 0x1000000);
        unsigned bytes[4];

        for (i = 0; i < S; i++)
            bytes[i] = rd_R(st, at, (int)i);
        if (X < 2) {
            sample_variant(st, k, X, S, at, bytes);
        } else {
            unsigned v = st->sel_sample.v;

            sample_variant(st, k, v, S, at, bytes);
            sample_variant(st, k, v ^ 1, S, at, bytes);
        }
    }
}

unsigned tok_sample(stream_state *st, rans *rc, unsigned S)
{
    coder k = {rc, 0, 0, st->rx->qtab};
    unsigned X = st->hd->raw >> 1, v, i, out[4] = {0};
    uint32_t t0 = st->t, price[2];

    if (st->hd->raw & 1)
        catch_up(st, &k, S);
    v = X < 2 ? X : st->sel_sample.v;
    k.replay = 0;
    k.price = 0;
    sample_variant(st, &k, v, S, t0, out);
    for (i = 0; i < S; i++)
        put_byte(st, out[i], 0);
    if (X >= 2) { /* X = 3 behaves as X = 2 */
        price[v] = k.price;
        k.replay = 1;
        k.price = 0;
        sample_variant(st, &k, v ^ 1, S, t0, out);
        price[v ^ 1] = k.price;
        selector_update(&st->sel_sample, price, 2, 8000);
    }
    if (S == 3 && (uint64_t)t0 + 3 < st->cap)
        st->win[t0 + 3] = 0;
    return S;
}
