/* SPDX-License-Identifier: MIT */
/* Header, layouts, blocks, chunks and the token loop (format sections 1-6). */
#include "thread.h"
#include <stdlib.h>
#include "pool.h"

#define FLUSH_AT (1u << 20)
/* A 32-bit address space does not hold the stacks of many threads. */
#define MAX_THREADS (SIZE_MAX > 0xffffffffu ? 64 : 16)
/* Added to the memory reserved for one job, for the small things. */
#define JOB_SLACK 65536u
/* What the jobs in flight may hold together (records, output not yet written,
   the states of independent blocks), whatever memory_limit says. */
#define JOB_BUDGET (SIZE_MAX > 0xffffffffu ? (uint64_t)512 << 20 \
                                           : (uint64_t)128 << 20)
/* Address space one thread may take besides its jobs (stack, a malloc arena),
   and what is left free on top, when the process has a limit on it. */
#define THREAD_ROOM (SIZE_MAX > 0xffffffffu ? (uint64_t)129 << 20 \
                                            : (uint64_t)3 << 20)
#define SPARE_ROOM ((uint64_t)32 << 20)
/* The window starts this large. */
#define WIN_FIRST 65536u
/* Milliseconds between calls of progress that report nothing new. */
#define TICK_MS 250u

/* ---- errors and memory --------------------------------------------------- */

static void set_msg(char *msg, size_t cap, const char *text)
{
    size_t n = strlen(text);

    if (!msg || !cap)
        return;
    if (n > cap - 1)
        n = cap - 1;
    memcpy(msg, text, n);
    msg[n] = '\0';
}

LZ_NORETURN void lz_fail(run_ctx *rx, lzdec_status status, const char *text)
{
    rx->status = status;
    set_msg(rx->msg, rx->msg_cap, text);
    longjmp(rx->fail, 1);
}

/* Allocations carry a header so that a failure can release all of them. */
typedef union block {
    struct {
        union block *prev, *next;
        uint64_t size;
    } h;
    long double align;
} block;

static void heap_lock(lz_heap *h)
{
    if (h->lock)
        lz_lock(h->lock);
}

static void heap_unlock(lz_heap *h)
{
    if (h->lock)
        lz_unlock(h->lock);
}

static void link_block(lz_heap *h, block *b)
{
    b->h.prev = NULL;
    b->h.next = h->blocks;
    if (b->h.next)
        b->h.next->h.prev = b;
    h->blocks = b;
}

static void unlink_block(lz_heap *h, block *b)
{
    if (b->h.prev)
        b->h.prev->h.next = b->h.next;
    else
        h->blocks = b->h.next;
    if (b->h.next)
        b->h.next->h.prev = b->h.prev;
}

/* Counts "size" more bytes against the limit. */
static void charge(run_ctx *rx, uint64_t size)
{
    lz_heap *h = rx->heap;
    int over;

    heap_lock(h);
    over = size > SIZE_MAX - sizeof(block) ||
           (h->limit && (size > h->limit || h->used > h->limit - size));
    if (!over)
        h->used += size;
    heap_unlock(h);
    if (over)
        lz_fail(rx, LZDEC_E_MEMORY, "out of memory: memory limit exceeded");
}

void *lz_alloc(run_ctx *rx, uint64_t size)
{
    lz_heap *h = rx->heap;
    block *b;

    charge(rx, size);
    b = calloc(1, sizeof(block) + (size_t)size);
    if (!b)
        lz_fail(rx, LZDEC_E_MEMORY, "out of memory");
    b->h.size = size;
    heap_lock(h);
    link_block(h, b);
    heap_unlock(h);
    return b + 1;
}

void *lz_grow(run_ctx *rx, void *ptr, uint64_t size)
{
    lz_heap *h = rx->heap;
    block *b, *nb;
    uint64_t old;

    if (!ptr)
        return lz_alloc(rx, size);
    if (size > SIZE_MAX - sizeof(block))
        lz_fail(rx, LZDEC_E_MEMORY, "out of memory: memory limit exceeded");
    b = (block *)ptr - 1;
    old = b->h.size;
    if (size > old)
        charge(rx, size - old);
    heap_lock(h);
    unlink_block(h, b);
    heap_unlock(h);
    nb = realloc(b, sizeof(block) + (size_t)size);
    heap_lock(h);
    if (nb)
        nb->h.size = size;
    link_block(h, nb ? nb : b);
    heap_unlock(h);
    if (!nb)
        lz_fail(rx, LZDEC_E_MEMORY, "out of memory");
    return nb + 1;
}

void lz_free(run_ctx *rx, void *ptr)
{
    lz_heap *h = rx->heap;
    block *b;

    if (!ptr)
        return;
    b = (block *)ptr - 1;
    heap_lock(h);
    h->used -= b->h.size;
    unlink_block(h, b);
    heap_unlock(h);
    free(b);
}

void lz_heap_release(lz_heap *h)
{
    block *b;

    while ((b = h->blocks) != NULL) {
        h->blocks = b->h.next;
        free(b);
    }
    h->used = 0;
}

