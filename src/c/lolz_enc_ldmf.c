/* lolz_enc_ldmf.c -- encoder-side ldmf blob encoder, long-distance match
 * finder and descriptor planner. */
#include "lolz_enc_ldmf.h"
#include "lolz_enc_rans.h"
#include "lolz_ldmf.h"
#include "lolz_tables.h"

#include <stdlib.h>
#include <string.h>

#define LDMF_TGT_32x2 (&lolz_targets_sym32_step2[0][0])
#define LDMF_TGT_16x2 (&lolz_targets_sym16_step2[0][0])
#define LDMF_TGT_16x4 (&lolz_targets_sym16_step4[0][0])
#define LDMF_TGT_16x8 (&lolz_targets_sym16_step8[0][0])

/* ------------------------------------------------------------------------- */
/* ldmf blob forward encoder (inverse of lolz_ldmf.c blob decoder)           */
/* ------------------------------------------------------------------------- */

typedef struct ldmf_enc_blob {
    uint16_t *M;
    lolz_enc_evvec ev;
    lolz_ctx *ctx;
    int failed;
} ldmf_enc_blob;

typedef struct ldmf_desc_state {
    uint32_t ld6;
    uint64_t prev_a;
    uint64_t prev_b;
    uint64_t prev_c;
} ldmf_desc_state;

static int32_t ldmf_sfloor_shift(int32_t v, unsigned shift)
{
    if (v >= 0) {
        return v >> shift;
    }
    return ~((~v) >> shift);
}

static void ldmb_fail(ldmf_enc_blob *b, const char *msg)
{
    if (!b->failed) {
        b->failed = 1;
    }
    (void)lolz_fail(b->ctx, LOLY_ERR_INTERNAL, "%s", msg);
}

static void ldmb_bin(ldmf_enc_blob *b, uint32_t byte_off, unsigned bits,
                     unsigned shift, int bit)
{
    if (b->failed) {
        return;
    }
    if ((byte_off & 1u) != 0u ||
        byte_off + 2u > LOLZ_LDMF_MODEL_BYTES) {
        ldmb_fail(b, "ldmf model offset out of range");
        return;
    }
    lolz_enc_ev_bin(&b->ev, b->M, byte_off, bits, shift, bit);
    if (b->ev.failed) {
        ldmb_fail(b, "ldmf binary event failed");
    }
}

static void ldmb_sym16(ldmf_enc_blob *b, uint32_t thr_off,
                       const uint16_t *tgt, unsigned shift, int sym)
{
    if (b->failed) {
        return;
    }
    if (sym < 0 || sym > 15 || (thr_off & 1u) != 0u ||
        thr_off + 0x22u > LOLZ_LDMF_MODEL_BYTES) {
        ldmb_fail(b, "ldmf sym16 out of range");
        return;
    }
    lolz_enc_ev_sym16(&b->ev, b->M, thr_off, tgt, shift, sym);
    if (b->ev.failed) {
        ldmb_fail(b, "ldmf sym16 event failed");
    }
}

static void ldmb_sym32(ldmf_enc_blob *b, uint32_t thr_off,
                       const uint16_t *tgt, unsigned shift, int sym)
{
    size_t wi;
    uint32_t lo;
    uint32_t hi;
    uint32_t width;
    const uint16_t *row;
    int k;

    if (b->failed) {
        return;
    }
    if (sym < 0 || sym > 31 || (thr_off & 1u) != 0u ||
        thr_off + 0x42u > LOLZ_LDMF_MODEL_BYTES) {
        ldmb_fail(b, "ldmf sym32 out of range");
        return;
    }
    wi = (size_t)(thr_off >> 1);
    lo = (uint32_t)b->M[wi + (size_t)sym];
    hi = (uint32_t)b->M[wi + (size_t)sym + 1u];
    width = (hi - lo) & 0xFFFFu;
    if (width == 0u || width > 0x8000u) {
        ldmb_fail(b, "ldmf sym32 width invalid");
        return;
    }
    lolz_enc_ev_push(&b->ev, lo, width, 15u);
    if (b->ev.failed) {
        ldmb_fail(b, "ldmf sym32 event failed");
        return;
    }
    row = tgt + (size_t)sym * 32u;
    for (k = 0; k < 32; k++) {
        uint16_t old = b->M[wi + (size_t)k];
        int32_t d = lolz_s16((uint16_t)(row[k] - old));
        b->M[wi + (size_t)k] =
            (uint16_t)(old + ldmf_sfloor_shift(d, shift));
    }
}

static void ldmb_low_bits(ldmf_enc_blob *b, unsigned bits, uint32_t value)
{
    if (b->failed) {
        return;
    }
    if (bits == 0u) {
        return;
    }
    lolz_enc_ev_low_bits(&b->ev, bits, value);
    if (b->ev.failed) {
        ldmb_fail(b, "ldmf low-bit event failed");
    }
}

static void ldmb_bit_tree(ldmf_enc_blob *b, uint32_t byte_off,
                          uint32_t nbits, uint32_t node_mask,
                          uint64_t value)
{
    uint32_t node = 1u;
    int i;

    for (i = (int)nbits - 1; i >= 0; i--) {
        uint32_t poff = byte_off + node * 2u;
        int bit = (int)((value >> (unsigned)i) & 1u);
        ldmb_bin(b, poff, 14u, 4u, bit);
        node = ((uint32_t)bit + 2u * node) & node_mask;
    }
}

static void ldmb_blob_build(ldmf_enc_blob *b, uint32_t base, uint32_t ctx,
                         uint64_t value, uint32_t node_mask)
{
    uint32_t n;

    if (b->failed) {
        return;
    }
    if (ctx >= 48u) {
        ldmb_fail(b, "ldmf value context out of range");
        return;
    }
    if (value == 0u) {
        ldmb_bin(b, base + (ctx != 0u ? 2u : 0u), 15u, 5u, 0);
        return;
    }
    ldmb_bin(b, base + (ctx != 0u ? 2u : 0u), 15u, 5u, 1);
    n = lolz_bitlen64(value);
    if (n == 0u) {
        return;
    }
    n--;
    if (n > 46u) {
        ldmb_fail(b, "ldmf value too large");
        return;
    }
    if (n <= 30u) {
        ldmb_sym32(b, base + 0x10u + ctx * 0x42u, LDMF_TGT_32x2, 6u,
                   (int)n);
    } else {
        ldmb_sym32(b, base + 0x10u + ctx * 0x42u, LDMF_TGT_32x2, 6u, 31);
        ldmb_sym16(b, base + 0xC70u + ctx * 0x22u, LDMF_TGT_16x2, 5u,
                   (int)(n - 31u));
    }
    ldmb_bit_tree(b, base + 0x12D0u + n * 0x2000u, n, node_mask, value);
}

static void ldmb_find_match(ldmf_enc_blob *b, uint32_t base, uint32_t ctx,
                         uint64_t value)
{
    ldmb_blob_build(b, base, ctx, value, 0x3FFu);
}

static uint64_t ldmf_map_base(const uint8_t *bits, int idx)
{
    uint64_t base = 0u;
    int i;
    for (i = 0; i < idx; i++) {
        base += (uint64_t)1u << bits[i];
    }
    return base;
}

