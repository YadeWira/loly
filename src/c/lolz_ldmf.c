/* lolz_ldmf.c -- ldmf blob decoder and descriptor state machine. */
#include "lolz_ldmf.h"
#include "lolz_framing.h"
#include "lolz_rans.h"
#include "lolz_tables.h"

#include <stdlib.h>
#include <string.h>

#define U64MASK 0xFFFFFFFFFFFFFFFFULL

/* ------------------------------------------------------------------------- */
/* Template builder                                                          */
/* ------------------------------------------------------------------------- */

static void fill16_uniform(uint16_t *dst, size_t word_off, uint16_t val,
                           size_t n)
{
    size_t i;
    for (i = 0; i < n; i++) {
        dst[word_off + i] = val;
    }
}

static void put_tpl16(uint16_t *dst, size_t byte_off)
{
    size_t w = byte_off >> 1;
    size_t i;
    for (i = 0; i < 16; i++) {
        dst[w + i] = (uint16_t)(0x800u * i);
    }
}

static void put_model16(uint16_t *dst, size_t byte_off)
{
    size_t w = byte_off >> 1;
    size_t i;
    for (i = 0; i < 16; i++) {
        dst[w + i] = (uint16_t)(0x800u * i);
    }
    dst[w + 16] = 0x8000u;
}

static void put_model32(uint16_t *dst, size_t byte_off)
{
    size_t w = byte_off >> 1;
    size_t i;
    for (i = 0; i < 32; i++) {
        dst[w + i] = (uint16_t)(0x400u * i);
    }
    dst[w + 32] = 0x8000u;
}

void lolz_ldmf_template_build(uint16_t *M)
{
    static const size_t bases[3] = { 0x20u, 0x612F0u, 0xC25C0u };
    static const size_t b6s[2] = { 0x1238D4u, 0x126174u };
    size_t bi;

    memset(M, 0, LOLZ_LDMF_MODEL_WORDS * sizeof(uint16_t));
    fill16_uniform(M, 0u, 0x2000u, 24u);
    for (bi = 0; bi < 3u; bi++) {
        size_t B = bases[bi];
        size_t i;
        {
            size_t w = B >> 1;
            for (i = 0; i < 8; i++) {
                M[w + i] = 0x4000u;
            }
        }
        {
            size_t base = B + 0x10u;
            for (i = 0; i < 0x18u; i++) {
                size_t row = i;
                size_t half;
                for (half = 0; half < 2u; half++) {
                    size_t o = base + row * 0x84u + half * 0x42u;
                    put_model32(M, o);
                }
            }
        }
        {
            size_t base = B + 0xC70u;
            for (i = 0; i < 0x18u; i++) {
                size_t o = base + i * 0x44u;
                put_model16(M, o);
                put_model16(M, o + 0x22u);
            }
        }
        fill16_uniform(M, (B + 0x12D0u) >> 1, 0x2000u, 0x3000u * 0x10u);
    }
    put_tpl16(M, 0x123890u);
    M[0x1238B0u >> 1] = 0x8000u;
    put_tpl16(M, 0x1238B2u);
    M[0x1238D2u >> 1] = 0x8000u;
    for (bi = 0; bi < 2u; bi++) {
        size_t B6 = b6s[bi];
        size_t w = B6 >> 1;
        size_t i;
        fill16_uniform(M, w, 0x8000u, 32u);
        for (i = 0; i < 32u; i++) {
            put_model16(M, B6 + 0x40u + i * 0x22u);
        }
        for (i = 0; i < 16u; i++) {
            put_model16(M, B6 + 0x480u + i * 0x22u);
        }
        for (i = 0; i < 256u; i++) {
            put_model16(M, B6 + 0x6A0u + i * 0x22u);
        }
    }
}

/* ------------------------------------------------------------------------- */
/* Blob rANS decoder                                                         */
/* ------------------------------------------------------------------------- */

static void blob_fail(lolz_ldmf_blob *d, const char *msg)
{
    if (!d->failed) {
        d->failed = 1;
        lolz_fail(d->ctx, LOLY_ERR_FILE, "%s", msg);
    }
}

static uint16_t blob_u16(lolz_ldmf_blob *d, uint32_t byte_off)
{
    size_t w = (size_t)(byte_off >> 1);
    if (w >= LOLZ_LDMF_MODEL_WORDS) {
        blob_fail(d, "ldmf model offset out of range");
        return 0;
    }
    return d->M[w];
}

static void blob_w16(lolz_ldmf_blob *d, uint32_t byte_off, uint32_t val)
{
    size_t w = (size_t)(byte_off >> 1);
    if (w >= LOLZ_LDMF_MODEL_WORDS) {
        blob_fail(d, "ldmf model offset out of range");
        return;
    }
    d->M[w] = (uint16_t)(val & 0xFFFFu);
}

static int64_t blob_renorm(lolz_ldmf_blob *d, int64_t x)
{
    if (d->failed) {
        return 0;
    }
    if (x < 0) {
        blob_fail(d, "ldmf rANS underrun");
        return 0;
    }
    while (x < 0x800000) {
        if (d->pos >= d->end) {
            blob_fail(d, "ldmf rANS underrun");
            return 0;
        }
        x = (x << 8) | (int64_t)d->buf[d->pos];
        d->pos++;
    }
    return x;
}