/*
 * A larger block with the same contents and zeros behind them, or NULL. calloc
 * rather than realloc: the new part then costs nothing until it is written.
 */
static void *try_extend(run_ctx *rx, void *ptr, uint64_t size)
{
    lz_heap *h = rx->heap;
    block *b = (block *)ptr - 1, *nb = NULL;
    uint64_t more = size - b->h.size;
    int over;

    /* count it first: several threads may be growing windows at once */
    heap_lock(h);
    over = size > SIZE_MAX - sizeof(block) ||
           (h->limit && (more > h->limit || h->used > h->limit - more));
    if (!over)
        h->used += more;
    heap_unlock(h);
    if (over)
        return NULL;
    nb = calloc(1, sizeof(block) + (size_t)size);
    if (!nb) {
        heap_lock(h);
        h->used -= more;
        heap_unlock(h);
        return NULL;
    }
    memcpy(nb + 1, ptr, (size_t)b->h.size);
    nb->h.size = size;
    heap_lock(h);
    unlink_block(h, b);
    link_block(h, nb);
    heap_unlock(h);
    free(b);
    return nb + 1;
}

/*
 * The size a window of "dsize" bytes has once positions below "end" were needed:
 * doubling up to a quarter of the ring, then the whole of it. So it is never
 * more than a few times what was produced, and growing to the full size never
 * needs much more than that size.
 */
static uint32_t win_size(uint32_t cap, uint32_t dsize, uint64_t end)
{
    while (cap < end && cap < dsize)
        cap = cap > dsize / 8 ? dsize : cap * 2;
    return cap;
}

void lz_win_grow(stream_state *st, uint64_t end)
{
    run_ctx *rx = st->rx;
    lz_heap *h = rx->heap;
    uint64_t want[3], step;
    uint8_t *p = NULL;
    unsigned i;

    if (end > st->dsize)
        end = st->dsize;
    /* when the preferred size cannot be had, smaller ones */
    want[0] = win_size(st->cap, st->dsize, end);
    step = WIN_FIRST;
    while (step < end / 64)
        step *= 2;
    want[2] = (end + step - 1) / step * step;
    want[1] = want[2] + want[2] / 8;
    if (h->limit) {         /* all that the limit still allows */
        heap_lock(h);
        want[1] = st->cap + (h->limit > h->used ? h->limit - h->used : 0);
        heap_unlock(h);
        want[2] = end;
    }
    for (i = 0; i < 3 && !p; i++) {
        uint64_t n = want[i] < want[0] ? want[i] : want[0];

        if (n < end)
            continue;
        p = try_extend(rx, st->win, n);
        if (p)
            st->cap = (uint32_t)n;
    }
    if (!p) {
        int over;

        heap_lock(h);
        over = h->limit && (end - st->cap > h->limit ||
                            h->used > h->limit - (end - st->cap));
        heap_unlock(h);
        lz_fail(rx, LZDEC_E_MEMORY,
                over ? "out of memory: memory limit exceeded" : "out of memory");
    }
    st->win = p;
}

/* ---- progress ------------------------------------------------------------ */

static void call_progress(run_ctx *rx)
{
    rx->called = lz_millis();
    if (rx->par->progress(rx->par->progress_ctx, rx->done))
        lz_fail(rx, LZDEC_E_CANCELLED, "cancelled");
}

void lz_tick(run_ctx *rx)
{
    if (rx->job) {
        if (pool_cancelled(rx))
            lz_fail(rx, LZDEC_E_CANCELLED, "cancelled");
    } else if (rx->par->progress && lz_millis() - rx->called >= TICK_MS) {
        call_progress(rx);
    }
}

void lz_report(run_ctx *rx, uint64_t done)
{
    rx->done = done;
    if (rx->par->progress)
        call_progress(rx);
}

/* ---- input --------------------------------------------------------------- */

#define TRUNCATED "truncated input"
#define NO_END "truncated input: missing terminator"

/* Reads up to n bytes; returns fewer only at end of input. */
static size_t read_some(run_ctx *rx, uint8_t *dst, size_t n)
{
    size_t got = 0;

    while (got < n) {
        ptrdiff_t r = rx->par->read(rx->par->read_ctx, dst + got, n - got);

        if (r < 0 || (size_t)r > n - got)
            lz_fail(rx, LZDEC_E_READ, "read error");
        if (!r)
            break;
        got += (size_t)r;
        rx->consumed += (size_t)r;
        lz_tick(rx);
    }
    return got;
}

static void read_exact(run_ctx *rx, uint8_t *dst, size_t n)
{
    if (read_some(rx, dst, n) != n)
        lz_fail(rx, LZDEC_E_CORRUPT, TRUNCATED);
}

static uint32_t le32(const uint8_t *b)
{
    return (uint32_t)b[0] | (uint32_t)b[1] << 8 | (uint32_t)b[2] << 16 |
           (uint32_t)b[3] << 24;
}

static uint32_t read_u32(run_ctx *rx)
{
    uint8_t b[4];

    read_exact(rx, b, 4);
    return le32(b);
}