static void ldmb_put_block(ldmf_enc_blob *b, uint32_t thr_off, uint64_t value)
{
    int found = 0;
    int s1 = 0;
    int idx = 0;
    uint32_t raw = 0u;
    uint32_t sh = 0u;
    int cand_s1;
    int cand_idx;

    if (b->failed) {
        return;
    }
    if (value <= 11u) {
        ldmb_sym16(b, thr_off, LDMF_TGT_16x4, 6u, (int)value);
        return;
    }
    for (cand_s1 = 12; cand_s1 <= 15 && !found; cand_s1++) {
        for (cand_idx = 0; cand_idx < 15; cand_idx++) {
            uint32_t bits = (uint32_t)lolz_ldmf_code_a_bits[cand_idx];
            uint64_t baseval =
                ldmf_map_base(lolz_ldmf_code_a_bits, cand_idx);
            uint32_t cand_sh = bits - 2u;
            int64_t rem = (int64_t)value - (int64_t)cand_s1 -
                          (int64_t)baseval;
            uint64_t raw64;
            if (rem < 0 || (rem & 3) != 0) {
                continue;
            }
            raw64 = (uint64_t)rem >> 2;
            if (raw64 < ((uint64_t)1u << cand_sh)) {
                found = 1;
                s1 = cand_s1;
                idx = cand_idx;
                raw = (uint32_t)raw64;
                sh = cand_sh;
                break;
            }
        }
    }
    if (!found) {
        ldmb_fail(b, "ldmf block value out of range");
        return;
    }
    ldmb_sym16(b, thr_off, LDMF_TGT_16x4, 6u, s1);
    ldmb_sym16(b, thr_off + 0x22u, LDMF_TGT_16x4, 6u, idx);
    if (sh > 0u) {
        ldmb_low_bits(b, sh, raw);
    }
}

static void ldmb_put_piece(ldmf_enc_blob *b, uint32_t base, uint32_t ctx,
                         uint64_t value)
{
    int s1 = -1;
    uint32_t bits = 0u;
    uint64_t baseval = 0u;
    uint64_t residual;
    int i;

    if (b->failed) {
        return;
    }
    if (ctx >= 32u) {
        ldmb_fail(b, "ldmf piece ctx out of range");
        return;
    }
    if (value == 0u) {
        ldmb_bin(b, base + ctx * 2u, 16u, 7u, 0);
        return;
    }
    if (value > 65568u) {
        ldmb_fail(b, "ldmf piece value out of range");
        return;
    }
    ldmb_bin(b, base + ctx * 2u, 16u, 7u, 1);
    for (i = 0; i < 16; i++) {
        uint32_t ibits = (uint32_t)lolz_ldmf_code_b_bits[i];
        uint64_t ibase = ldmf_map_base(lolz_ldmf_code_b_bits, i);
        if (ibase < value && value <= ibase + ((uint64_t)1u << ibits)) {
            s1 = i;
            bits = ibits;
            baseval = ibase;
            break;
        }
    }
    if (s1 < 0) {
        ldmb_fail(b, "ldmf piece map entry missing");
        return;
    }
    residual = value - baseval - 1u;
    ldmb_sym16(b, base + ctx * 0x22u + 0x40u, LDMF_TGT_16x2, 5u, s1);
    if (bits > 4u) {
        uint32_t shift = ((bits > 8u) ? bits : 8u) - 4u;
        uint64_t s2 = residual >> shift;
        uint64_t low = residual & (((uint64_t)1u << shift) - 1u);
        uint64_t s3;
        if (s2 >= 16u) {
            ldmb_fail(b, "ldmf piece s2 overflow");
            return;
        }
        ldmb_sym16(b, base + (uint32_t)s1 * 0x22u + 0x480u,
                   LDMF_TGT_16x4, 6u, (int)s2);
        if (bits >= 9u) {
            uint32_t sh = bits - 8u;
            uint64_t raw = low >> 4;
            s3 = low & 15u;
            ldmb_low_bits(b, sh, (uint32_t)raw);
        } else {
            s3 = low;
        }
        ldmb_sym16(b,
                   base + (uint32_t)s1 * 0x22u + (uint32_t)s2 * 0x220u +
                       0x6A0u,
                   LDMF_TGT_16x8, 7u, (int)s3);
    } else {
        uint64_t s3 = residual;
        if (s3 >= 16u) {
            ldmb_fail(b, "ldmf piece s3 overflow");
            return;
        }
        ldmb_sym16(b, base + (uint32_t)s1 * 0x22u + 0x6A0u,
                   LDMF_TGT_16x8, 7u, (int)s3);
    }
}

/* Descriptor commands: kind 0 regular, 1 copy-B, 2 run, 3 flush. */
static void ldmb_cmd_emit(ldmf_enc_blob *b, ldmf_desc_state *d, int kind,
                          uint64_t a, uint64_t bb, uint64_t c,
                          uint32_t arg, uint32_t arg2)
{
    if (b->failed) {
        return;
    }
    switch (kind) {
    case 0: /* regular entry {A,B,C} */
        ldmb_bin(b, d->ld6 * 2u, 14u, 5u, 0);
        ldmb_find_match(b, 0x20u, lolz_bitlen64(d->prev_a), a);
        ldmb_blob_build(b, 0x20u, lolz_bitlen64(d->prev_b), bb, 0xFFFu);
        ldmb_blob_build(b, 0xC25C0u, lolz_bitlen64(d->prev_c), c, 0xFFFu);
        d->ld6 = (uint32_t)lolz_ldmf_next_state[d->ld6];
        d->prev_a = a;
        d->prev_b = bb;
        d->prev_c = c;
        break;
    case 1: /* copy-B: A, C and pivot (B copied from history) */
        ldmb_bin(b, d->ld6 * 2u, 14u, 5u, 1);
        ldmb_bin(b, 0x10u, 14u, 5u, 1);
        ldmb_find_match(b, 0x20u, lolz_bitlen64(d->prev_a), a);
        ldmb_blob_build(b, 0xC25C0u, lolz_bitlen64(d->prev_c), c, 0xFFFu);
        ldmb_put_piece(b, 0x126174u, 0u, (uint64_t)arg);
        d->ld6 = (uint32_t)lolz_ldmf_next_state[d->ld6 + 16u];
        d->prev_a = a;
        d->prev_b = bb;
        d->prev_c = c;
        break;
    case 2: /* run/repeat: run count (arg), pivot (arg2); copied A,B,C */
        ldmb_bin(b, d->ld6 * 2u, 14u, 5u, 1);
        ldmb_bin(b, 0x10u, 14u, 5u, 0);
        ldmb_bin(b, 0x12u, 14u, 2u, 0);
        ldmb_put_block(b, 0x123890u, (uint64_t)arg);
        ldmb_put_piece(b, 0x1238D4u, lolz_bitlen64((uint64_t)arg),
                     (uint64_t)arg2);
        d->ld6 = (uint32_t)lolz_ldmf_next_state[d->ld6 + 8u];
        d->prev_a = a;
        d->prev_b = bb;
        d->prev_c = c;
        break;
    case 3: /* flush/finish command */
    default:
        ldmb_bin(b, d->ld6 * 2u, 14u, 5u, 1);
        ldmb_bin(b, 0x10u, 14u, 5u, 0);
        ldmb_bin(b, 0x12u, 14u, 2u, 1);
        break;
    }
}