static int blob_bin(lolz_ldmf_blob *d, uint32_t poff, int bits, int shift)
{
    uint32_t p;
    uint32_t tot = 1u << bits;
    uint32_t mask = tot - 1u;
    uint64_t x;
    uint32_t slot;
    int bit;
    if (d->failed) {
        return 0;
    }
    p = blob_u16(d, poff);
    if (d->failed) {
        return 0;
    }
    x = (uint64_t)d->rng;
    slot = (uint32_t)(x & mask);
    if (slot < p) {
        x = (uint64_t)slot + ((x >> bits) * (uint64_t)p);
        blob_w16(d, poff, p + ((tot - p) >> shift));
        bit = 0;
    } else {
        x = x - ((x >> bits) * (uint64_t)p) - (uint64_t)p;
        blob_w16(d, poff, p - (p >> shift));
        bit = 1;
    }
    if (d->failed) {
        return 0;
    }
    d->rng = blob_renorm(d, (int64_t)x);
    return bit;
}

static int blob_sym16(lolz_ldmf_blob *d, uint32_t thr_off,
                      const uint16_t *tgt, int shift, int *k_out)
{
    uint64_t x;
    uint32_t slot;
    uint16_t th[16];
    uint16_t bnd;
    uint32_t mask = 0;
    uint32_t ctz;
    int sym;
    uint32_t lo;
    uint32_t hi;
    int64_t nx;
    int i;
    if (d->failed) {
        return 0;
    }
    for (i = 0; i < 16; i++) {
        th[i] = blob_u16(d, thr_off + (uint32_t)(2 * i));
    }
    bnd = blob_u16(d, thr_off + 0x20u);
    if (d->failed) {
        return 0;
    }
    x = (uint64_t)d->rng;
    slot = (uint32_t)(x & 0x7FFFu);
    for (i = 0; i < 16; i++) {
        if (lolz_s16(th[i]) > (int32_t)slot) {
            mask |= 1u << i;
        }
    }
    mask |= 1u << 16;
    ctz = lolz_ctz32(mask);
    sym = (int)ctz - 1;
    lo = (sym >= 0) ? th[sym] : 0u;
    hi = (ctz < 16u) ? th[ctz] : bnd;
    nx = (int64_t)(x & 0x7FFFu) +
         (int64_t)(x >> 15) * ((int64_t)hi - (int64_t)lo) - (int64_t)lo;
    if (sym >= 0) {
        const uint16_t *row = tgt + (size_t)sym * 16u;
        for (i = 0; i < 16; i++) {
            uint16_t old = th[i];
            int32_t dd = lolz_s16((uint16_t)(row[i] - old));
            blob_w16(d, thr_off + (uint32_t)(2 * i),
                     (uint32_t)(uint16_t)(old + (dd >> shift)));
        }
    }
    if (d->failed) {
        return 0;
    }
    d->rng = blob_renorm(d, nx);
    if (k_out != NULL) {
        *k_out = (int)ctz;
    }
    return sym;
}

static int blob_sym32(lolz_ldmf_blob *d, uint32_t thr_off,
                      const uint16_t *tgt, int shift, int *k_out)
{
    uint64_t x;
    uint32_t slot;
    uint16_t th[32];
    uint16_t bnd;
    uint32_t mask = 0;
    uint32_t ctz;
    int sym;
    uint32_t lo;
    uint32_t hi;
    int64_t nx;
    int i;
    if (d->failed) {
        return 0;
    }
    for (i = 0; i < 32; i++) {
        th[i] = blob_u16(d, thr_off + (uint32_t)(2 * i));
    }
    bnd = blob_u16(d, thr_off + 0x40u);
    if (d->failed) {
        return 0;
    }
    x = (uint64_t)d->rng;
    slot = (uint32_t)(x & 0x7FFFu);
    for (i = 0; i < 32; i++) {
        if (lolz_s16(th[i]) > (int32_t)slot) {
            mask |= 1u << i;
        }
    }
    if (mask == 0u) {
        ctz = 32u;
        sym = 31;
        lo = th[31];
        hi = bnd;
    } else {
        ctz = lolz_ctz32(mask);
        sym = (int)ctz - 1;
        lo = (sym >= 0) ? th[sym] : 0u;
        hi = (ctz < 32u) ? th[ctz] : bnd;
    }
    nx = (int64_t)(x & 0x7FFFu) +
         (int64_t)(x >> 15) * ((int64_t)hi - (int64_t)lo) - (int64_t)lo;
    if (sym >= 0) {
        const uint16_t *row = tgt + (size_t)sym * 32u;
        for (i = 0; i < 32; i++) {
            uint16_t old = th[i];
            int32_t dd = lolz_s16((uint16_t)(row[i] - old));
            blob_w16(d, thr_off + (uint32_t)(2 * i),
                     (uint32_t)(uint16_t)(old + (dd >> shift)));
        }
    }
    if (d->failed) {
        return 0;
    }
    d->rng = blob_renorm(d, nx);
    if (k_out != NULL) {
        *k_out = (int)ctz;
    }
    return sym;
}

static uint64_t blob_bit_tree(lolz_ldmf_blob *d, uint32_t off, uint32_t nbits,
                              uint32_t node_mask)
{
    uint64_t val = 1;
    uint32_t node = 1;
    uint64_t x;
    uint32_t i;
    if (d->failed) {
        return 0;
    }
    x = (uint64_t)d->rng;
    for (i = 0; i < nbits; i++) {
        uint32_t poff = off + node * 2u;
        uint32_t p = blob_u16(d, poff);
        uint32_t slot = (uint32_t)(x & 0x3FFFu);
        int bit;
        if (d->failed) {
            return 0;
        }
        if (slot < p) {
            x = (uint64_t)slot + ((x >> 14) * (uint64_t)p);
            blob_w16(d, poff, p + ((0x4000u - p) >> 4));
            bit = 0;
        } else {
            x = x - ((x >> 14) * (uint64_t)p) - (uint64_t)p;
            blob_w16(d, poff, p - (p >> 4));
            bit = 1;
        }
        if (d->failed) {
            return 0;
        }
        d->rng = blob_renorm(d, (int64_t)x);
        if (d->failed) {
            return 0;
        }
        x = (uint64_t)d->rng;
        val = (uint64_t)bit + val * 2u;
        node = ((uint32_t)bit + node * 2u) & node_mask;
    }
    return val;
}

