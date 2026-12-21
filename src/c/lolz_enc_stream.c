/* lolz_enc_stream.c -- lolz v22c4b stream assembly: settings, framing,
 * blocks/chunks, raw fallback and chunk-header H stream. */
#include "lolz_enc_stream.h"
#include "lolz_enc_lz.h"
#include "lolz_enc_ldmf.h"
#include "lolz_enc_parser.h"
#include "lolz_enc_rans.h"

#include <stdlib.h>
#include <string.h>

#define ENC_TWO_MIB ((uint64_t)2u * 1024u * 1024u)

typedef struct enc_buf {
    uint8_t *p;
    size_t len;
    size_t cap;
    int failed;
} enc_buf;

typedef struct enc_run_stats {
    uint64_t chunks;
    uint64_t raw_chunks;
} enc_run_stats;

static void buf_init(enc_buf *b)
{
    b->p = NULL;
    b->len = 0u;
    b->cap = 0u;
    b->failed = 0;
}

static void buf_free(enc_buf *b)
{
    free(b->p);
    b->p = NULL;
    b->len = 0u;
    b->cap = 0u;
    b->failed = 0;
}

static int buf_reserve(enc_buf *b, size_t add)
{
    size_t need;
    size_t ncap;
    uint8_t *np;
    if (b->failed) {
        return 0;
    }
    if (add > (size_t)-1 - b->len) {
        b->failed = 1;
        return 0;
    }
    need = b->len + add;
    if (need <= b->cap) {
        return 1;
    }
    ncap = (b->cap == 0u) ? 4096u : b->cap;
    while (ncap < need) {
        if (ncap > ((size_t)-1) / 2u) {
            b->failed = 1;
            return 0;
        }
        ncap *= 2u;
    }
    np = (uint8_t *)realloc(b->p, ncap);
    if (np == NULL) {
        b->failed = 1;
        return 0;
    }
    b->p = np;
    b->cap = ncap;
    return 1;
}

static int buf_append(enc_buf *b, const void *data, size_t len)
{
    if (len == 0u) {
        return 1;
    }
    if (!buf_reserve(b, len)) {
        return 0;
    }
    memcpy(b->p + b->len, data, len);
    b->len += len;
    return 1;
}

static int buf_append_u32(enc_buf *b, uint32_t v)
{
    uint8_t tmp[4];
    tmp[0] = (uint8_t)(v & 0xFFu);
    tmp[1] = (uint8_t)((v >> 8) & 0xFFu);
    tmp[2] = (uint8_t)((v >> 16) & 0xFFu);
    tmp[3] = (uint8_t)((v >> 24) & 0xFFu);
    return buf_append(b, tmp, 4u);
}

static void put_le16(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8) & 0xFFu);
}

static void put_le32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8) & 0xFFu);
    p[2] = (uint8_t)((v >> 16) & 0xFFu);
    p[3] = (uint8_t)((v >> 24) & 0xFFu);
}

/* Pack the 9-byte settings header (default v22c4b parameters; ldmf bit set
 * only for mtt0 streams with cfg->ldmf on). */
static void build_settings_header(uint8_t hdr9[9], const lolz_enc_cfg *cfg,
                                  int mtt)
{
    uint32_t w0 = 4u | (4u << 4) | (8u << 8) | (4u << 12) | (8u << 16) |
                  (2u << 20) |
                  ((((uint32_t)cfg->dmY) & 7u) << 23) |
                  ((((uint32_t)cfg->dmX) & 7u) << 26) | (1u << 29) |
                  (((uint32_t)(cfg->cm ? 1 : 0)) << 30) |
                  (((uint32_t)(mtt ? 1 : 0)) << 31);
    uint32_t w1 = 0x1Fu | ((cfg->dict_field & 0x7Fu) << 13) |
                  ((cfg->blockbyte & 0xFFu) << 24);
    uint32_t ldmf_bit = (!mtt && cfg->ldmf) ? 1u : 0u;

    put_le32(hdr9, w0);
    put_le32(hdr9 + 4u, w1);
    hdr9[8] = (uint8_t)(((((uint32_t)cfg->gm) & 7u) << 1) | ldmf_bit);
}

static int fail_buf(lolz_ctx *c, enc_buf *b, const char *what)
{
    if (b->failed) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    return lolz_fail(c, LOLY_ERR_INTERNAL, "%s", what);
}

/* ------------------------------------------------------------------------- */
/* Practical data-type detection and per-chunk candidate selection           */
/* ------------------------------------------------------------------------- */

typedef struct enc_cand {
    int type;
    uint32_t aux;
} enc_cand;

static uint32_t enc_lag_score(const uint8_t *s, uint32_t n, uint32_t lag)
{
    uint32_t wlen;
    uint32_t nwin;
    uint32_t wi;
    uint64_t sum = 0u;
    uint64_t cnt = 0u;
    if (n <= lag) {
        return 0x7FFFFFFFu;
    }
    wlen = (n < 1024u) ? n : 1024u;
    nwin = (wlen == 0u) ? 0u : (n / wlen);
    if (nwin < 1u) {
        nwin = 1u;
    }
    if (nwin > 32u) {
        nwin = 32u;
    }
    for (wi = 0u; wi < nwin; wi++) {
        uint32_t start = (nwin > 1u) ?
            (uint32_t)(((uint64_t)(n - wlen) * (uint64_t)wi) /
                       (uint64_t)(nwin - 1u)) : 0u;
        uint32_t end = start + wlen;
        uint32_t i;
        if (end > n) {
            end = n;
        }
        i = start + lag;
        while (i < end) {
            int d = (int)s[i] - (int)s[i - lag];
            sum += (uint64_t)(d < 0 ? -d : d);
            cnt++;
            i++;
        }
    }
    if (cnt == 0u) {
        return 0x7FFFFFFFu;
    }
    return (uint32_t)((sum * 16u) / cnt);
}

