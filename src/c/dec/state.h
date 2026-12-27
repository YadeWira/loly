/* SPDX-License-Identifier: MIT */
/* Decoder state of one stream and the small helpers that work on it. */
#ifndef LZ_STATE_H
#define LZ_STATE_H

#include <setjmp.h>
#include <string.h>
#include "entropy.h"
#include "lzdec.h"
#include "names.h"

#define NCLASS 73

typedef uint16_t D4[5], D7[8], D8[9], D9[10], D16[17], D32[33];

/* A set of allocations that can be released together. */
typedef struct {
    void *blocks;               /* every live allocation */
    uint64_t used, limit;       /* bytes; limit 0 = unlimited */
    struct lz_mutex *lock;      /* set while several threads use the heap */
} lz_heap;

typedef struct {
    uint8_t *p;
    size_t cap, len;
} buffer;

/* Context of one decoding thread; lz_fail leaves through it. */
typedef struct {
    const lzdec_params *par;
    char *msg;
    size_t msg_cap;
    jmp_buf fail;
    lzdec_status status;
    uint64_t written;           /* output bytes of this context */
    lz_heap *heap;              /* where lz_alloc takes memory from */
    const uint16_t *qtab;       /* 8192 entries, shared */
    struct pool *pool;          /* NULL until threads are used */
    void *job;                  /* set in a worker: output goes to the job */
    struct lz_mutex *heap_mutex;    /* room for the heap's lock */
    int reading;                /* input is being read ahead of the output */
    uint64_t consumed;          /* input bytes read */
    uint64_t done;              /* of those, how many are fully delivered */
    uint32_t called;            /* when progress was last called, in ms */
} run_ctx;

LZ_NORETURN void lz_fail(run_ctx *rx, lzdec_status st, const char *text);
void *lz_alloc(run_ctx *rx, uint64_t size);                  /* zeroed */
void *lz_grow(run_ctx *rx, void *ptr, uint64_t new_size);    /* keeps data */
void lz_free(run_ctx *rx, void *ptr);
void lz_heap_release(lz_heap *h);
/* Calls progress if it is time to; in a worker, leaves when the result is no
   longer wanted. */
void lz_tick(run_ctx *rx);
void lz_report(run_ctx *rx, uint64_t done);                  /* and calls it */

typedef struct {
    unsigned mkb, wsb, llb, hrb, hpb, ph0, aev, cev, mix, lay;
    unsigned age, rz, du, streams, far, raw;
    uint32_t dsize, bsize;
} header;

typedef struct {                /* literal and match objects (7, 8, 9) */
    uint16_t is_match[NCLASS][16], is_struct[NCLASS][16];
    D16 hi_a[NCLASS][64], hi_b[NCLASS][256];
    D16 lo_a[NCLASS][32], lo_b[NCLASS][256];
    uint16_t w_hi[64][NCLASS][16], w_lo[64][NCLASS][16];
    D16 kind_a[NCLASS][16], kind_b[2049];
    uint16_t kind_w[64][16];
    D8 short_hi[NCLASS], short_lo[NCLASS][2][8];
    struct {
        D16 slot, slot_b[33], slot_ext, mid[31], low[16][31];
        uint16_t slot_w[16], par[16][31];
    } dist[2];
    uint16_t len23[1200];
    D16 far_len1[NCLASS][18], far_len2[9];
    D16 older[NCLASS][16];
    D8 re_len[NCLASS][16][2];
    D16 re_len1[NCLASS][16][2], re_len2[2];
    D16 ro_len1[NCLASS][16], ro_len2, ro_slot[8];
    uint16_t ro_bits[512];
} lz_model;

