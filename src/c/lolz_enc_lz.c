/* lolz_enc_lz.c -- encoder-side model templates, greedy LZ parser and type-0
 * token event recording (inverse of the decoder LZ core). */
#include "lolz_enc_lz.h"
#include "lolz_tables.h"

#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------------------- */
/* Model buffer initial templates (mirror of decoder build_b50 / build_b58)  */
/* ------------------------------------------------------------------------- */

static size_t fill_bin16(uint16_t *d, size_t byte_off, size_t count,
                         uint16_t val)
{
    size_t w = byte_off >> 1;
    size_t i;
    for (i = 0; i < count * 16u; i++) {
        d[w + i] = val;
    }
    return byte_off + count * 32u;
}

static size_t fill_models16(uint16_t *d, size_t byte_off, size_t nmodels)
{
    size_t w = byte_off >> 1;
    size_t m;
    size_t i;
    for (m = 0; m < nmodels; m++) {
        size_t b = w + m * 17u;
        for (i = 0; i < 16u; i++) {
            d[b + i] = (uint16_t)(0x800u * i);
        }
        d[b + 16u] = 0x8000u;
    }
    return byte_off + nmodels * 34u;
}

static size_t fill_models8(uint16_t *d, size_t byte_off, size_t nmodels)
{
    size_t w = byte_off >> 1;
    size_t m;
    size_t i;
    for (m = 0; m < nmodels; m++) {
        size_t b = w + m * 9u;
        for (i = 0; i < 8u; i++) {
            d[b + i] = (uint16_t)(0x1000u * i);
        }
        d[b + 8u] = 0x8000u;
    }
    return byte_off + nmodels * 18u;
}

static void build_b50(uint16_t *d)
{
    size_t off = 0;
    memset(d, 0, LOLZ_ENC_B50_BYTES);
    off = fill_bin16(d, off, 0x92u, 0x2000u);
    off = fill_models16(d, off, 0x248u * 2u);
    off = fill_models16(d, off, 0x400u * 2u);
    off = fill_bin16(d, off, 0x40u, 0x8000u);
    off = fill_models8(d, off, 0x24u * 2u);
    off = fill_models8(d, off, 1u);
    off = fill_models8(d, off, 584u * 2u);
    off = fill_bin16(d, off, 73u, 0x2000u);
    off = fill_models16(d, off, 17u * 2u);
    off = fill_bin16(d, off, 1u, 0x8000u);
    off = fill_models16(d, off, 16u * 2u);
    off = fill_models16(d, off, 256u * 2u);
    off = fill_bin16(d, off, 32u, 0x2000u);
    off = fill_models16(d, off, 584u * 2u);
    off = fill_models16(d, off, 16u);
    off = fill_models16(d, off, 17u * 2u);
    off = fill_bin16(d, off, 1u, 0x8000u);
    off = fill_models16(d, off, 16u * 2u);
    off = fill_models16(d, off, 256u * 2u);
    off = fill_bin16(d, off, 32u, 0x2000u);
    off = fill_models16(d, off, 0x248u * 2u);
    off = fill_models8(d, off, 0x490u * 2u);
    off = fill_models16(d, off, 0x2480u * 2u);
    off = fill_models16(d, off, 0x24u * 2u);
    off = fill_models16(d, off, 1u);
    (void)off;
    d[0xE5FE0u >> 1] = 0x2000u;
    d[(0xE5FE2u) >> 1] = 0x6000u;
    d[(0xE5FE4u) >> 1] = 0x0000u;
}

static void build_b58(uint16_t *d)
{
    size_t off = 0;
    memset(d, 0, LOLZ_ENC_B58_BYTES);
    off = fill_models16(d, off, 0x920u * 2u);
    off = fill_models16(d, off, 0x2480u * 2u);
    off = fill_bin16(d, off, 0x1240u, 0x8000u);
    off = fill_models16(d, off, 0x490u * 2u);
    off = fill_models16(d, off, 0x2480u * 2u);
    off = fill_bin16(d, off, 0x1240u, 0x8000u);
    (void)off;
}

/* ------------------------------------------------------------------------- */
/* Encoder state and rollback snapshots                                      */
/* ------------------------------------------------------------------------- */

