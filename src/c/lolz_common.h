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
    uint16_t u = (uint16_t)v;
    return (u & 0x8000u) ? (int32_t)u - 0x10000 : (int32_t)u;
}

static inline int32_t lolz_s8(uint32_t v)
{
    uint32_t u = v & 0xFFu;
    return (u & 0x80u) ? (int32_t)u - 0x100 : (int32_t)u;
}

static inline uint32_t lolz_bitlen32(uint32_t v)
{
    uint32_t n = 0;
    while (v != 0u) {
        n++;
        v >>= 1;
    }
    return n;
}

static inline uint32_t lolz_bitlen64(uint64_t v)
{
    uint32_t n = 0;
    while (v != 0u) {
        n++;
        v >>= 1;
    }
    return n;
}

static inline uint32_t lolz_ctz32(uint32_t v)
{
    uint32_t n = 0;
    if (v == 0u) {
        return 32u;
    }
    while ((v & 1u) == 0u) {
        n++;
        v >>= 1;
    }
    return n;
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
} lolz_ring;

int lolz_ring_init(lolz_ring *r, uint64_t size, lolz_ctx *c);
void lolz_ring_free(lolz_ring *r);
uint8_t lolz_ring_read(lolz_ring *r, int64_t idx);
void lolz_ring_write(lolz_ring *r, int64_t idx, uint8_t v);
uint8_t lolz_ring_read_u(lolz_ring *r, uint64_t idx);
void lolz_ring_write_u(lolz_ring *r, uint64_t idx, uint8_t v);
void lolz_ring_read_range(lolz_ring *r, uint64_t start, uint64_t len,
                          uint8_t *out);
void lolz_ring_fill(lolz_ring *r, int64_t start, uint64_t len, uint8_t v);
uint64_t lolz_ring_mod_sub(uint64_t size, uint64_t a, uint64_t b);

/* Input loading. */
int lolz_input_validate(const loly_input_t *in, char *msg);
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
int lolz_progress(lolz_ctx *c, uint32_t stage);
int lolz_tick(lolz_ctx *c);
void lolz_progress_set_total(lolz_ctx *c, uint64_t total);
void lolz_progress_set_processed(lolz_ctx *c, uint64_t processed);
void lolz_progress_advance(lolz_ctx *c, uint64_t delta);
void lolz_progress_complete(lolz_ctx *c);

#endif /* LOLZ_COMMON_H */