static uint64_t blob_read_bounded(lolz_ldmf_blob *d, uint32_t base, uint32_t ctx,
                             uint32_t node_mask)
{
    int sym;
    uint32_t n;
    if (d->failed) {
        return 0;
    }
    if (blob_bin(d, base + (ctx != 0u ? 2u : 0u), 15, 5) == 0) {
        return 0;
    }
    if (d->failed) {
        return 0;
    }
    sym = blob_sym32(d, base + 0x10u + ctx * 0x42u,
                     &lolz_targets_sym32_step2[0][0], 6, NULL);
    if (d->failed) {
        return 0;
    }
    if (sym == 31) {
        int k2 = 0;
        (void)blob_sym16(d, base + 0xC70u + ctx * 0x22u,
                         &lolz_targets_sym16_step2[0][0], 5, &k2);
        if (d->failed) {
            return 0;
        }
        n = (uint32_t)k2 + 0x1Eu;
    } else {
        n = (uint32_t)sym;
    }
    return blob_bit_tree(d, base + 0x12D0u + n * 0x2000u, n, node_mask);
}

static uint64_t map_code_base(const uint8_t *bits, int idx)
{
    uint64_t b = 0;
    int i;
    for (i = 0; i < idx; i++) {
        b += (uint64_t)1u << bits[i];
    }
    return b;
}

static uint64_t blob_read_run(lolz_ldmf_blob *d, uint32_t base, uint32_t ctx)
{
    int s1;
    int s2;
    uint32_t bits;
    uint64_t baseval;
    uint64_t ivar25;
    uint32_t uvar24 = 0;
    uint32_t off;
    int k3 = 0;
    if (d->failed) {
        return 0;
    }
    if (blob_bin(d, base + ctx * 2u, 16, 7) == 0) {
        return 0;
    }
    if (d->failed) {
        return 0;
    }
    s1 = blob_sym16(d, base + ctx * 0x22u + 0x40u,
                    &lolz_targets_sym16_step2[0][0], 5, NULL);
    if (d->failed) {
        return 0;
    }
    if (s1 < 0) {
        s1 = 0;
    }
    bits = lolz_ldmf_code_b_bits[s1 & 15];
    baseval = map_code_base(lolz_ldmf_code_b_bits, s1 & 15);
    ivar25 = baseval;
    if (bits > 4u) {
        s2 = blob_sym16(d, base + (uint32_t)(s1 & 15) * 0x22u + 0x480u,
                        &lolz_targets_sym16_step4[0][0], 6, NULL);
        if (d->failed) {
            return 0;
        }
        if (s2 < 0) {
            s2 = 0;
        }
        uvar24 = (uint32_t)s2;
        {
            uint32_t b21 = (bits > 8u) ? bits : 8u;
            uint32_t sh1 = (b21 + 0x1Cu) & 0x1Fu;
            if (sh1 < 32u) {
                ivar25 += (uint64_t)uvar24 << sh1;
            }
        }
        if (bits >= 9u) {
            uint32_t sh = (bits + 0x18u) & 0x1Fu;
            int64_t old = d->rng;
            if (old < 0 || sh >= 63u) {
                blob_fail(d, "ldmf rANS underrun");
                return 0;
            }
            d->rng = blob_renorm(d, old >> sh);
            if (d->failed) {
                return 0;
            }
            ivar25 += (uint64_t)(old & ((1LL << sh) - 1LL)) * 0x10u;
        }
    }
    off = base + (uint32_t)(s1 & 15) * 0x22u + uvar24 * 0x220u + 0x6A0u;
    (void)blob_sym16(d, off, &lolz_targets_sym16_step8[0][0], 7, &k3);
    if (d->failed) {
        return 0;
    }
    return ivar25 + (uint64_t)k3;
}

static uint64_t blob_read_offset(lolz_ldmf_blob *d, uint32_t thr_off)
{
    int s1;
    int s2;
    int64_t x;
    uint32_t idx;
    uint32_t bits;
    uint64_t baseval;
    uint64_t val;
    if (d->failed) {
        return 0;
    }
    s1 = blob_sym16(d, thr_off, &lolz_targets_sym16_step4[0][0], 6, NULL);
    if (d->failed) {
        return 0;
    }
    x = d->rng;
    idx = (uint32_t)(s1 >= 0 ? s1 : 0);
    if (s1 > 0xB) {
        s2 = blob_sym16(d, thr_off + 0x22u, &lolz_targets_sym16_step4[0][0], 6,
                        NULL);
        if (d->failed) {
            return 0;
        }
        idx = (uint32_t)(s2 >= 0 ? s2 : 0);
        x = d->rng;
    }
    if (s1 <= 0xB) {
        return (uint64_t)(s1 >= 0 ? s1 : 0);
    }
    if (idx >= 15u) {
        blob_fail(d, "ldmf invalid map symbol");
        return 0;
    }
    bits = lolz_ldmf_code_a_bits[idx];
    baseval = map_code_base(lolz_ldmf_code_a_bits, (int)idx);
    val = (uint64_t)(s1 >= 0 ? s1 : 0) + baseval;
    if (bits > 2u) {
        uint32_t sh = (bits + 0x1Eu) & 0x1Fu;
        int64_t old = x;
        if (old < 0 || sh >= 63u) {
            blob_fail(d, "ldmf rANS underrun");
            return 0;
        }
        d->rng = blob_renorm(d, old >> sh);
        if (d->failed) {
            return 0;
        }
        val += (uint64_t)(old & ((1LL << sh) - 1LL)) * 4u;
    }
    return val;
}