/* Reads n bytes into a buffer that grows only as data actually arrives. */
static void read_buffer(run_ctx *rx, buffer *buf, uint32_t n)
{
    size_t got = 0;

    while (got < n) {
        size_t step = n - got;

        if (got == buf->cap) {
            /* doubling must not wrap a 32-bit size_t */
            size_t want = !buf->cap ? 65536 : buf->cap > n / 2 ? n : buf->cap * 2;

            if (want > n)
                want = n;
            buf->p = lz_grow(rx, buf->p, want);
            buf->cap = want;
        }
        if (step > buf->cap - got)
            step = buf->cap - got;
        read_exact(rx, buf->p + got, step);
        got += step;
    }
    buf->len = n;
}

/* ---- output -------------------------------------------------------------- */

static void flush(stream_state *st)
{
    run_ctx *rx = st->rx;
    const lzdec_params *par = rx->par;
    uint64_t n = st->T - st->flushed;
    uint32_t at = (uint32_t)(st->flushed % st->dsize);

    if (par->max_output &&
        (rx->written > par->max_output || n > par->max_output - rx->written))
        lz_fail(rx, LZDEC_E_LIMIT, "output limit exceeded");
    for (uint64_t check = n; n; check = 0) {
        uint64_t part = st->dsize - at;

        if (part > n)
            part = n;
        if (rx->job)
            pool_emit(rx, st->win + at, (size_t)part, check);
        else if (par->write(par->write_ctx, st->win + at, (size_t)part))
            lz_fail(rx, LZDEC_E_WRITE, "write error");
        rx->written += part;
        n -= part;
        at = 0;
    }
    st->flushed = st->T;
}

/* ---- stream state -------------------------------------------------------- */

static void state_free(run_ctx *rx, stream_state *st)
{
    lz_free(rx, st->win);
    lz_free(rx, st->ro_buf);
    lz_free(rx, st->ro_head);
    lz_free(rx, st->ro_count);
    lz_free(rx, st->side_buf);
    lz_free(rx, st);
}

static stream_state *state_new(run_ctx *rx, const header *hd)
{
    stream_state *st = lz_alloc(rx, sizeof(*st));
    unsigned i;

    st->rx = rx;
    st->hd = hd;
    st->dsize = hd->dsize;
    st->cap = WIN_FIRST;                  /* dsize is at least 16 MiB */
    st->win = lz_alloc(rx, st->cap);
    st->mask = (1u << hd->ph0) - 1;
    st->sel_colour.v = 1;
    st->sel_alpha.v = 3;
    if (hd->rz == 1) {
        st->ro_cap = (hd->age + 1) * 2048;
        st->ro_buf = lz_alloc(rx, (uint64_t)st->ro_cap * 256 * sizeof(uint32_t));
        st->ro_head = lz_alloc(rx, 256 * sizeof(uint32_t));
        st->ro_count = lz_alloc(rx, 256 * sizeof(uint32_t));
    }
    INIT_CELLS(st->same, 16384);
    INIT_SYM(st->ty1, 16);
    INIT_SYM(st->ty2, 16);
    for (i = 0; i < 3; i++) {
        INIT_CELLS(st->size[i].nz, 16384);
        INIT_SYM(st->size[i].mg1, 16);
        INIT_SYM(st->size[i].mg2, 16);
        INIT_CELLS(st->size[i].tr, 16384);
    }
    lz_model_init(&st->lz);
    tex_model_init(&st->tex);
    smp_model_init(&st->smp);
    return st;
}

/* Takes ownership of the side stream's bytes. */
static void set_side(stream_state *st, buffer *buf)
{
    st->side_buf = buf->p;
    if (rans_init(&st->side, buf->p, buf->len))
        lz_fail(st->rx, LZDEC_E_CORRUPT, "side stream too short");
}

/* ---- chunk descriptions -------------------------------------------------- */

static uint32_t size_int(rans *rc, struct size_code *c)
{
    unsigned f, e, i, node = 1;
    uint32_t value = 1;

    f = rc_bit(rc, &c->nz[c->z], 15, 4);
    c->z = (2 * c->z + f) & 3;
    if (!f) {
        c->g = 0;
        return 0;
    }
    e = rc_sym(rc, c->mg1[c->g], 16, 2, 5);
    if (e == 15)
        e = 15 + rc_sym(rc, c->mg2[c->g], 16, 2, 5);
    for (i = 0; i < e; i++) {
        unsigned b = rc_bit(rc, &c->tr[e][node], 15, 4);

        node = (2 * node + b) & 63;
        value = 2 * value + b;
    }
    c->g = e + 1;
    return value;
}

static unsigned chunk_type(stream_state *st)
{
    rans *rc = &st->side;
    unsigned u, v;

    st->same_prev = rc_bit(rc, &st->same[st->same_prev], 15, 5);
    if (st->same_prev)
        return st->prev_type;
    u = rc_sym(rc, st->ty1, 16, 2, 5);
    if (u <= 8)
        return u;
    if (u <= 12)
        return u + 3;
    if (u == 13)
        return 0x3F;
    if (u == 14)
        return 0x3E;
    v = rc_sym(rc, st->ty2, 16, 2, 5);
    if (v <= 3)
        return v + 0x10;
    if (v <= 8)
        return v + 0x1C;
    return 0;
}