static uint32_t enc_block_ep_score(const uint8_t *s, uint32_t n,
                                   uint32_t bs, uint32_t off,
                                   uint32_t elen)
{
    uint32_t nb;
    uint32_t wblocks;
    uint32_t nwin;
    uint32_t wi;
    uint64_t sum = 0u;
    uint64_t cnt = 0u;
    if (n < bs * 2u || (n % bs) != 0u) {
        return 0x7FFFFFFFu;
    }
    nb = n / bs;
    wblocks = 16u;
    if (wblocks > nb) {
        wblocks = nb;
    }
    nwin = nb / wblocks;
    if (nwin < 1u) {
        nwin = 1u;
    }
    if (nwin > 32u) {
        nwin = 32u;
    }
    for (wi = 0u; wi < nwin; wi++) {
        uint32_t start = (nwin > 1u) ?
            (uint32_t)(((uint64_t)(nb - wblocks) * (uint64_t)wi) /
                       (uint64_t)(nwin - 1u)) : 0u;
        uint32_t bi;
        for (bi = start + 1u; bi < start + wblocks; bi++) {
            uint32_t p = bi * bs + off;
            uint32_t q = (bi - 1u) * bs + off;
            uint32_t k;
            for (k = 0u; k < elen; k++) {
                int d = (int)s[p + k] - (int)s[q + k];
                sum += (uint64_t)(d < 0 ? -d : d);
                cnt++;
            }
        }
    }
    if (cnt == 0u) {
        return 0x7FFFFFFFu;
    }
    return (uint32_t)((sum * 16u) / cnt);
}

static int enc_sample_all_same(const uint8_t *s, uint32_t n)
{
    uint32_t i;
    uint32_t step = (n > 4096u) ? (n / 4096u) : 1u;
    uint8_t b = s[0];
    for (i = 0u; i < n; i += step) {
        if (s[i] != b) {
            return 0;
        }
    }
    if (s[n - 1u] != b) {
        return 0;
    }
    return 1;
}

static int enc_build_candidates(const uint8_t *s, uint32_t n,
                                const lolz_enc_cfg *cfg, enc_cand out[],
                                int max_out)
{
    int cnt = 1;
    int raw_like = 0;
    uint32_t raw_score[4];
    uint32_t raw_best;
    int raw_type = 0;
    uint32_t lag1;
    uint32_t lags[6];
    int lag_vals[6] = { 2, 4, 8, 16, 32, 64 };
    int pi;
    int periodic_type = -1;
    int try_o1 = 0;
    int dxt_cand = 0;
    uint32_t ep8;
    uint32_t ep16;
    int i;

    out[0].type = 0;
    out[0].aux = 0u;
    if (!cfg->detect || n < 16u) {
        return 1;
    }
    if (enc_sample_all_same(s, n)) {
        return 1;
    }
    lag1 = enc_lag_score(s, n, 1u);
    raw_score[0] = enc_lag_score(s, n, 1u);
    raw_score[1] = enc_lag_score(s, n, 2u);
    raw_score[2] = enc_lag_score(s, n, 3u);
    raw_score[3] = enc_lag_score(s, n, 4u);
    raw_best = raw_score[0];
    for (i = 1; i < 4; i++) {
        if (raw_score[i] < raw_best) {
            raw_best = raw_score[i];
        }
    }
    /* mean |delta| <= 16 (fixed-point 1/16 units: 16*16) */
    if (raw_best <= 16u * 16u) {
        raw_like = 1;
        for (i = 0; i < 4; i++) {
            if (raw_score[i] == raw_best) {
                raw_type = i + 1;
                break;
            }
        }
    }
    for (i = 0; i < 6; i++) {
        lags[i] = enc_lag_score(s, n, (uint32_t)lag_vals[i]);
    }
    if (!raw_like) {
        for (pi = 0; pi < 6; pi++) {
            /* strong periodicity: mean delta <= 4 and <= lag1/4 */
            if (lags[pi] <= 4u * 16u &&
                (uint64_t)lags[pi] * 4u <= (uint64_t)lag1) {
                int lv = lag_vals[pi];
                if (lv <= 2) {
                    periodic_type = 12;
                } else if (lv <= 4) {
                    periodic_type = 13;
                } else if (lv <= 8) {
                    periodic_type = 14;
                } else {
                    periodic_type = 15;
                }
                break;
            }
        }
        if (periodic_type < 0) {
            for (pi = 0; pi < 6; pi++) {
                /* weaker positional structure: try o1 context candidates */
                if (lags[pi] <= 32u * 16u &&
                    (uint64_t)lags[pi] * 2u <= (uint64_t)lag1) {
                    try_o1 = 1;
                    break;
                }
            }
        }
    }
    if (!raw_like && periodic_type < 0) {
        ep8 = (n % 8u == 0u) ? enc_block_ep_score(s, n, 8u, 0u, 4u)
                             : 0x7FFFFFFFu;
        ep16 = (n % 16u == 0u) ?
                   enc_block_ep_score(s, n, 16u, 8u, 4u) :
                   0x7FFFFFFFu;
        if (ep8 <= 25u * 16u || ep16 <= 22u * 16u ||
            (n >= 132u && s[0] == 'D' && s[1] == 'D' && s[2] == 'S' &&
             s[3] == ' ')) {
            dxt_cand = 1;
        }
    }
    if (raw_like) {
        if (cnt < max_out) {
            out[cnt].type = raw_type;
            out[cnt].aux = 0u;
            cnt++;
        }
    } else if (periodic_type >= 0) {
        if (cnt < max_out) {
            out[cnt].type = periodic_type;
            out[cnt].aux = 0u;
            cnt++;
        }
    } else {
        if (dxt_cand) {
            if (n % 8u == 0u && cnt < max_out) {
                out[cnt].type = 5;
                out[cnt].aux = 0u;
                cnt++;
            }
            if (n % 16u == 0u && cnt < max_out) {
                out[cnt].type = 6;
                out[cnt].aux = 0u;
                cnt++;
                if (cnt < max_out) {
                    out[cnt].type = 7;
                    out[cnt].aux = 0u;
                    cnt++;
                }
            }
        }
        if (try_o1) {
            int t;
            for (t = 12; t <= 15 && cnt < max_out; t++) {
                out[cnt].type = t;
                out[cnt].aux = 0u;
                cnt++;
            }
        }
    }
    return cnt;
}