/* ------------------------------------------------------------------------- */
/* LdmfState helpers                                                         */
/* ------------------------------------------------------------------------- */

static int ldmf_grow_entries(lolz_ldmf_state *s, lolz_ctx *c)
{
    size_t ncap = (s->entries_cap == 0u) ? 1024u : s->entries_cap * 2u;
    lolz_ldmf_entry *ne;
    if (ncap < s->entries_cap) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    ne = (lolz_ldmf_entry *)realloc(s->entries2,
                                    ncap * sizeof(lolz_ldmf_entry));
    if (ne == NULL) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    s->entries2 = ne;
    s->entries_cap = ncap;
    return 1;
}

static int ldmf_append_entry(lolz_ldmf_state *s, uint32_t *eid_out,
                             uint64_t val, uint64_t lo, uint32_t hi,
                             lolz_ctx *c)
{
    uint32_t eid = s->count2;
    if (s->entries_n >= s->entries_cap) {
        if (!ldmf_grow_entries(s, c)) {
            return 0;
        }
    }
    s->entries2[s->entries_n].next = -1;
    s->entries2[s->entries_n].val = val;
    s->entries2[s->entries_n].lo = lo;
    s->entries2[s->entries_n].hi = hi;
    s->entries_n++;
    s->count2++;
    *eid_out = eid;
    return 1;
}

static int ldmf_grow_values(lolz_ldmf_state *s, lolz_ctx *c)
{
    size_t ncap = (s->values_cap == 0u) ? 256u : s->values_cap * 2u;
    uint64_t *nv;
    if (ncap < s->values_cap) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    nv = (uint64_t *)realloc(s->values, ncap * sizeof(uint64_t));
    if (nv == NULL) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    s->values = nv;
    s->values_cap = ncap;
    return 1;
}

static int ldmf_ensure_out(lolz_ldmf_state *s, size_t idx, lolz_ctx *c)
{
    if (idx < s->out_cap) {
        if (idx >= s->out_n) {
            memset(s->out + s->out_n, 0,
                   (idx + 1u - s->out_n) * sizeof(lolz_ldmf_outent));
            s->out_n = idx + 1u;
        }
        return 1;
    }
    {
        size_t ncap = (s->out_cap == 0u) ? 256u : s->out_cap;
        lolz_ldmf_outent *no;
        while (ncap <= idx) {
            if (ncap > (SIZE_MAX / 2u)) {
                return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            }
            ncap *= 2u;
        }
        no = (lolz_ldmf_outent *)realloc(s->out,
                                         ncap * sizeof(lolz_ldmf_outent));
        if (no == NULL) {
            return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        }
        memset(no + s->out_cap, 0,
               (ncap - s->out_cap) * sizeof(lolz_ldmf_outent));
        s->out = no;
        s->out_cap = ncap;
        if (idx >= s->out_n) {
            s->out_n = idx + 1u;
        }
        return 1;
    }
}

static int ldmf_ensure_vm_used(lolz_ldmf_state *s, size_t page, lolz_ctx *c)
{
    if (page < s->vm_used_n) {
        return 1;
    }
    {
        size_t ncap = (s->vm_used_n == 0u) ? 64u : s->vm_used_n;
        uint32_t *nu;
        while (ncap <= page) {
            if (ncap > (SIZE_MAX / 2u)) {
                return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            }
            ncap *= 2u;
        }
        nu = (uint32_t *)realloc(s->vm_used, ncap * sizeof(uint32_t));
        if (nu == NULL) {
            return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        }
        memset(nu + s->vm_used_n, 0,
               (ncap - s->vm_used_n) * sizeof(uint32_t));
        s->vm_used = nu;
        s->vm_used_n = ncap;
        return 1;
    }
}

static uint64_t ldmf_vm_alloc(lolz_ldmf_state *s, uint64_t length, lolz_ctx *c)
{
    uint64_t aligned;
    size_t p;
    if (length == 0u) {
        return 0u;
    }
    aligned = (length + 0xFu) & ~0xFuLL;
    if (aligned < 0x90u) {
        aligned = 0x90u;
    }
    if (aligned > LOLZ_LDMF_VM_PAGE_SIZE) {
        lolz_fail(c, LOLY_ERR_FILE, "ldmf VM allocation too large");
        return U64MASK;
    }
    for (p = 0; p < 0x10000u; p++) {
        uint32_t used;
        if (!ldmf_ensure_vm_used(s, p, c)) {
            return U64MASK;
        }
        used = s->vm_used[p];
        if ((uint64_t)used + aligned <= LOLZ_LDMF_VM_PAGE_SIZE) {
            uint64_t addr = (uint64_t)p * LOLZ_LDMF_VM_PAGE_SIZE + used;
            s->vm_used[p] = (uint32_t)((uint64_t)used + aligned);
            return addr;
        }
    }
    lolz_fail(c, LOLY_ERR_FILE, "ldmf VM address space exhausted");
    return U64MASK;
}

