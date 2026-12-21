/* lolz_enc_ldmf.c -- encoder-side ldmf blob encoder, long-distance match
 * finder and descriptor planner (port of tools/ref/lolz_refenc_ldmf.py). */
#include "lolz_enc_ldmf.h"
#include "lolz_enc_rans.h"
#include "lolz_ldmf.h"
#include "lolz_tables.h"

#include <stdlib.h>
#include <string.h>

#define LDMF_TGT32_2140 (&lolz_target32_step2_2140[0][0])
#define LDMF_TGT16_2980 (&lolz_target16_step2_2980[0][0])
#define LDMF_TGT16_1F00 (&lolz_target16_step4_1f00[0][0])
#define LDMF_TGT16_1C00 (&lolz_target16_step8_1c00[0][0])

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

static void ldmb_f_2dc90(ldmf_enc_blob *b, uint32_t base, uint32_t ctx,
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
        ldmb_sym32(b, base + 0x10u + ctx * 0x42u, LDMF_TGT32_2140, 6u,
                   (int)n);
    } else {
        ldmb_sym32(b, base + 0x10u + ctx * 0x42u, LDMF_TGT32_2140, 6u, 31);
        ldmb_sym16(b, base + 0xC70u + ctx * 0x22u, LDMF_TGT16_2980, 5u,
                   (int)(n - 31u));
    }
    ldmb_bit_tree(b, base + 0x12D0u + n * 0x2000u, n, node_mask, value);
}

static void ldmb_f_2e160(ldmf_enc_blob *b, uint32_t base, uint32_t ctx,
                         uint64_t value)
{
    ldmb_f_2dc90(b, base, ctx, value, 0x3FFu);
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

static void ldmb_f_2eab0(ldmf_enc_blob *b, uint32_t thr_off, uint64_t value)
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
        ldmb_sym16(b, thr_off, LDMF_TGT16_1F00, 6u, (int)value);
        return;
    }
    for (cand_s1 = 12; cand_s1 <= 15 && !found; cand_s1++) {
        for (cand_idx = 0; cand_idx < 15; cand_idx++) {
            uint32_t bits = (uint32_t)lolz_ldmf_map_a_a716[cand_idx];
            uint64_t baseval =
                ldmf_map_base(lolz_ldmf_map_a_a716, cand_idx);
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
        ldmb_fail(b, "ldmf f_2eab0 value out of range");
        return;
    }
    ldmb_sym16(b, thr_off, LDMF_TGT16_1F00, 6u, s1);
    ldmb_sym16(b, thr_off + 0x22u, LDMF_TGT16_1F00, 6u, idx);
    if (sh > 0u) {
        ldmb_low_bits(b, sh, raw);
    }
}