static int enc_write_ring_bytes(lolz_enc_state *st, const uint8_t *data,
                                uint32_t len)
{
    uint64_t d = st->dict_bytes;
    uint64_t pos = st->ppos % d;
    uint32_t i;
    for (i = 0u; i < len; i++) {
        lolz_ring_write_u(&st->ring, pos, data[i]);
        pos++;
        if (pos == d) {
            pos = 0u;
        }
    }
    st->ppos = pos;
    st->abs_pos += (uint64_t)len;
    return 1;
}

/*
 * Encode one chunk of input bytes into chunk_events/payload, selecting the
 * chunk type/aux (forced, type-0/raw with detect off, or candidates compared
 * conservatively) and adding its header events + record bytes.
 */
static int encode_one_chunk(enc_buf *rec, lolz_enc_state *st,
                            lolz_enc_matcher *m, lolz_enc_snap *snap,
                            lolz_enc_msnap *msnap,
                            lolz_enc_evvec *chunk_ev, lolz_enc_evvec *hdr_ev,
                            lolz_enc_hdr_state *hs, const uint8_t *sdata,
                            uint32_t clen, const lolz_enc_cfg *cfg,
                            const lolz_enc_ldmf_span *spans, size_t nspans,
                            int raw_allowed, int *raw_used, enc_run_stats *rs,
                            lolz_ctx *c)
{
    enc_cand cands[8];
    int ncand;
    int best_type = 0;
    uint32_t best_aux = 0u;
    uint64_t best_cost = 0u;
    int i;

    if (raw_used != NULL) {
        *raw_used = 0;
    }
    if (clen == 0u) {
        return 1;
    }
    if (nspans > 0u) {
        /* ldmf spans are only supported by the plain type-0 LZ token loop. */
        ncand = 1;
        cands[0].type = 0;
        cands[0].aux = 0u;
    } else if (cfg->force_type >= 0) {
        ncand = 1;
        cands[0].type = cfg->force_type;
        cands[0].aux = (cfg->force_aux >= 0) ? (uint32_t)cfg->force_aux : 0u;
    } else {
        ncand = enc_build_candidates(sdata, clen, cfg, cands, 8);
    }
    lolz_enc_state_snapshot(st, snap);
    best_type = cands[0].type;
    best_aux = cands[0].aux;
    if (ncand > 1) {
        lolz_enc_msnap_take(m, msnap);
        for (i = 0; i < ncand; i++) {
            uint8_t *payload = NULL;
            size_t plen;
            uint64_t cost;
            lolz_enc_state_restore(st, snap);
            lolz_enc_msnap_restore(m, msnap);
            lolz_enc_evvec_reset(chunk_ev);
            if (!lolz_enc_state_encode_chunk_ldmf(st, m, chunk_ev, sdata,
                                                  (size_t)clen,
                                                  cands[i].type,
                                                  cands[i].aux,
                                                  cfg->match_min, spans,
                                                  nspans, c)) {
                if (!c->failed) {
                    return lolz_fail(c, LOLY_ERR_INTERNAL,
                                     "token encoding failed");
                }
                return 0;
            }
            if (chunk_ev->failed) {
                return lolz_fail(c, LOLY_ERR_INTERNAL, "token event failed");
            }
            plen = lolz_enc_rans_flush(chunk_ev, &payload);
            if (payload == NULL || plen == 0u || plen > 0xFFFFFFFFu) {
                free(payload);
                return lolz_fail(c, LOLY_ERR_INTERNAL,
                                 "payload rANS flush failed");
            }
            cost = (raw_allowed && plen >= (size_t)clen) ?
                       (uint64_t)clen : (uint64_t)plen;
            free(payload);
            if (i == 0) {
                best_cost = cost;
                best_type = cands[0].type;
                best_aux = cands[0].aux;
            } else if (cost + 8u <= best_cost) {
                best_cost = cost;
                best_type = cands[i].type;
                best_aux = cands[i].aux;
            }
        }
        lolz_enc_state_restore(st, snap);
        lolz_enc_msnap_restore(m, msnap);
    }
    if (best_type == 0x3F && raw_allowed) {
        lolz_enc_hdr_chunk(hdr_ev, hs, 0x3Fu, clen, 0u, 0u);
        if (hdr_ev->failed) {
            return lolz_fail(c, LOLY_ERR_INTERNAL,
                             "chunk header event failed");
        }
        if (!buf_append(rec, sdata, (size_t)clen)) {
            return fail_buf(c, rec, "record allocation failed");
        }
        (void)enc_write_ring_bytes(st, sdata, clen);
        if (rs != NULL) {
            rs->chunks++;
            rs->raw_chunks++;
        }
        if (raw_used != NULL) {
            *raw_used = 1;
        }
        return 1;
    }
    if (best_type == 0x3F) {
        best_type = 0;
        best_aux = 0u;
    }
    lolz_enc_evvec_reset(chunk_ev);
    if (!lolz_enc_state_encode_chunk_ldmf(st, m, chunk_ev, sdata,
                                          (size_t)clen, best_type, best_aux,
                                          cfg->match_min, spans, nspans, c)) {
        if (!c->failed) {
            return lolz_fail(c, LOLY_ERR_INTERNAL, "token encoding failed");
        }
        return 0;
    }
    if (chunk_ev->failed) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "token event failed");
    }
    {
        uint8_t *payload = NULL;
        size_t plen = lolz_enc_rans_flush(chunk_ev, &payload);
        int use_raw;
        if (payload == NULL || plen == 0u || plen > 0xFFFFFFFFu) {
            free(payload);
            return lolz_fail(c, LOLY_ERR_INTERNAL,
                             "payload rANS flush failed");
        }
        use_raw = (raw_allowed && plen >= (size_t)clen);
        if (use_raw) {
            /* Roll back models/history; ring already holds the raw bytes. */
            lolz_enc_state_rollback_raw(st, snap, (uint64_t)clen);
            lolz_enc_hdr_chunk(hdr_ev, hs, 0x3Fu, clen, 0u, 0u);
            if (hdr_ev->failed) {
                free(payload);
                return lolz_fail(c, LOLY_ERR_INTERNAL,
                                 "chunk header event failed");
            }
            if (!buf_append(rec, sdata, (size_t)clen)) {
                free(payload);
                return fail_buf(c, rec, "record allocation failed");
            }
            if (rs != NULL) {
                rs->raw_chunks++;
            }
            if (raw_used != NULL) {
                *raw_used = 1;
            }
        } else {
            lolz_enc_hdr_chunk(hdr_ev, hs, (uint8_t)best_type, clen,
                               (uint32_t)plen, best_aux);
            if (hdr_ev->failed) {
                free(payload);
                return lolz_fail(c, LOLY_ERR_INTERNAL,
                                 "chunk header event failed");
            }
            if (!buf_append(rec, payload, plen)) {
                free(payload);
                return fail_buf(c, rec, "record allocation failed");
            }
        }
        free(payload);
    }
    if (rs != NULL) {
        rs->chunks++;
    }
    return 1;
}