typedef struct ldmf_ent {
    uint64_t a;
    uint64_t b;
    uint64_t c;
} ldmf_ent;

static uint64_t ldmf_mix64(uint64_t x)
{
    x += 0x9E3779B97F4A7C15ULL;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ULL;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBULL;
    return x ^ (x >> 31);
}

/* Approximate event bit cost in 1/4096 bit units (for choosing descriptor
 * commands; only the ordering matters, not exact rANS byte counts). */
static uint64_t ldmf_event_cost(const lolz_enc_evvec *v, size_t from)
{
    uint64_t total = 0u;
    size_t i;
    for (i = from; i < v->count; i++) {
        const lolz_enc_event *e = &v->ev[i];
        uint64_t bits = (uint64_t)e->bits;
        uint32_t freq = (uint32_t)e->freq;
        int64_t w;
        if (freq <= 1u) {
            w = (int64_t)bits * 4096;
        } else if (freq == 2u) {
            w = ((int64_t)bits - 1) * 4096;
        } else if (freq == 3u) {
            w = (int64_t)bits * 4096 - 6492;
        } else {
            uint32_t idx = freq >> 2;
            if (idx > 8191u) {
                idx = 8191u;
            }
            w = ((int64_t)bits - 15) * 4096 +
                (int64_t)lolz_price_bits[idx];
        }
        if (w < 0) {
            w = 0;
        }
        total += (uint64_t)w;
    }
    return total;
}

static int ldmf_build_prev_chains(const ldmf_ent *ent, size_t n,
                                  int64_t *prev_tri, int64_t *prev_b)
{
    size_t cap = 64u;
    int64_t *slots;
    size_t k;
    while (cap < n * 2u + 1u) {
        if (cap > ((~(size_t)0)) / 2u) {
            return 0;
        }
        cap *= 2u;
    }
    slots = (int64_t *)malloc(cap * sizeof(int64_t));
    if (slots == NULL) {
        return 0;
    }
    {
        size_t i;
        for (i = 0u; i < cap; i++) {
            slots[i] = -1;
        }
    }
    if (prev_tri != NULL) {
        for (k = 0u; k < n; k++) {
            uint64_t h = ldmf_mix64(ent[k].a ^
                                    ldmf_mix64(ent[k].b) ^
                                    ldmf_mix64(ent[k].c));
            size_t pos = (size_t)(h & (uint64_t)(cap - 1u));
            for (;;) {
                int64_t j = slots[pos];
                if (j < 0 ||
                    (ent[(size_t)j].a == ent[k].a &&
                     ent[(size_t)j].b == ent[k].b &&
                     ent[(size_t)j].c == ent[k].c)) {
                    prev_tri[k] = j;
                    slots[pos] = (int64_t)k;
                    break;
                }
                pos = (pos + 1u) & (cap - 1u);
            }
        }
    }
    {
        size_t i;
        for (i = 0u; i < cap; i++) {
            slots[i] = -1;
        }
    }
    if (prev_b != NULL) {
        for (k = 0u; k < n; k++) {
            uint64_t h = ldmf_mix64(ent[k].b);
            size_t pos = (size_t)(h & (uint64_t)(cap - 1u));
            for (;;) {
                int64_t j = slots[pos];
                if (j < 0 || ent[(size_t)j].b == ent[k].b) {
                    prev_b[k] = j;
                    slots[pos] = (int64_t)k;
                    break;
                }
                pos = (pos + 1u) & (cap - 1u);
            }
        }
    }
    free(slots);
    return 1;
}

/* Emit one descriptor command on a backup/restore trial basis. */
static int ldmf_try_cmd(ldmf_enc_blob *b, ldmf_desc_state *d,
                        uint16_t *backup, ldmf_desc_state *dsave,
                        size_t ev0, uint64_t *cost_out,
                        int kind, uint64_t a, uint64_t bb, uint64_t c,
                        uint32_t arg, uint32_t arg2)
{
    int bf = b->failed;
    int ef = b->ev.failed;
    memcpy(backup, b->M, (size_t)LOLZ_LDMF_MODEL_BYTES);
    *dsave = *d;
    ldmb_cmd_emit(b, d, kind, a, bb, c, arg, arg2);
    if (b->failed || b->ev.failed) {
        memcpy(b->M, backup, (size_t)LOLZ_LDMF_MODEL_BYTES);
        b->ev.count = ev0;
        b->ev.failed = ef;
        b->failed = bf;
        *d = *dsave;
        return 0;
    }
    *cost_out = ldmf_event_cost(&b->ev, ev0);
    memcpy(b->M, backup, (size_t)LOLZ_LDMF_MODEL_BYTES);
    b->ev.count = ev0;
    b->ev.failed = ef;
    b->failed = bf;
    *d = *dsave;
    return 1;
}

/* Trial-encode m regular entries starting at k and return the total cost.
 * For long runs only a sample is simulated and the average is extrapolated. */
static int ldmf_try_regular_span(ldmf_enc_blob *b, ldmf_desc_state *d,
                                 uint16_t *backup, ldmf_desc_state *dsave,
                                 size_t ev0, const ldmf_ent *ent,
                                 size_t k, uint32_t m, uint64_t *cost_out)
{
    int bf = b->failed;
    int ef = b->ev.failed;
    uint32_t sample = (m < 4u) ? m : 4u;
    uint32_t t;
    uint64_t total = 0u;
    memcpy(backup, b->M, (size_t)LOLZ_LDMF_MODEL_BYTES);
    *dsave = *d;
    for (t = 0u; t < sample; t++) {
        size_t e0 = b->ev.count;
        ldmb_cmd_emit(b, d, 0, ent[k + t].a, ent[k + t].b,
                      ent[k + t].c, 0u, 0u);
        if (b->failed || b->ev.failed) {
            memcpy(b->M, backup, (size_t)LOLZ_LDMF_MODEL_BYTES);
            b->ev.count = ev0;
            b->ev.failed = ef;
            b->failed = bf;
            *d = *dsave;
            return 0;
        }
        total += ldmf_event_cost(&b->ev, e0);
    }
    if (m > sample && sample > 0u) {
        uint64_t avg = total / (uint64_t)sample;
        total += avg * (uint64_t)(m - sample);
    }
    memcpy(b->M, backup, (size_t)LOLZ_LDMF_MODEL_BYTES);
    b->ev.count = ev0;
    b->ev.failed = ef;
    b->failed = bf;
    *d = *dsave;
    *cost_out = total;
    return 1;
}