static uint32_t type_mask(unsigned type)
{
    static const uint8_t mask[37] = {
        0, 0, 1, 0, 3, 7, 15, 15, 15, 0, 0, 0, 1, 3, 7, 15,
        0, 1, 1, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        3, 3, 7, 3, 15
    };

    return mask[type];
}

static unsigned context_class(unsigned type, unsigned ph)
{
    switch (type) {
    case 1: return 55;
    case 2: return ph < 2 ? 56 + ph : 0;
    case 3: return ph < 3 ? 58 + ph : 0;
    case 4: return ph < 4 ? 61 + ph : 0;
    case 5: return ph < 8 ? 31 + ph : 0;
    case 6: return ph < 8 ? 39 + ph : ph < 16 ? 31 + ph - 8 : 0;
    case 7: return ph < 8 ? 47 + ph : ph < 16 ? 31 + ph - 8 : 0;
    case 12: return ph < 2 ? 1 + ph : 0;
    case 13: return ph < 4 ? 3 + ph : 0;
    case 14: return ph < 8 ? 7 + ph : 0;
    case 15: case 0x3E: return ph < 16 ? 15 + ph : 0;
    case 32: return ph < 4 ? 65 + ph : 0;
    case 33: case 34: case 35: case 36:
        return ph == 0 ? 69 + type - 33 : ph < 4 ? 65 + ph : 0;
    default: return 0;
    }
}

/* ---- token loop ---------------------------------------------------------- */

/* Returns the number of bytes the structured token of class c produces. */
static unsigned token_size(unsigned c)
{
    switch (c) {
    case 31: case 35: return 4;
    case 39: return 8;
    case 47: return 2;
    case 49: return 6;
    case 55: return 1;
    case 56: return 2;
    case 58: return 3;
    case 61: return 4;
    default: return 0;
    }
}

static void structured(stream_state *st, rans *rc, unsigned c)
{
    unsigned size = token_size(c), done;

    if (!size || size > st->A - st->n)
        lz_fail(st->rx, LZDEC_E_CORRUPT, "invalid structured token");
    switch (c) {
    case 31: done = tok_colour_ends(st, rc); break;
    case 35: done = tok_colour_indices(st, rc); break;
    case 39: done = tok_alpha4(st, rc); break;
    case 47: done = tok_alpha_ends(st, rc); break;
    case 49: done = tok_alpha_indices(st, rc); break;
    default: done = tok_sample(st, rc, size); break;
    }
    st->n += done;
    st->s = 15;
}

static void compressed_chunk(stream_state *st, const uint8_t *data, size_t len)
{
    static const uint8_t after_literal[16] =
        {0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 7, 8, 0};
    rans rc;

    if (rans_init(&rc, data, len))
        lz_fail(st->rx, LZDEC_E_CORRUPT, "chunk too short");
    st->n = 0;
    for (unsigned tokens = 1; st->n < st->A; tokens++) {
        unsigned c;

        if (!(tokens & 1023))
            lz_tick(st->rx);

        if (st->T - st->flushed >= FLUSH_AT)
            flush(st);
        if (st->far) {
            far_step_save(st);
            if (far_step_copy(st))
                continue;
        }
        c = context_class(st->type, (unsigned)(st->n & st->mask));
        if (rc_bit(&rc, &st->lz.is_match[c][st->s], 14, 5)) {
            lz_match(st, &rc, c);
        } else if ((token_size(c) || c == 65 || (c >= 69 && c <= 72)) &&
                   rc_bit(&rc, &st->lz.is_struct[c][st->s], 14, 5)) {
            structured(st, &rc, c);
        } else {
            put_byte(st, lz_literal(st, &rc, c), 1);
            st->n++;
            st->s = after_literal[st->s];
        }
        if (rc.err)
            lz_fail(st->rx, LZDEC_E_CORRUPT, "chunk data ends too early");
    }
}

static void raw_chunk(stream_state *st, const uint8_t *data, size_t len)
{
    while (len) {
        size_t part = len < 65536 ? len : 65536, i;

        if (st->far) {
            uint64_t room;

            far_step_save(st);
            room = far_room(st);
            if (part > room)
                part = (size_t)room;
        }
        lz_tick(st->rx);
        if (!st->ro_buf && part && part <= st->dsize - st->t) {
            win_reserve(st, (uint64_t)st->t + part);
            memcpy(st->win + st->t, data, part);
            st->p = data[part - 1];
            st->t += (uint32_t)part;
            if (st->t == st->dsize)
                st->t = 0;
            st->T += part;
        } else {
            for (i = 0; i < part; i++)
                put_byte(st, data[i], 1);
        }
        data += part;
        len -= part;
        if (st->T - st->flushed >= FLUSH_AT)
            flush(st);
    }
    if (st->far)
        far_step_save(st);
}

/*
 * Every side stream closes with a zero-length raw chunk description. A block
 * that is not short leaves it unread; finding another description there instead
 * means that the file has lost data.
 */