static int flush_hstream(lolz_enc_evvec *hdr_ev, uint8_t **H_out,
                         size_t *Hlen_out, lolz_ctx *c)
{
    uint8_t *H;
    size_t Hlen;
    if (hdr_ev->failed) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "chunk header event failed");
    }
    Hlen = lolz_enc_rans_flush(hdr_ev, &H);
    if (H == NULL || Hlen == 0u || Hlen > 0xFFFFFFFFu) {
        free(H);
        return lolz_fail(c, LOLY_ERR_INTERNAL, "H stream rANS flush failed");
    }
    *H_out = H;
    *Hlen_out = Hlen;
    return 1;
}

static int emit_u32_bytes(lolz_ctx *c, uint32_t v)
{
    uint8_t b[4];
    put_le32(b, v);
    return lolz_out_bytes(c, b, 4u);
}

static size_t enc_src_end_gt(const lolz_enc_ldmf_plan *plan, uint64_t target)
{
    size_t lo = 0u;
    size_t hi = plan->npieces;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2u;
        uint64_t send = plan->pieces[mid].src +
                        (uint64_t)plan->pieces[mid].len;
        if (send <= target) {
            lo = mid + 1u;
        } else {
            hi = mid;
        }
    }
    return lo;
}

static int enc_ldmf_raw_safe(const lolz_enc_ldmf_plan *plan,
                             uint64_t chunk_end, uint64_t saved_upto,
                             uint64_t dict_bytes)
{
    size_t i;
    size_t j;
    uint64_t earliest;
    if (plan->npieces == 0u) {
        return 1;
    }
    i = enc_src_end_gt(plan, saved_upto);
    j = enc_src_end_gt(plan, chunk_end);
    if (i >= j) {
        return 1;
    }
    if (chunk_end <= dict_bytes) {
        return 1;
    }
    earliest = plan->pieces[i].src;
    return earliest >= chunk_end - dict_bytes;
}

static int enc_build_chunk_arrays(size_t len, uint64_t block_target,
                                  uint32_t chunk_max, uint64_t **starts_out,
                                  uint64_t **ends_out, size_t *nout,
                                  lolz_ctx *c)
{
    uint64_t *starts = NULL;
    uint64_t *ends = NULL;
    size_t n = 0u;
    size_t k;
    uint64_t off;

    *starts_out = NULL;
    *ends_out = NULL;
    *nout = 0u;
    if (len == 0u) {
        return 1;
    }
    if (block_target == 0u || chunk_max == 0u) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "invalid chunk layout");
    }
    for (off = 0u; off < (uint64_t)len; off += block_target) {
        uint64_t remain = (uint64_t)len - off;
        uint64_t blen = (remain < block_target) ? remain : block_target;
        uint64_t pos = 0u;
        while (pos < blen) {
            uint64_t left = blen - pos;
            uint64_t clen = (left < (uint64_t)chunk_max) ?
                                left : (uint64_t)chunk_max;
            n++;
            pos += clen;
        }
    }
    if (n == 0u) {
        return 1;
    }
    if (n > ((~(size_t)0) / sizeof(uint64_t))) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "chunk layout overflow");
    }
    starts = (uint64_t *)malloc(n * sizeof(uint64_t));
    ends = (uint64_t *)malloc(n * sizeof(uint64_t));
    if (starts == NULL || ends == NULL) {
        free(starts);
        free(ends);
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    k = 0u;
    for (off = 0u; off < (uint64_t)len; off += block_target) {
        uint64_t remain = (uint64_t)len - off;
        uint64_t blen = (remain < block_target) ? remain : block_target;
        uint64_t pos = 0u;
        while (pos < blen) {
            uint64_t left = blen - pos;
            uint64_t clen = (left < (uint64_t)chunk_max) ?
                                left : (uint64_t)chunk_max;
            starts[k] = off + pos;
            ends[k] = off + pos + clen;
            k++;
            pos += clen;
        }
    }
    *starts_out = starts;
    *ends_out = ends;
    *nout = n;
    return 1;
}