static uint8_t *ldmf_vm_page(lolz_ldmf_state *s, uint64_t page, int create,
                             lolz_ctx *c)
{
    size_t i;
    for (i = 0; i < s->vmp_n; i++) {
        if (s->vmp[i].page == page) {
            return s->vmp[i].data;
        }
    }
    if (!create) {
        return NULL;
    }
    if (s->vmp_n >= s->vmp_cap) {
        size_t ncap = (s->vmp_cap == 0u) ? 8u : s->vmp_cap * 2u;
        lolz_ldmf_vmpage *nv;
        if (ncap < s->vmp_cap) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            return NULL;
        }
        nv = (lolz_ldmf_vmpage *)realloc(s->vmp,
                                         ncap * sizeof(lolz_ldmf_vmpage));
        if (nv == NULL) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            return NULL;
        }
        s->vmp = nv;
        s->vmp_cap = ncap;
    }
    {
        uint8_t *pg = (uint8_t *)calloc(1u, LOLZ_LDMF_VM_PAGE_SIZE);
        if (pg == NULL) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            return NULL;
        }
        s->vmp[s->vmp_n].page = page;
        s->vmp[s->vmp_n].data = pg;
        s->vmp_n++;
        return pg;
    }
}

static void ldmf_vm_write(lolz_ldmf_state *s, uint64_t va,
                          const uint8_t *data, uint64_t n, lolz_ctx *c)
{
    uint64_t pos = 0;
    while (pos < n) {
        uint64_t page = va >> 23;
        uint32_t off = (uint32_t)(va & LOLZ_LDMF_VM_PAGE_MASK);
        uint64_t take = n - pos;
        uint8_t *pg;
        if (take > LOLZ_LDMF_VM_PAGE_SIZE - (uint64_t)off) {
            take = LOLZ_LDMF_VM_PAGE_SIZE - (uint64_t)off;
        }
        pg = ldmf_vm_page(s, page, 1, c);
        if (pg == NULL) {
            return;
        }
        memcpy(pg + off, data + pos, (size_t)take);
        va += take;
        pos += take;
    }
}

static void ldmf_vm_read(lolz_ldmf_state *s, uint64_t va, uint8_t *out,
                         uint64_t n, lolz_ctx *c)
{
    uint64_t pos = 0;
    while (pos < n) {
        uint64_t page = va >> 23;
        uint32_t off = (uint32_t)(va & LOLZ_LDMF_VM_PAGE_MASK);
        uint64_t take = n - pos;
        uint8_t *pg;
        if (take > LOLZ_LDMF_VM_PAGE_SIZE - (uint64_t)off) {
            take = LOLZ_LDMF_VM_PAGE_SIZE - (uint64_t)off;
        }
        pg = ldmf_vm_page(s, page, 0, c);
        if (pg != NULL) {
            memcpy(out + pos, pg + off, (size_t)take);
        } else {
            memset(out + pos, 0, (size_t)take);
        }
        va += take;
        pos += take;
    }
}

static int ldmf_finish(lolz_ldmf_state *s, int from_cond, lolz_ctx *c)
{
    uint64_t total;
    uint64_t u18;
    uint64_t n;
    int64_t best;
    uint64_t k;
    if (from_cond) {
        s->LD2 = s->pending_local58;
        s->LD3 = s->pending_u24;
    }
    s->LD0 = s->max_high;
    total = (s->max_high - s->seg_base) & U64MASK;
    if (s->cnt_out == 0u) {
        u18 = 0u;
        n = 0u;
    } else {
        u18 = s->cnt_out - 1u;
        n = u18;
    }
    s->LD40 = total;
    if (total != 0u) {
        uint64_t vbase = ldmf_vm_alloc(s, total, c);
        uint32_t vid;
        if (vbase == U64MASK && c->failed) {
            return 0;
        }
        vid = s->cnt_values;
        s->cnt_values++;
        if (s->values_n >= s->values_cap) {
            if (!ldmf_grow_values(s, c)) {
                return 0;
            }
        }
        s->values[s->values_n] =
            (vbase + ((total & 0xFFFFFFFFULL) << 40)) & U64MASK;
        s->values_n++;
        s->LD41 = vid;
        best = s->best;
        for (k = 0; k < n; k++) {
            lolz_ldmf_outent oe;
            uint64_t packed_lo;
            uint32_t packed_hi;
            uint32_t eid;
            uint32_t key;
            uint32_t head;
            if (k >= s->out_n) {
                return lolz_fail(c, LOLY_ERR_FILE,
                                 "ldmf descriptor state error");
            }
            oe = s->out[k];
            packed_lo = (((uint64_t)oe.delta & 0xFFFFFFFFULL) +
                         ((uint64_t)(vid & 0xFFFFFFFFu) << 32)) & U64MASK;
            packed_hi = (uint32_t)(oe.C & 0xFFFFFFFFULL);
            if (k == (uint64_t)s->max_u24_idx) {
                packed_hi |= 0x80000000u;
            }
            if (!ldmf_append_entry(s, &eid, oe.local50, packed_lo, packed_hi,
                                   c)) {
                return 0;
            }
            {
                uint32_t key_sh = (uint32_t)(s->shift & 0x3Fu);
                uint16_t key16;
                if (key_sh >= 64u) {
                    key16 = 0u;
                } else {
                    key16 = (uint16_t)((oe.local50 >> key_sh) & 0xFFFFu);
                }
                key = key16;
            }
            head = s->bucket[key];
            if (head == (uint32_t)-1) {
                s->bucket[key] = eid;
                if (best == -1 || oe.local50 <= s->entries2[best].val) {
                    best = (int64_t)eid;
                }
            } else {
                if (s->entries2[head].val < oe.local50) {
                    int64_t cur = (int64_t)head;
                    int64_t prev = -1;
                    while (cur != -1) {
                        if (oe.local50 <= s->entries2[cur].val) {
                            s->entries2[eid].next = cur;
                            break;
                        }
                        prev = cur;
                        cur = s->entries2[cur].next;
                    }
                    if (prev != -1) {
                        s->entries2[prev].next = (int64_t)eid;
                    } else {
                        s->bucket[key] = eid;
                    }
                    if (best == -1 || oe.local50 <= s->entries2[best].val) {
                        best = (int64_t)eid;
                    }
                } else {
                    s->entries2[eid].next = (int64_t)head;
                    s->bucket[key] = eid;
                    if (best == -1 || oe.local50 <= s->entries2[best].val) {
                        best = (int64_t)eid;
                    }
                }
            }
        }
        s->best = best;
        if (s->cnt_out != 0u && s->out_n > (size_t)u18) {
            lolz_ldmf_outent last = s->out[(size_t)u18];
            s->out[0].delta = 0u;
            s->out[0].C = last.C;
            s->out[0].local50 = last.local50;
        }
    }
    if (s->best != -1) {
        s->LD1 = s->entries2[(size_t)s->best].val;
    } else {
        s->LD1 = U64MASK;
    }
    s->LD3e = 1u;
    s->in_call = 0;
    return 1;
}