static void expect_end_mark(stream_state *st)
{
    unsigned type;
    uint32_t B;

    if (st->ended)
        return;
    type = chunk_type(st);
    B = size_int(&st->side, &st->size[0]);
    if (type != 0x3F || B || st->side.err)
        lz_fail(st->rx, LZDEC_E_CORRUPT, "truncated stream: data is missing");
    st->ended = 1;
}

/* One block from one record (5.4). */
static void decode_block(stream_state *st, const uint8_t *rec, size_t len)
{
    run_ctx *rx = st->rx;
    const header *hd = st->hd;
    uint64_t produced = 0;
    size_t pos = 0;

    if (st->ended)
        lz_fail(rx, LZDEC_E_CORRUPT, "record after the end of its stream");
    while (produced < hd->bsize) {
        unsigned type = chunk_type(st);
        uint32_t A, B, C = 0;

        A = size_int(&st->side, &st->size[0]);
        B = type == 0x3F ? A : size_int(&st->side, &st->size[1]);
        if (type >= 1 && type <= 11)
            C = size_int(&st->side, &st->size[2]);
        if (st->side.err)
            lz_fail(rx, LZDEC_E_CORRUPT, "side stream ends too early");
        st->prev_type = type;
        st->type = type;
        st->rho = (uint64_t)C * (type >= 1 && type <= 4 ? type :
                                 type == 5 ? 2 : type == 6 || type == 7 ? 4 : 1);
        st->rm = (uint32_t)(st->rho % st->dsize);
        if (type < 0x25)
            st->mask = type_mask(type);
        if (B > len - pos)
            lz_fail(rx, LZDEC_E_CORRUPT, "chunk is larger than its record");
        if (type == 0x3F) {
            if (!B) {
                st->ended = 1;
                break;
            }
            raw_chunk(st, rec + pos, B);
            produced += B;
        } else {
            if (B < 4 || A > hd->bsize)
                lz_fail(rx, LZDEC_E_CORRUPT, "invalid chunk size");
            st->A = A;
            compressed_chunk(st, rec + pos, B);
            produced += st->n;
        }
        pos += B;
    }
    flush(st);
}

/* Writes what the threads still hold and stops them. */
static void finish_threads(run_ctx *rx)
{
    pool_drain(rx->pool);
    pool_free(rx->pool);
    rx->pool = NULL;
}

/* ---- header -------------------------------------------------------------- */

/* NULL if the 9 bytes are an acceptable header, else why not. */
static const char *check_header(const uint8_t *b, header *hd,
                                lzdec_status *status)
{
    uint32_t h0 = le32(b), h1 = le32(b + 4);
    int ok;

    hd->mkb = h0 & 15;
    hd->wsb = (h0 >> 4) & 15;
    hd->llb = (h0 >> 8) & 15;
    hd->hrb = (h0 >> 12) & 15;
    hd->hpb = (h0 >> 16) & 15;
    hd->ph0 = (h0 >> 20) & 7;
    hd->aev = (h0 >> 23) & 7;
    hd->cev = (h0 >> 26) & 3;
    hd->mix = (h0 >> 30) & 1;
    hd->lay = h0 >> 31;
    hd->age = h1 & 255;
    hd->rz = (h1 >> 11) & 3;
    hd->du = (h1 >> 13) & 127;
    hd->streams = ((h1 >> 20) & 15) + 1;
    hd->far = b[8] & 1;
    hd->raw = (b[8] >> 1) & 7;
    /* RSV (h1 bits 8-10) 1..4 is decoded like 0 */
    ok = hd->mkb <= 6 && hd->wsb <= 6 && hd->llb <= 8 && hd->hrb <= 6 &&
         hd->hpb <= 8 && hd->ph0 <= 4 && hd->aev <= 4 &&
         ((h0 >> 28) & 3) == 2 && (hd->rz == 1 || hd->age == 31) &&
         ((h1 >> 8) & 7) <= 4 && hd->rz <= 2 && hd->du >= 1 &&
         (b[8] >> 4) == 0;
    if (!ok) {
        *status = LZDEC_E_CORRUPT;
        return "invalid stream header";
    }
    if (hd->rz == 2) {
        *status = LZDEC_E_UNSUPPORTED;
        return "invalid stream header: RZ = 2 is not supported";
    }
    hd->dsize = (uint32_t)hd->du << 24;
    hd->bsize = ((h1 >> 24) + 1) << 21;
    if (hd->lay) {
        hd->streams = 1;
        hd->far = 0;
    }
    *status = LZDEC_OK;
    return NULL;
}

static void parse_header(run_ctx *rx, header *hd)
{
    uint8_t b[9];
    lzdec_status status;
    const char *why;

    read_exact(rx, b, 9);
    why = check_header(b, hd, &status);
    if (why)
        lz_fail(rx, status, why);
}

