/* SPDX-License-Identifier: MIT */
/* Far copies (format section 17). */
#include "state.h"

#define RING 65536
#define WINDOW_MAX 0x7FFF80u
#define PENDING_MAX (1u << 26)

typedef struct {
    uint16_t flag[2];
    D32 exp[64];
    D16 exp2[64];
    uint16_t tree[47][4096];
} wide_set;

typedef struct {
    uint16_t flag[64];
    D16 a[64], bb[16], bc[16][16];
} back_set;

typedef struct {
    uint64_t A, B, C;
} desc;

typedef struct {
    uint64_t start, end;
    uint8_t *data;              /* saved bytes of [start, end) */
    uint32_t refs;
} window;

typedef struct {
    uint64_t dst;
    uint32_t off, len;          /* off: from the window start */
    window *win;
} copy;

struct far_state {
    rans rc;
    wide_set x, y;
    back_set run, partial;
    D16 cn1, cn2;
    uint16_t cmd0[8], cmd1, cmd2;
    desc ring[RING];
    unsigned head, q;
    uint32_t repeat, run_dist;

    uint64_t base;
    int ended, last_zero;
    window *open;               /* window still collecting descriptors */
    copy *oc;                   /* its copies */
    size_t oc_n, oc_cap;
    window *next;               /* closed, bytes not yet saved */
    copy *nc;
    size_t nc_n, nc_cap;
    copy *heap;                 /* pending copies, smallest destination first */
    size_t heap_n, heap_cap;
};

static LZ_NORETURN void bad(run_ctx *rx)
{
    lz_fail(rx, LZDEC_E_CORRUPT, "invalid far-copy data");
}

static uint64_t wide(struct far_state *f, wide_set *s, unsigned k, unsigned M)
{
    unsigned e, i, node = 1;
    uint64_t value = 1;

    if (k > 63)
        k = 63;
    if (!rc_bit(&f->rc, &s->flag[k != 0], 15, 5))
        return 0;
    e = rc_sym(&f->rc, s->exp[k], 32, 2, 6);
    if (e == 31)
        e = 31 + rc_sym(&f->rc, s->exp2[k], 16, 2, 5);
    for (i = 0; i < e; i++) {
        unsigned b = rc_bit(&f->rc, &s->tree[e][node], 14, 4);

        value = 2 * value + b;
        node = (2 * node + b) % M;
    }
    return value;
}

static uint32_t count_code(run_ctx *rx, struct far_state *f)
{
    static const uint8_t extra[15] = {2,2,2,3,3,4,5,6,4,4,4,4,5,5,6};
    unsigned a, b, i;
    uint32_t v;

    a = rc_sym(&f->rc, f->cn1, 16, 4, 6);
    if (a <= 11)
        return a;
    b = rc_sym(&f->rc, f->cn2, 16, 4, 6);
    if (b == 15)
        bad(rx);
    v = a;
    for (i = 0; i < b; i++)
        v += 1u << extra[i];
    if (extra[b] > 2)
        v += 4 * rc_plain(&f->rc, extra[b] - 2u);
    return v;
}

static uint32_t back_code(struct far_state *f, back_set *s, unsigned k)
{
    static const uint8_t extra[16] = {4,4,4,4,5,5,6,7,8,9,10,11,12,13,14,15};
    unsigned a, w, j = 0, i, q;
    uint32_t v = 0;

    if (k > 63)
        k = 63;
    if (!rc_bit(&f->rc, &s->flag[k], 16, 7))
        return 0;
    a = rc_sym(&f->rc, s->a[k], 16, 2, 5);
    w = extra[a];
    for (i = 0; i < a; i++)
        v += 1u << extra[i];
    if (w > 4) {
        j = rc_sym(&f->rc, s->bb[a], 16, 4, 6);
        v += (uint32_t)j << ((w > 8 ? w : 8) - 4);
    }
    if (w >= 9)
        v += 16 * rc_plain(&f->rc, w - 8);
    q = rc_sym(&f->rc, s->bc[j][a], 16, 8, 7);
    return v + q + 1;
}

static const desc *entry_back(const struct far_state *f, uint32_t dist)
{
    return &f->ring[(f->head - dist) & (RING - 1)];
}