static void ldmb_f_2e630(ldmf_enc_blob *b, uint32_t base, uint32_t ctx,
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
        ldmb_fail(b, "ldmf f_2e630 ctx out of range");
        return;
    }
    if (value == 0u) {
        ldmb_bin(b, base + ctx * 2u, 16u, 7u, 0);
        return;
    }
    if (value > 65568u) {
        ldmb_fail(b, "ldmf f_2e630 value out of range");
        return;
    }
    ldmb_bin(b, base + ctx * 2u, 16u, 7u, 1);
    for (i = 0; i < 16; i++) {
        uint32_t ibits = (uint32_t)lolz_ldmf_map_b_a71e[i];
        uint64_t ibase = ldmf_map_base(lolz_ldmf_map_b_a71e, i);
        if (ibase < value && value <= ibase + ((uint64_t)1u << ibits)) {
            s1 = i;
            bits = ibits;
            baseval = ibase;
            break;
        }
    }
    if (s1 < 0) {
        ldmb_fail(b, "ldmf f_2e630 map entry missing");
        return;
    }
    residual = value - baseval - 1u;
    ldmb_sym16(b, base + ctx * 0x22u + 0x40u, LDMF_TGT16_2980, 5u, s1);
    if (bits > 4u) {
        uint32_t shift = ((bits > 8u) ? bits : 8u) - 4u;
        uint64_t s2 = residual >> shift;
        uint64_t low = residual & (((uint64_t)1u << shift) - 1u);
        uint64_t s3;
        if (s2 >= 16u) {
            ldmb_fail(b, "ldmf f_2e630 s2 overflow");
            return;
        }
        ldmb_sym16(b, base + (uint32_t)s1 * 0x22u + 0x480u,
                   LDMF_TGT16_1F00, 6u, (int)s2);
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
                   LDMF_TGT16_1C00, 7u, (int)s3);
    } else {
        uint64_t s3 = residual;
        if (s3 >= 16u) {
            ldmb_fail(b, "ldmf f_2e630 s3 overflow");
            return;
        }
        ldmb_sym16(b, base + (uint32_t)s1 * 0x22u + 0x6A0u,
                   LDMF_TGT16_1C00, 7u, (int)s3);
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
        ldmb_f_2e160(b, 0x20u, lolz_bitlen64(d->prev_a), a);
        ldmb_f_2dc90(b, 0x20u, lolz_bitlen64(d->prev_b), bb, 0xFFFu);
        ldmb_f_2dc90(b, 0xC25C0u, lolz_bitlen64(d->prev_c), c, 0xFFFu);
        d->ld6 = (uint32_t)lolz_ldmf_state_a72e[d->ld6];
        d->prev_a = a;
        d->prev_b = bb;
        d->prev_c = c;
        break;
    case 1: /* copy-B: A, C and pivot (B copied from history) */
        ldmb_bin(b, d->ld6 * 2u, 14u, 5u, 1);
        ldmb_bin(b, 0x10u, 14u, 5u, 1);
        ldmb_f_2e160(b, 0x20u, lolz_bitlen64(d->prev_a), a);
        ldmb_f_2dc90(b, 0xC25C0u, lolz_bitlen64(d->prev_c), c, 0xFFFu);
        ldmb_f_2e630(b, 0x126174u, 0u, (uint64_t)arg);
        d->ld6 = (uint32_t)lolz_ldmf_state_a72e[d->ld6 + 16u];
        d->prev_a = a;
        d->prev_b = bb;
        d->prev_c = c;
        break;
    case 2: /* run/repeat: run count (arg), pivot (arg2); copied A,B,C */
        ldmb_bin(b, d->ld6 * 2u, 14u, 5u, 1);
        ldmb_bin(b, 0x10u, 14u, 5u, 0);
        ldmb_bin(b, 0x12u, 14u, 2u, 0);
        ldmb_f_2eab0(b, 0x123890u, (uint64_t)arg);
        ldmb_f_2e630(b, 0x1238D4u, lolz_bitlen64((uint64_t)arg),
                     (uint64_t)arg2);
        d->ld6 = (uint32_t)lolz_ldmf_state_a72e[d->ld6 + 8u];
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

int lolz_enc_ldmf_encode_blob(uint64_t total_size,
                              const lolz_enc_ldmf_piece *pieces,
                              size_t npieces, uint64_t dict_bytes,
                              uint8_t **out_blob, size_t *out_len,
                              lolz_ctx *ctx)
{
    ldmf_enc_blob b;
    ldmf_desc_state d;
    uint64_t hint;
    uint64_t f4;
    uint64_t base = 0u;
    uint64_t prev_dest_end = 0u;
    uint64_t prev_src_end = 0u;
    int first = 1;
    size_t i;
    uint8_t *blob = NULL;
    size_t blob_len = 0u;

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

    hint = (npieces > 0u) ? 1u : 0u;
    if (total_size == 0u) {
        f4 = 0u;
    } else {
        uint32_t bl = lolz_bitlen64(total_size);
        f4 = (bl > 16u) ? (uint64_t)(bl - 16u) : 0u;
    }

    ldmb_f_2dc90(&b, 0xC25C0u, 0u, hint, 0xFFFu);
    ldmb_f_2dc90(&b, 0xC25C0u, 0u, hint, 0xFFFu);
    ldmb_f_2dc90(&b, 0xC25C0u, 0u, hint, 0xFFFu);
    ldmb_f_2eab0(&b, 0x123890u, f4);

    if (npieces == 0u) {
        ldmb_cmd_emit(&b, &d, 0, total_size, 0u, 0u, 0u, 0u);
        ldmb_cmd_emit(&b, &d, 3, 0u, 0u, 0u, 0u, 0u);
    } else {
        for (i = 0; i < npieces; i++) {
            uint64_t dest = pieces[i].dest;
            uint64_t src = pieces[i].src;
            uint64_t len = (uint64_t)pieces[i].len;
            uint64_t a;
            uint64_t bb;
            if (len == 0u || len > 65535u) {
                ldmb_fail(&b, "bad ldmf piece length");
                break;
            }
            if (!first && dest < prev_dest_end) {
                ldmb_fail(&b, "ldmf destinations overlap/out of order");
                break;
            }
            if (!first && src < prev_src_end) {
                ldmb_fail(&b, "ldmf sources overlap/out of order");
                break;
            }
            if (src + len > dest) {
                ldmb_fail(&b, "ldmf source overlaps destination");
                break;
            }
            if (dest > total_size || len > total_size - dest) {
                ldmb_fail(&b, "ldmf destination beyond chunk");
                break;
            }
            if (src > dest || dest - src <= dict_bytes) {
                ldmb_fail(&b, "ldmf match is not outside dictionary");
                break;
            }
            a = src - base;
            bb = dest - src - dict_bytes;
            ldmb_cmd_emit(&b, &d, 0, a, bb, len, 0u, 0u);
            base += a;
            prev_dest_end = dest + len;
            prev_src_end = src + len;
            first = 0;
        }
        if (!b.failed) {
            uint64_t close_a = total_size - base;
            ldmb_cmd_emit(&b, &d, 0, close_a, 0u, 0u, 0u, 0u);
            ldmb_cmd_emit(&b, &d, 3, 0u, 0u, 0u, 0u, 0u);
        }
    }

    if (!b.failed) {
        blob_len = lolz_enc_rans_flush(&b.ev, &blob);
        if (blob == NULL || blob_len == 0u) {
            free(blob);
            blob = NULL;
            ldmb_fail(&b, "ldmf blob rANS flush failed");
        }
    }
    lolz_enc_evvec_free(&b.ev);
    free(b.M);
    if (b.failed || blob == NULL) {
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
 * Look up key data[pos..pos+15] and optionally record latest position pos.
 * Returns the previous stored position when *found is set (returns 1);
 * returns 0 when absent.  Work is bounded by a probe limit.
 */
static int ldmf_ht_access(ldmf_ht *ht, const uint8_t *data, size_t n,
                          size_t pos, int insert, size_t *prev_out)
{
    uint64_t h = ldmf_hash16(data + pos);
    uint32_t tag = (uint32_t)(h >> 32);
    size_t idx = (size_t)(h & (uint64_t)ht->mask);
    uint32_t p1_new = (uint32_t)(pos + 1u);
    size_t probes;
    size_t limit = 256u;

    if (limit > ht->cap) {
        limit = ht->cap;
    }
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
                memcmp(data + stored, data + pos, 16u) == 0) {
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

static size_t ldmf_lcp(const uint8_t *data, size_t x, size_t y, size_t maxlen)
{
    size_t l = 0u;

    while (l + 4096u <= maxlen &&
           memcmp(data + x + l, data + y + l, 4096u) == 0) {
        l += 4096u;
    }
    while (l + 64u <= maxlen &&
           memcmp(data + x + l, data + y + l, 64u) == 0) {
        l += 64u;
    }
    while (l + 8u <= maxlen) {
        uint64_t a;
        uint64_t b;
        memcpy(&a, data + x + l, 8u);
        memcpy(&b, data + y + l, 8u);
        if (a != b) {
            break;
        }
        l += 8u;
    }
    while (l < maxlen && data[x + l] == data[y + l]) {
        l++;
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

int lolz_enc_ldmf_find_matches(const uint8_t *data, size_t len,
                               uint64_t dict_bytes, uint32_t min_len,
                               uint32_t parser_level, uint32_t memory_level,
                               lolz_enc_ldmf_match **out,
                               size_t *out_count, lolz_ctx *ctx)
{
    uint32_t step;
    uint64_t budget_bytes;
    uint64_t budget_slots;
    size_t cap;
    ldmf_ht ht;
    lolz_enc_ldmf_match *matches = NULL;
    size_t nmatch = 0u;
    size_t mcap = 0u;
    size_t i = 0u;
    uint64_t last_src_end = 0u;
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

    while (i + 16u <= len) {
        size_t prev = 0u;
        int found = ldmf_ht_access(&ht, data, len, i, 0, &prev);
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
                l = ldmf_lcp(data, prev, i, maxl);
                if ((uint64_t)l >= (uint64_t)min_len) {
                    lolz_enc_ldmf_match *nm;
                    if (nmatch == mcap) {
                        size_t ncap = (mcap == 0u) ? 16u : mcap * 2u;
                        lolz_enc_ldmf_match *tmp;
                        if (ncap < mcap ||
                            ncap > ((~(size_t)0) /
                                    sizeof(lolz_enc_ldmf_match))) {
                            ldmf_ht_free(&ht);
                            free(matches);
                            return lolz_fail(ctx, LOLY_ERR_INTERNAL,
                                             "ldmf match list overflow");
                        }
                        tmp = (lolz_enc_ldmf_match *)realloc(
                            matches, ncap * sizeof(lolz_enc_ldmf_match));
                        if (tmp == NULL) {
                            ldmf_ht_free(&ht);
                            free(matches);
                            return lolz_fail(ctx, LOLY_ERR_INTERNAL,
                                             "out of memory");
                        }
                        matches = tmp;
                        mcap = ncap;
                    }
                    nm = &matches[nmatch];
                    nm->dest = (uint64_t)i;
                    nm->src = (uint64_t)prev;
                    nm->len = (uint64_t)l;
                    nmatch++;
                    last_src_end = (uint64_t)prev + (uint64_t)l;
                    /* Index grid points inside the copied span. */
                    {
                        size_t j;
                        for (j = i + step; j < i + l; j += step) {
                            if (j + 16u <= len) {
                                (void)ldmf_ht_access(&ht, data, len, j, 1,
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
                    ldmf_ht_free(&ht);
                    free(matches);
                    return 0;
                }
            }
            continue;
        }
        (void)ldmf_ht_access(&ht, data, len, i, 1, NULL);
        i += step;
        if (i >= progress_next) {
            progress_next = i + 65536u;
            if (!lolz_progress(ctx, LOLY_STAGE_ENCODE)) {
                ldmf_ht_free(&ht);
                free(matches);
                return 0;
            }
        }
    }
    ldmf_ht_free(&ht);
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

int lolz_enc_ldmf_plan_build(const uint8_t *data, size_t len,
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
    if (!lolz_enc_ldmf_find_matches(data, len, dict_bytes, min_len,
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
            if (take64 > 65535u) {
                take64 = 65535u;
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