/* ------------------------------------------------------------------------- */
/* mtt0: single shared stream/state, one record per block                    */
/* ------------------------------------------------------------------------- */

static int encode_mtt0(const uint8_t *input, size_t len,
                       const lolz_enc_cfg *cfg, lolz_ctx *c,
                       uint64_t *blocks_out, enc_run_stats *rs)
{
    lolz_enc_state st;
    lolz_enc_snap snap;
    lolz_enc_msnap msnap;
    lolz_enc_evvec chunk_ev;
    lolz_enc_evvec hdr_ev;
    lolz_enc_matcher m;
    uint16_t *hdr_model = NULL;
    lolz_enc_hdr_state hs;
    enc_buf all;
    size_t max_record = 0u;
    uint8_t *H = NULL;
    size_t Hlen = 0u;
    uint64_t block_target = ((uint64_t)cfg->blockbyte + 1u) * ENC_TWO_MIB;
    uint64_t off;
    uint64_t blocks_done = 0u;
    uint8_t hdr9[9];
    uint8_t a16buf[2];
    uint8_t vbuf[4];
    int ok = 0;
    int ldmf_on = (cfg->ldmf && cfg->lmode == 0) ? 1 : 0;
    lolz_enc_ldmf_plan plan;
    uint8_t *blob = NULL;
    size_t blob_len = 0u;
    uint64_t *chunk_starts = NULL;
    uint64_t *chunk_ends = NULL;
    size_t nchunks = 0u;
    size_t chunk_idx = 0u;
    uint64_t saved_upto = 0u;

    buf_init(&all);
    lolz_enc_evvec_init(&chunk_ev);
    lolz_enc_evvec_init(&hdr_ev);
    memset(&m, 0, sizeof(m));
    memset(&st, 0, sizeof(st));
    memset(&snap, 0, sizeof(snap));
    memset(&msnap, 0, sizeof(msnap));
    lolz_enc_ldmf_plan_init(&plan);

    if (!lolz_progress(c, LOLY_STAGE_HEADER)) {
        goto done;
    }
    if (!lolz_enc_state_init(&st, cfg->cm, cfg->dict_field, cfg->gm,
                             cfg->dmX, cfg->dmY, c)) {
        goto done;
    }
    if (ldmf_on) {
        if (!enc_build_chunk_arrays(len, block_target, cfg->chunk_max,
                                    &chunk_starts, &chunk_ends, &nchunks,
                                    c)) {
            goto done;
        }
        if (!lolz_enc_ldmf_plan_build(input, len, st.dict_bytes,
                                      cfg->ldmf_min_len, cfg->ldmf_parser,
                                      cfg->ldmf_memory, chunk_starts,
                                      chunk_ends, nchunks, &plan, c)) {
            goto done;
        }
        if (!lolz_enc_ldmf_encode_blob((uint64_t)len, plan.pieces,
                                       plan.npieces, st.dict_bytes, &blob,
                                       &blob_len, c)) {
            goto done;
        }
        if (blob_len == 0u || blob_len > 0xFFFFFFFFu) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "invalid ldmf blob size");
            goto done;
        }
    }
    if (!lolz_enc_snap_init(&snap, c)) {
        goto done;
    }
    if (!lolz_enc_matcher_init(&m, input, len, st.dict_bytes,
                               cfg->max_chain, cfg->no_lz, st.hist, c)) {
        goto done;
    }
    (void)lolz_enc_parser_init(&m, cfg->parser_mode, cfg->parser_paths,
                               cfg->parser_oh, cfg->parser_os,
                               cfg->parser_long_skip,
                               cfg->parser_short_lens);
    if (!lolz_enc_msnap_init(&msnap, &m, c)) {
        goto done;
    }
    hdr_model = (uint16_t *)malloc((size_t)LOLZ_ENC_HDR_MODEL_WORDS *
                                   sizeof(uint16_t));
    if (hdr_model == NULL) {
        lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        goto done;
    }
    lolz_enc_hdr_model_init(hdr_model);
    lolz_enc_hdr_state_init(&hs, hdr_model);

    for (off = 0u; off < (uint64_t)len; off += block_target) {
        uint64_t remain = (uint64_t)len - off;
        uint64_t blen = (remain < block_target) ? remain : block_target;
        uint64_t pos = 0u;
        enc_buf rec;
        buf_init(&rec);
        while (pos < blen) {
            uint64_t left = blen - pos;
            uint32_t clen = (uint32_t)((left < (uint64_t)cfg->chunk_max) ?
                                           left : (uint64_t)cfg->chunk_max);
            size_t abs_off = (size_t)(off + pos);
            uint64_t c_end = off + pos + (uint64_t)clen;
            const lolz_enc_ldmf_span *cspans = NULL;
            size_t cnspans = 0u;
            int raw_allowed;
            int raw_used = 0;

            if (ldmf_on) {
                if (chunk_idx >= plan.nchunks) {
                    buf_free(&rec);
                    lolz_fail(c, LOLY_ERR_INTERNAL,
                              "ldmf chunk layout mismatch");
                    goto done;
                }
                if (plan.chunk_off[chunk_idx + 1u] >
                    plan.chunk_off[chunk_idx]) {
                    cspans = &plan.spans[plan.chunk_off[chunk_idx]];
                    cnspans = plan.chunk_off[chunk_idx + 1u] -
                              plan.chunk_off[chunk_idx];
                }
            }
            raw_allowed = cfg->raw_fallback && (cnspans == 0u) &&
                          (!ldmf_on ||
                           enc_ldmf_raw_safe(&plan, c_end, saved_upto,
                                             st.dict_bytes));
            m.chunk_start = abs_off;
            m.chunk_end = abs_off + (size_t)clen;
            if (!encode_one_chunk(&rec, &st, &m, &snap, &msnap, &chunk_ev,
                                  &hdr_ev, &hs, input + abs_off, clen, cfg,
                                  cspans, cnspans, raw_allowed, &raw_used,
                                  rs, c)) {
                buf_free(&rec);
                goto done;
            }
            if (!raw_used && c_end > saved_upto) {
                saved_upto = c_end;
            }
            chunk_idx++;
            pos += (uint64_t)clen;
        }
        if (rec.failed) {
            buf_free(&rec);
            fail_buf(c, &rec, "record allocation failed");
            goto done;
        }
        if (rec.len > max_record) {
            max_record = rec.len;
        }
        if (rec.len > 0xFFFFFFFFu) {
            buf_free(&rec);
            lolz_fail(c, LOLY_ERR_INTERNAL, "record too large");
            goto done;
        }
        if (!buf_append_u32(&all, (uint32_t)rec.len) ||
            !buf_append(&all, rec.p, rec.len)) {
            buf_free(&rec);
            fail_buf(c, &all, "record allocation failed");
            goto done;
        }
        buf_free(&rec);
        blocks_done++;
        if (!lolz_progress(c, LOLY_STAGE_ENCODE)) {
            goto done;
        }
    }

    /* Explicit end-of-block marker chunk header: type 0x3f, A=0. */
    lolz_enc_hdr_chunk(&hdr_ev, &hs, 0x3Fu, 0u, 0u, 0u);
    if (!flush_hstream(&hdr_ev, &H, &Hlen, c)) {
        goto done;
    }
    if (ldmf_on && chunk_idx != plan.nchunks) {
        lolz_fail(c, LOLY_ERR_INTERNAL, "ldmf chunk layout mismatch");
        goto done;
    }
    {
        uint64_t a16 = (max_record > 0u) ?
                           ((max_record + 0xFFFFu) / 0x10000u) : 0u;
        if (a16 > 0xFFFFu) {
            lolz_fail(c, LOLY_ERR_FILE, "record too large for stream");
            goto done;
        }
        build_settings_header(hdr9, cfg, 0);
        put_le16(a16buf, (uint32_t)a16);
        put_le32(vbuf, (uint32_t)Hlen);
    }
    if (!lolz_progress(c, LOLY_STAGE_OUTPUT)) {
        goto done;
    }
    if (!lolz_out_bytes(c, hdr9, 9u)) {
        goto done;
    }
    if (ldmf_on) {
        if (!emit_u32_bytes(c, (uint32_t)blob_len) ||
            !lolz_out_bytes(c, blob, blob_len)) {
            goto done;
        }
    }
    if (!lolz_out_bytes(c, a16buf, 2u) ||
        !lolz_out_bytes(c, vbuf, 4u) ||
        !lolz_out_bytes(c, H, Hlen) ||
        !lolz_out_bytes(c, all.p, all.len) ||
        !emit_u32_bytes(c, 0u)) {
        goto done;
    }
    ok = 1;
    *blocks_out = blocks_done;