typedef struct {                /* texture objects (11 - 15) */
    D7 nb0[8][8][8], nb1[8][8][8][8];
    D8 pl0[6][6][8], pl1[6][6][8];
    D32 bf_b0[8][8], bf_b1[32], bf_r0[32][64], bf_r1[32][64];
    D8 bf_h0[32], bf_h1[32], bf_l0[8][32], bf_l1[8][32];
    D32 rf_r0[32][16], rf_r1[32], rf_b0[32][64], rf_b1[32][64];
    D8 rf_h0[32], rf_h1[32], rf_l0[8][32], rf_l1[8][32];
    struct {
        D4 px0[4], top[4][4], edge[4][4], inner[4][4][4][4];
    } ci[8][2];
    D16 nib[16][16][16];
    D9 v0n[9][9];
    uint16_t v0b[9][8][8][4][3];
    uint16_t v1g[8][2], v2g[9][2];
    D16 v1a[256], v1b[16][256], v1c[256][2], v1d[16][256][2];
    D16 v2a[9][8][2], v2b[16][9][8][2], v2c[16][5], v2d[16][16][5];
    D16 v3a[64][8], v3b[16][64][8], v3c[64][8], v3d[16][64][8];
    struct {
        D8 edge[17][8], inner[8][8][8][8];
    } ai[8];
} tex_model;

typedef struct {                /* sample token objects (16) */
    int16_t w[10][3][8];        /* per width and byte position: F, P, Q */
    D16 res[10][16][16][16];
    D9 cnt[4][9][8][16];
    uint16_t bits1[8][128], bits2[8][2048];
    D8 sym3[8][512];
    D16 sym4[8][2048];
} smp_model;

typedef struct {
    unsigned v, w;
} selector;

struct far_state;

typedef struct {
    run_ctx *rx;
    const header *hd;

    uint8_t *win;               /* dictionary ring, as far as it was needed */
    uint32_t cap;               /* bytes of it that exist; the rest are zero */
    uint32_t dsize, t;          /* ring size and position */
    uint64_t T, flushed;        /* output position; bytes already written */
    unsigned p;                 /* last produced byte */

    unsigned s;                 /* token history */
    uint32_t H[22];
    uint32_t mask;
    unsigned prev_type;
    selector sel_colour, sel_alpha, sel_sample;
    uint32_t smp_last[5];

    uint32_t *ro_buf, *ro_head, *ro_count, ro_cap;   /* RZ = 1 only */
    struct far_state *far;                          /* FAR only */

    /* side stream: coder, size-integer objects */
    rans side;
    uint8_t *side_buf;
    uint16_t same[2];
    unsigned same_prev;
    D16 ty1, ty2;
    struct size_code {
        unsigned z, g;
        uint16_t nz[4];
        D16 mg1[32], mg2[32];
        uint16_t tr[31][64];
    } size[3];

    /* the chunk being decoded */
    unsigned type;
    uint64_t rho;               /* row distance */
    uint32_t rm;                /* rho mod dsize */
    uint64_t A, n;
    int ended;                  /* the side stream's end mark was read */

    lz_model lz;
    tex_model tex;
    smp_model smp;
} stream_state;

static inline unsigned bitlen(uint64_t v)
{
#ifdef __GNUC__
    return v ? 64u - (unsigned)__builtin_clzll(v) : 0;
#else
    unsigned n = 0;

    while (v) {
        v >>= 1;
        n++;
    }
    return n;
#endif
}

static inline int iabs(int v) { return v < 0 ? -v : v; }
static inline int int8_of(int v) { return ((v & 255) ^ 128) - 128; }
static inline unsigned zig8(int d) { return d >= 0 ? 2u * (unsigned)d : 2u * (unsigned)-d - 1; }
static inline int unzig(unsigned y) { return (y & 1) ? -(int)((y + 1) / 2) : (int)(y / 2); }

static inline int med(int l, int t, int x)
{
    int lo = l < t ? l : t, hi = l < t ? t : l;

    return x >= hi ? lo : x <= lo ? hi : l + t - x;
}

