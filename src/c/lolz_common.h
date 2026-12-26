/* lolz_common.h -- shared decode context, ring buffer, input and sink helpers. */
#ifndef LOLZ_COMMON_H
#define LOLZ_COMMON_H

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#include "loly_dec.h"

#define LOLZ_OBUF_SIZE 65536u

typedef struct lolz_ctx {
    /* input stream (fully loaded in memory for the duration of the call) */
    const uint8_t *in;
    size_t in_len;

    /* error reporting */
    loly_status_t status;
    int failed;
    char err[256];
    /* The encoder ran short of memory somewhere it can carry on from, so its
     * output is valid but not the one it would normally produce. */
    int degraded;

    /* output */
    loly_write_fn write;
    void *write_user;
    int test_only;
    uint64_t max_output;
    uint64_t out_total;
    uint8_t obuf[LOLZ_OBUF_SIZE];
    size_t obuf_len;

    /* progress */
    loly_progress_fn progress;
    void *progress_user;
    uint32_t steps;
    uint64_t blocks;
    uint64_t total_input;
    uint64_t processed_input;
    uint32_t progress_pass;
    uint32_t progress_pass_count;
    uint64_t progress_partial;   /* encoded bytes of the current chunk */
} lolz_ctx;

/* Error helpers: return 0 for convenience.  The first error is kept. */
void lolz_err_init(lolz_ctx *c);
int lolz_fail(lolz_ctx *c, loly_status_t st, const char *fmt, ...);
void lolz_err_message(loly_error_t *error, loly_status_t st, const char *msg);

/* Little-endian and bit helpers. */
static inline uint32_t lolz_le16(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8);
}

static inline uint32_t lolz_le32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline int32_t lolz_s16(uint32_t v)
{
    return (int32_t)(((uint32_t)(uint16_t)v ^ 0x8000u) - 0x8000u);
}

/* Signed 16-bit comparison against a 15-bit non-negative slot (0..0x7fff).
   Equivalent to (int16_t)th > (int16_t)slot without signed casts. */
static inline int lolz_s16_gt_slot(uint16_t th, uint32_t slot)
{
    return (uint32_t)(th ^ 0x8000u) > slot + 0x8000u;
}

static inline int32_t lolz_s8(uint32_t v)
{
    return (int32_t)((((uint32_t)v & 0xFFu) ^ 0x80u) - 0x80u);
}

static inline uint32_t lolz_bitlen32(uint32_t v)
{
#if defined(__GNUC__) || defined(__clang__)
    return (v != 0u) ? (uint32_t)(32 - __builtin_clz((unsigned int)v)) : 0u;
#else
    uint32_t n = 0;
    while (v != 0u) {
        n++;
        v >>= 1;
    }
    return n;
#endif
}

static inline uint32_t lolz_bitlen64(uint64_t v)
{
#if defined(__GNUC__) || defined(__clang__)
    return (v != 0u) ? (uint32_t)(64 - __builtin_clzll((unsigned long long)v))
                     : 0u;
#else
    uint32_t n = 0;
    while (v != 0u) {
        n++;
        v >>= 1;
    }
    return n;
#endif
}

static inline uint32_t lolz_ctz32(uint32_t v)
{
#if defined(__GNUC__) || defined(__clang__)
    return (v != 0u) ? (uint32_t)__builtin_ctz((unsigned int)v) : 32u;
#else
    uint32_t n = 0;
    if (v == 0u) {
        return 32u;
    }
    while ((v & 1u) == 0u) {
        n++;
        v >>= 1;
    }
    return n;
#endif
}

static inline uint8_t lolz_zigzag_s8(uint32_t v)
{
    int32_t x = lolz_s8(v);
    if (x >= 0) {
        return (uint8_t)(x << 1);
    }
    return (uint8_t)((-x << 1) - 1);
}

/* Lazy-page ring buffer (64 KiB pages, Python reference Ring semantics). */
typedef struct lolz_ring {
    uint64_t size;
    uint8_t **pages;
    size_t npages;
    /* A page could not be allocated, so bytes written to it are lost and
       anything decoded from the ring since may be wrong: the codec must
       stop with an error. */
    int oom;
} lolz_ring;

int lolz_ring_init(lolz_ring *r, uint64_t size, lolz_ctx *c);
void lolz_ring_free(lolz_ring *r);
uint8_t *lolz_ring_page_ensure(lolz_ring *r, uint64_t page);
uint8_t lolz_ring_read(lolz_ring *r, int64_t idx);
void lolz_ring_write(lolz_ring *r, int64_t idx, uint8_t v);
uint8_t lolz_ring_read_u(lolz_ring *r, uint64_t idx);
void lolz_ring_write_u(lolz_ring *r, uint64_t idx, uint8_t v);
void lolz_ring_write_bytes(lolz_ring *r, uint64_t start, const uint8_t *data,
                           uint64_t len);
void lolz_ring_read_range(lolz_ring *r, uint64_t start, uint64_t len,
                          uint8_t *out);