done:
    free(blob);
    free(chunk_starts);
    free(chunk_ends);
    lolz_enc_ldmf_plan_free(&plan);
    free(H);
    free(hdr_model);
    buf_free(&all);
    lolz_enc_evvec_free(&chunk_ev);
    lolz_enc_evvec_free(&hdr_ev);
    lolz_enc_msnap_free(&msnap);
    lolz_enc_matcher_free(&m);
    lolz_enc_snap_free(&snap);
    lolz_enc_state_free(&st);
    if (!ok && !c->failed) {
        lolz_fail(c, LOLY_ERR_INTERNAL, "encode failed");
    }
    return ok;
}

/* ------------------------------------------------------------------------- */
/* mtt1: independent blocks, each with its own state, header and H stream    */
/* ------------------------------------------------------------------------- */

typedef struct mtt1_block {
    uint8_t *H;
    size_t Hlen;
    uint8_t *rec;
    size_t reclen;
} mtt1_block;

static int encode_mtt1(const uint8_t *input, size_t len,
                       const lolz_enc_cfg *cfg, lolz_ctx *c,
                       uint64_t *blocks_out, enc_run_stats *rs)
{
    uint64_t block_target = ((uint64_t)cfg->blockbyte + 1u) * ENC_TWO_MIB;
    uint64_t off;
    uint64_t blocks_done = 0u;
    uint64_t block_cap = 0u;
    mtt1_block *blocks = NULL;
    size_t max_record = 0u;
    uint8_t hdr9[9];
    uint8_t a16buf[2];
    uint8_t vbuf[4];
    uint8_t lbuf[4];
    uint16_t *hdr_model = NULL;
    lolz_enc_evvec hdr_ev;
    lolz_enc_evvec chunk_ev;
    lolz_enc_snap snap;
    int ok = 0;
    uint64_t bi;

    lolz_enc_evvec_init(&hdr_ev);
    lolz_enc_evvec_init(&chunk_ev);
    memset(&snap, 0, sizeof(snap));

    if (!lolz_progress(c, LOLY_STAGE_HEADER)) {
        goto done;
    }
    if (!lolz_enc_snap_init(&snap, c)) {
        goto done;
    }
    hdr_model = (uint16_t *)malloc((size_t)LOLZ_ENC_HDR_MODEL_WORDS *
                                   sizeof(uint16_t));
    if (hdr_model == NULL) {
        lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        goto done;
    }

    for (off = 0u; off < (uint64_t)len; off += block_target) {
        uint64_t remain = (uint64_t)len - off;
        size_t blen = (size_t)((remain < block_target) ? remain : block_target);
        const uint8_t *bdata = input + (size_t)off;
        lolz_enc_state st;
        lolz_enc_matcher m;
        lolz_enc_msnap msnap;
        lolz_enc_hdr_state hs;
        enc_buf rec;
        uint8_t *H = NULL;
        size_t Hlen = 0u;
        size_t pos = 0u;
        int chunk_ok = 1;

        memset(&st, 0, sizeof(st));
        memset(&m, 0, sizeof(m));
        memset(&msnap, 0, sizeof(msnap));
        buf_init(&rec);
        lolz_enc_evvec_reset(&hdr_ev);
        lolz_enc_hdr_model_init(hdr_model);
        lolz_enc_hdr_state_init(&hs, hdr_model);

        if (!lolz_enc_state_init(&st, cfg->cm, cfg->dict_field, cfg->gm,
                             cfg->dmX, cfg->dmY, c)) {
            buf_free(&rec);
            goto done;
        }
        if (!lolz_enc_matcher_init(&m, bdata, blen, st.dict_bytes,
                                   cfg->max_chain, cfg->no_lz, st.hist, c)) {
            lolz_enc_state_free(&st);
            buf_free(&rec);
            goto done;
        }
        (void)lolz_enc_parser_init(&m, cfg->parser_mode, cfg->parser_paths,
                                   cfg->parser_oh, cfg->parser_os,
                                   cfg->parser_long_skip,
                                   cfg->parser_short_lens);
        if (!lolz_enc_msnap_init(&msnap, &m, c)) {
            lolz_enc_matcher_free(&m);
            lolz_enc_state_free(&st);
            buf_free(&rec);
            goto done;
        }
        while (pos < blen) {
            size_t left = blen - pos;
            uint32_t clen = (uint32_t)((left < (size_t)cfg->chunk_max) ?
                                           left :
                                           (size_t)cfg->chunk_max);
            int raw_used = 0;
            m.chunk_start = pos;
            m.chunk_end = pos + (size_t)clen;
            if (!encode_one_chunk(&rec, &st, &m, &snap, &msnap, &chunk_ev,
                                  &hdr_ev, &hs, bdata + pos, clen, cfg,
                                  NULL, 0u, cfg->raw_fallback, &raw_used,
                                  rs, c)) {
                chunk_ok = 0;
                break;
            }
            pos += (size_t)clen;
        }
        if (!chunk_ok) {
            lolz_enc_msnap_free(&msnap);
            lolz_enc_matcher_free(&m);
            lolz_enc_state_free(&st);
            buf_free(&rec);
            goto done;
        }
        lolz_enc_hdr_chunk(&hdr_ev, &hs, 0x3Fu, 0u, 0u, 0u);
        if (!flush_hstream(&hdr_ev, &H, &Hlen, c)) {
            lolz_enc_msnap_free(&msnap);
            lolz_enc_matcher_free(&m);
            lolz_enc_state_free(&st);
            buf_free(&rec);
            goto done;
        }
        lolz_enc_msnap_free(&msnap);
        lolz_enc_matcher_free(&m);
        lolz_enc_state_free(&st);
        if (rec.failed) {
            free(H);
            fail_buf(c, &rec, "record allocation failed");
            buf_free(&rec);
            goto done;
        }
        if (blocks_done == block_cap) {
            uint64_t ncap = (block_cap == 0u) ? 16u : block_cap * 2u;
            mtt1_block *nb = (mtt1_block *)realloc(
                blocks, (size_t)ncap * sizeof(mtt1_block));
            if (nb == NULL) {
                free(H);
                buf_free(&rec);
                lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
                goto done;
            }
            blocks = nb;
            block_cap = ncap;
        }
        blocks[blocks_done].H = H;
        blocks[blocks_done].Hlen = Hlen;
        blocks[blocks_done].rec = rec.p;
        blocks[blocks_done].reclen = rec.len;
        rec.p = NULL;
        rec.len = 0u;
        rec.cap = 0u;
        blocks_done++;
        if (blocks[blocks_done - 1u].reclen > max_record) {
            max_record = blocks[blocks_done - 1u].reclen;
        }
        if (blocks[blocks_done - 1u].reclen > 0xFFFFFFFFu) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "record too large");
            goto done;
        }
        if (!lolz_progress(c, LOLY_STAGE_ENCODE)) {
            goto done;
        }
    }

    {
        uint64_t a16 = (max_record > 0u) ?
                           ((max_record + 0xFFFFu) / 0x10000u) : 0u;
        if (a16 > 0xFFFFu) {
            lolz_fail(c, LOLY_ERR_FILE, "record too large for stream");
            goto done;
        }
        build_settings_header(hdr9, cfg, 1);
        put_le16(a16buf, (uint32_t)a16);
    }
    if (!lolz_progress(c, LOLY_STAGE_OUTPUT)) {
        goto done;
    }
    if (!lolz_out_bytes(c, hdr9, 9u) ||
        !lolz_out_bytes(c, a16buf, 2u)) {
        goto done;
    }
    for (bi = 0u; bi < blocks_done; bi++) {
        if (blocks[bi].Hlen > 0xFFFFFFFFu ||
            blocks[bi].reclen > 0xFFFFFFFFu) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "block too large");
            goto done;
        }
        put_le32(vbuf, (uint32_t)blocks[bi].Hlen);
        put_le32(lbuf, (uint32_t)blocks[bi].reclen);
        if (!lolz_out_bytes(c, vbuf, 4u) ||
            !lolz_out_bytes(c, blocks[bi].H, blocks[bi].Hlen) ||
            !lolz_out_bytes(c, lbuf, 4u) ||
            !lolz_out_bytes(c, blocks[bi].rec, blocks[bi].reclen)) {
            goto done;
        }
    }
    if (!emit_u32_bytes(c, 0u)) {
        goto done;
    }
    ok = 1;
    *blocks_out = blocks_done;