/* Fills an array of distributions: the first one, then copies of it. */
static inline void init_sym(uint16_t *a, size_t cells, unsigned n)
{
    size_t i, done = n + 1;

    for (i = 0; i < done; i++)
        a[i] = (uint16_t)(32768u * i / n);
    for (; done < cells; done += i) {
        i = done < cells - done ? done : cells - done;
        memcpy(a + done, a, i * sizeof(a[0]));
    }
}

static inline void init_cells(uint16_t *a, size_t cells, unsigned v)
{
    size_t i;

    for (i = 0; i < cells; i++)
        a[i] = (uint16_t)v;
}

#define INIT_SYM(obj, n) \
    init_sym((uint16_t *)&(obj), sizeof(obj) / sizeof(uint16_t), (n))
#define INIT_CELLS(obj, v) \
    init_cells((uint16_t *)&(obj), sizeof(obj) / sizeof(uint16_t), (v))

void lz_win_grow(stream_state *st, uint64_t end);

/* Makes ring positions below "end" (or the whole ring) writable. */
static inline void win_reserve(stream_state *st, uint64_t end)
{
    if (end > st->cap && st->cap < st->dsize)
        lz_win_grow(st, end);
}

/* The byte at ring position "pos" < dsize. */
static inline unsigned win_at(const stream_state *st, uint32_t pos)
{
    return pos < st->cap ? st->win[pos] : 0;
}

/* Ring byte at any position near the ring (negative and beyond included). */
static inline unsigned ring_at(const stream_state *st, int64_t pos)
{
    while (pos < 0)
        pos += st->dsize;
    while (pos >= (int64_t)st->dsize)
        pos -= st->dsize;
    return win_at(st, (uint32_t)pos);
}

/* R[k] and U[k] of the format, relative to ring position "base". */
static inline unsigned rd_R(const stream_state *st, uint32_t base, int k)
{
    return ring_at(st, (int64_t)base + k);
}

static inline unsigned rd_U(const stream_state *st, uint32_t base, int k)
{
    return ring_at(st, (int64_t)base - st->rm + k);
}

static inline void ro_add(stream_state *st, unsigned key, uint32_t pos)
{
    uint32_t h = st->ro_head[key];

    st->ro_buf[(size_t)key * st->ro_cap + h] = pos;
    st->ro_head[key] = h + 1 == st->ro_cap ? 0 : h + 1;
    if (st->ro_count[key] < st->ro_cap)
        st->ro_count[key]++;
}

/* Output one byte; "listed" says whether it enters the reduced-offset lists. */
static inline void put_byte(stream_state *st, unsigned b, int listed)
{
    if (listed && st->ro_buf)
        ro_add(st, st->p, st->t);
    if (st->t >= st->cap)
        lz_win_grow(st, (uint64_t)st->t + 1);
    st->win[st->t] = (uint8_t)b;
    st->p = b;
    if (++st->t == st->dsize)
        st->t = 0;
    st->T++;
}

void lz_model_init(lz_model *m);
void tex_model_init(tex_model *m);
void smp_model_init(smp_model *m);

unsigned lz_literal(stream_state *st, rans *rc, unsigned c);
void lz_match(stream_state *st, rans *rc, unsigned c);

/* Structured tokens. Each returns the number of bytes it produced. */
unsigned tok_colour_ends(stream_state *st, rans *rc);
unsigned tok_colour_indices(stream_state *st, rans *rc);
unsigned tok_alpha4(stream_state *st, rans *rc);
unsigned tok_alpha_ends(stream_state *st, rans *rc);
unsigned tok_alpha_indices(stream_state *st, rans *rc);
unsigned tok_sample(stream_state *st, rans *rc, unsigned width);
void selector_update(selector *sel, const uint32_t *price, unsigned count,
                     unsigned lim);

struct far_state *far_new(run_ctx *rx, const uint8_t *data, size_t len);
void far_step_save(stream_state *st);       /* 17.5 step 1 */
int far_step_copy(stream_state *st);        /* 17.5 step 2; 1 if copied */
uint64_t far_room(const stream_state *st);  /* bytes until the next save */

#endif