static int ldmf_encode_entries(uint64_t total_size, const ldmf_ent *ent,
                               size_t nent, int hint, int optimize,
                               uint8_t **out_blob, size_t *out_len,
                               lolz_ctx *ctx)
{
    ldmf_enc_blob b;
    ldmf_desc_state d;
    uint64_t f4;
    uint8_t *blob = NULL;
    size_t blob_len = 0u;
    size_t k;
    int64_t *prev_tri = NULL;
    int64_t *prev_b = NULL;
    uint16_t *backup = NULL;
    int ok = 0;

    *out_blob = NULL;
    *out_len = 0u;
    memset(&b, 0, sizeof(b));
    memset(&d, 0, sizeof(d));
    b.ctx = ctx;
    lolz_enc_evvec_init(&b.ev);
    b.M = (uint16_t *)malloc((size_t)LOLZ_LDMF_MODEL_BYTES);
    if (b.M == NULL) {
        lolz_enc_evvec_free(&b.ev);
        return lolz_fail(ctx, LOLY_ERR_INTERNAL, "out of memory");
    }
    lolz_ldmf_template_build(b.M);

    if (total_size == 0u) {
        f4 = 0u;
    } else {
        uint32_t bl = lolz_bitlen64(total_size);
        f4 = (bl > 16u) ? (uint64_t)(bl - 16u) : 0u;
    }
    ldmb_blob_build(&b, 0xC25C0u, 0u, (uint64_t)(hint ? 1u : 0u), 0xFFFu);
    ldmb_blob_build(&b, 0xC25C0u, 0u, (uint64_t)(hint ? 1u : 0u), 0xFFFu);
    ldmb_blob_build(&b, 0xC25C0u, 0u, (uint64_t)(hint ? 1u : 0u), 0xFFFu);
    ldmb_put_block(&b, 0x123890u, f4);
    if (b.failed) {
        goto done;
    }

    if (optimize && nent > 1u) {
        prev_tri = (int64_t *)malloc(nent * sizeof(int64_t));
        prev_b = (int64_t *)malloc(nent * sizeof(int64_t));
        backup = (uint16_t *)malloc((size_t)LOLZ_LDMF_MODEL_BYTES);
        if (prev_tri == NULL || prev_b == NULL || backup == NULL) {
            lolz_fail(ctx, LOLY_ERR_INTERNAL, "out of memory");
            goto done;
        }
        if (!ldmf_build_prev_chains(ent, nent, prev_tri, prev_b)) {
            lolz_fail(ctx, LOLY_ERR_INTERNAL, "out of memory");
            goto done;
        }
    }

    k = 0u;
    while (k < nent) {
        if (!optimize || prev_tri == NULL) {
            ldmb_cmd_emit(&b, &d, 0, ent[k].a, ent[k].b, ent[k].c,
                          0u, 0u);
            if (b.failed) {
                goto done;
            }
            k++;
            continue;
        }
        {
            uint64_t reg_cost = 0u;
            uint64_t cb_cost = 0u;
            uint64_t run_cost = 0u;
            uint64_t span_cost = 0u;
            int have_cb = 0;
            int have_run = 0;
            int64_t j;
            uint32_t run_m = 0u;
            size_t run_j = 0u;
            uint32_t run_piv = 0u;
            uint32_t cb_piv = 0u;
            ldmf_desc_state dsave;
            size_t ev0 = b.ev.count;
            uint32_t best_choice = 0u; /* 0 regular, 1 copyB, 2 run */

            if (!ldmf_try_cmd(&b, &d, backup, &dsave, ev0, &reg_cost,
                              0, ent[k].a, ent[k].b, ent[k].c, 0u,
                              0u)) {
                goto done;
            }
            /* copy-B candidate: nearest previous entry with equal B. */
            j = prev_b[k];
            if (j >= 0 && (uint64_t)k - (uint64_t)j <= 65535u) {
                cb_piv = (uint32_t)(k - (size_t)j - 1u);
                if (!ldmf_try_cmd(&b, &d, backup, &dsave, ev0,
                                  &cb_cost, 1, ent[k].a, ent[k].b,
                                  ent[k].c, cb_piv, 0u)) {
                    goto done;
                }
                have_cb = 1;
            }
            /* Run candidate: longest contiguous repeat of previous entries.
             * The run count is encoded by block encode (0..343), so m <= 344. */
            j = prev_tri[k];
            {
                int tries = 0;
                while (j >= 0 && (uint64_t)k - (uint64_t)j <= 65535u &&
                       tries < 256) {
                    uint32_t lim = 344u;
                    uint32_t m = 0u;
                    uint32_t nonov = (uint32_t)(k - (size_t)j);
                    if (lim > (uint32_t)(nent - k)) {
                        lim = (uint32_t)(nent - k);
                    }
                    if (lim > nonov) {
                        lim = nonov;
                    }
                    while (m < lim &&
                           ent[(size_t)j + m].a == ent[k + m].a &&
                           ent[(size_t)j + m].b == ent[k + m].b &&
                           ent[(size_t)j + m].c == ent[k + m].c) {
                        m++;
                    }
                    if (m > run_m ||
                        (m == run_m && m > 0u &&
                         (size_t)j > run_j)) {
                        run_m = m;
                        run_j = (size_t)j;
                    }
                    j = prev_tri[(size_t)j];
                    tries++;
                }
            }
            if (run_m >= 1u) {
                run_piv = (uint32_t)(k - run_j - 1u);
                if (!ldmf_try_cmd(&b, &d, backup, &dsave, ev0,
                                  &run_cost, 2, ent[k].a, ent[k].b,
                                  ent[k].c, run_m - 1u, run_piv)) {
                    goto done;
                }
                if (run_m == 1u) {
                    have_run = 1;
                } else {
                    if (!ldmf_try_regular_span(&b, &d, backup, &dsave,
                                               ev0, ent, k, run_m,
                                               &span_cost)) {
                        goto done;
                    }
                    if (run_cost < span_cost) {
                        have_run = 1;
                    }
                }
            }
            if (have_run && (run_m > 1u ||
                             !have_cb || run_cost < cb_cost)) {
                if (run_m > 1u || run_cost <= reg_cost) {
                    best_choice = 2u;
                }
            }
            if (best_choice == 0u && have_cb && cb_cost < reg_cost) {
                best_choice = 1u;
            }
            if (best_choice == 2u) {
                ldmb_cmd_emit(&b, &d, 2, ent[k].a, ent[k].b, ent[k].c,
                              run_m - 1u, run_piv);
                if (b.failed) {
                    goto done;
                }
                d.prev_a = ent[k + run_m - 1u].a;
                d.prev_b = ent[k + run_m - 1u].b;
                d.prev_c = ent[k + run_m - 1u].c;
                k += run_m;
            } else if (best_choice == 1u) {
                ldmb_cmd_emit(&b, &d, 1, ent[k].a, ent[k].b, ent[k].c,
                              cb_piv, 0u);
                if (b.failed) {
                    goto done;
                }
                k++;
            } else {
                ldmb_cmd_emit(&b, &d, 0, ent[k].a, ent[k].b, ent[k].c,
                              0u, 0u);
                if (b.failed) {
                    goto done;
                }
                k++;
            }
        }
    }
    if (!b.failed) {
        ldmb_cmd_emit(&b, &d, 3, 0u, 0u, 0u, 0u, 0u);
    }
    if (!b.failed) {
        blob_len = lolz_enc_rans_flush(&b.ev, &blob);
        if (blob == NULL || blob_len == 0u) {
            free(blob);
            blob = NULL;
            lolz_fail(ctx, LOLY_ERR_INTERNAL, "ldmf blob rANS flush failed");
            goto done;
        }
        ok = 1;
    }

done:
    free(prev_tri);
    free(prev_b);
    free(backup);
    lolz_enc_evvec_free(&b.ev);
    free(b.M);
    if (!ok) {
        free(blob);
        if (ctx != NULL && !ctx->failed) {
            (void)lolz_fail(ctx, LOLY_ERR_INTERNAL,
                            "ldmf blob encoding failed");
        }
        return 0;
    }
    *out_blob = blob;
    *out_len = blob_len;
    return 1;
}