/* Decodes one descriptor; returns 0 on the end command. */
static int next_desc(run_ctx *rx, struct far_state *f, desc *out)
{
    const desc *prev = entry_back(f, 1);
    desc d;

    if (f->repeat) {
        f->repeat--;
        d = *entry_back(f, f->run_dist);
    } else if (!rc_bit(&f->rc, &f->cmd0[f->q], 14, 5)) {
        d.A = wide(f, &f->x, bitlen(prev->A), 1024);
        d.B = wide(f, &f->x, bitlen(prev->B), 4096);
        d.C = wide(f, &f->y, bitlen(prev->C), 4096);
        f->q = f->q > 2 ? f->q - 2 : 0;
    } else if (rc_bit(&f->rc, &f->cmd1, 14, 5)) {
        d.A = wide(f, &f->x, bitlen(prev->A), 1024);
        d.C = wide(f, &f->y, bitlen(prev->C), 4096);
        d.B = entry_back(f, back_code(f, &f->partial, 0) + 1)->B;
        f->q = f->q < 4 ? 5 : 7;
    } else if (rc_bit(&f->rc, &f->cmd2, 14, 2)) {
        if (f->rc.err)
            bad(rx);
        return 0;
    } else {
        uint32_t N = count_code(rx, f);

        f->run_dist = back_code(f, &f->run, bitlen(N)) + 1;
        d = *entry_back(f, f->run_dist);
        f->repeat = N;
        f->q = f->q < 4 ? 4 : 6;
    }
    if (f->rc.err)
        bad(rx);
    f->ring[f->head & (RING - 1)] = d;
    f->head++;
    *out = d;
    return 1;
}

static void push_copy(run_ctx *rx, copy **v, size_t *n, size_t *cap, copy c)
{
    if (*n == *cap) {
        size_t nc = *cap ? 2 * *cap : 64;

        if (nc > PENDING_MAX)
            lz_fail(rx, LZDEC_E_MEMORY, "out of memory: too many pending far copies");
        *v = lz_grow(rx, *v, (uint64_t)nc * sizeof(copy));
        *cap = nc;
    }
    (*v)[(*n)++] = c;
}

static void heap_push(run_ctx *rx, struct far_state *f, copy c)
{
    size_t i;

    push_copy(rx, &f->heap, &f->heap_n, &f->heap_cap, c);
    for (i = f->heap_n - 1; i && f->heap[(i - 1) / 2].dst > c.dst; i = (i - 1) / 2)
        f->heap[i] = f->heap[(i - 1) / 2];
    f->heap[i] = c;
}

static copy heap_pop(struct far_state *f)
{
    copy top = f->heap[0], last = f->heap[--f->heap_n];
    size_t i = 0, c;

    while ((c = 2 * i + 1) < f->heap_n) {
        if (c + 1 < f->heap_n && f->heap[c + 1].dst < f->heap[c].dst)
            c++;
        if (f->heap[c].dst >= last.dst)
            break;
        f->heap[i] = f->heap[c];
        i = c;
    }
    if (f->heap_n)
        f->heap[i] = last;
    return top;
}

/* The open window becomes the next window. Its copies join the pending set. */
static void close_window(run_ctx *rx, struct far_state *f)
{
    size_t i;

    f->next = f->open;
    f->open = NULL;
    f->next->refs = (uint32_t)f->oc_n;
    for (i = 0; i < f->oc_n; i++) {
        copy c = f->oc[i];

        c.win = f->next;
        heap_push(rx, f, c);
    }
    f->oc_n = 0;
}