static int ldmf_step(lolz_ldmf_state *s, lolz_ctx *c)
{
    uint32_t idx_cur;
    int flushcmd = 0;
    if (!s->in_call) {
        s->max_high = s->LD2;
        s->max_u24 = s->LD3;
        s->seg_base = s->base;
        s->max_u24_idx = 0u;
        s->cnt_out = s->LD3e;
        s->in_call = 1;
    }
    idx_cur = s->idx;
    if (s->run == 0u) {
        int b0 = blob_bin(&s->dec, (uint32_t)(s->LD6 * 2u), 14, 5);
        if (s->dec.failed) {
            return 0;
        }
        if (b0 == 0) {
            uint32_t prev = (idx_cur - 1u) & 0xFFFFu;
            uint32_t blA = lolz_bitlen64(s->hist[prev * 3u + 0u]);
            uint32_t blB = lolz_bitlen64(s->hist[prev * 3u + 1u]);
            uint32_t blC = lolz_bitlen64(s->hist[prev * 3u + 2u]);
            uint64_t A = blob_read_bounded(&s->dec, 0x20u, blA, 0x3FFu);
            uint64_t B;
            uint64_t C;
            if (s->dec.failed) {
                return 0;
            }
            B = blob_read_bounded(&s->dec, 0x20u, blB, 0xFFFu);
            if (s->dec.failed) {
                return 0;
            }
            C = blob_read_bounded(&s->dec, 0xC25C0u, blC, 0xFFFu);
            if (s->dec.failed) {
                return 0;
            }
            s->hist[idx_cur * 3u + 0u] = A;
            s->hist[idx_cur * 3u + 1u] = B;
            s->hist[idx_cur * 3u + 2u] = C;
            s->LD6 = s->tab[(s->LD6 + 0u) & 0x3Fu];
        } else {
            int b1 = blob_bin(&s->dec, 0x10u, 14, 5);
            if (s->dec.failed) {
                return 0;
            }
            if (b1 == 0) {
                int b2 = blob_bin(&s->dec, 0x12u, 14, 2);
                if (s->dec.failed) {
                    return 0;
                }
                if (b2 == 1) {
                    flushcmd = 1;
                } else {
                    uint64_t run = blob_read_offset(&s->dec, 0x123890u);
                    uint32_t rbl;
                    uint64_t piv;
                    uint32_t src;
                    if (s->dec.failed) {
                        return 0;
                    }
                    s->run = run;
                    rbl = lolz_bitlen64(run);
                    piv = blob_read_run(&s->dec, 0x1238D4u, rbl);
                    if (s->dec.failed) {
                        return 0;
                    }
                    s->rep = -(int64_t)piv - 1;
                    src = (uint32_t)((int64_t)idx_cur + s->rep) & 0xFFFFu;
                    s->hist[idx_cur * 3u + 0u] = s->hist[src * 3u + 0u];
                    s->hist[idx_cur * 3u + 1u] = s->hist[src * 3u + 1u];
                    s->hist[idx_cur * 3u + 2u] = s->hist[src * 3u + 2u];
                    s->LD6 = s->tab[(s->LD6 + 8u) & 0x3Fu];
                }
            } else {
                uint32_t prev = (idx_cur - 1u) & 0xFFFFu;
                uint32_t blA = lolz_bitlen64(s->hist[prev * 3u + 0u]);
                uint32_t blC = lolz_bitlen64(s->hist[prev * 3u + 2u]);
                uint64_t A = blob_read_bounded(&s->dec, 0x20u, blA, 0x3FFu);
                uint64_t C;
                uint64_t piv;
                uint32_t src;
                if (s->dec.failed) {
                    return 0;
                }
                C = blob_read_bounded(&s->dec, 0xC25C0u, blC, 0xFFFu);
                if (s->dec.failed) {
                    return 0;
                }
                s->hist[idx_cur * 3u + 0u] = A;
                s->hist[idx_cur * 3u + 2u] = C;
                piv = blob_read_run(&s->dec, 0x126174u, 0u);
                if (s->dec.failed) {
                    return 0;
                }
                src = (uint32_t)((int64_t)idx_cur - (int64_t)piv - 1) &
                      0xFFFFu;
                s->hist[idx_cur * 3u + 1u] = s->hist[src * 3u + 1u];
                s->LD6 = s->tab[(s->LD6 + 0x10u) & 0x3Fu];
            }
        }
    } else {
        uint32_t src;
        s->run--;
        src = (uint32_t)((int64_t)idx_cur + s->rep) & 0xFFFFu;
        s->hist[idx_cur * 3u + 0u] = s->hist[src * 3u + 0u];
        s->hist[idx_cur * 3u + 1u] = s->hist[src * 3u + 1u];
        s->hist[idx_cur * 3u + 2u] = s->hist[src * 3u + 2u];
    }
    if (flushcmd) {
        return ldmf_finish(s, 0, c);
    }
    {
        uint32_t old = idx_cur;
        uint64_t A;
        uint64_t B;
        uint64_t C;
        uint64_t new_base;
        uint64_t local58;
        uint64_t newcnt;
        uint64_t local50;
        uint64_t u24;
        int flush;
        s->idx = (old + 1u) & 0xFFFFu;
        A = s->hist[old * 3u + 0u];
        B = s->hist[old * 3u + 1u];
        C = s->hist[old * 3u + 2u];
        new_base = (A + s->base) & U64MASK;
        s->base = new_base;
        local58 = (C + new_base) & U64MASK;
        if (s->cnt_out == 0u) {
            newcnt = 1u;
            s->seg_base = new_base;
            s->max_high = local58;
        } else {
            newcnt = s->cnt_out + 1u;
        }
        local50 = (B + new_base + s->dict_size) & U64MASK;
        u24 = (C + local50) & U64MASK;
        if (s->cnt_out == 0u) {
            s->max_u24 = u24;
        }
        {
            size_t idx_out = (size_t)s->cnt_out;
            if (!ldmf_ensure_out(s, idx_out, c)) {
                return 0;
            }
            s->out[idx_out].delta =
                (uint32_t)((new_base - s->seg_base) & 0xFFFFFFFFULL);
            s->out[idx_out].C = C;
            s->out[idx_out].local50 = local50;
        }
        s->cnt_out = newcnt;
        s->pending_local58 = local58;
        s->pending_u24 = u24;
        flush = (s->max_high <= new_base) ||
                (0x7FFF80ULL < ((local58 - s->seg_base) & U64MASK));
        if (flush) {
            return ldmf_finish(s, 1, c);
        }
        if (s->max_high <= local58) {
            s->max_high = local58;
        }
        if (s->max_u24 < u24) {
            s->max_u24 = u24;
            s->max_u24_idx = (uint32_t)(newcnt - 1u);
        }
    }
    return 1;
}