int lolz_enc_ldmf_encode_blob(uint64_t total_size,
                              const lolz_enc_ldmf_piece *pieces,
                              size_t npieces, uint64_t dict_bytes,
                              uint8_t **out_blob, size_t *out_len,
                              lolz_ctx *ctx)
{
    ldmf_ent *ent = NULL;
    size_t nent;
    size_t i;
    uint64_t base = 0u;
    uint64_t prev_dest_end = 0u;
    uint64_t prev_src_end = 0u;
    int first = 1;
    uint8_t *blob0 = NULL;
    size_t len0 = 0u;
    uint8_t *blob1 = NULL;
    size_t len1 = 0u;
    int ok = 0;

    *out_blob = NULL;
    *out_len = 0u;
    if (npieces > ((~(size_t)0) / sizeof(ldmf_ent)) - 1u) {
        return lolz_fail(ctx, LOLY_ERR_INTERNAL, "ldmf piece overflow");
    }
    nent = npieces + 1u;
    ent = (ldmf_ent *)malloc(nent * sizeof(ldmf_ent));
    if (ent == NULL) {
        return lolz_fail(ctx, LOLY_ERR_INTERNAL, "out of memory");
    }
    for (i = 0u; i < npieces; i++) {
        uint64_t dest = pieces[i].dest;
        uint64_t src = pieces[i].src;
        uint64_t len = (uint64_t)pieces[i].len;
        uint64_t a;
        uint64_t bb;
        if (len == 0u || len > LOLZ_ENC_LDMF_MAX_PIECE) {
            lolz_fail(ctx, LOLY_ERR_INTERNAL, "bad ldmf piece length");
            goto done;
        }
        if (!first && dest < prev_dest_end) {
            lolz_fail(ctx, LOLY_ERR_INTERNAL,
                      "ldmf destinations overlap/out of order");
            goto done;
        }
        if (!first && src < prev_src_end) {
            lolz_fail(ctx, LOLY_ERR_INTERNAL,
                      "ldmf sources overlap/out of order");
            goto done;
        }
        if (src + len > dest) {
            lolz_fail(ctx, LOLY_ERR_INTERNAL,
                      "ldmf source overlaps destination");
            goto done;
        }
        if (dest > total_size || len > total_size - dest) {
            lolz_fail(ctx, LOLY_ERR_INTERNAL,
                      "ldmf destination beyond chunk");
            goto done;
        }
        if (src > dest || dest - src <= dict_bytes) {
            lolz_fail(ctx, LOLY_ERR_INTERNAL,
                      "ldmf match is not outside dictionary");
            goto done;
        }
        a = src - base;
        bb = dest - src - dict_bytes;
        ent[i].a = a;
        ent[i].b = bb;
        ent[i].c = len;
        base += a;
        prev_dest_end = dest + len;
        prev_src_end = src + len;
        first = 0;
    }
    ent[npieces].a = total_size - base;
    ent[npieces].b = 0u;
    ent[npieces].c = 0u;
    if (!ldmf_encode_entries(total_size, ent, nent, (npieces > 0u) ? 1 : 0,
                             0, &blob0, &len0, ctx)) {
        goto done;
    }
    if (nent > 1u) {
        if (!ldmf_encode_entries(total_size, ent, nent,
                                 (npieces > 0u) ? 1 : 0, 1, &blob1, &len1,
                                 ctx)) {
            goto done;
        }
        if (len1 < len0) {
            free(blob0);
            *out_blob = blob1;
            *out_len = len1;
            blob0 = NULL;
            blob1 = NULL;
        } else {
            free(blob1);
            *out_blob = blob0;
            *out_len = len0;
            blob0 = NULL;
        }
        blob1 = NULL;
        ok = 1;
    } else {
        *out_blob = blob0;
        *out_len = len0;
        blob0 = NULL;
        ok = 1;
    }

done:
    free(ent);
    free(blob0);
    free(blob1);
    if (!ok) {
        if (ctx != NULL && !ctx->failed) {
            (void)lolz_fail(ctx, LOLY_ERR_INTERNAL,
                            "ldmf blob encoding failed");
        }
        return 0;
    }
    return 1;
}

/* ------------------------------------------------------------------------- */
/* Long-distance match finder (hash grid over 16-byte keys)                  */
/* ------------------------------------------------------------------------- */

typedef struct ldmf_ht {
    uint64_t *slots; /* low 32: pos+1 (0 empty), high 32: hash tag */
    size_t cap;
    size_t mask;
    size_t count;
} ldmf_ht;

static uint64_t ldmf_hash16(const uint8_t *p)
{
    uint64_t a;
    uint64_t c;
    uint64_t h;

    memcpy(&a, p, 8u);
    memcpy(&c, p + 8u, 8u);
    h = a * 0x9E3779B97F4A7C15ULL;
    h ^= c * 0xC2B2AE3D27D4EB4FULL;
    h ^= h >> 32;
    h *= 0xD6E8FEB86659FD93ULL;
    h ^= h >> 29;
    return h;
}

static int ldmf_ht_init(ldmf_ht *ht, size_t cap)
{
    ht->slots = (uint64_t *)calloc(cap, sizeof(uint64_t));
    if (ht->slots == NULL) {
        return 0;
    }
    ht->cap = cap;
    ht->mask = cap - 1u;
    ht->count = 0u;
    return 1;
}

static void ldmf_ht_free(ldmf_ht *ht)
{
    free(ht->slots);
    ht->slots = NULL;
    ht->cap = 0u;
    ht->mask = 0u;
    ht->count = 0u;
}

/*
 * The stream as the match finder reads it: from memory, or through a cache of
 * file pages.  A miss costs one checked read of a page, so pages are small.
 * The cache is set associative and drops the least recently used page of a
 * set: the two pointers of a comparison stay valid.  A key that straddles two
 * pages is put together in one of two buffers, used in turn.
 */
#define LDMF_PAGE_SHIFT 16
#define LDMF_PAGE ((size_t)1u << LDMF_PAGE_SHIFT)
#define LDMF_SETS 128
#define LDMF_WAYS 4
#define LDMF_KEY 16u

typedef struct ldmf_slot {
    uint8_t *page;
    size_t tag;                  /* page number + 1; 0 empty */
    uint64_t used;
} ldmf_slot;

typedef struct ldmf_reader {
    const lolz_enc_view *view;
    const uint8_t *mem;
    size_t len;
    lolz_ctx *ctx;
    int failed;
    ldmf_slot *slots;            /* LDMF_SETS x LDMF_WAYS; NULL in memory */
    uint64_t clock;
    unsigned turn;
    uint8_t edge[2][LDMF_KEY];
    uint8_t none[LDMF_KEY];      /* handed out after a failure */
} ldmf_reader;