/* Decode descriptors until another window closes. */
static void read_window(stream_state *st)
{
    run_ctx *rx = st->rx;
    struct far_state *f = st->far;
    desc d;

    for (unsigned n = 1;; n++) {
        uint64_t src, end, len;
        window *w;
        copy c;
        int joins;

        if (!(n & 4095))
            lz_tick(rx);
        if (!next_desc(rx, f, &d)) {
            f->ended = 1;
            /* the descriptor read last is the closing one: drop it */
            if (f->open) {
                if (f->oc_n)
                    f->oc_n--;
                close_window(rx, f);
            }
            return;
        }
        if (f->last_zero)
            bad(rx);
        len = d.C & 0xffff;
        f->last_zero = len == 0;
        if (d.A > UINT64_MAX / 4 - f->base || d.B > UINT64_MAX / 4 ||
            d.C > UINT64_MAX / 4)
            bad(rx);
        f->base += d.A;
        src = f->base;
        end = src + d.C;
        w = f->open;
        joins = w && src < w->end && end - w->start <= WINDOW_MAX;
        c.dst = src + d.B + st->dsize;
        c.len = (uint32_t)len;
        c.win = NULL;
        if (joins) {
            c.off = (uint32_t)(src - w->start);
            if (end > w->end)
                w->end = end;
            push_copy(rx, &f->oc, &f->oc_n, &f->oc_cap, c);
        } else {
            window *fresh;
            int closed = 0;

            if (d.C > WINDOW_MAX)
                bad(rx);
            fresh = lz_alloc(rx, sizeof(*fresh));
            fresh->start = src;
            fresh->end = end;
            if (w) {
                close_window(rx, f);
                closed = 1;
            }
            f->open = fresh;
            c.off = 0;
            push_copy(rx, &f->oc, &f->oc_n, &f->oc_cap, c);
            if (closed)
                return;
        }
    }
}

struct far_state *far_new(run_ctx *rx, const uint8_t *data, size_t len)
{
    struct far_state *f = lz_alloc(rx, sizeof(*f));
    unsigned i;

    if (rans_init(&f->rc, data, len))
        bad(rx);
    for (i = 0; i < 2; i++) {
        wide_set *s = i ? &f->y : &f->x;

        INIT_CELLS(s->flag, 16384);
        INIT_SYM(s->exp, 32);
        INIT_SYM(s->exp2, 16);
        INIT_CELLS(s->tree, 8192);
    }
    for (i = 0; i < 2; i++) {
        back_set *s = i ? &f->partial : &f->run;

        INIT_CELLS(s->flag, 32768);
        INIT_SYM(s->a, 16);
        INIT_SYM(s->bb, 16);
        INIT_SYM(s->bc, 16);
    }
    INIT_SYM(f->cn1, 16);
    INIT_SYM(f->cn2, 16);
    INIT_CELLS(f->cmd0, 8192);
    f->cmd1 = f->cmd2 = 8192;
    for (i = 0; i < 3; i++)
        (void)wide(f, &f->y, 0, 4096);
    (void)count_code(rx, f);
    if (f->rc.err)
        bad(rx);
    return f;
}

static void release(run_ctx *rx, window *w)
{
    lz_free(rx, w->data);
    lz_free(rx, w);
}

void far_step_save(stream_state *st)
{
    struct far_state *f = st->far;
    run_ctx *rx = st->rx;

    if (!f->next && !f->ended)
        read_window(st);
    while (f->next && st->T >= f->next->end) {
        window *w = f->next;

        if (w->refs) {
            uint64_t n = w->end - w->start, i;
            uint32_t pos = (uint32_t)(w->start % st->dsize);

            w->data = lz_alloc(rx, n ? n : 1);
            for (i = 0; i < n; i++) {
                w->data[i] = (uint8_t)win_at(st, pos);
                if (++pos == st->dsize)
                    pos = 0;
            }
        } else {
            release(rx, w);
        }
        f->next = NULL;
        if (!f->ended)
            read_window(st);
    }
}

uint64_t far_room(const stream_state *st)
{
    const struct far_state *f = st->far;

    if (f->next && f->next->end > st->T)
        return f->next->end - st->T;
    return UINT64_MAX;
}

int far_step_copy(stream_state *st)
{
    struct far_state *f = st->far;
    copy c;
    uint32_t i;

    if (!f->heap_n || f->heap[0].dst > st->T)
        return 0;
    /* its window must have been saved already */
    if (!f->heap[0].win->data)
        bad(st->rx);
    c = heap_pop(f);
    for (i = 0; i < c.len; i++)
        put_byte(st, c.win->data[c.off + i], 0);
    st->n += c.len;
    st->s = 13;
    if (!--c.win->refs)
        release(st->rx, c.win);
    return 1;
}