LZ_ENTRY lzdec_status lzdec_inspect(const uint8_t *data, size_t len,
                                    lzdec_info *info, char *msg, size_t msg_cap)
{
    header hd;
    lzdec_status status;
    const char *why;

    set_msg(msg, msg_cap, "");
    if (!info || (!data && len)) {
        set_msg(msg, msg_cap, "bad argument");
        return LZDEC_E_ARG;
    }
    if (len < LZDEC_HEADER_SIZE) {
        set_msg(msg, msg_cap, TRUNCATED);
        return LZDEC_E_CORRUPT;
    }
    why = check_header(data, &hd, &status);
    if (why) {
        set_msg(msg, msg_cap, why);
        return status;
    }
    info->du = hd.du;
    info->block_size = hd.bsize;
    info->lay = hd.lay;
    info->streams = hd.streams;
    info->far_copies = hd.far;
    info->rz = hd.rz;
    info->mix = hd.mix;
    info->raw = hd.raw;
    return LZDEC_OK;
}

/* ---- LAY = 0: streams interleaved record by record ----------------------- */

static void decode_stream_job(void *ctx, job *j)
{
    stream_state *st = ((stream_state **)ctx)[j->stream];

    st->rx = &j->rx;
    decode_block(st, j->rec.p, j->rec.len);
}

/* Bytes one block can produce when its record has at most "len" bytes. */
static uint64_t output_bound(const header *hd, uint64_t len)
{
    /* + 64 KiB: a far copy may run past the end of its chunk */
    return hd->bsize + 65536 + (len > hd->bsize ? len : hd->bsize);
}

/*
 * Whether "count" blocks of "size" bytes and "extra" further ones of "esize"
 * can be had at the same time. Nothing is kept.
 */
static int room_for(uint64_t size, unsigned count, uint64_t esize,
                    unsigned extra)
{
    void *got[160];
    size_t len[160];
    unsigned n = 0, i;
    int ok = 1;

    for (i = 0; ok && i < count + extra + 1 && n < 160; i++) {
        uint64_t want = i < count ? size : i < count + extra ? esize : SPARE_ROOM;

        ok = want <= SIZE_MAX / 2 && (got[n] = lz_reserve((size_t)want)) != NULL;
        if (ok)
            len[n++] = (size_t)want;
    }
    while (n) {
        n--;
        lz_unreserve(got[n], len[n]);
    }
    return ok;
}

/*
 * Threads for the streams of a file, or NULL to decode on the calling thread.
 * Threads must not make anything fail that one thread does: under a memory
 * limit, or in a process whose address space is limited, the jobs must fit
 * beside everything the single-threaded decoder may come to take (every window
 * at full size). Far copies take an amount that is not known in advance, so
 * they then use one thread.
 */
static pool *stream_pool(run_ctx *rx, const header *hd, stream_state **st,
                         uint64_t max_record)
{
    lz_heap *h = rx->heap;
    unsigned threads = rx->par->threads, slots;
    uint64_t per, fit;
    int limited;

    if (threads > hd->streams)
        threads = hd->streams;
    if (threads < 2)
        return NULL;
    limited = lz_limited_process();
    if ((h->limit || limited) && hd->far)
        return NULL;
    slots = threads + 2;
    per = max_record + output_bound(hd, max_record) + JOB_SLACK;
    if (max_record >= JOB_BUDGET)
        return NULL;
    fit = (JOB_BUDGET - max_record) / per;
    if (h->limit) {
        uint64_t windows = (uint64_t)hd->streams * hd->dsize;
        uint64_t room = h->limit > h->used ? h->limit - h->used : 0;

        if (room < windows + max_record)
            return NULL;
        room -= windows + max_record;
        if (fit > room / per)
            fit = room / per;
    }
    if (fit < 2)
        return NULL;
    if (slots > fit)
        slots = (unsigned)fit;
    if (threads > slots)
        threads = slots;
    while (limited &&
           !room_for((uint64_t)hd->dsize + hd->dsize / 4, hd->streams,
                     slots * per + threads * THREAD_ROOM, 1)) {
        if (threads <= 2)
            return NULL;
        threads /= 2;
        slots = threads;
    }
    return pool_new(rx, decode_stream_job, st, threads, slots);
}