static int ldmf_reader_init(ldmf_reader *r, const lolz_enc_view *view,
                            lolz_ctx *ctx)
{
    memset(r, 0, sizeof(*r));
    r->view = view;
    r->mem = view->mem;
    r->len = view->len;
    r->ctx = ctx;
    if (r->mem == NULL) {
        r->slots = (ldmf_slot *)calloc((size_t)LDMF_SETS * LDMF_WAYS,
                                       sizeof(*r->slots));
        if (r->slots == NULL) {
            return lolz_fail(ctx, LOLY_ERR_INTERNAL, "out of memory");
        }
    }
    return 1;
}

static void ldmf_reader_free(ldmf_reader *r)
{
    size_t i;
    if (r->slots != NULL) {
        for (i = 0u; i < (size_t)LDMF_SETS * LDMF_WAYS; i++) {
            free(r->slots[i].page);
        }
        free(r->slots);
    }
}

/* The page holding pos, or NULL after a failure. */
static const uint8_t *ldmf_page(ldmf_reader *r, size_t pos)
{
    size_t num = pos >> LDMF_PAGE_SHIFT;
    size_t first = num << LDMF_PAGE_SHIFT;
    size_t plen = r->len - first;
    ldmf_slot *set = r->slots + (num % LDMF_SETS) * LDMF_WAYS;
    ldmf_slot *s = set;
    int i;
    for (i = 0; i < LDMF_WAYS; i++) {
        if (set[i].tag == num + 1u) {
            set[i].used = ++r->clock;
            return set[i].page;
        }
        if (set[i].used < s->used) {
            s = &set[i];
        }
    }
    if (plen > LDMF_PAGE) {
        plen = LDMF_PAGE;
    }
    if (r->failed) {
        return NULL;
    }
    if (s->page == NULL) {
        s->page = (uint8_t *)malloc(LDMF_PAGE);
        if (s->page == NULL) {
            (void)lolz_fail(r->ctx, LOLY_ERR_INTERNAL, "out of memory");
            r->failed = 1;
            return NULL;
        }
    }
    s->tag = 0u;
    if (!lolz_enc_view_read(r->view, (uint64_t)first, s->page, plen,
                            r->ctx)) {
        r->failed = 1;
        return NULL;
    }
    s->tag = num + 1u;
    s->used = ++r->clock;
    return s->page;
}

static const uint8_t *ldmf_load(ldmf_reader *r, size_t pos, size_t *span)
{
    size_t in = pos & (LDMF_PAGE - 1u);
    size_t here = LDMF_PAGE - in;
    size_t left = r->len - pos;
    const uint8_t *p = ldmf_page(r, pos);
    if (p != NULL && (here >= LDMF_KEY || here >= left)) {
        *span = (here < left) ? here : left;
        return p + in;
    }
    if (p != NULL) {
        uint8_t *e = r->edge[r->turn++ & 1u];
        size_t more = ((left < LDMF_KEY) ? left : LDMF_KEY) - here;
        const uint8_t *q;
        memset(e, 0, LDMF_KEY);
        memcpy(e, p + in, here);
        q = ldmf_page(r, pos + here);
        if (q != NULL) {
            memcpy(e + here, q, more);
            *span = here + more;
            return e;
        }
    }
    *span = 1u;
    return r->none;
}

/* Bytes from pos; *span of them are contiguous (at least 16, or up to the
 * end). */
static inline const uint8_t *ldmf_at(ldmf_reader *r, size_t pos, size_t *span)
{
    size_t in;
    size_t num;
    size_t here;
    ldmf_slot *set;
    int i;
    if (r->mem != NULL) {
        *span = r->len - pos;
        return r->mem + pos;
    }
    /* A key inside a cached page, the usual case, needs no call. */
    in = pos & (LDMF_PAGE - 1u);
    num = pos >> LDMF_PAGE_SHIFT;
    set = r->slots + (num % LDMF_SETS) * LDMF_WAYS;
    here = LDMF_PAGE - in;
    if (here >= LDMF_KEY) {
        for (i = 0; i < LDMF_WAYS; i++) {
            if (set[i].tag == num + 1u) {
                size_t left = r->len - pos;
                set[i].used = ++r->clock;
                *span = (here < left) ? here : left;
                return set[i].page + in;
            }
        }
    }
    return ldmf_load(r, pos, span);
}

static inline uint8_t ldmf_byte(ldmf_reader *r, size_t pos)
{
    size_t span;
    return *ldmf_at(r, pos, &span);
}

/*
 * Look up key data[pos..pos+15] and optionally record latest position pos.
 * Returns the previous stored position when *found is set (returns 1);
 * returns 0 when absent.  Work is bounded by a probe limit.
 */
static int ldmf_ht_access(ldmf_ht *ht, ldmf_reader *r, size_t pos,
                          int insert, size_t *prev_out)
{
    size_t n = r->len;
    size_t span;
    uint8_t key[LDMF_KEY];
    uint64_t h;
    uint32_t tag;
    size_t idx;
    uint32_t p1_new = (uint32_t)(pos + 1u);
    size_t probes;
    size_t limit = 256u;

    if (limit > ht->cap) {
        limit = ht->cap;
    }
    /* a copy: the lookup of a stored position need not be followed by one of
     * this position again */
    memcpy(key, ldmf_at(r, pos, &span), LDMF_KEY);
    h = ldmf_hash16(key);
    tag = (uint32_t)(h >> 32);
    idx = (size_t)(h & (uint64_t)ht->mask);
    for (probes = 0u; probes < limit; probes++) {
        uint64_t s = ht->slots[idx];
        uint32_t p1 = (uint32_t)(s & 0xFFFFFFFFu);
        uint32_t s_tag = (uint32_t)(s >> 32);
        if (p1 == 0u) {
            if (insert && ht->count + 1u < ht->cap) {
                ht->slots[idx] = ((uint64_t)tag << 32) | (uint64_t)p1_new;
                ht->count++;
            }
            return 0;
        }
        if (s_tag == tag) {
            size_t stored = (size_t)(p1 - 1u);
            if (stored + 16u <= n &&
                memcmp(ldmf_at(r, stored, &span), key, LDMF_KEY) == 0) {
                if (prev_out != NULL) {
                    *prev_out = stored;
                }
                if (insert) {
                    ht->slots[idx] =
                        ((uint64_t)tag << 32) | (uint64_t)p1_new;
                }
                return 1;
            }
        }
        idx = (idx + 1u) & ht->mask;
    }
    /* Probe limit exceeded: treat as miss / skip insertion (bounded work). */
    return 0;
}

static size_t ldmf_lcp_mem(const uint8_t *px, const uint8_t *py,
                           size_t maxlen)
{
    size_t l = 0u;

    while (l + 4096u <= maxlen &&
           memcmp(px + l, py + l, 4096u) == 0) {
        l += 4096u;
    }
    while (l + 64u <= maxlen &&
           memcmp(px + l, py + l, 64u) == 0) {
        l += 64u;
    }
    while (l + 8u <= maxlen) {
        uint64_t a;
        uint64_t b;
        memcpy(&a, px + l, 8u);
        memcpy(&b, py + l, 8u);
        if (a != b) {
            break;
        }
        l += 8u;
    }
    while (l < maxlen && px[l] == py[l]) {
        l++;
    }
    return l;
}