done:
    if (blocks != NULL) {
        for (bi = 0u; bi < blocks_done; bi++) {
            free(blocks[bi].H);
            free(blocks[bi].rec);
        }
        free(blocks);
    }
    free(hdr_model);
    lolz_enc_evvec_free(&hdr_ev);
    lolz_enc_evvec_free(&chunk_ev);
    lolz_enc_snap_free(&snap);
    if (!ok && !c->failed) {
        lolz_fail(c, LOLY_ERR_INTERNAL, "encode failed");
    }
    return ok;
}

static int encode_core(const uint8_t *input, size_t len,
                       const lolz_enc_cfg *cfg, lolz_ctx *c,
                       uint64_t *blocks_out, enc_run_stats *rs)
{
    if (cfg->lmode == 1) {
        return encode_mtt1(input, len, cfg, c, blocks_out, rs);
    }
    return encode_mtt0(input, len, cfg, c, blocks_out, rs);
}

static loly_status_t capture_write(void *user_data, const loly_u8 *data,
                                   size_t len)
{
    enc_buf *b = (enc_buf *)user_data;
    if (!buf_append(b, data, len)) {
        return LOLY_ERR_INTERNAL;
    }
    return LOLY_OK;
}

static int capture_run(const uint8_t *input, size_t len,
                       const lolz_enc_cfg *cfg, lolz_ctx *c,
                       enc_buf *out, uint64_t *blocks_out,
                       enc_run_stats *rs)
{
    lolz_ctx tc;
    int ok;

    buf_init(out);
    lolz_err_init(&tc);
    tc.in = c->in;
    tc.in_len = c->in_len;
    lolz_out_init(&tc, capture_write, out, 0, 0u, c->progress,
                  c->progress_user);
    ok = encode_core(input, len, cfg, &tc, blocks_out, rs);
    if (ok) {
        ok = lolz_out_flush(&tc);
    }
    if (!ok) {
        if (tc.failed) {
            lolz_fail(c, tc.status, "%s", tc.err);
        } else if (out->failed) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        } else {
            lolz_fail(c, LOLY_ERR_INTERNAL, "encode failed");
        }
        buf_free(out);
        return 0;
    }
    return 1;
}