void lolz_ldmf_state_free(lolz_ldmf_state *s)
{
    size_t i;
    if (s == NULL) {
        return;
    }
    free(s->dec.M);
    free(s->hist);
    free(s->entries2);
    free(s->vm_used);
    if (s->vmp != NULL) {
        for (i = 0; i < s->vmp_n; i++) {
            free(s->vmp[i].data);
        }
        free(s->vmp);
    }
    free(s->bucket);
    free(s->values);
    free(s->out);
    free(s);
    (void)i;
}

int lolz_ldmf_state_create(const uint16_t *tpl_model, const uint8_t *blob,
                           size_t blob_len, uint64_t dict_size,
                           lolz_ctx *ctx, lolz_ldmf_state **out)
{
    lolz_ldmf_state *s;
    uint64_t f4;
    *out = NULL;
    if (blob_len < 4u) {
        return lolz_fail(ctx, LOLY_ERR_FILE, "ldmf blob too short");
    }
    s = (lolz_ldmf_state *)calloc(1u, sizeof(lolz_ldmf_state));
    if (s == NULL) {
        return lolz_fail(ctx, LOLY_ERR_INTERNAL, "out of memory");
    }
    s->dec.ctx = ctx;
    s->dec.M = (uint16_t *)malloc(LOLZ_LDMF_MODEL_WORDS * sizeof(uint16_t));
    if (s->dec.M == NULL) {
        lolz_fail(ctx, LOLY_ERR_INTERNAL, "out of memory");
        lolz_ldmf_state_free(s);
        return 0;
    }
    memcpy(s->dec.M, tpl_model, LOLZ_LDMF_MODEL_WORDS * sizeof(uint16_t));
    s->dec.buf = blob;
    s->dec.end = blob_len;
    s->dec.pos = 4u;
    s->dec.rng = (int64_t)lolz_le32(blob);
    s->hist = (uint64_t *)calloc(0x10000u * 3u, sizeof(uint64_t));
    s->bucket = (uint32_t *)malloc(0x10000u * sizeof(uint32_t));
    if (s->hist == NULL || s->bucket == NULL) {
        lolz_fail(ctx, LOLY_ERR_INTERNAL, "out of memory");
        lolz_ldmf_state_free(s);
        return 0;
    }
    {
        size_t i;
        for (i = 0; i < 0x10000u; i++) {
            s->bucket[i] = (uint32_t)-1;
        }
    }
    memset(s->tab, 0, sizeof(s->tab));
    memcpy(s->tab, lolz_ldmf_next_state, 24u);
    s->best = -1;
    s->dict_size = dict_size;
    s->in_call = 0;
    s->LD3e = 0u;
    s->LD1 = U64MASK;
    /* Worker initial descriptor advance: three 32-symbol decodes and one
       map-A decode before the state machine starts. */
    (void)blob_read_bounded(&s->dec, 0xC25C0u, 0u, 0xFFFu);
    if (s->dec.failed) {
        lolz_ldmf_state_free(s);
        return 0;
    }
    (void)blob_read_bounded(&s->dec, 0xC25C0u, 0u, 0xFFFu);
    if (s->dec.failed) {
        lolz_ldmf_state_free(s);
        return 0;
    }
    (void)blob_read_bounded(&s->dec, 0xC25C0u, 0u, 0xFFFu);
    if (s->dec.failed) {
        lolz_ldmf_state_free(s);
        return 0;
    }
    f4 = blob_read_offset(&s->dec, 0x123890u);
    if (s->dec.failed) {
        lolz_ldmf_state_free(s);
        return 0;
    }
    s->shift = f4;
    if (!ldmf_step(s, ctx)) {
        lolz_ldmf_state_free(s);
        return 0;
    }
    *out = s;
    return 1;
}