static size_t ldmf_lcp(ldmf_reader *r, size_t x, size_t y, size_t maxlen)
{
    size_t l = 0u;
    while (l < maxlen && !r->failed) {
        size_t sx;
        size_t sy;
        const uint8_t *px = ldmf_at(r, x + l, &sx);
        const uint8_t *py = ldmf_at(r, y + l, &sy);
        size_t n = maxlen - l;
        size_t k;
        if (n > sx) {
            n = sx;
        }
        if (n > sy) {
            n = sy;
        }
        k = ldmf_lcp_mem(px, py, n);
        l += k;
        if (k < n) {
            break;
        }
    }
    return l;
}

static size_t ldmf_next_pow2_cap(uint64_t want, uint64_t max_slots)
{
    uint64_t cap = 1024u;
    uint64_t lim = max_slots;
    if (lim > (1ULL << 24)) {
        lim = 1ULL << 24;
    }
    if (lim < 1024u) {
        lim = 1024u;
    }
    while (cap < want && cap < lim) {
        cap <<= 1;
    }
    if (cap > lim) {
        cap = lim;
    }
    return (size_t)cap;
}

int lolz_enc_ldmf_find_matches(const lolz_enc_view *view,
                               uint64_t dict_bytes, uint32_t min_len,
                               uint32_t parser_level, uint32_t memory_level,
                               lolz_enc_ldmf_match **out,
                               size_t *out_count, lolz_ctx *ctx)
{
    uint32_t step;
    size_t len = view->len;
    ldmf_reader rd;
    size_t span;
    uint64_t budget_bytes;
    uint64_t budget_slots;
    size_t cap;
    ldmf_ht ht;
    lolz_enc_ldmf_match *matches = NULL;
    size_t nmatch = 0u;
    size_t mcap = 0u;
    size_t i = 0u;
    uint64_t last_src_end = 0u;
    uint64_t last_dest_end = 0u;
    unsigned mem_eff;
    size_t progress_next = 65536u;
    int ok = 0;

    *out = NULL;
    *out_count = 0u;
    memset(&ht, 0, sizeof(ht));
    if (len < 16u || min_len < 16u) {
        *out = NULL;
        *out_count = 0u;
        return 1;
    }
    if ((uint64_t)len <= dict_bytes + (uint64_t)min_len) {
        return 1;
    }
    if (parser_level > 2u) {
        parser_level = 2u;
    }
    mem_eff = (memory_level > 4u) ? 4u : memory_level;
    budget_bytes = (16ULL * 1024ULL * 1024ULL) << mem_eff;
    budget_slots = budget_bytes / 8u;

    step = 16u >> parser_level;
    if (step < 1u) {
        step = 1u;
    }
    /* Clamp the grid coarser if the hash budget cannot hold the grid at a
     * bounded load (<= ~75% of slots). */
    for (;;) {
        uint64_t grid = ((uint64_t)len + step - 1u) / step + 16u;
        uint64_t lim = (budget_slots * 3u) / 4u;
        if (lim < 1024u) {
            lim = 1024u;
        }
        if (grid <= lim || step >= 16u) {
            break;
        }
        step *= 2u;
    }
    {
        uint64_t grid = ((uint64_t)len + step - 1u) / step + 16u;
        cap = ldmf_next_pow2_cap(grid * 2u, budget_slots);
    }
    if (!ldmf_ht_init(&ht, cap)) {
        return lolz_fail(ctx, LOLY_ERR_INTERNAL, "out of memory");
    }
    if (!ldmf_reader_init(&rd, view, ctx)) {
        ldmf_ht_free(&ht);
        return 0;
    }

    {
        size_t mask = step - 1u;
        while (i + 16u <= len && !rd.failed) {
            uint64_t h = ldmf_hash16(ldmf_at(&rd, i, &span));
            if ((size_t)(h & (uint64_t)mask) == 0u) {
                size_t prev = 0u;
                int found = ldmf_ht_access(&ht, &rd, i, 0, &prev);
                int matched = 0;
                if (found && (uint64_t)(i - prev) > dict_bytes &&
                    (uint64_t)prev >= last_src_end) {
                    size_t maxl = len - i;
                    size_t dist = i - prev;
                    size_t l;
                    if (dist < maxl) {
                        maxl = dist;
                    }
                    if ((uint64_t)maxl >= (uint64_t)min_len) {
                        l = ldmf_lcp(&rd, prev, i, maxl);
                        if ((uint64_t)l >= (uint64_t)min_len) {
                            lolz_enc_ldmf_match *nm;
                            size_t back = 0u;
                            size_t maxback = 0u;
                            if (l < dist) {
                                maxback = dist - l;
                                if ((uint64_t)i > last_dest_end) {
                                    size_t d = (size_t)((uint64_t)i -
                                                        last_dest_end);
                                    if (d < maxback) {
                                        maxback = d;
                                    }
                                } else {
                                    maxback = 0u;
                                }
                                if (maxback > 0u) {
                                    if ((uint64_t)prev > last_src_end) {
                                        size_t s2 = (size_t)(
                                            (uint64_t)prev - last_src_end);
                                        if (s2 < maxback) {
                                            maxback = s2;
                                        }
                                    } else {
                                        maxback = 0u;
                                    }
                                }
                            }
                            while (back < maxback) {
                                uint8_t b = ldmf_byte(&rd, i - back - 1u);
                                if (b != ldmf_byte(&rd, prev - back - 1u)) {
                                    break;
                                }
                                back++;
                            }
                            if (nmatch == mcap) {
                                size_t ncap = (mcap == 0u) ? 16u : mcap * 2u;
                                lolz_enc_ldmf_match *tmp;
                                if (ncap < mcap ||
                                    ncap > ((~(size_t)0) /
                                            sizeof(lolz_enc_ldmf_match))) {
                                    ldmf_reader_free(&rd);
                                    ldmf_ht_free(&ht);
                                    free(matches);
                                    return lolz_fail(ctx, LOLY_ERR_INTERNAL,
                                                     "ldmf match list overflow");
                                }
                                tmp = (lolz_enc_ldmf_match *)realloc(
                                    matches,
                                    ncap * sizeof(lolz_enc_ldmf_match));
                                if (tmp == NULL) {
                                    ldmf_reader_free(&rd);
                                    ldmf_ht_free(&ht);
                                    free(matches);
                                    return lolz_fail(ctx, LOLY_ERR_INTERNAL,
                                                     "out of memory");
                                }
                                matches = tmp;
                                mcap = ncap;
                            }
                            nm = &matches[nmatch];
                            nm->dest = (uint64_t)(i - back);
                            nm->src = (uint64_t)(prev - back);
                            nm->len = (uint64_t)(l + back);
                            nmatch++;
                            last_src_end = (uint64_t)prev + (uint64_t)l;
                            last_dest_end = (uint64_t)i + (uint64_t)l;
                            {
                                size_t j;
                                size_t span_end = i + l;
                                for (j = i + 1u;
                                     j + 16u <= span_end &&
                                     j + 16u <= len;
                                     j++) {
                                    uint64_t hj =
                                        ldmf_hash16(ldmf_at(&rd, j, &span));
                                    if ((size_t)(hj & (uint64_t)mask) == 0u) {
                                        (void)ldmf_ht_access(&ht, &rd, j, 1,
                                                             NULL);
                                    }
                                }
                            }
                            i += l;
                            matched = 1;
                        }
                    }
                }
                if (matched) {
                    if (i >= progress_next) {
                        progress_next = i + 65536u;
                        if (!lolz_progress(ctx, LOLY_STAGE_ENCODE)) {
                            ldmf_reader_free(&rd);
                            ldmf_ht_free(&ht);
                            free(matches);
                            return 0;
                        }
                    }
                    continue;
                }
                (void)ldmf_ht_access(&ht, &rd, i, 1, NULL);
            }
            i++;
            if (i >= progress_next) {
                progress_next = i + 65536u;
                if (!lolz_progress(ctx, LOLY_STAGE_ENCODE)) {
                    ldmf_reader_free(&rd);
                    ldmf_ht_free(&ht);
                    free(matches);
                    return 0;
                }
            }
        }
    }
    ldmf_reader_free(&rd);
    ldmf_ht_free(&ht);
    if (rd.failed) {
        free(matches);
        return 0;
    }
    *out = matches;
    *out_count = nmatch;
    ok = 1;
    return ok;
}