static void decode_interleaved(run_ctx *rx, const header *hd)
{
    stream_state **st = lz_alloc(rx, 16 * sizeof(*st));
    lz_heap *main_heap = rx->heap;
    uint32_t max_record[16], largest = 0;
    buffer rec = {0};
    pool *p;
    unsigned i, j = 0;
    int any = 0;

    for (i = 0; i < hd->streams; i++) {
        buffer far = {0}, side = {0};
        uint8_t k[2];

        st[i] = state_new(rx, hd);
        if (hd->far) {
            read_buffer(rx, &far, read_u32(rx));
            st[i]->far = far_new(rx, far.p, far.len);
        }
        read_exact(rx, k, 2);
        max_record[i] = (uint32_t)(k[0] | k[1] << 8) << 16;
        if (max_record[i] > largest)
            largest = max_record[i];
        read_buffer(rx, &side, read_u32(rx));
        set_side(st[i], &side);
    }

    p = stream_pool(rx, hd, st, largest);
    if (p) {
        /* the streams' states share the heap from here on */
        if (lz_mutex_init(rx->heap_mutex)) {
            pool_free(p);
            p = NULL;
        } else {
            main_heap->lock = rx->heap_mutex;
            rx->pool = p;
        }
    }

    for (;;) {
        uint8_t b[4] = {0};
        job *jb = p ? pool_slot(p) : NULL;
        size_t got;
        uint32_t L;

        rx->reading = 1;
        got = read_some(rx, b, 4);
        L = le32(b);
        if (got < 4 && !(got && any && !L))
            lz_fail(rx, LZDEC_E_CORRUPT, NO_END);
        if (!L)
            break;
        if (L > max_record[j])
            lz_fail(rx, LZDEC_E_CORRUPT, "record larger than declared");
        if (jb) {
            rx->heap = &jb->heap;
            read_buffer(rx, &jb->rec, L);
            rx->heap = main_heap;
            jb->stream = (int)j;
            jb->in_end = rx->consumed;
            rx->reading = 0;
            pool_submit(p, jb);
        } else {
            read_buffer(rx, &rec, L);
            rx->reading = 0;
            decode_block(st[j], rec.p, rec.len);
            lz_report(rx, rx->consumed);
        }
        any = 1;
        j = (j + 1) % hd->streams;
    }
    rx->reading = 0;
    if (p)
        finish_threads(rx);
    for (i = 0; i < hd->streams; i++) {
        st[i]->rx = rx;
        expect_end_mark(st[i]);
    }
}

/* ---- LAY = 1: independent blocks ----------------------------------------- */

static void decode_one(run_ctx *rx, const header *hd, buffer *side,
                       const buffer *rec)
{
    stream_state *st = state_new(rx, hd);

    set_side(st, side);
    decode_block(st, rec->p, rec->len);
    expect_end_mark(st);
    state_free(rx, st);
}

static void decode_block_job(void *ctx, job *j)
{
    j->rx.heap = &j->heap;
    decode_one(&j->rx, ctx, &j->side, &j->rec);
    /* state_free released the side stream */
    lz_heap_release(&j->heap);
    memset(&j->rec, 0, sizeof(j->rec));
    memset(&j->side, 0, sizeof(j->side));
}

/* What has been read of the next block, and of the blocks before it. */
typedef struct {
    int any;                    /* at least one block was seen */
    int have_v, have_l;
    uint32_t V, L;
    buffer side;                /* p == NULL until read */
    uint32_t largest;           /* largest record before this block */
} next_block;

/* Reads V; returns 0 at the end of the file. */
static int read_v(run_ctx *rx, next_block *nx)
{
    uint8_t b[4] = {0};
    size_t got = read_some(rx, b, 4);

    nx->V = le32(b);
    if (got < 4 && !(got && nx->any && !nx->V))
        lz_fail(rx, LZDEC_E_CORRUPT, NO_END);
    nx->have_v = nx->V != 0;
    return nx->have_v;
}

/* Memory a job takes for a block whose side stream and record have V and L
   bytes (L <= the block size counts as that). */
static uint64_t block_bytes(const header *hd, uint64_t v, uint64_t l)
{
    uint64_t out = output_bound(hd, l);
    uint64_t n = sizeof(stream_state) + JOB_SLACK + v + l + out;

    n += win_size(WIN_FIRST, hd->dsize, out + 32);
    if (hd->rz == 1)
        n += (uint64_t)(hd->age + 1) * 2048 * 256 * sizeof(uint32_t) +
             2 * 256 * sizeof(uint32_t);
    return n;
}

/*
 * Decodes blocks on several threads. Returns 1 at the end of the file, or 0 when
 * the rest has to be decoded on the calling thread: no threads, or the next
 * block does not fit a job's share of the memory; nx then says what has been
 * read of it. "max_record" is what the file declares.
 */
static int threaded_blocks(run_ctx *rx, const header *hd, next_block *nx,
                           uint64_t max_record)
{
    lz_heap *main_heap = rx->heap;
    uint64_t budget = JOB_BUDGET, share, per, fit;
    unsigned threads = rx->par->threads, slots;
    pool *p;

    if (threads > MAX_THREADS)
        threads = MAX_THREADS;
    if (threads < 2)
        return 0;
    if (main_heap->limit && main_heap->limit < budget)
        budget = main_heap->limit;
    if (max_record < hd->bsize)
        max_record = hd->bsize;
    per = block_bytes(hd, hd->bsize / 2, max_record);
    fit = budget / per;
    if (fit < 2)
        return 0;
    slots = threads + 2;
    if (slots > fit)
        slots = (unsigned)fit;
    if (threads > slots)
        threads = slots;
    share = budget / slots;
    /* one share more than the jobs have: the calling thread may need it */
    while (lz_limited_process() &&
           !room_for(share, slots + 1, THREAD_ROOM, threads)) {
        if (threads <= 2)
            return 0;
        threads /= 2;
        slots = threads;
    }
    p = pool_new(rx, decode_block_job, (void *)hd, threads, slots);
    if (!p)
        return 0;
    rx->pool = p;

    for (;;) {
        job *jb = pool_slot(p);

        rx->reading = 1;
        if (!read_v(rx, nx))
            break;
        if (block_bytes(hd, nx->V, 0) > share)
            goto serial;
        rx->heap = &jb->heap;
        read_buffer(rx, &jb->side, nx->V);
        rx->heap = main_heap;
        nx->L = read_u32(rx);
        if (block_bytes(hd, nx->V, nx->L) > share) {
            nx->have_l = 1;
            nx->side = jb->side;
            goto serial;
        }
        rx->heap = &jb->heap;
        read_buffer(rx, &jb->rec, nx->L);
        rx->heap = main_heap;
        rx->reading = 0;
        jb->stream = -1;
        jb->in_end = rx->consumed;
        pool_submit(p, jb);
        nx->any = 1;
        nx->have_v = 0;
        if (nx->L > nx->largest)
            nx->largest = nx->L;
    }
    rx->reading = 0;
    finish_threads(rx);
    return 1;

serial:
    rx->reading = 0;
    pool_drain(p);
    if (nx->side.p) {           /* move it out of the job's heap */
        uint8_t *copy = lz_alloc(rx, nx->side.len);

        memcpy(copy, nx->side.p, nx->side.len);
        nx->side.p = copy;
        nx->side.cap = nx->side.len;
    }
    finish_threads(rx);
    return 0;
}