int lolz_ldmf_advance(lolz_ldmf_state *s, lolz_ring *ring, uint64_t abs_pos,
                      lolz_ctx *ctx)
{
    int guard = 0;
    if (s == NULL) {
        return 1;
    }
    while (s->LD0 <= abs_pos) {
        uint64_t flen;
        guard++;
        if (guard > 100000) {
            return lolz_fail(ctx, LOLY_ERR_FILE, "ldmf descriptor loop");
        }
        flen = s->LD40;
        if (flen != 0u) {
            uint64_t vid = s->LD41;
            uint64_t start;
            uint64_t va;
            uint8_t *data;
            if (vid >= s->values_n) {
                return lolz_fail(ctx, LOLY_ERR_FILE,
                                 "ldmf history index out of range");
            }
            start = s->LD0 - flen;
            va = s->values[vid] & 0xFFFFFFFFFFULL;
            if (flen > 0x10000000ULL || flen > (uint64_t)SIZE_MAX) {
                return lolz_fail(ctx, LOLY_ERR_FILE,
                                 "ldmf history too large");
            }
            {
                uint8_t stackbuf[1024];
                int heap = 0;
                if (flen <= (uint64_t)sizeof(stackbuf)) {
                    data = stackbuf;
                } else {
                    data = (uint8_t *)malloc((size_t)flen);
                    heap = 1;
                }
                if (data == NULL) {
                    return lolz_fail(ctx, LOLY_ERR_INTERNAL, "out of memory");
                }
                lolz_ring_read_range(ring, start, flen, data);
                ldmf_vm_write(s, va, data, flen, ctx);
                if (heap) {
                    free(data);
                }
            }
            if (ctx->failed) {
                return 0;
            }
        }
        if (!ldmf_step(s, ctx)) {
            return 0;
        }
        if (!lolz_tick_fast(ctx)) {
            return 0;
        }
    }
    return 1;
}

int lolz_ldmf_take_match(lolz_ldmf_state *s, lolz_ring *ring,
                         uint64_t *cur, uint64_t *abs_pos,
                         uint8_t *last, int *has_last, uint32_t *nbytes,
                         lolz_ctx *ctx)
{
    lolz_ldmf_entry e;
    uint32_t C;
    uint32_t delta;
    uint32_t vid;
    uint64_t va;
    uint64_t old_best;
    int64_t nxt;
    uint64_t sh;
    uint64_t key;
    int64_t best;
    uint64_t k;
    if (s->best < 0 || (size_t)s->best >= s->entries_n) {
        return lolz_fail(ctx, LOLY_ERR_FILE, "ldmf no active match");
    }
    old_best = (uint64_t)s->best;
    e = s->entries2[(size_t)old_best];
    C = e.hi & 0xFFFFu;
    delta = (uint32_t)(e.lo & 0xFFFFFFFFULL);
    vid = (uint32_t)((e.lo >> 32) & 0xFFFFFFFFULL);
    if (vid >= s->values_n) {
        return lolz_fail(ctx, LOLY_ERR_FILE, "ldmf history index out of range");
    }
    va = (s->values[vid] & 0xFFFFFFFFFFULL) + (uint64_t)delta;
    *has_last = 0;
    if (C > 0u) {
        uint8_t stackbuf[512];
        uint8_t *data;
        int heap = 0;
        if (C <= (uint32_t)sizeof(stackbuf)) {
            data = stackbuf;
        } else {
            data = (uint8_t *)malloc((size_t)C);
            heap = 1;
        }
        if (data == NULL) {
            return lolz_fail(ctx, LOLY_ERR_INTERNAL, "out of memory");
        }
        ldmf_vm_read(s, va, data, (uint64_t)C, ctx);
        if (ctx->failed) {
            if (heap) {
                free(data);
            }
            return 0;
        }
        lolz_ring_write_bytes(ring, *cur, data, (uint64_t)C);
        if (!lolz_out_bytes(ctx, data, (size_t)C)) {
            if (heap) {
                free(data);
            }
            return 0;
        }
        *last = data[C - 1u];
        *has_last = 1;
        *cur = (*cur + (uint64_t)C) % s->dict_size;
        if (heap) {
            free(data);
        }
    }
    *abs_pos += (uint64_t)C;
    nxt = e.next;
    if (nxt >= 0) {
        s->best = nxt;
    } else {
        sh = s->shift & 0x3Fu;
        key = (sh >= 64u) ? 0u : ((e.val >> sh) & 0xFFFFULL);
        best = -1;
        for (k = key + 1u; k < 0x10000u; k++) {
            uint32_t b = s->bucket[(size_t)k];
            if (b != (uint32_t)-1) {
                best = (int64_t)b;
                break;
            }
        }
        s->best = best;
    }
    if (s->best >= 0 && (size_t)s->best < s->entries_n) {
        s->LD1 = s->entries2[(size_t)s->best].val;
    } else {
        s->LD1 = U64MASK;
    }
    *nbytes = C;
    return 1;
}