int lolz_enc_state_init(lolz_enc_state *st, int cm, uint32_t dict_field,
                        lolz_ctx *c)
{
    uint64_t dict_bytes;
    memset(st, 0, sizeof(*st));
    dict_field &= 0x7Fu;
    if (dict_field == 0u) {
        return lolz_fail(c, LOLY_ERR_FILE, "zero dictionary");
    }
    dict_bytes = ((uint64_t)dict_field) << 24;
    st->cm = cm ? 1 : 0;
    st->dict_bytes = dict_bytes;
    st->block_count = dict_field;
    if (!lolz_ring_init(&st->ring, dict_bytes, c)) {
        return 0;
    }
    st->b50 = (uint16_t *)malloc((size_t)LOLZ_ENC_B50_BYTES);
    st->b58 = (uint16_t *)malloc((size_t)LOLZ_ENC_B58_BYTES);
    if (st->b50 == NULL || st->b58 == NULL) {
        lolz_enc_state_free(st);
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    build_b50(st->b50);
    build_b58(st->b58);
    memset(st->hist, 0, sizeof(st->hist));
    st->lit_state = 0;
    st->ppos = 0u;
    st->abs_pos = 0u;
    st->ctx_mask = 0u;
    /* Settings defaults: bm=4, bc=4, bll=8, blr=4, blo=8. */
    st->sh_bm = 4u;
    st->sh_bc = 4u;
    st->sh_bll = 0u;
    st->sh_blo = 0u;
    st->sh_blr = 4u;
    return 1;
}

void lolz_enc_state_free(lolz_enc_state *st)
{
    if (st == NULL) {
        return;
    }
    free(st->b50);
    free(st->b58);
    st->b50 = NULL;
    st->b58 = NULL;
    lolz_ring_free(&st->ring);
    memset(st, 0, sizeof(*st));
}

int lolz_enc_snap_init(lolz_enc_snap *snap, lolz_ctx *c)
{
    memset(snap, 0, sizeof(*snap));
    snap->b50 = (uint16_t *)malloc((size_t)LOLZ_ENC_B50_BYTES);
    snap->b58 = (uint16_t *)malloc((size_t)LOLZ_ENC_B58_BYTES);
    if (snap->b50 == NULL || snap->b58 == NULL) {
        lolz_enc_snap_free(snap);
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    return 1;
}

void lolz_enc_snap_free(lolz_enc_snap *snap)
{
    if (snap == NULL) {
        return;
    }
    free(snap->b50);
    free(snap->b58);
    snap->b50 = NULL;
    snap->b58 = NULL;
}

void lolz_enc_state_snapshot(const lolz_enc_state *st, lolz_enc_snap *snap)
{
    memcpy(snap->b50, st->b50, (size_t)LOLZ_ENC_B50_BYTES);
    memcpy(snap->b58, st->b58, (size_t)LOLZ_ENC_B58_BYTES);
    memcpy(snap->hist, st->hist, sizeof(snap->hist));
    snap->lit_state = st->lit_state;
    snap->ppos = st->ppos;
    snap->abs_pos = st->abs_pos;
}

void lolz_enc_state_rollback_raw(lolz_enc_state *st,
                                 const lolz_enc_snap *snap, uint64_t clen)
{
    memcpy(st->b50, snap->b50, (size_t)LOLZ_ENC_B50_BYTES);
    memcpy(st->b58, snap->b58, (size_t)LOLZ_ENC_B58_BYTES);
    memcpy(st->hist, snap->hist, sizeof(st->hist));
    st->lit_state = snap->lit_state;
    /* Raw chunks do not run the token loop, but advance output position.
     * The ring already holds the raw bytes written by the attempted token
     * simulation (tokens reconstruct exactly the chunk bytes). */
    st->ppos = (snap->ppos + clen) % st->dict_bytes;
    st->abs_pos = snap->abs_pos + clen;
}

/* ------------------------------------------------------------------------- */
/* Greedy hash-chain matcher                                                 */
/* ------------------------------------------------------------------------- */

static uint32_t hash3(const uint8_t *p)
{
    uint32_t key = ((uint32_t)p[0] << 16) | ((uint32_t)p[1] << 8) |
                   (uint32_t)p[2];
    return (key * 2654435761u) >> 14; /* 18-bit bucket index */
}

int lolz_enc_matcher_init(lolz_enc_matcher *m, const uint8_t *data,
                          size_t n, uint64_t dict_bytes, uint32_t max_chain,
                          int no_lz, uint64_t *hist, lolz_ctx *c)
{
    memset(m, 0, sizeof(*m));
    if ((uint64_t)n > 0x7FFFFFF0ULL) {
        return lolz_fail(c, LOLY_ERR_FILE, "input too large for encoder");
    }
    m->data = data;
    m->n = n;
    m->dict_bytes = dict_bytes;
    m->max_chain = max_chain;
    m->no_lz = no_lz ? 1 : 0;
    m->hist = hist;
    m->head3 = (int32_t *)malloc((size_t)LOLZ_ENC_H3_BUCKETS *
                                 sizeof(int32_t));
    m->head2 = (int32_t *)malloc(65536u * sizeof(int32_t));
    m->prev3 = (n > 0u) ? (int32_t *)malloc(n * sizeof(int32_t)) : NULL;
    if (m->head3 == NULL || m->head2 == NULL ||
        (n > 0u && m->prev3 == NULL)) {
        lolz_enc_matcher_free(m);
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    {
        size_t i;
        for (i = 0u; i < (size_t)LOLZ_ENC_H3_BUCKETS; i++) {
            m->head3[i] = -1;
        }
        for (i = 0u; i < 65536u; i++) {
            m->head2[i] = -1;
        }
    }
    m->inserted = 0u;
    m->chunk_start = 0u;
    m->chunk_end = 0u;
    return 1;
}

void lolz_enc_matcher_free(lolz_enc_matcher *m)
{
    if (m == NULL) {
        return;
    }
    free(m->head3);
    free(m->head2);
    free(m->prev3);
    memset(m, 0, sizeof(*m));
}

static void matcher_insert_until(lolz_enc_matcher *m, size_t limit)
{
    const uint8_t *data = m->data;
    size_t n = m->n;
    size_t i = m->inserted;
    if (limit > n) {
        limit = n;
    }
    while (i < limit) {
        if (i + 3u <= n) {
            uint32_t hb = hash3(data + i);
            m->prev3[i] = m->head3[hb];
            m->head3[hb] = (int32_t)i;
        }
        if (i + 2u <= n) {
            uint32_t k2 = ((uint32_t)data[i] << 8) | (uint32_t)data[i + 1u];
            m->head2[k2] = (int32_t)i;
        }
        i++;
    }
    m->inserted = i;
}

static size_t matcher_lcp(const uint8_t *data, size_t pos, size_t src,
                          size_t maxlen)
{
    size_t l = 0u;
    while (l + 64u <= maxlen &&
           memcmp(data + pos + l, data + src + l, 64u) == 0) {
        l += 64u;
    }
    while (l < maxlen && data[pos + l] == data[src + l]) {
        l++;
    }
    return l;
}

static uint32_t bitlen64(uint64_t v)
{
    uint32_t n = 0u;
    while (v != 0u) {
        n++;
        v >>= 1;
    }
    return n;
}

int lolz_enc_matcher_choose(lolz_enc_matcher *m, size_t rel,
                            uint32_t *len_out, uint64_t *arg_out)
{
    static const uint8_t rep_slots[22] = {
        0u, 1u, 2u, 3u, 17u, 18u, 4u, 5u, 6u, 7u, 8u, 9u, 10u, 11u,
        12u, 13u, 14u, 15u, 16u, 19u, 20u, 21u
    };
    const uint8_t *data = m->data;
    size_t pos;
    size_t remaining;
    size_t max_rep;
    size_t dict_bytes;
    uint64_t *hist = m->hist;
    int have_best = 0;
    uint32_t best_len = 0u;
    int best_kind = 0; /* 1 new, 2 rep */
    uint64_t best_arg = 0u;
    uint64_t best_prio_index = 0u;
    int si;

    if (m->no_lz) {
        return 0;
    }
    pos = m->chunk_start + rel;
    remaining = (m->chunk_end > pos) ? (m->chunk_end - pos) : 0u;
    if (remaining < 2u || m->n == 0u) {
        return 0;
    }
    dict_bytes = (size_t)m->dict_bytes;
    max_rep = remaining < 4201u ? remaining : 4201u;

    /* Rep candidates against current live history. */
    for (si = 0; si < 22; si++) {
        int idx = (int)rep_slots[si];
        uint64_t dm1 = hist[idx];
        uint64_t dist = dm1 + 1u;
        size_t src;
        size_t maxl;
        size_t l;
        if (dist < 1u || dist > (uint64_t)pos || dist > (uint64_t)dict_bytes) {
            continue;
        }
        src = pos - (size_t)dist;
        maxl = max_rep;
        if (maxl < 2u) {
            continue;
        }
        if (data[pos] != data[src] || data[pos + 1u] != data[src + 1u]) {
            continue;
        }
        l = matcher_lcp(data, pos, src, maxl);
        if (l < 2u) {
            continue;
        }
        if (l == 2u && idx > 3) {
            continue;
        }
        /* priority: longer wins, rep preferred on tie, earlier slot on tie */
        if (!have_best || l > (size_t)best_len ||
            (l == (size_t)best_len &&
             (best_kind != 2 || (uint64_t)idx < best_prio_index))) {
            have_best = 1;
            best_len = (uint32_t)l;
            best_kind = 2;
            best_arg = (uint64_t)idx;
            best_prio_index = (uint64_t)idx;
        }
    }

    /* New matches via 3-byte hash chain. */
    matcher_insert_until(m, pos);
    {
        size_t max_new = remaining < 4196u ? remaining : 4196u;
        if (max_new >= 3u && pos + 3u <= m->n) {
            uint32_t hb = hash3(data + pos);
            int32_t cand = m->head3[hb];
            uint32_t steps = 0u;
            uint64_t win = ((uint64_t)pos < (uint64_t)dict_bytes) ?
                               (uint64_t)pos : (uint64_t)dict_bytes;
            uint32_t best_new_len = 0u;
            uint64_t best_new_dm1 = 0u;
            while (cand >= 0 && steps < m->max_chain) {
                uint64_t dist;
                size_t maxl;
                size_t l;
                int ok;
                steps++;
                if ((size_t)cand >= pos) {
                    break;
                }
                dist = (uint64_t)(pos - (size_t)cand);
                if (dist > win) {
                    break;
                }
                maxl = max_new < remaining ? max_new : remaining;
                l = matcher_lcp(data, pos, (size_t)cand, maxl);
                if (l > (size_t)best_new_len) {
                    uint64_t dm1 = dist - 1u;
                    if (l >= 5u) {
                        ok = 1;
                    } else if (l == 3u || l == 4u) {
                        ok = (dm1 < 524320u);
                    } else {
                        ok = 0;
                    }
                    if (ok) {
                        best_new_len = (uint32_t)l;
                        best_new_dm1 = dm1;
                        if (l >= maxl) {
                            break;
                        }
                    }
                }
                cand = m->prev3[cand];
            }
            if (best_new_len >= 3u) {
                int better = 0;
                if (!have_best) {
                    better = 1;
                } else if (best_new_len > best_len) {
                    better = 1;
                } else if (best_new_len == best_len) {
                    /* rep beats new on equal length; new tie smaller dm1 */
                    if (best_kind == 1 && best_prio_index > best_new_dm1) {
                        better = 1;
                    }
                }
                if (better) {
                    have_best = 1;
                    best_len = best_new_len;
                    best_kind = 1;
                    best_arg = best_new_dm1;
                    best_prio_index = best_new_dm1;
                }
            }
        }
    }

    /* 2-byte new match (class 1, dist <=64) only if nothing longer found. */
    if (!have_best && remaining >= 2u && pos + 2u <= m->n) {
        uint32_t k2 = ((uint32_t)data[pos] << 8) | (uint32_t)data[pos + 1u];
        int32_t cand = m->head2[k2];
        if (cand >= 0 && (size_t)cand < pos) {
            uint64_t dist = (uint64_t)(pos - (size_t)cand);
            if (dist >= 1u && dist <= 64u && dist <= (uint64_t)pos &&
                dist <= (uint64_t)dict_bytes) {
                have_best = 1;
                best_len = 2u;
                best_kind = 1;
                best_arg = dist - 1u;
            }
        }
    }
    if (!have_best) {
        return 0;
    }
    *len_out = best_len;
    *arg_out = best_arg;
    return best_kind;
}

/* ------------------------------------------------------------------------- */
/* Length / distance / token event encoders                                  */
/* ------------------------------------------------------------------------- */

#define TGT16_2980 (&lolz_target16_step2_2980[0][0])
#define TGT16_1F00 (&lolz_target16_step4_1f00[0][0])
#define TGT16_1C00 (&lolz_target16_step8_1c00[0][0])
#define TGT8_11A0 (&lolz_target8_step8_11a0[0][0])
#define TGT8_2F20 (&lolz_target8_step16_2f20[0][0])

static uint32_t enc_len_max(void)
{
    uint32_t base = 0u;
    int i;
    for (i = 0; i < 15; i++) {
        base += 1u << lolz_code_len_a6d7[i];
    }
    return base + (1u << lolz_code_len_a6d7[15]) + 7u;
}

static uint64_t enc_dist_base(int slot, uint32_t *bits_out)
{
    uint64_t base = 0u;
    int i;
    for (i = 0; i < slot; i++) {
        base += (uint64_t)1u << lolz_code_dist_a6e7[i];
    }
    *bits_out = (uint32_t)lolz_code_dist_a6e7[slot];
    return base;
}

static int dist_slot_for(uint64_t dm1, uint32_t *slot_out,
                         lolz_enc_evvec *ev)
{
    int slot;
    int chosen = -1;
    uint64_t acc = 0u;
    for (slot = 0; slot < 31; slot++) {
        uint64_t width = (uint64_t)1u << lolz_code_dist_a6e7[slot];
        if (dm1 >= acc && dm1 < acc + width) {
            chosen = slot;
            break;
        }
        acc += width;
    }
    if (chosen < 0) {
        ev->failed = 1;
        return -1;
    }
    *slot_out = (uint32_t)chosen;
    return chosen;
}

static void encode_length(lolz_enc_evvec *ev, uint16_t *m16,
                          uint32_t off4, uint32_t off5, uint32_t length)
{
    uint32_t maxlen;
    int s2;
    uint32_t base = 0u;
    uint32_t bits = 0u;
    uint32_t off;
    uint32_t s1;
    uint32_t low;
    int i;

    if (ev->failed) {
        return;
    }
    if (length < 8u) {
        lolz_enc_ev_sym16(ev, m16, off4, TGT16_1F00, 6u, (int)length);
        return;
    }
    maxlen = enc_len_max();
    if (length > maxlen) {
        ev->failed = 1;
        return;
    }
    s2 = 0;
    base = 0u;
    bits = (uint32_t)lolz_code_len_a6d7[0];
    {
        uint64_t acc = 0u;
        for (i = 0; i < 16; i++) {
            uint32_t b = (uint32_t)lolz_code_len_a6d7[i];
            if ((uint64_t)length >= acc + 8u) {
                s2 = i;
                base = (uint32_t)acc;
                bits = b;
            } else {
                break;
            }
            acc += (uint64_t)1u << b;
        }
    }
    off = length - base;
    s1 = 8u + (off & 7u);
    low = (off - s1) >> 3;
    if (s1 < 8u || s1 > 15u) {
        ev->failed = 1;
        return;
    }
    lolz_enc_ev_sym16(ev, m16, off4, TGT16_1F00, 6u, (int)s1);
    lolz_enc_ev_sym16(ev, m16, off5, TGT16_1F00, 6u, s2);
    if (bits > 3u) {
        if (low >= (1u << (bits - 3u))) {
            ev->failed = 1;
            return;
        }
        lolz_enc_ev_low_bits(ev, bits - 3u, low);
    }
}

static void encode_dist_tail(lolz_enc_evvec *ev, uint16_t *m16,
                             uint32_t base_off, int slot, uint64_t dm1)
{
    uint64_t base_val;
    uint32_t bitlen;
    uint64_t off;
    uint32_t low5;
    uint32_t extra = 0u;
    uint32_t raw = 0u;
    uint32_t s3;
    int bit;

    if (ev->failed) {
        return;
    }
    base_val = enc_dist_base(slot, &bitlen);
    if (dm1 < base_val) {
        ev->failed = 1;
        return;
    }
    off = dm1 - base_val;
    if (bitlen < 32u && off >= ((uint64_t)1u << bitlen)) {
        ev->failed = 1;
        return;
    }
    low5 = (uint32_t)(off & 31u);
    if (bitlen >= 6u) {
        if (bitlen >= 10u) {
            unsigned sh = bitlen - 4u;
            uint64_t rem;
            extra = (uint32_t)(off >> sh);
            rem = off - ((uint64_t)extra << sh);
            raw = (uint32_t)(rem >> 5);
        } else {
            extra = (uint32_t)(off >> 5);
            raw = 0u;
        }
        if (extra > 15u) {
            ev->failed = 1;
            return;
        }
        lolz_enc_ev_sym16(ev, m16,
                          base_off + 0x4A4u + (uint32_t)slot * 0x22u,
                          TGT16_1F00, 6u, (int)extra);
        if (bitlen >= 10u) {
            lolz_enc_ev_low_bits(ev, bitlen - 9u, raw);
        }
    }
    s3 = low5 >> 1;
    bit = (int)(low5 & 1u);
    lolz_enc_ev_sym16(ev, m16,
                      base_off + 0x8E4u + extra * 0x440u +
                          (uint32_t)slot * 0x22u,
                      TGT16_1C00, 7u, (int)s3);
    lolz_enc_ev_bin(ev, m16,
                    base_off + 0x4CE4u + extra * 0x40u +
                        (uint32_t)slot * 2u,
                    14u, 5u, bit);
}

static void code_sym16(const lolz_enc_state *st, lolz_enc_evvec *ev,
                       uint16_t *mv, uint32_t a_off, uint32_t b_off,
                       uint32_t w_off, const uint16_t *tgt,
                       unsigned shift, int sym)
{
    if (st->cm) {
        lolz_enc_ev_sym16_mixed(ev, mv, a_off, b_off, w_off, tgt, shift,
                                sym);
    } else {
        lolz_enc_ev_sym16(ev, mv, a_off, tgt, shift, sym);
    }
}

static void code_literal(const lolz_enc_state *st, lolz_enc_evvec *ev,
                         uint8_t byte, int lit_state, uint8_t last,
                         uint32_t rep0s)
{
    uint16_t *m58 = st->b58;
    uint32_t hi = (uint32_t)byte >> 4;
    uint32_t lo = (uint32_t)byte & 0xFu;
    uint32_t a_off = ((uint32_t)rep0s >> st->sh_blr) * 0x22u;
    uint32_t b_off = 0x26C80u +
                     (((uint32_t)last >> st->sh_blo) * 0x22u);
    uint32_t w_off = 0xC1E80u +
                     (((uint32_t)last >> st->sh_bc) * 0x920u) +
                     (uint32_t)lit_state * 2u;
    uint32_t lowctx;
    uint32_t a2_off;
    uint32_t b2_off;
    uint32_t w2_off;

    code_sym16(st, ev, m58, a_off, b_off, w_off, TGT16_1F00, 6u, (int)hi);
    lowctx = (hi != ((uint32_t)rep0s >> 4)) ? hi
                                            : (0x10u + ((uint32_t)rep0s & 0xFu));
    a2_off = 0xE6680u + lowctx * 0x22u;
    b2_off = 0xF9CC0u +
             (((uint32_t)last >> st->sh_bll) * 0x22u);
    w2_off = 0x194EC0u +
             (((uint32_t)last >> st->sh_bc) * 0x920u) +
             (uint32_t)lit_state * 2u;
    code_sym16(st, ev, m58, a2_off, b2_off, w2_off, TGT16_1C00, 7u, (int)lo);
}

static void code_match_class(const lolz_enc_state *st, lolz_enc_evvec *ev,
                             int k, int lit_state, uint8_t last,
                             uint32_t rep0s, uint64_t rep0_dist)
{
    uint16_t *m16 = st->b50;
    uint32_t a_off = 0x1240u + (uint32_t)lit_state * 0x22u;
    uint32_t b_off = 0xAD60u +
                     ((rep0s >> st->sh_bm) * 0x440u) +
                     bitlen64(rep0_dist) * 0x22u;
    uint32_t w_off = 0x1BD60u +
                     (((uint32_t)last >> st->sh_bc) * 0x20u) +
                     (uint32_t)lit_state * 2u;
    code_sym16(st, ev, m16, a_off, b_off, w_off, TGT16_1F00, 6u, k);
}

static void emit_dist_slot(const lolz_enc_state *st, lolz_enc_evvec *ev,
                           uint32_t base_off, int slot, int lit_state,
                           uint64_t rep0_dist)
{
    uint32_t bl = bitlen64(rep0_dist);
    uint16_t *m16 = st->b50;
    code_sym16(st, ev, m16, base_off,
               base_off + 0x44u + bl * 0x22u,
               base_off + 0x484u + (uint32_t)lit_state * 2u,
               TGT16_2980, 5u, slot);
}

static void hist_insert17(lolz_enc_state *st, uint64_t dm1)
{
    st->hist[21] = st->hist[20];
    st->hist[20] = st->hist[19];
    st->hist[19] = st->hist[18];
    st->hist[18] = st->hist[17];
    st->hist[17] = dm1;
}

static int emit_new_match(lolz_enc_state *st, lolz_enc_evvec *ev,
                          uint32_t length, uint64_t dm1, int lit_state,
                          uint8_t last, uint32_t rep0s, int *newst)
{
    uint16_t *m16 = st->b50;
    uint64_t rep0_dist = st->hist[0];

    if (length == 2u) {
        uint32_t s1;
        uint32_t s2;
        uint64_t pos_off;
        if (dm1 >= 64u) {
            ev->failed = 1;
            return 0;
        }
        code_match_class(st, ev, 1, lit_state, last, rep0s, rep0_dist);
        s1 = (uint32_t)(dm1 >> 3);
        s2 = (uint32_t)(dm1 & 7u);
        lolz_enc_ev_sym8(ev, m16, 0x1C560u, TGT8_11A0, 6u, (int)s1);
        pos_off = 0x1CA82u +
                  ((lit_state > 9) ? 0x90u : 0u) +
                  (uint64_t)s1 * 0x12u;
        lolz_enc_ev_sym8(ev, m16, (uint32_t)pos_off, TGT8_2F20, 7u, (int)s2);
        hist_insert17(st, dm1);
        *newst = (int)lolz_state_match_123_11_a270[lit_state];
        return 1;
    } else {
        uint32_t slot = 0u;
        if (dist_slot_for(dm1, &slot, ev) < 0) {
            return 0;
        }
        if (length == 3u || length == 4u) {
            uint32_t g;
            uint32_t p_off;
            int bit;
            if (slot > 15u) {
                ev->failed = 1;
                return 0;
            }
            code_match_class(st, ev, 2, lit_state, last, rep0s, rep0_dist);
            emit_dist_slot(st, ev, 0x225C2u, (int)slot, lit_state, rep0_dist);
            encode_dist_tail(ev, m16, 0x225C2u, (int)slot, dm1);
            g = (dm1 != 0u) ? (bitlen64(dm1) & ~3u) : 0u;
            p_off = 0x21CA2u + ((lit_state == 0) ? 2u : 0u) + g;
            bit = (int)(length - 3u);
            lolz_enc_ev_bin(ev, m16, p_off, 14u, 5u, bit);
            hist_insert17(st, dm1);
            *newst = (int)lolz_state_match_123_11_a270[lit_state];
            return 1;
        }
        if (length > 4196u) {
            ev->failed = 1;
            return 0;
        }
        code_match_class(st, ev, 3, lit_state, last, rep0s, rep0_dist);
        if (slot < 15u) {
            emit_dist_slot(st, ev, 0x313E6u, (int)slot, lit_state,
                           rep0_dist);
        } else {
            emit_dist_slot(st, ev, 0x313E6u, 15, lit_state, rep0_dist);
            lolz_enc_ev_sym16(ev, m16, 0x313E6u + 0x22u, TGT16_2980, 5u,
                              (int)(slot - 15u));
        }
        encode_dist_tail(ev, m16, 0x313E6u, (int)slot, dm1);
        {
            uint32_t g = bitlen64(dm1);
            uint32_t q = (g >> 2) * 0x44u;
            uint32_t off4 = 0x276A6u + ((lit_state == 0) ? 0x22u : 0u) + q;
            uint32_t off5 = 0x311C6u + ((g >> 2) * 0x22u);
            encode_length(ev, m16, off4, off5, length - 5u);
        }
        hist_insert17(st, dm1);
        *newst = (int)lolz_state_match_123_11_a270[lit_state];
        return 1;
    }
}

static int rep_selector_for(uint64_t idx)
{
    int i;
    for (i = 0; i < 16; i++) {
        if ((uint64_t)lolz_rep_select_a697[i] == idx) {
            return i;
        }
    }
    return -1;
}

static int emit_rep_match(lolz_enc_state *st, lolz_enc_evvec *ev,
                          uint32_t length, int idx, int lit_state,
                          uint8_t last, uint32_t rep0s, int *newst)
{
    uint16_t *m16 = st->b50;
    uint64_t rep0_dist = st->hist[0];
    uint64_t dm1 = st->hist[idx];

    if (length == 2u) {
        int k;
        if (idx > 3) {
            ev->failed = 1;
            return 0;
        }
        k = 12 + idx;
        code_match_class(st, ev, k, lit_state, last, rep0s, rep0_dist);
        if (idx != 0) {
            int i;
            for (i = idx; i >= 1; i--) {
                st->hist[i] = st->hist[i - 1];
            }
            st->hist[0] = dm1;
        }
        *newst = (int)lolz_state_match_other_a280[lit_state];
        return 1;
    }
    {
        int k;
        uint32_t flag;
        if (idx <= 3) {
            k = 4 + idx;
        } else if (idx == 17) {
            k = 8;
        } else if (idx == 18) {
            k = 9;
        } else if ((idx >= 4 && idx <= 16) ||
                   (idx >= 19 && idx <= 21)) {
            k = 10;
        } else {
            ev->failed = 1;
            return 0;
        }
        if (length < 3u || length > 4201u) {
            ev->failed = 1;
            return 0;
        }
        code_match_class(st, ev, k, lit_state, last, rep0s, rep0_dist);
        flag = (idx != 0) ? 1u : 0u;
        if (k == 10) {
            int sel = rep_selector_for((uint64_t)idx);
            if (sel < 0) {
                ev->failed = 1;
                return 0;
            }
            lolz_enc_ev_sym16(ev, m16,
                              0x364CAu + (uint32_t)lit_state * 0x22u,
                              TGT16_1F00, 6u, sel);
        }
        {
            uint32_t base = 0x3FFEAu + (uint32_t)lit_state * 0x24u +
                            flag * 0x12u;
            if (length <= 9u) {
                lolz_enc_ev_sym8(ev, m16, base, TGT8_2F20, 7u,
                                 (int)(length - 3u));
            } else {
                uint32_t extra = length - 10u;
                uint32_t off4 = 0x4A42Au +
                                (uint32_t)lit_state * 0x22u +
                                flag * 0x220u;
                uint32_t off5 = 0xE562Au + flag * 0x22u;
                lolz_enc_ev_sym8(ev, m16, base, TGT8_2F20, 7u, 7);
                encode_length(ev, m16, off4, off5, extra);
            }
        }
        if (idx != 0) {
            if (idx < 17) {
                int i;
                for (i = idx; i >= 1; i--) {
                    st->hist[i] = st->hist[i - 1];
                }
                st->hist[0] = dm1;
            } else {
                int i;
                for (i = 16; i >= 1; i--) {
                    st->hist[i] = st->hist[i - 1];
                }
                if (idx < 21) {
                    for (i = idx; i < 21; i++) {
                        st->hist[i] = st->hist[i + 1];
                    }
                }
                st->hist[0] = dm1;
                st->hist[21] = (st->ctx_mask > 7u) ?
                                   (uint64_t)st->ctx_mask : 7u;
            }
        }
        *newst = (int)lolz_state_match_other_a280[lit_state];
        return 1;
    }
}

static void ring_write_slice(lolz_enc_state *st, uint64_t cur,
                             const uint8_t *data, size_t len)
{
    uint64_t d = st->dict_bytes;
    uint64_t pos = cur;
    size_t i;
    for (i = 0u; i < len; i++) {
        lolz_ring_write_u(&st->ring, pos, data[i]);
        pos++;
        if (pos == d) {
            pos = 0u;
        }
    }
}

int lolz_enc_state_encode_chunk(lolz_enc_state *st, lolz_enc_matcher *m,
                                lolz_enc_evvec *ev,
                                const uint8_t *sdata, size_t total,
                                lolz_ctx *c)
{
    uint64_t dict_bytes = st->dict_bytes;
    uint64_t ppos_start = st->ppos;
    uint64_t cur = ppos_start % dict_bytes;
    uint32_t block_idx = (uint32_t)(ppos_start >> 24);
    uint64_t pos_start = ppos_start & 0xFFFFFFu;
    uint8_t last;
    int lit_state = st->lit_state;
    size_t rel = 0u;
    uint32_t next_progress = 4096u;

    if (block_idx >= st->block_count) {
        block_idx = 0u;
    }
    if (pos_start == 0u) {
        uint64_t idx = ((uint64_t)block_idx * 0x1000000ULL + 0xFFFFFFULL) %
                       dict_bytes;
        last = lolz_ring_read_u(&st->ring, idx);
    } else {
        last = lolz_ring_read_u(&st->ring, cur - 1u);
    }
    while (rel < total) {
        int stslot = lit_state;
        uint32_t slot_off = (uint32_t)stslot * 4u;
        int64_t src_idx = (int64_t)cur - (int64_t)st->hist[0] - 1;
        uint32_t rep0s = (uint32_t)lolz_ring_read(&st->ring, src_idx);
        uint32_t mlen = 0u;
        uint64_t marg = 0u;
        int kind = 0;

        if (m != NULL) {
            kind = lolz_enc_matcher_choose(m, rel, &mlen, &marg);
        }
        if (kind == 0) {
            uint8_t byte = sdata[rel];
            lolz_enc_ev_bin(ev, st->b50, slot_off, 14u, 5u, 0);
            code_literal(st, ev, byte, stslot, last, rep0s);
            lolz_ring_write_u(&st->ring, cur, byte);
            cur++;
            if (cur == dict_bytes) {
                cur = 0u;
            }
            last = byte;
            lit_state = (int)lolz_state_literal_a260[stslot];
            rel++;
        } else {
            uint32_t length = mlen;
            uint64_t dm1;
            int newst = 0;
            lolz_enc_ev_bin(ev, st->b50, slot_off, 14u, 5u, 1);
            if (kind == 1) {
                dm1 = marg;
                if (!emit_new_match(st, ev, length, dm1, stslot, last,
                                    rep0s, &newst)) {
                    return 0;
                }
            } else {
                int idx = (int)marg;
                if (idx < 0 || idx >= 22) {
                    ev->failed = 1;
                    return 0;
                }
                dm1 = st->hist[idx];
                if (!emit_rep_match(st, ev, length, idx, stslot, last,
                                    rep0s, &newst)) {
                    return 0;
                }
            }
            if (rel + (size_t)length > total) {
                ev->failed = 1;
                return 0;
            }
            ring_write_slice(st, cur, sdata + rel, (size_t)length);
            cur = (cur + (uint64_t)length) % dict_bytes;
            last = sdata[rel + (size_t)length - 1u];
            lit_state = newst;
            rel += (size_t)length;
        }
        if (ev->failed) {
            return 0;
        }
        if (rel >= (size_t)next_progress) {
            next_progress = (uint32_t)(rel + 4096u);
            if (!lolz_progress(c, LOLY_STAGE_ENCODE)) {
                return 0;
            }
        }
    }
    st->lit_state = lit_state;
    st->ppos = cur;
    st->abs_pos += (uint64_t)total;
    return 1;
}