static void decode_independent(run_ctx *rx, const header *hd)
{
    next_block nx = {0};
    buffer rec = {0};
    uint8_t k[2];

    read_exact(rx, k, 2);
    if (!threaded_blocks(rx, hd, &nx, (uint64_t)(k[0] | k[1] << 8) << 16)) {
        /* the record buffer is as large as if no thread had been used */
        if (nx.largest) {
            rec.p = lz_alloc(rx, nx.largest);
            rec.cap = nx.largest;
        }
        for (;;) {
            if (!nx.have_v && !read_v(rx, &nx))
                break;
            if (!nx.side.p)
                read_buffer(rx, &nx.side, nx.V);
            read_buffer(rx, &rec, nx.have_l ? nx.L : read_u32(rx));
            decode_one(rx, hd, &nx.side, &rec);
            lz_report(rx, rx->consumed);
            memset(&nx.side, 0, sizeof(nx.side));
            nx.have_v = nx.have_l = 0;
            nx.any = 1;
        }
    }
    /* Only an empty file has no block, and it declares no record size. */
    if (!nx.any && (k[0] | k[1]))
        lz_fail(rx, LZDEC_E_CORRUPT, "truncated stream: data is missing");
}

/* 53248 - round(4096 * log2 i), in integers (3.6). */
static void price_table(uint16_t *q)
{
    unsigned i, k;

    q[0] = 65535;
    for (i = 1; i < 8192; i++) {
        unsigned e = bitlen(i) - 1;
        uint64_t m = (uint64_t)i << (31 - e);     /* mantissa in [1, 2), Q31 */
        uint32_t frac = 0;

        for (k = 0; k < 24; k++) {
            m = m * m >> 31;
            frac <<= 1;
            if (m >> 32) {
                m >>= 1;
                frac |= 1;
            }
        }
        q[i] = (uint16_t)(53248 - (((e << 24 | frac) + 2048) >> 12));
    }
}

LZ_ENTRY lzdec_status lzdec_run(const lzdec_params *params, char *msg, size_t msg_cap)
{
    struct call {
        run_ctx rx;
        lz_heap heap;
        uint16_t qtab[8192];
        header hd;
        struct lz_mutex heap_mutex;
    } *c;
    run_ctx *rx;
    lzdec_status status;

    set_msg(msg, msg_cap, "");
    if (!params || !params->read || !params->write) {
        set_msg(msg, msg_cap, "bad argument");
        return LZDEC_E_ARG;
    }
    c = calloc(1, sizeof(*c));
    if (!c) {
        set_msg(msg, msg_cap, "out of memory");
        return LZDEC_E_MEMORY;
    }
    rx = &c->rx;
    rx->par = params;
    rx->msg = msg;
    rx->msg_cap = msg_cap;
    rx->heap = &c->heap;
    rx->heap_mutex = &c->heap_mutex;
    c->heap.limit = params->memory_limit;
    price_table(c->qtab);
    rx->called = lz_millis();
    rx->qtab = c->qtab;

    if (!setjmp(rx->fail)) {
        parse_header(rx, &c->hd);
        if (c->hd.lay)
            decode_independent(rx, &c->hd);
        else
            decode_interleaved(rx, &c->hd);
        lz_report(rx, rx->consumed);
        rx->status = LZDEC_OK;
    } else if (rx->reading && rx->pool && rx->status != LZDEC_E_CANCELLED) {
        /* Reading ran ahead of the output: an error in an earlier block
           comes first. */
        lzdec_status read_status = rx->status;

        rx->reading = 0;
        if (!setjmp(rx->fail)) {
            pool_drain(rx->pool);
            rx->status = read_status;
        }
    }
    status = rx->status;
    pool_free(rx->pool);
    if (c->heap.lock)
        lz_mutex_destroy(c->heap.lock);
    lz_heap_release(&c->heap);
    free(c);
    return status;
}