int lolz_enc_stream_encode(const uint8_t *input, size_t len,
                           const lolz_enc_cfg *cfg, lolz_ctx *c,
                           uint64_t *blocks_out)
{
    *blocks_out = 0u;
    if (cfg->parser_mode != LOLZ_ENC_PARSER_AUTO) {
        enc_run_stats rs;
        rs.chunks = 0u;
        rs.raw_chunks = 0u;
        return encode_core(input, len, cfg, c, blocks_out, &rs);
    }
    {
        lolz_enc_cfg cg = *cfg;
        lolz_enc_cfg co = *cfg;
        enc_buf out_g;
        enc_buf out_o;
        enc_run_stats rs_g;
        enc_run_stats rs_o;
        uint64_t blocks_g = 0u;
        uint64_t blocks_o = 0u;
        const enc_buf *win;
        uint64_t win_blocks;

        cg.parser_mode = LOLZ_ENC_PARSER_GREEDY;
        co.parser_mode = LOLZ_ENC_PARSER_OPTIMAL;
        rs_g.chunks = 0u;
        rs_g.raw_chunks = 0u;
        rs_o.chunks = 0u;
        rs_o.raw_chunks = 0u;
        if (!capture_run(input, len, &cg, c, &out_g, &blocks_g, &rs_g)) {
            return 0;
        }
        if (len == 0u ||
            (rs_g.chunks > 0u && rs_g.raw_chunks == rs_g.chunks)) {
            /* Greedy already fell back to raw for every chunk: skip the
             * expensive optimal parse (identical-or-worse guard). */
            if (!lolz_progress(c, LOLY_STAGE_OUTPUT) ||
                !lolz_out_bytes(c, out_g.p, out_g.len)) {
                buf_free(&out_g);
                return 0;
            }
            *blocks_out = blocks_g;
            buf_free(&out_g);
            return 1;
        }
        if (!capture_run(input, len, &co, c, &out_o, &blocks_o, &rs_o)) {
            buf_free(&out_g);
            return 0;
        }
        if (out_o.len <= out_g.len) {
            win = &out_o;
            win_blocks = blocks_o;
        } else {
            win = &out_g;
            win_blocks = blocks_g;
        }
        if (!lolz_progress(c, LOLY_STAGE_OUTPUT) ||
            !lolz_out_bytes(c, win->p, win->len)) {
            buf_free(&out_g);
            buf_free(&out_o);
            return 0;
        }
        *blocks_out = win_blocks;
        buf_free(&out_g);
        buf_free(&out_o);
        return 1;
    }
}