/* ------------------------------------------------------------------------- */
/* Descriptor plan: split matches at chunks / 65535, per-chunk skip spans   */
/* ------------------------------------------------------------------------- */

void lolz_enc_ldmf_plan_init(lolz_enc_ldmf_plan *plan)
{
    memset(plan, 0, sizeof(*plan));
}

void lolz_enc_ldmf_plan_free(lolz_enc_ldmf_plan *plan)
{
    free(plan->pieces);
    free(plan->spans);
    free(plan->chunk_off);
    memset(plan, 0, sizeof(*plan));
}

static int ldmf_add_piece(lolz_enc_ldmf_plan *plan, size_t *pcap,
                          uint64_t dest, uint64_t src, uint32_t len)
{
    lolz_enc_ldmf_piece *np;
    if (plan->npieces == *pcap) {
        size_t ncap = (*pcap == 0u) ? 64u : *pcap * 2u;
        if (ncap < *pcap ||
            ncap > ((~(size_t)0) / sizeof(lolz_enc_ldmf_piece))) {
            return 0;
        }
        np = (lolz_enc_ldmf_piece *)realloc(
            plan->pieces, ncap * sizeof(lolz_enc_ldmf_piece));
        if (np == NULL) {
            return 0;
        }
        plan->pieces = np;
        *pcap = ncap;
    }
    plan->pieces[plan->npieces].dest = dest;
    plan->pieces[plan->npieces].src = src;
    plan->pieces[plan->npieces].len = len;
    plan->npieces++;
    return 1;
}

static int ldmf_add_span(lolz_enc_ldmf_plan *plan, size_t *scap,
                         uint64_t start, uint64_t end)
{
    lolz_enc_ldmf_span *ns;
    if (plan->nspans == *scap) {
        size_t ncap = (*scap == 0u) ? 64u : *scap * 2u;
        if (ncap < *scap ||
            ncap > ((~(size_t)0) / sizeof(lolz_enc_ldmf_span))) {
            return 0;
        }
        ns = (lolz_enc_ldmf_span *)realloc(
            plan->spans, ncap * sizeof(lolz_enc_ldmf_span));
        if (ns == NULL) {
            return 0;
        }
        plan->spans = ns;
        *scap = ncap;
    }
    plan->spans[plan->nspans].start = start;
    plan->spans[plan->nspans].end = end;
    plan->nspans++;
    return 1;
}

int lolz_enc_ldmf_plan_build(const lolz_enc_view *view,
                             uint64_t dict_bytes, uint32_t min_len,
                             uint32_t parser_level, uint32_t memory_level,
                             const uint64_t *chunk_starts,
                             const uint64_t *chunk_ends, size_t nchunks,
                             lolz_enc_ldmf_plan *plan, lolz_ctx *ctx)
{
    lolz_enc_ldmf_match *matches = NULL;
    size_t nmatch = 0u;
    size_t pcap = 0u;
    size_t scap = 0u;
    size_t ci_cur = 0u;
    size_t fill_chunk = 0u;
    size_t mi;

    lolz_enc_ldmf_plan_free(plan);
    plan->nchunks = nchunks;
    plan->chunk_off = (size_t *)calloc(nchunks + 1u, sizeof(size_t));
    if (plan->chunk_off == NULL) {
        return lolz_fail(ctx, LOLY_ERR_INTERNAL, "out of memory");
    }
    plan->chunk_off[0] = 0u;
    if (!lolz_enc_ldmf_find_matches(view, dict_bytes, min_len,
                                    parser_level, memory_level, &matches,
                                    &nmatch, ctx)) {
        lolz_enc_ldmf_plan_free(plan);
        return 0;
    }
    if (nmatch > 0u && nchunks == 0u) {
        free(matches);
        lolz_enc_ldmf_plan_free(plan);
        return lolz_fail(ctx, LOLY_ERR_INTERNAL, "ldmf spans without chunks");
    }

    for (mi = 0u; mi < nmatch; mi++) {
        uint64_t mdest = matches[mi].dest;
        uint64_t msrc = matches[mi].src;
        uint64_t mlen = matches[mi].len;
        uint64_t cur = mdest;
        uint64_t end = mdest + mlen;

        while (cur < end) {
            uint64_t lim;
            uint64_t take64;
            uint32_t take;
            size_t ci;

            while (ci_cur < nchunks && chunk_ends[ci_cur] <= cur) {
                ci_cur++;
            }
            if (ci_cur >= nchunks || chunk_starts[ci_cur] > cur) {
                free(matches);
                lolz_enc_ldmf_plan_free(plan);
                return lolz_fail(ctx, LOLY_ERR_INTERNAL,
                                 "ldmf span outside chunks");
            }
            ci = ci_cur;
            lim = end;
            if (chunk_ends[ci] < lim) {
                lim = chunk_ends[ci];
            }
            take64 = lim - cur;
            if (take64 > LOLZ_ENC_LDMF_MAX_PIECE) {
                take64 = LOLZ_ENC_LDMF_MAX_PIECE;
            }
            if (take64 == 0u) {
                free(matches);
                lolz_enc_ldmf_plan_free(plan);
                return lolz_fail(ctx, LOLY_ERR_INTERNAL,
                                 "ldmf piece split failed");
            }
            take = (uint32_t)take64;
            while (fill_chunk < ci) {
                plan->chunk_off[fill_chunk + 1u] = plan->nspans;
                fill_chunk++;
            }
            if (!ldmf_add_piece(plan, &pcap, cur,
                                msrc + (cur - mdest), take)) {
                free(matches);
                lolz_enc_ldmf_plan_free(plan);
                return lolz_fail(ctx, LOLY_ERR_INTERNAL, "out of memory");
            }
            if (plan->nspans > plan->chunk_off[ci] &&
                plan->spans[plan->nspans - 1u].end == cur) {
                plan->spans[plan->nspans - 1u].end = cur + take64;
            } else {
                if (!ldmf_add_span(plan, &scap, cur, cur + take64)) {
                    free(matches);
                    lolz_enc_ldmf_plan_free(plan);
                    return lolz_fail(ctx, LOLY_ERR_INTERNAL,
                                     "out of memory");
                }
            }
            cur += take64;
        }
    }
    while (fill_chunk < nchunks) {
        plan->chunk_off[fill_chunk + 1u] = plan->nspans;
        fill_chunk++;
    }
    free(matches);
    return 1;
}