void lolz_ring_fill(lolz_ring *r, int64_t start, uint64_t len, uint8_t v);
uint64_t lolz_ring_mod_sub(uint64_t size, uint64_t a, uint64_t b);

/* Inline fast accessors for hot decode loops.  Indices are normalized to
   [0, size); unwritten pages read as zero and are allocated on write. */
static inline uint64_t lolz_ring_norm(const lolz_ring *r, uint64_t idx)
{
    return (idx < r->size) ? idx : (idx % r->size);
}

static inline uint8_t lolz_ring_get_u_fast(lolz_ring *r, uint64_t idx)
{
    uint64_t m = lolz_ring_norm(r, idx);
    uint8_t *pg = r->pages[m >> 16];
    return (pg != NULL) ? pg[m & 0xFFFFu] : 0u;
}

static inline void lolz_ring_set_u_fast(lolz_ring *r, uint64_t idx, uint8_t v)
{
    uint64_t m = lolz_ring_norm(r, idx);
    uint8_t *pg = r->pages[m >> 16];
    if (pg == NULL) {
        pg = lolz_ring_page_ensure(r, m >> 16);
        if (pg == NULL) {
            return;
        }
    }
    pg[m & 0xFFFFu] = v;
}

static inline uint8_t lolz_ring_read_fast(lolz_ring *r, int64_t idx)
{
    if (idx >= 0 && (uint64_t)idx < r->size) {
        return lolz_ring_get_u_fast(r, (uint64_t)idx);
    }
    return lolz_ring_read(r, idx);
}

/* The original stores a 3-byte raw token (state 7) with a 4-byte write and a
   6-byte DXT token (state 1) with an 8-byte write, so the ring bytes just
   after such a token are zeroed although they are not output.  Literal
   contexts and matches at a distance close to the dictionary size read them.
   The write is linear: at the end of the dictionary it lands in a guard area
   and does not wrap to position 0.  `cur' is the token start. */
static inline void lolz_ring_special_tail(lolz_ring *r, uint64_t cur, int sid)
{
    uint64_t i = cur + ((sid == 7) ? 3u : 6u);
    uint64_t end = cur + ((sid == 7) ? 4u : 8u);
    if (sid != 7 && sid != 1) {
        return;
    }
    for (; i < end && i < r->size; i++) {
        lolz_ring_set_u_fast(r, i, 0u);
    }
}

/* Input loading. */
int lolz_input_validate(const loly_input_t *in, char *msg);
/* A regular file read in order, when its remaining size is known. */
typedef struct lolz_input_file {
    int fd;
    FILE *fp;       /* opened here (path input), else NULL */
    int64_t start;  /* position to rewind to */
    size_t len;     /* bytes from start to the end */
} lolz_input_file;

/* 0 when the input is not such a file: load it with lolz_input_load. */
int lolz_input_file_open(const loly_input_t *in, lolz_input_file *f);
int lolz_input_file_read(lolz_input_file *f, uint8_t *dst, size_t len);
int lolz_input_file_at_end(lolz_input_file *f);
/* rewind: put the caller's descriptor back; 0 when that fails. */
int lolz_input_file_close(lolz_input_file *f, int rewind);
int lolz_input_load(const loly_input_t *in, uint8_t **buf, size_t *len,
                    int *allocated, loly_status_t *st, char *msg);
void lolz_input_free(uint8_t *buf, int allocated);
uint64_t lolz_input_size_hint(const loly_input_t *in);

/* Output and progress. */
void lolz_out_init(lolz_ctx *c, loly_write_fn write, void *user,
                   int test_only, uint64_t max_output,
                   loly_progress_fn progress, void *progress_user);
int lolz_out_flush(lolz_ctx *c);
int lolz_out_bytes(lolz_ctx *c, const uint8_t *data, size_t len);
int lolz_out_byte(lolz_ctx *c, uint8_t b);
int lolz_out_fill(lolz_ctx *c, uint8_t b, uint64_t len);
int lolz_progress(lolz_ctx *c, uint32_t stage);
int lolz_tick(lolz_ctx *c);
void lolz_progress_set_total(lolz_ctx *c, uint64_t total);
void lolz_progress_set_processed(lolz_ctx *c, uint64_t processed);
void lolz_progress_advance(lolz_ctx *c, uint64_t delta);
void lolz_progress_complete(lolz_ctx *c);

static inline int lolz_tick_fast(lolz_ctx *c)
{
    if (!c->failed && c->steps < 32767u) {
        c->steps++;
        return 1;
    }
    return lolz_tick(c);
}

static inline int lolz_out_byte_fast(lolz_ctx *c, uint8_t b)
{
    if (c->failed) {
        return 0;
    }
    if (c->max_output != 0u && c->out_total >= c->max_output) {
        return lolz_out_byte(c, b);
    }
    if (c->test_only) {
        c->out_total++;
        return 1;
    }
    if (c->obuf_len < (size_t)LOLZ_OBUF_SIZE - 1u) {
        c->obuf[c->obuf_len++] = b;
        c->out_total++;
        return 1;
    }
    return lolz_out_byte(c, b);
}

#endif /* LOLZ_COMMON_H */
