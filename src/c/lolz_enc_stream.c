#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif
/* lolz_enc_stream.c -- lolz v22c4b stream assembly: settings, framing,
 * blocks/chunks, raw fallback and chunk-header H stream. */
#include "lolz_enc_stream.h"
#include "lolz_enc_lz.h"
#include "lolz_enc_ldmf.h"
#include "lolz_enc_out.h"
#include "lolz_enc_parser.h"
#include "lolz_enc_rans.h"
#include "lolz_port.h"

#include <stdlib.h>
#include <string.h>

#define ENC_TWO_MIB ((uint64_t)2u * 1024u * 1024u)
/* Smallest input share of one stream or worker when the count is automatic. */
#define ENC_AUTO_STREAM_MIN ((uint64_t)8u << 20)
#define ENC_MAX_STREAMS LOLZ_ENC_MAX_STREAMS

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
 * only for mtt0 streams with cfg->ldmf on).  mt_count is the stream/thread
 * count stored in bits 20..23 of w1 as mt-1 (1..16). */
static void build_settings_header(uint8_t hdr9[9], const lolz_enc_cfg *cfg,
                                  int mtt, int mt_count)
{
    uint32_t mt_nib = (mt_count > 1) ? ((uint32_t)(mt_count - 1) & 0xFu) : 0u;
    uint32_t w0 = (((uint32_t)cfg->bm) & 0xFu) |
                  ((((uint32_t)cfg->bc) & 0xFu) << 4) |
                  ((((uint32_t)cfg->bll) & 0xFu) << 8) |
                  ((((uint32_t)cfg->blr) & 0xFu) << 12) |
                  ((((uint32_t)cfg->blo) & 0xFu) << 16) |
                  (2u << 20) |
                  ((((uint32_t)cfg->dmY) & 7u) << 23) |
                  ((((uint32_t)cfg->dmX) & 7u) << 26) | (1u << 29) |
                  (((uint32_t)(cfg->cm ? 1 : 0)) << 30) |
                  (((uint32_t)(mtt ? 1 : 0)) << 31);
    uint32_t w1 = 0x1Fu | ((cfg->dict_field & 0x7Fu) << 13) |
                  (mt_nib << 20) | ((cfg->blockbyte & 0xFFu) << 24);
    uint32_t ldmf_bit = (!mtt && cfg->ldmf) ? 1u : 0u;

    if (cfg->rolz_rd >= 0) { /* rt=1; rd sizes the rolz history */
        w1 = (w1 & ~0xFFu) | ((uint32_t)cfg->rolz_rd & 0xFFu) | (1u << 11);
    }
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

/* ------------------------------------------------------------------------- */
/* Full candidate list for screened chunks                                   */
/* ------------------------------------------------------------------------- */

#define ENC_MAX_CANDS 20
#define ENC_SCREEN_SAMPLE 4096u
/* Segmented encode: chunk size, fully tried chunk types, raw model. */
#define ENC_SCREEN_CHUNK 32768u
#define ENC_SCREEN_KEEP 3
/* Whole chunks with more candidates than that: sample size and how many
 * (type 0 included) get a full trial. */
#define ENC_WHOLE_SAMPLE 32768u
#define ENC_WHOLE_KEEP 2
#define ENC_SCREEN_GM 4
#define ENC_STRIDE_MAX 2048u

/* Approximate order-0 cost (1/16 bit per byte) of s[i] - s[i - lag]; lag 0
 * measures the bytes themselves. */
static uint32_t enc_residual_cost(const uint8_t *s, uint32_t n, uint32_t lag)
{
    uint32_t hist[256];
    uint32_t i;
    uint32_t cnt;
    uint64_t sum = 0u;
    if (n <= lag) {
        return 0xFFFFFFFFu;
    }
    memset(hist, 0, sizeof(hist));
    for (i = lag; i < n; i++) {
        uint8_t v = (uint8_t)(s[i] - (lag != 0u ? s[i - lag] : 0u));
        hist[v]++;
    }
    cnt = n - lag;
    for (i = 0u; i < 256u; i++) {
        if (hist[i] != 0u) {
            /* log2(cnt / hist[i]) in 1/16 units, linear between powers */
            uint32_t q = (uint32_t)(((uint64_t)cnt << 8) / hist[i]);
            uint32_t e = 0u;
            uint32_t t = q;
            while (t > 1u) {
                t >>= 1;
                e++;
            }
            sum += (uint64_t)hist[i] *
                   (16u * (e - 8u) + (((q << 4) >> e) - 16u));
        }
    }
    return (uint32_t)(sum / cnt);
}

/* Row width (in units of `unit` bytes) with the smallest vertical delta, or
 * 0 when no row distance is clearly better than the previous sample. */
static uint32_t enc_find_stride(const uint8_t *s, uint32_t n, uint32_t unit)
{
    uint32_t probe = (n < 8192u) ? n : 8192u;
    uint32_t max_w = probe / (2u * unit);
    uint32_t best_w = 0u;
    uint64_t best = ~(uint64_t)0;
    uint64_t left = 0u;
    uint32_t w;
    uint32_t i;
    if (max_w > ENC_STRIDE_MAX) {
        max_w = ENC_STRIDE_MAX;
    }
    for (w = 2u; w <= max_w; w++) {
        uint32_t lag = w * unit;
        uint32_t cnt = 0u;
        uint64_t sum = 0u;
        for (i = lag; i < probe; i += 7u) {
            int d = (int)s[i] - (int)s[i - lag];
            sum += (uint64_t)(d < 0 ? -d : d);
            cnt++;
        }
        if (cnt < 32u) {
            break;
        }
        sum = (sum * 256u) / cnt;
        if (sum < best) {
            best = sum;
            best_w = w;
        }
    }
    {
        uint32_t cnt = 0u;
        for (i = unit; i < probe; i += 7u) {
            int d = (int)s[i] - (int)s[i - unit];
            left += (uint64_t)(d < 0 ? -d : d);
            cnt++;
        }
        if (cnt == 0u) {
            return 0u;
        }
        left = (left * 256u) / cnt;
    }
    return (best_w != 0u && best * 4u < left * 3u) ? best_w : 0u;
}

static void enc_add_cand(enc_cand out[], int *cnt, int type, uint32_t aux)
{
    int i;
    for (i = 0; i < *cnt; i++) {
        if (out[i].type == type && out[i].aux == aux) {
            return;
        }
    }
    if (*cnt < ENC_MAX_CANDS) {
        out[*cnt].type = type;
        out[*cnt].aux = aux;
        (*cnt)++;
    }
}

/* Row length in bytes of picture-like data: a lag of 8..32768 bytes whose
 * mean absolute difference stands clearly below the average over all lags,
 * or 0.  The smallest near-best lag is taken, so that a multiple of the row
 * does not win.  Sampled: 512 bytes per lag. */
#define ENC_ROW_LAG_MAX 32768u
static uint32_t enc_find_row_bytes(const uint8_t *s, uint32_t n)
{
    uint32_t max_lag = n / 4u;
    uint32_t pos[8];
    uint32_t *score;
    uint32_t lag;
    uint32_t w;
    uint32_t i;
    uint64_t total = 0u;
    uint32_t best = 0xFFFFFFFFu;
    uint32_t mean;
    uint32_t found = 0u;
    if (max_lag > ENC_ROW_LAG_MAX) {
        max_lag = ENC_ROW_LAG_MAX;
    }
    if (max_lag < 64u || n - max_lag < 64u * 8u) {
        return 0u;
    }
    score = (uint32_t *)malloc((size_t)(max_lag + 1u) * sizeof(*score));
    if (score == NULL) {
        return 0u; /* only the ratio suffers */
    }
    for (w = 0u; w < 8u; w++) {
        pos[w] = max_lag +
                 (uint32_t)(((uint64_t)(n - max_lag - 64u) * w) / 7u);
    }
    for (lag = 8u; lag <= max_lag; lag++) {
        uint32_t sum = 0u;
        for (w = 0u; w < 8u; w++) {
            const uint8_t *a = s + pos[w];
            const uint8_t *b = a - lag;
            for (i = 0u; i < 64u; i++) {
                int d = (int)a[i] - (int)b[i];
                sum += (uint32_t)(d < 0 ? -d : d);
            }
        }
        score[lag] = sum;
        total += sum;
        if (sum < best) {
            best = sum;
        }
    }
    mean = (uint32_t)(total / (max_lag - 7u));
    if ((uint64_t)best * 4u < (uint64_t)mean * 3u) {
        uint32_t limit = best + best / 8u;
        for (lag = 8u; lag <= max_lag; lag++) {
            if (score[lag] <= limit) {
                /* the bottom of this dip */
                while (lag < max_lag && score[lag + 1u] < score[lag]) {
                    lag++;
                }
                found = lag;
                break;
            }
        }
    }
    free(score);
    return found;
}

/* Raw picture and sample candidates: the most promising element size without
 * a row width, and the most promising one that divides the detected row. */
static void enc_add_raw_cands(const uint8_t *s, uint32_t n, enc_cand out[],
                              int *cnt)
{
    uint32_t plain;
    uint32_t cost[5];
    uint32_t row;
    uint32_t u;
    uint32_t flat = 0u;
    uint32_t wide = 0u;
    if (n < 4096u || enc_sample_all_same(s, n)) {
        return;
    }
    plain = enc_residual_cost(s, n, 0u);
    row = enc_find_row_bytes(s, n);
    if (row != 0u && enc_residual_cost(s, n, row) > plain - plain / 4u) {
        row = 0u; /* a period, but rows predict too little to matter */
    }
    for (u = 1u; u <= 4u; u++) {
        cost[u] = enc_residual_cost(s, n, u);
        if (cost[u] < plain - plain / 16u &&
            (flat == 0u || cost[u] < cost[flat])) {
            flat = u;
        }
        if (row != 0u && row % u == 0u && cost[u] < plain + plain / 4u &&
            (wide == 0u || cost[u] < cost[wide])) {
            wide = u;
        }
    }
    if (flat != 0u) {
        enc_add_cand(out, cnt, (int)flat, 0u);
    }
    if (wide != 0u) {
        enc_add_cand(out, cnt, (int)wide, row / wide);
    }
}

static int enc_build_screen_candidates(const uint8_t *s, uint32_t n,
                                       const lolz_enc_cfg *cfg,
                                       enc_cand out[])
{
    int cnt = enc_build_candidates(s, n, cfg, out, ENC_MAX_CANDS);
    uint32_t plain;
    uint32_t unit;
    int t;
    if (n < 64u || enc_sample_all_same(s, n)) {
        return cnt;
    }
    plain = enc_residual_cost(s, n, 0u);
    for (unit = 1u; unit <= 4u; unit++) {
        uint32_t w;
        /* keep a raw model if horizontal deltas are not much worse than the
           bytes themselves, or if rows line up at some width */
        if (enc_residual_cost(s, n, unit) <= plain + plain / 16u) {
            enc_add_cand(out, &cnt, (int)unit, 0u);
        }
        w = enc_find_stride(s, n, unit);
        if (w != 0u) {
            enc_add_cand(out, &cnt, (int)unit, w);
        }
    }
    enc_add_raw_cands(s, n, out, &cnt);
    for (t = 12; t <= 15; t++) {
        enc_add_cand(out, &cnt, t, 0u);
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
/* The chunk's ring positions before any trial encode.  Trials write the
 * chunk into the ring, but the decoder still has the previous dictionary
 * cycle there until the real encode reaches each position. */
static uint8_t *enc_ring_save(lolz_enc_state *st, size_t n)
{
    uint8_t *save = (uint8_t *)malloc(n);
    size_t i;
    if (save != NULL) {
        for (i = 0u; i < n; i++) {
            save[i] = lolz_ring_read_u(&st->ring,
                                       (st->ppos + i) % st->dict_bytes);
        }
    }
    return save;
}

static void enc_ring_restore(lolz_enc_state *st, const uint8_t *save,
                             size_t n)
{
    size_t i;
    for (i = 0u; i < n; i++) {
        lolz_ring_write_u(&st->ring, (st->ppos + i) % st->dict_bytes,
                          save[i]);
    }
}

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
    enc_cand cands[ENC_MAX_CANDS];
    int ncand;
    int best_type = 0;
    uint32_t best_aux = 0u;
    uint64_t best_cost = 0u;
    int i;
    uint8_t *ring_save = NULL;
    size_t ring_n = 0u;
    uint8_t *win = NULL;
    size_t win_len = 0u;
    lolz_enc_snap wsnap;
    lolz_enc_msnap wmsnap;
    int win_i = -1;
    uint32_t sample;
    memset(&wsnap, 0, sizeof(wsnap));
    memset(&wmsnap, 0, sizeof(wmsnap));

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
    } else if (cfg->screen) {
        ncand = enc_build_screen_candidates(sdata, clen, cfg, cands);
    } else {
        ncand = enc_build_candidates(sdata, clen, cfg, cands,
                                     ENC_MAX_CANDS);
        if (cfg->raw_detect) {
            enc_add_raw_cands(sdata, clen, cands, &ncand);
        }
    }
    lolz_enc_state_snapshot(st, snap);
    lolz_enc_msnap_take_rolz(m, msnap);
    if (ncand > 1) {
        lolz_enc_msnap_take(m, msnap);
        ring_n = ((uint64_t)clen < st->dict_bytes) ? (size_t)clen
                                                  : (size_t)st->dict_bytes;
        ring_save = enc_ring_save(st, ring_n);
        if (ring_save == NULL) {
            return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        }
    }
    /* Rank many candidates on the head of the chunk, keep the generic model
       plus the best ones for the full trial. */
    /* A sample for ranking whole chunks must hold several rows. */
    sample = ENC_SCREEN_SAMPLE;
    if (!cfg->screen) {
        sample = ENC_WHOLE_SAMPLE;
        for (i = 1; i < ncand; i++) {
            if (cands[i].type >= 1 && cands[i].type <= 4 &&
                cands[i].aux * (uint32_t)cands[i].type * 6u > sample) {
                sample = cands[i].aux * (uint32_t)cands[i].type * 6u;
            }
        }
    }
    if (ncand > ENC_SCREEN_KEEP && clen > sample) {
        size_t score[ENC_MAX_CANDS];
        int keep = cfg->screen ? ENC_SCREEN_KEEP : ENC_WHOLE_KEEP;
        int saved_mode = m->parser_mode;
        /* ranking only needs relative sizes: the fast parser is enough */
        m->parser_mode = LOLZ_ENC_PARSER_GREEDY;
        for (i = 1; i < ncand; i++) { /* 0 is always kept */
            uint8_t *payload = NULL;
            lolz_enc_state_restore(st, snap);
            enc_ring_restore(st, ring_save, ring_n);
            lolz_enc_msnap_restore(m, msnap);
            lolz_enc_parser_reset(m);
            lolz_enc_evvec_reset(chunk_ev);
            if (!lolz_enc_state_encode_chunk_ldmf(
                    st, m, chunk_ev, sdata, (size_t)sample, cands[i].type,
                    cands[i].aux, cfg->match_min, spans, nspans, c) ||
                chunk_ev->failed) {
                if (!c->failed) {
                    free(ring_save);
                    return lolz_fail(c, LOLY_ERR_INTERNAL,
                                     "token encoding failed");
                }
                free(ring_save);
                return 0;
            }
            score[i] = lolz_enc_rans_flush(chunk_ev, &payload);
            free(payload);
        }
        m->parser_mode = saved_mode;
        if (keep > ncand) {
            keep = ncand;
        }
        for (i = 1; i < keep; i++) {
            int j;
            int best = i;
            enc_cand tc;
            size_t ts;
            for (j = i + 1; j < ncand; j++) {
                if (score[j] < score[best]) {
                    best = j;
                }
            }
            tc = cands[i];
            cands[i] = cands[best];
            cands[best] = tc;
            ts = score[i];
            score[i] = score[best];
            score[best] = ts;
        }
        ncand = keep;
        lolz_enc_state_restore(st, snap);
        enc_ring_restore(st, ring_save, ring_n);
        lolz_enc_msnap_restore(m, msnap);
        lolz_enc_parser_reset(m);
    }
    best_type = cands[0].type;
    best_aux = cands[0].aux;
    if (ncand > 1) {
        for (i = 0; i < ncand; i++) {
            uint8_t *payload = NULL;
            size_t plen;
            uint64_t cost;
            lolz_enc_state_restore(st, snap);
            enc_ring_restore(st, ring_save, ring_n);
            lolz_enc_msnap_restore(m, msnap);
            lolz_enc_evvec_reset(chunk_ev);
            if (!lolz_enc_state_encode_chunk_ldmf(st, m, chunk_ev, sdata,
                                                  (size_t)clen,
                                                  cands[i].type,
                                                  cands[i].aux,
                                                  cfg->match_min, spans,
                                                  nspans, c)) {
                if (!c->failed) {
                    lolz_enc_snap_free(&wsnap);
                    lolz_enc_msnap_free(&wmsnap);
                    free(win);
                    free(ring_save);
                    return lolz_fail(c, LOLY_ERR_INTERNAL,
                                     "token encoding failed");
                }
                lolz_enc_snap_free(&wsnap);
                lolz_enc_msnap_free(&wmsnap);
                free(win);
                free(ring_save);
                return 0;
            }
            if (chunk_ev->failed) {
                lolz_enc_snap_free(&wsnap);
                lolz_enc_msnap_free(&wmsnap);
                free(win);
                free(ring_save);
                return lolz_fail(c, LOLY_ERR_INTERNAL, "token event failed");
            }
            plen = lolz_enc_rans_flush(chunk_ev, &payload);
            if (payload == NULL || plen == 0u || plen > 0xFFFFFFFFu) {
                free(payload);
                lolz_enc_snap_free(&wsnap);
                lolz_enc_msnap_free(&wmsnap);
                free(win);
                free(ring_save);
                return lolz_fail(c, LOLY_ERR_INTERNAL,
                                 "payload rANS flush failed");
            }
            cost = (raw_allowed && plen >= (size_t)clen) ?
                       (uint64_t)clen : (uint64_t)plen;
            if (i == 0 || cost + 8u <= best_cost) {
                free(win);
                win = payload;
                win_len = plen;
                win_i = i;
                if (i + 1 < ncand) { /* a later trial will overwrite it */
                    if (wsnap.b50 == NULL &&
                        (!lolz_enc_snap_init(&wsnap, m->rolz != NULL, c) ||
                         !lolz_enc_msnap_init(&wmsnap, m, c))) {
                        lolz_enc_snap_free(&wsnap);
                        lolz_enc_msnap_free(&wmsnap);
                        free(win);
                        free(ring_save);
                        return 0;
                    }
                    lolz_enc_state_snapshot(st, &wsnap);
                    lolz_enc_msnap_take(m, &wmsnap);
                }
            } else {
                free(payload);
            }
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
        if (win_i != ncand - 1) {
            /* the ring holds the same chunk bytes after every trial */
            lolz_enc_state_restore(st, &wsnap);
            lolz_enc_msnap_restore(m, &wmsnap);
        }
    }
    lolz_enc_snap_free(&wsnap);
    lolz_enc_msnap_free(&wmsnap);
    free(ring_save);
    if (best_type == 0x3F && win != NULL) {
        /* raw, or re-encoded below as type 0: the kept trial is not used */
        free(win);
        win = NULL;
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
        if (st->ring.oom) {
            return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        }
        /* raw bytes are all recorded, whatever the trials skipped */
        lolz_enc_msnap_restore_rolz(m, msnap);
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
    if (win == NULL &&
        !lolz_enc_state_encode_chunk_ldmf(st, m, chunk_ev, sdata,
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
    /* With two or more candidates the winner was already encoded: keep that
     * payload and end state instead of encoding it a second time. */
    {
        uint8_t *payload = win;
        size_t plen = win_len;
        if (win == NULL) {
            plen = lolz_enc_rans_flush(chunk_ev, &payload);
        }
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
            lolz_enc_msnap_restore_rolz(m, msnap);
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

static int out_u32(lolz_enc_out *o, uint32_t v, lolz_ctx *c)
{
    uint8_t b[4];
    put_le32(b, v);
    return lolz_enc_out_copy(o, b, 4u, c);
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
/* Shared worker control (progress/cancel serialisation) and results         */
/* ------------------------------------------------------------------------- */

typedef struct enc_record {
    uint8_t *data;        /* NULL when spooled */
    uint64_t off;         /* in the temporary of the result */
    size_t len;
} enc_record;

typedef struct enc_thread_result {
    enc_record *recs;
    size_t nrecs;
    size_t rec_cap;
    uint8_t *H;
    size_t Hlen;
    uint8_t *blob;
    size_t blob_len;
    int ldmf_needed;
    uint64_t max_record;
    enc_run_stats rs;
    lolz_tmp *tmp;        /* not owned; records go there when set */
} enc_thread_result;

static void enc_thread_result_init(enc_thread_result *r)
{
    memset(r, 0, sizeof(*r));
}

static void enc_thread_result_free(enc_thread_result *r)
{
    size_t i;
    if (r == NULL) {
        return;
    }
    for (i = 0u; i < r->nrecs; i++) {
        free(r->recs[i].data);
    }
    free(r->recs);
    free(r->H);
    free(r->blob);
    memset(r, 0, sizeof(*r));
}

static int enc_thread_result_add_rec(enc_thread_result *r, uint8_t *data,
                                     size_t len, lolz_ctx *c)
{
    if (r->nrecs == r->rec_cap) {
        size_t ncap = (r->rec_cap == 0u) ? 8u : r->rec_cap * 2u;
        enc_record *nr;
        if (ncap < r->rec_cap ||
            ncap > ((~(size_t)0) / sizeof(enc_record))) {
            return lolz_fail(c, LOLY_ERR_INTERNAL, "record list overflow");
        }
        nr = (enc_record *)realloc(r->recs, ncap * sizeof(enc_record));
        if (nr == NULL) {
            return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        }
        r->recs = nr;
        r->rec_cap = ncap;
    }
    r->recs[r->nrecs].data = data;
    r->recs[r->nrecs].off = 0u;
    r->recs[r->nrecs].len = len;
    if (r->tmp != NULL) {
        if (!lolz_tmp_append(r->tmp, data, len, &r->recs[r->nrecs].off)) {
            return lolz_fail(c, LOLY_ERR_FILE,
                             "cannot write the encoder temporary (disk full?)");
        }
        free(data);
        r->recs[r->nrecs].data = NULL;
    }
    r->nrecs++;
    return 1;
}

typedef struct enc_shared_ctl {
    lolz_mutex lock;
    int cancel;
    loly_progress_fn user_cb;
    void *user_data;
    uint64_t total_input;
    uint64_t agg_processed;
    uint32_t pass;
    uint32_t pass_count;
} enc_shared_ctl;

typedef struct enc_worker_prog {
    enc_shared_ctl *ctl;
    uint64_t last_processed;
} enc_worker_prog;

static int enc_shared_ctl_init(enc_shared_ctl *ctl, const lolz_ctx *parent)
{
    ctl->cancel = 0;
    ctl->user_cb = parent->progress;
    ctl->user_data = parent->progress_user;
    ctl->total_input = parent->total_input != 0u ? parent->total_input
                                                 : parent->in_len;
    ctl->agg_processed = 0u;
    ctl->pass = parent->progress_pass == 0u ? 1u : parent->progress_pass;
    ctl->pass_count = parent->progress_pass_count == 0u
                          ? 1u : parent->progress_pass_count;
    if (!lolz_mutex_init(&ctl->lock)) {
        return 0;
    }
    return 1;
}

static void enc_shared_ctl_destroy(enc_shared_ctl *ctl)
{
    lolz_mutex_destroy(&ctl->lock);
}

static void enc_shared_cancel(enc_shared_ctl *ctl)
{
    lolz_mutex_lock(&ctl->lock);
    ctl->cancel = 1;
    lolz_mutex_unlock(&ctl->lock);
}

static int enc_worker_progress(void *user_data,
                               const loly_codec_progress_t *p)
{
    enc_worker_prog *wp = (enc_worker_prog *)user_data;
    enc_shared_ctl *ctl = wp->ctl;
    int rc = 0;
    lolz_mutex_lock(&ctl->lock);
    if (ctl->cancel) {
        rc = 1;
    } else {
        if (p->processed_input > wp->last_processed) {
            uint64_t delta = (uint64_t)p->processed_input -
                             wp->last_processed;
            wp->last_processed = (uint64_t)p->processed_input;
            if (ctl->total_input == 0u ||
                delta <= ctl->total_input - ctl->agg_processed) {
                ctl->agg_processed += delta;
            } else {
                ctl->agg_processed = ctl->total_input;
            }
        }
        if (ctl->user_cb != NULL) {
            loly_codec_progress_t q = *p;
            q.input_bytes = (loly_u64)ctl->total_input;
            q.total_input = (loly_u64)ctl->total_input;
            q.processed_input = (loly_u64)ctl->agg_processed;
            q.pass = (loly_u32)ctl->pass;
            q.pass_count = (loly_u32)ctl->pass_count;
            rc = ctl->user_cb(ctl->user_data, &q);
            if (rc != 0) {
                ctl->cancel = 1;
            }
        }
    }
    lolz_mutex_unlock(&ctl->lock);
    return rc;
}

static void enc_worker_ctx_init(lolz_ctx *wc, const lolz_ctx *parent,
                                enc_shared_ctl *ctl, enc_worker_prog *wp)
{
    memset(wc, 0, sizeof(*wc));
    lolz_err_init(wc);
    wc->in = parent->in;
    wc->in_len = parent->in_len;
    wp->ctl = ctl;
    wp->last_processed = 0u;
    lolz_out_init(wc, NULL, NULL, 1, 0u, enc_worker_progress, wp);
    wc->total_input = parent->total_input;
    wc->progress_pass = parent->progress_pass;
    wc->progress_pass_count = parent->progress_pass_count;
}

/* Effective thread/stream count: explicit 1..256 capped to 16 (the 4-bit
 * header field); auto 0 = min(online CPUs, 16, len/8MiB), at least 1: every
 * stream starts with empty models and history, so it needs enough input. */
static int enc_resolve_threads(int requested, size_t len)
{
    int eff;
    if (requested > 0) {
        eff = requested;
    } else {
        int n = lolz_num_cpus();
        uint64_t per;
        if (n < 1) {
            n = 1;
        }
        eff = (n > ENC_MAX_STREAMS) ? ENC_MAX_STREAMS : n;
        per = (uint64_t)len / ENC_AUTO_STREAM_MIN;
        if (per < 1u) {
            per = 1u;
        }
        if ((uint64_t)eff > per) {
            eff = (int)per;
        }
    }
    if (eff < 1) {
        eff = 1;
    }
    if (eff > ENC_MAX_STREAMS) {
        eff = ENC_MAX_STREAMS;
    }
    return eff;
}

/* ------------------------------------------------------------------------- */
/* mtt0: one logical stream/state per thread, round-major record layout      */
/* ------------------------------------------------------------------------- */

/*
 * The bytes of one stream as the match finder and the models see them: all of
 * them, or a window holding the dictionary and the current block.  data is
 * then where byte 0 would be; only [base, end) may be read through it.
 */
typedef struct enc_feed {
    const lolz_enc_view *view;
    const uint8_t *data;
    uint8_t *buf;         /* the window; NULL when all is in memory */
    size_t base;
    size_t end;
    size_t keep;          /* bytes kept before the current block */
} enc_feed;

/* Read past the block end by the match finder's hashes; rounded up. */
#define ENC_FEED_AHEAD 16u
/* More than the decoder's window reaches back, plus the byte before. */
#define ENC_FEED_BEHIND 64u

static int enc_feed_init(enc_feed *f, const lolz_enc_view *v,
                         uint64_t dict_bytes, uint64_t block_target,
                         lolz_ctx *c)
{
    uint64_t cap;
    memset(f, 0, sizeof(*f));
    f->view = v;
    f->data = v->mem;
    if (v->mem != NULL || v->len == 0u) {
        return 1;
    }
    f->keep = (size_t)dict_bytes + ENC_FEED_BEHIND;
    cap = (uint64_t)f->keep + block_target + ENC_FEED_AHEAD;
    if (cap > (uint64_t)v->len) {
        cap = (uint64_t)v->len;
    }
    f->buf = (uint8_t *)malloc((size_t)cap);
    if (f->buf == NULL) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    f->data = f->buf;
    return 1;
}

/* Make [off - keep, off + blen + ENC_FEED_AHEAD) readable; off and blen only
 * grow.  m, when given, reads through the window. */
static int enc_feed_block(enc_feed *f, uint64_t off, uint64_t blen,
                          lolz_enc_matcher *m, lolz_ctx *c)
{
    size_t len = f->view->len;
    size_t base;
    size_t want;
    if (f->buf == NULL) {
        return 1;
    }
    base = ((size_t)off > f->keep) ? (size_t)off - f->keep : 0u;
    want = (size_t)(off + blen);
    want = (len - want > ENC_FEED_AHEAD) ? want + ENC_FEED_AHEAD : len;
    if (base > f->base) {
        lolz_enc_matcher_advance(m, base);
        memmove(f->buf, f->buf + (base - f->base), f->end - base);
        f->base = base;
    }
    if (want > f->end) {
        if (!lolz_enc_view_read(f->view, (uint64_t)f->end,
                                f->buf + (f->end - f->base), want - f->end,
                                c)) {
            return 0;
        }
        f->end = want;
    }
    /* Through an integer: the result points before the buffer. */
    f->data = (const uint8_t *)((uintptr_t)f->buf - (uintptr_t)f->base);
    m->data = f->data;
    return 1;
}

static int encode_thread_stream(lolz_ctx *c, const lolz_enc_view *view,
                                const lolz_enc_cfg *cfg, int ldmf_on,
                                uint64_t block_target,
                                enc_thread_result *out)
{
    lolz_enc_state st;
    lolz_enc_snap snap;
    lolz_enc_msnap msnap;
    lolz_enc_evvec chunk_ev;
    lolz_enc_evvec hdr_ev;
    lolz_enc_matcher m;
    uint16_t *hdr_model = NULL;
    lolz_enc_hdr_state hs;
    size_t max_record = 0u;
    uint8_t *H = NULL;
    size_t Hlen = 0u;
    uint64_t off;
    int ok = 0;
    lolz_enc_ldmf_plan plan;
    uint8_t *blob = NULL;
    size_t blob_len = 0u;
    uint64_t *chunk_starts = NULL;
    uint64_t *chunk_ends = NULL;
    size_t nchunks = 0u;
    size_t chunk_idx = 0u;
    uint64_t saved_upto = 0u;
    enc_run_stats rs;
    enc_feed feed;
    size_t len = view->len;

    memset(&feed, 0, sizeof(feed));
    rs.chunks = 0u;
    rs.raw_chunks = 0u;
    lolz_enc_evvec_init(&chunk_ev);
    lolz_enc_evvec_init(&hdr_ev);
    memset(&m, 0, sizeof(m));
    memset(&st, 0, sizeof(st));
    memset(&snap, 0, sizeof(snap));
    memset(&msnap, 0, sizeof(msnap));
    lolz_enc_ldmf_plan_init(&plan);

    if (!lolz_enc_state_init(&st, cfg->cm, cfg->dict_field, cfg->gm,
                             cfg->dmX, cfg->dmY, cfg->bm, cfg->bc,
                             cfg->bll, cfg->blr, cfg->blo, c) ||
        (cfg->rolz_rd >= 0 &&
         !lolz_enc_state_enable_rolz(&st, cfg->rolz_rd, c))) {
        goto done;
    }
    if (ldmf_on) {
        if (!enc_build_chunk_arrays(len, block_target, cfg->chunk_max,
                                    &chunk_starts, &chunk_ends, &nchunks,
                                    c)) {
            goto done;
        }
        if (!lolz_enc_ldmf_plan_build(view, st.dict_bytes,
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
    if (!lolz_enc_snap_init(&snap, cfg->rolz_rd >= 0, c)) {
        goto done;
    }
    if (!enc_feed_init(&feed, view, st.dict_bytes, block_target, c)) {
        goto done;
    }
    if (!lolz_enc_matcher_init(&m, feed.data, len, st.dict_bytes,
                               cfg->chunk_max, cfg->max_chain, cfg->no_lz, st.hist, c) ||
        (cfg->rolz_rd >= 0 && !lolz_enc_matcher_enable_rolz(&m, c))) {
        goto done;
    }
    m.parser_short_rep = cfg->short_rep;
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
        if (!enc_feed_block(&feed, off, blen, &m, c)) {
            goto done;
        }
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
                                  &hdr_ev, &hs, feed.data + abs_off, clen, cfg,
                                  cspans, cnspans, raw_allowed, &raw_used,
                                  &rs, c)) {
                buf_free(&rec);
                goto done;
            }
            lolz_progress_advance(c, (uint64_t)clen);
            if (!lolz_progress(c, LOLY_STAGE_ENCODE)) {
                buf_free(&rec);
                goto done;
            }
            /* The decoder saves a source span at the first token that
             * starts at or after its end.  Only the chunk's first token is
             * known to start there, so count up to the chunk start. */
            if (!raw_used && (uint64_t)abs_off > saved_upto) {
                saved_upto = (uint64_t)abs_off;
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
        if (!enc_thread_result_add_rec(out, rec.p, rec.len, c)) {
            buf_free(&rec);
            goto done;
        }
        rec.p = NULL;
        rec.len = 0u;
        rec.cap = 0u;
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
    out->H = H;
    out->Hlen = Hlen;
    out->blob = blob;
    out->blob_len = blob_len;
    /* Only streams that carry at least one long-distance piece need an
     * ldmf blob; if no stream does, the caller turns the header bit off. */
    out->ldmf_needed = (ldmf_on && plan.npieces > 0u) ? 1 : 0;
    out->max_record = max_record;
    out->rs = rs;
    H = NULL;
    blob = NULL;
    blob_len = 0u;
    ok = 1;

done:
    free(blob);
    free(chunk_starts);
    free(chunk_ends);
    lolz_enc_ldmf_plan_free(&plan);
    free(H);
    free(hdr_model);
    lolz_enc_evvec_free(&chunk_ev);
    lolz_enc_evvec_free(&hdr_ev);
    lolz_enc_msnap_free(&msnap);
    lolz_enc_matcher_free(&m);
    lolz_enc_snap_free(&snap);
    lolz_enc_state_free(&st);
    free(feed.buf);
    if (!ok && !c->failed) {
        lolz_fail(c, LOLY_ERR_INTERNAL, "encode failed");
    }
    return ok;
}

typedef struct enc_mtt0_job {
    enc_shared_ctl *ctl;
    lolz_ctx *wctx;
    const lolz_enc_cfg *cfg;
    const lolz_enc_view *view;
    uint64_t block_target;
    int ldmf_on;
    enc_thread_result *res;
    int ok;
} enc_mtt0_job;

static void *enc_mtt0_worker(void *arg)
{
    enc_mtt0_job *j = (enc_mtt0_job *)arg;
    j->ok = encode_thread_stream(j->wctx, j->view, j->cfg,
                                 j->ldmf_on, j->block_target, j->res);
    if (!j->ok) {
        enc_shared_cancel(j->ctl);
    }
    return NULL;
}

/* How mtt0 deals an input out to its streams: full rounds of one block per
 * stream, then the remainder. */
typedef struct enc_layout {
    uint32_t dict_field;
    uint32_t blockbyte;
    uint64_t block_target;
    uint64_t full_rounds;
    uint64_t rem;
    uint64_t share[ENC_MAX_STREAMS]; /* of the remainder */
    uint64_t expected_blocks[ENC_MAX_STREAMS];
    size_t tlen[ENC_MAX_STREAMS];
} enc_layout;

static int enc_mtt0_streams(const lolz_enc_cfg *cfg, size_t len)
{
    int S = enc_resolve_threads(cfg->threads, len);
    if (len == 0u) {
        S = 1;
    } else if ((uint64_t)S > (uint64_t)len) {
        S = (int)len;
    }
    if (S < 1) {
        S = 1;
    }
    return S;
}

static int enc_mtt0_layout(enc_layout *l, const lolz_enc_cfg *cfg, size_t len,
                           int S, lolz_ctx *c)
{
    uint64_t ulen = (uint64_t)len;
    uint64_t full_round_bytes;
    uint64_t base_thread_bytes;
    int t;

    memset(l, 0, sizeof(*l));
    l->dict_field = cfg->dict_field;
    l->blockbyte = cfg->blockbyte;
    /* Per-stream header limits.  Keep the existing single-stream values
     * unchanged; for multiple streams bound dictionary and block size by the
     * per-stream share (mirrors the original packer validation and keeps the
     * mtt0 block <= dictionary/2 rule). */
    if (ulen > 0u) {
        uint64_t pt = (ulen + (uint64_t)S - 1u) / (uint64_t)S;
        uint64_t need_dict = (pt + (16u * 1024u * 1024u - 1u)) /
                             (16u * 1024u * 1024u);
        uint64_t need_block = (pt + ENC_TWO_MIB - 1u) / ENC_TWO_MIB;
        uint64_t du = (uint64_t)cfg->dict_field;
        uint64_t bu = (uint64_t)cfg->blockbyte + 1u;
        if (need_dict < 1u) {
            need_dict = 1u;
        }
        if (need_block < 1u) {
            need_block = 1u;
        }
        if (need_dict < du) {
            du = need_dict;
        }
        if (du < 1u) {
            du = 1u;
        }
        if (du > 127u) {
            du = 127u;
        }
        if (need_block < bu) {
            bu = need_block;
        }
        if (bu < 1u) {
            bu = 1u;
        }
        if (bu > 255u) {
            bu = 255u;
        }
        if (bu > 4u * du) {
            bu = 4u * du;
        }
        l->dict_field = (uint32_t)du;
        l->blockbyte = (uint32_t)(bu - 1u);
    }
    l->block_target = ((uint64_t)l->blockbyte + 1u) * ENC_TWO_MIB;

    full_round_bytes = l->block_target * (uint64_t)S;
    l->full_rounds = (full_round_bytes > 0u) ? (ulen / full_round_bytes) : 0u;
    l->rem = ulen - l->full_rounds * full_round_bytes;
    base_thread_bytes = l->full_rounds * l->block_target;
    if (l->rem > 0u) {
        uint64_t q = l->rem / (uint64_t)S;
        uint64_t r = l->rem % (uint64_t)S;
        if (q + r <= l->block_target) {
            l->share[0] = q + r;
            for (t = 1; t < S; t++) {
                l->share[t] = q;
            }
        } else {
            for (t = 0; t < S; t++) {
                l->share[t] = q + (((uint64_t)t < r) ? 1u : 0u);
            }
        }
    }
    for (t = 0; t < S; t++) {
        uint64_t total = base_thread_bytes + l->share[t];
        if (total > (uint64_t)(~(size_t)0)) {
            return lolz_fail(c, LOLY_ERR_INTERNAL, "thread stream too large");
        }
        l->tlen[t] = (size_t)total;
        l->expected_blocks[t] = l->full_rounds +
                                ((l->share[t] > 0u) ? 1u : 0u);
    }
    return 1;
}

void lolz_enc_src_init(lolz_enc_src *src, const lolz_enc_cfg *cfg, size_t len)
{
    memset(src, 0, sizeof(*src));
    src->len = len;
    src->streams = (cfg->lmode == 1) ? 1 : enc_mtt0_streams(cfg, len);
}

int lolz_enc_src_map(lolz_enc_src *src, const lolz_enc_cfg *cfg, lolz_ctx *c)
{
    enc_layout l;
    uint64_t at;
    int t;
    if (src->streams <= 1) {
        return 1;
    }
    if (!enc_mtt0_layout(&l, cfg, src->len, src->streams, c)) {
        return 0;
    }
    src->block_target = l.block_target;
    src->full_rounds = l.full_rounds;
    at = l.full_rounds * l.block_target * (uint64_t)src->streams;
    for (t = 0; t < src->streams; t++) {
        src->tail_off[t] = at;
        at += l.share[t];
    }
    return 1;
}

void lolz_enc_src_free(lolz_enc_src *src)
{
    int t;
    if (src->paged) {
        if (src->spool == NULL) {
            lolz_enc_src_close_file(src);
        }
        src->paged = 0;
    }
    free(src->sums);
    src->sums = NULL;
    lolz_tmp_free(src->spool);
    src->spool = NULL;
    for (t = 0; t < ENC_MAX_STREAMS; t++) {
        free(src->stream[t]);
        src->stream[t] = NULL;
    }
}

int lolz_enc_src_split(lolz_enc_src *src, const lolz_enc_cfg *cfg,
                       lolz_enc_read_fn read, void *user, lolz_ctx *c)
{
    enc_layout l;
    int S = src->streams;
    int t;
    uint64_t r;
    uint64_t done = 0u;

    if (!enc_mtt0_layout(&l, cfg, src->len, S, c)) {
        return -1;
    }
    for (t = 0; t < S; t++) {
        if (l.tlen[t] > 0u) {
            src->stream[t] = (uint8_t *)malloc(l.tlen[t]);
            if (src->stream[t] == NULL) {
                lolz_enc_src_free(src);
                (void)lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
                return -1;
            }
        }
    }
    for (r = 0u; r < l.full_rounds; r++) {
        for (t = 0; t < S; t++) {
            if (!read(user, src->stream[t] + (size_t)(r * l.block_target),
                      (size_t)l.block_target)) {
                lolz_enc_src_free(src);
                return 0;
            }
            done += l.block_target;
        }
    }
    for (t = 0; t < S; t++) {
        if (l.share[t] == 0u) {
            continue;
        }
        if (!read(user,
                  src->stream[t] + (size_t)(l.full_rounds * l.block_target),
                  (size_t)l.share[t])) {
            lolz_enc_src_free(src);
            return 0;
        }
        done += l.share[t];
    }
    if (done != (uint64_t)src->len) {
        lolz_enc_src_free(src);
        (void)lolz_fail(c, LOLY_ERR_INTERNAL, "thread layout mismatch");
        return -1;
    }
    src->data = NULL;
    return 1;
}

static int encode_mtt0(const lolz_enc_src *src, const lolz_enc_cfg *cfg_in,
                       lolz_ctx *c, lolz_enc_out *out,
                       uint64_t *blocks_out, enc_run_stats *rs)
{
    lolz_enc_cfg cfg = *cfg_in;
    int S = src->streams;
    int t;
    int ldmf_on;
    uint64_t block_target;
    enc_layout layout;
    lolz_enc_view view[ENC_MAX_STREAMS];
    enc_thread_result res[ENC_MAX_STREAMS];
    lolz_ctx *wctx = NULL; /* 64 KiB each: not on the caller's stack */
    enc_mtt0_job jobs[ENC_MAX_STREAMS];
    lolz_thread pth[ENC_MAX_STREAMS];
    int started[ENC_MAX_STREAMS];
    int ctl_inited = 0;
    enc_shared_ctl ctl;
    uint8_t hdr9[9];
    uint8_t a16buf[2];
    uint8_t vbuf[4];
    uint64_t blocks_total = 0u;
    enc_run_stats rs_total;
    int ok = 0;
    enc_worker_prog wprog[ENC_MAX_STREAMS];

    rs_total.chunks = 0u;
    rs_total.raw_chunks = 0u;
    memset(wprog, 0, sizeof(wprog));
    memset(view, 0, sizeof(view));
    memset(jobs, 0, sizeof(jobs));
    for (t = 0; t < ENC_MAX_STREAMS; t++) {
        enc_thread_result_init(&res[t]);
    }

    if (!lolz_progress(c, LOLY_STAGE_HEADER)) {
        goto done;
    }
    if (!enc_mtt0_layout(&layout, cfg_in, src->len, S, c)) {
        goto done;
    }
    cfg.dict_field = layout.dict_field;
    cfg.blockbyte = layout.blockbyte;
    block_target = layout.block_target;
    ldmf_on = (cfg.ldmf && cfg.lmode == 0) ? 1 : 0;
    for (t = 0; t < S; t++) {
        res[t].tmp = out->tmp;
        view[t].src = src;
        view[t].stream = t;
        view[t].len = layout.tlen[t];
        view[t].mem = (S == 1) ? src->data : src->stream[t];
    }

    if (S == 1) {
        jobs[0].ctl = NULL;
        jobs[0].wctx = c;
        jobs[0].cfg = &cfg;
        jobs[0].view = &view[0];
        jobs[0].block_target = block_target;
        jobs[0].ldmf_on = ldmf_on;
        jobs[0].res = &res[0];
        jobs[0].ok = encode_thread_stream(c, &view[0], &cfg,
                                          ldmf_on, block_target, &res[0]);
        if (!jobs[0].ok) {
            goto done;
        }
    } else {
        if (!enc_shared_ctl_init(&ctl, c)) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            goto done;
        }
        ctl_inited = 1;
        wctx = (lolz_ctx *)malloc((size_t)S * sizeof(*wctx));
        if (wctx == NULL) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            goto done;
        }
        memset(started, 0, sizeof(started));
        for (t = 0; t < S; t++) {
            enc_worker_ctx_init(&wctx[t], c, &ctl, &wprog[t]);
            jobs[t].ctl = &ctl;
            jobs[t].wctx = &wctx[t];
            jobs[t].cfg = &cfg;
            jobs[t].view = &view[t];
            jobs[t].block_target = block_target;
            jobs[t].ldmf_on = ldmf_on;
            jobs[t].res = &res[t];
            jobs[t].ok = 0;
            started[t] = lolz_thread_create(&pth[t], enc_mtt0_worker,
                                            &jobs[t]);
        }
        /* Streams without a thread run here: same output, only slower. */
        for (t = 0; t < S; t++) {
            if (!started[t]) {
                (void)enc_mtt0_worker(&jobs[t]);
            }
        }
        for (t = 0; t < S; t++) {
            if (started[t]) {
                (void)lolz_thread_join(pth[t]);
            }
        }
        {
            int first_fail = -1;
            int noncancel = -1;
            for (t = 0; t < S; t++) {
                int failed = (!jobs[t].ok || wctx[t].failed);
                if (failed) {
                    if (first_fail < 0) {
                        first_fail = t;
                    }
                    if (wctx[t].failed &&
                        wctx[t].status != LOLY_ERR_CANCELLED &&
                        noncancel < 0) {
                        noncancel = t;
                    }
                }
            }
            if (first_fail >= 0) {
                int pick = (noncancel >= 0) ? noncancel : first_fail;
                loly_status_t st = wctx[pick].failed ? wctx[pick].status
                                                     : LOLY_ERR_INTERNAL;
                const char *em = (wctx[pick].failed &&
                                  wctx[pick].err[0] != '\0')
                                     ? wctx[pick].err : "encode failed";
                lolz_fail(c, st, "%s", em);
                goto done;
            }
        }
    }

    for (t = 0; t < S; t++) {
        if (res[t].nrecs != layout.expected_blocks[t]) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "record count mismatch");
            goto done;
        }
    }

    lolz_progress_complete(c);
    if (!lolz_progress(c, LOLY_STAGE_OUTPUT)) {
        goto done;
    }
    if (ldmf_on) {
        int any_ldmf = 0;
        for (t = 0; t < S; t++) {
            if (res[t].ldmf_needed) {
                any_ldmf = 1;
                break;
            }
        }
        if (!any_ldmf) {
            /* No stream has any long-distance piece: omit the ldmf bit and
             * per-stream blobs entirely (identical token payloads). */
            ldmf_on = 0;
            cfg.ldmf = 0;
        }
    }
    build_settings_header(hdr9, &cfg, 0, S);
    if (!lolz_enc_out_copy(out, hdr9, 9u, c)) {
        goto done;
    }
    for (t = 0; t < S; t++) {
        uint64_t a16 = (res[t].max_record > 0u) ?
                           ((res[t].max_record + 0xFFFFu) / 0x10000u) : 0u;
        if (a16 > 0xFFFFu) {
            lolz_fail(c, LOLY_ERR_FILE, "record too large for stream");
            goto done;
        }
        if (ldmf_on) {
            if (res[t].blob_len > 0xFFFFFFFFu) {
                lolz_fail(c, LOLY_ERR_INTERNAL, "ldmf blob too large");
                goto done;
            }
            if (!out_u32(out, (uint32_t)res[t].blob_len, c) ||
                !lolz_enc_out_take(out, &res[t].blob, res[t].blob_len, c)) {
                goto done;
            }
        }
        if (res[t].Hlen > 0xFFFFFFFFu) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "H stream too large");
            goto done;
        }
        put_le16(a16buf, (uint32_t)a16);
        put_le32(vbuf, (uint32_t)res[t].Hlen);
        if (!lolz_enc_out_copy(out, a16buf, 2u, c) ||
            !lolz_enc_out_copy(out, vbuf, 4u, c) ||
            !lolz_enc_out_take(out, &res[t].H, res[t].Hlen, c)) {
            goto done;
        }
    }
    {
        size_t max_recs = 0u;
        size_t r;
        for (t = 0; t < S; t++) {
            if (res[t].nrecs > max_recs) {
                max_recs = res[t].nrecs;
            }
        }
        for (r = 0u; r < max_recs; r++) {
            for (t = 0; t < S; t++) {
                enc_record *rec;
                if (r >= res[t].nrecs) {
                    continue;
                }
                rec = &res[t].recs[r];
                if (rec->len > 0xFFFFFFFFu) {
                    lolz_fail(c, LOLY_ERR_INTERNAL, "record too large");
                    goto done;
                }
                if (!out_u32(out, (uint32_t)rec->len, c) ||
                    !((rec->data != NULL)
                          ? lolz_enc_out_take(out, &rec->data, rec->len, c)
                          : lolz_enc_out_spooled(out, rec->off, rec->len,
                                                 c))) {
                    goto done;
                }
            }
        }
    }
    if (!out_u32(out, 0u, c)) {
        goto done;
    }
    for (t = 0; t < S; t++) {
        blocks_total += (uint64_t)res[t].nrecs;
        rs_total.chunks += res[t].rs.chunks;
        rs_total.raw_chunks += res[t].rs.raw_chunks;
    }
    *blocks_out = blocks_total;
    *rs = rs_total;
    ok = 1;

done:
    if (ctl_inited) {
        enc_shared_ctl_destroy(&ctl);
    }
    for (t = 0; t < ENC_MAX_STREAMS; t++) {
        enc_thread_result_free(&res[t]);
    }
    free(wctx);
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
    uint8_t *rec;         /* NULL when spooled */
    uint64_t recoff;
    size_t reclen;
    enc_run_stats rs;
    lolz_tmp *tmp;        /* not owned; the record goes there when set */
} mtt1_block;

static void mtt1_block_free(mtt1_block *b)
{
    if (b == NULL) {
        return;
    }
    free(b->H);
    free(b->rec);
    memset(b, 0, sizeof(*b));
}

static int encode_mtt1_one_block(lolz_ctx *c, const uint8_t *bdata,
                                 size_t blen, const lolz_enc_cfg *cfg,
                                 lolz_enc_snap *snap,
                                 lolz_enc_evvec *chunk_ev,
                                 uint16_t *hdr_model, mtt1_block *out)
{
    lolz_enc_state st;
    lolz_enc_matcher m;
    lolz_enc_msnap msnap;
    lolz_enc_hdr_state hs;
    lolz_enc_evvec hdr_ev;
    enc_buf rec;
    uint8_t *H = NULL;
    size_t Hlen = 0u;
    size_t pos = 0u;
    int chunk_ok = 1;
    int ok = 0;
    enc_run_stats rs;

    rs.chunks = 0u;
    rs.raw_chunks = 0u;
    memset(&st, 0, sizeof(st));
    memset(&m, 0, sizeof(m));
    memset(&msnap, 0, sizeof(msnap));
    buf_init(&rec);
    lolz_enc_evvec_init(&hdr_ev);
    lolz_enc_hdr_model_init(hdr_model);
    lolz_enc_hdr_state_init(&hs, hdr_model);

    if (!lolz_enc_state_init(&st, cfg->cm, cfg->dict_field, cfg->gm,
                             cfg->dmX, cfg->dmY, cfg->bm, cfg->bc,
                             cfg->bll, cfg->blr, cfg->blo, c) ||
        (cfg->rolz_rd >= 0 &&
         !lolz_enc_state_enable_rolz(&st, cfg->rolz_rd, c))) {
        goto done;
    }
    if (!lolz_enc_matcher_init(&m, bdata, blen, st.dict_bytes,
                               cfg->chunk_max, cfg->max_chain, cfg->no_lz, st.hist, c) ||
        (cfg->rolz_rd >= 0 && !lolz_enc_matcher_enable_rolz(&m, c))) {
        goto done;
    }
    m.parser_short_rep = cfg->short_rep;
    (void)lolz_enc_parser_init(&m, cfg->parser_mode, cfg->parser_paths,
                               cfg->parser_oh, cfg->parser_os,
                               cfg->parser_long_skip,
                               cfg->parser_short_lens);
    if (!lolz_enc_msnap_init(&msnap, &m, c)) {
        goto done;
    }
    while (pos < blen) {
        size_t left = blen - pos;
        uint32_t clen = (uint32_t)((left < (size_t)cfg->chunk_max) ?
                                       left : (size_t)cfg->chunk_max);
        int raw_used = 0;
        m.chunk_start = pos;
        m.chunk_end = pos + (size_t)clen;
        if (!encode_one_chunk(&rec, &st, &m, snap, &msnap, chunk_ev,
                              &hdr_ev, &hs, bdata + pos, clen, cfg,
                              NULL, 0u, cfg->raw_fallback, &raw_used,
                              &rs, c)) {
            chunk_ok = 0;
            break;
        }
        lolz_progress_advance(c, (uint64_t)clen);
        if (!lolz_progress(c, LOLY_STAGE_ENCODE)) {
            chunk_ok = 0;
            break;
        }
        pos += (size_t)clen;
    }
    if (!chunk_ok) {
        goto done;
    }
    lolz_enc_hdr_chunk(&hdr_ev, &hs, 0x3Fu, 0u, 0u, 0u);
    if (!flush_hstream(&hdr_ev, &H, &Hlen, c)) {
        goto done;
    }
    if (rec.failed) {
        fail_buf(c, &rec, "record allocation failed");
        goto done;
    }
    if (out->tmp != NULL) {
        if (!lolz_tmp_append(out->tmp, rec.p, rec.len, &out->recoff)) {
            lolz_fail(c, LOLY_ERR_FILE,
                      "cannot write the encoder temporary (disk full?)");
            goto done;
        }
        out->rec = NULL;
        out->reclen = rec.len;
        buf_free(&rec);
    } else {
        out->rec = rec.p;
        out->reclen = rec.len;
    }
    out->H = H;
    out->Hlen = Hlen;
    out->rs = rs;
    H = NULL;
    rec.p = NULL;
    rec.len = 0u;
    rec.cap = 0u;
    ok = 1;

done:
    lolz_enc_msnap_free(&msnap);
    lolz_enc_matcher_free(&m);
    lolz_enc_state_free(&st);
    free(H);
    buf_free(&rec);
    lolz_enc_evvec_free(&hdr_ev);
    if (!ok && !c->failed) {
        lolz_fail(c, LOLY_ERR_INTERNAL, "encode failed");
    }
    return ok;
}

/* One block, read into a buffer of its own when the input is not in memory. */
static int encode_mtt1_view_block(lolz_ctx *c, const lolz_enc_view *v,
                                  uint64_t off, size_t blen,
                                  const lolz_enc_cfg *cfg,
                                  lolz_enc_snap *snap,
                                  lolz_enc_evvec *chunk_ev,
                                  uint16_t *hdr_model, mtt1_block *out)
{
    uint8_t *buf = NULL;
    const uint8_t *data;
    int ok;
    if (v->mem != NULL) {
        data = v->mem + (size_t)off;
    } else {
        buf = (uint8_t *)malloc(blen);
        if (buf == NULL) {
            return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        }
        if (!lolz_enc_view_read(v, off, buf, blen, c)) {
            free(buf);
            return 0;
        }
        data = buf;
    }
    ok = encode_mtt1_one_block(c, data, blen, cfg, snap, chunk_ev, hdr_model,
                               out);
    free(buf);
    return ok;
}

typedef struct enc_mtt1_common {
    enc_shared_ctl ctl;
    lolz_mutex next_lock;
    size_t next;
    size_t nblocks;
    const lolz_enc_view *view;
    uint64_t block_target;
    const lolz_enc_cfg *cfg;
    mtt1_block *results;
} enc_mtt1_common;

typedef struct enc_mtt1_worker_arg {
    enc_mtt1_common *common;
    lolz_ctx *parent;
    lolz_ctx wctx;
    enc_worker_prog prog;
    int ok;
} enc_mtt1_worker_arg;

static void *enc_mtt1_worker(void *arg)
{
    enc_mtt1_worker_arg *wa = (enc_mtt1_worker_arg *)arg;
    enc_mtt1_common *co = wa->common;
    lolz_enc_snap snap;
    lolz_enc_evvec chunk_ev;
    uint16_t *hdr_model = NULL;
    int ok = 0;

    memset(&snap, 0, sizeof(snap));
    lolz_enc_evvec_init(&chunk_ev);
    enc_worker_ctx_init(&wa->wctx, wa->parent, &co->ctl, &wa->prog);
    if (!lolz_enc_snap_init(&snap, co->cfg->rolz_rd >= 0, &wa->wctx)) {
        goto done;
    }
    hdr_model = (uint16_t *)malloc((size_t)LOLZ_ENC_HDR_MODEL_WORDS *
                                   sizeof(uint16_t));
    if (hdr_model == NULL) {
        lolz_fail(&wa->wctx, LOLY_ERR_INTERNAL, "out of memory");
        goto done;
    }
    ok = 1;
    for (;;) {
        size_t i;
        uint64_t off;
        size_t blen;
        lolz_mutex_lock(&co->next_lock);
        i = co->next;
        if (i < co->nblocks) {
            co->next = i + 1u;
        }
        lolz_mutex_unlock(&co->next_lock);
        if (i >= co->nblocks) {
            break;
        }
        off = (uint64_t)i * co->block_target;
        blen = (size_t)(((uint64_t)co->view->len - off < co->block_target) ?
                            ((uint64_t)co->view->len - off) :
                            co->block_target);
        if (!encode_mtt1_view_block(&wa->wctx, co->view, off, blen, co->cfg,
                                    &snap, &chunk_ev, hdr_model,
                                    &co->results[i])) {
            ok = 0;
            break;
        }
        if (!lolz_progress(&wa->wctx, LOLY_STAGE_ENCODE)) {
            ok = 0;
            break;
        }
    }

done:
    free(hdr_model);
    lolz_enc_evvec_free(&chunk_ev);
    lolz_enc_snap_free(&snap);
    wa->ok = ok && !wa->wctx.failed;
    if (!wa->ok) {
        enc_shared_cancel(&co->ctl);
    }
    return NULL;
}

static int encode_mtt1(const lolz_enc_view *view,
                       const lolz_enc_cfg *cfg, lolz_ctx *c,
                       lolz_enc_out *out, uint64_t *blocks_out,
                       enc_run_stats *rs)
{
    size_t len = view->len;
    uint64_t block_target = ((uint64_t)cfg->blockbyte + 1u) * ENC_TWO_MIB;
    uint64_t nblocks64;
    size_t nblocks;
    int eff;
    int W;
    int ok = 0;
    mtt1_block *results = NULL;
    size_t i;
    uint64_t max_record = 0u;
    uint8_t hdr9[9];
    uint8_t a16buf[2];
    uint8_t vbuf[4];
    uint8_t lbuf[4];
    enc_run_stats rs_total;

    rs_total.chunks = 0u;
    rs_total.raw_chunks = 0u;
    if (!lolz_progress(c, LOLY_STAGE_HEADER)) {
        return 0;
    }
    eff = enc_resolve_threads(cfg->threads, len);
    if (len == 0u) {
        nblocks64 = 0u;
    } else {
        uint64_t ulen = (uint64_t)len;
        nblocks64 = ulen / block_target +
                    ((ulen % block_target) != 0u ? 1u : 0u);
    }
    if (nblocks64 > (uint64_t)((~(size_t)0) / sizeof(mtt1_block))) {
        lolz_fail(c, LOLY_ERR_INTERNAL, "too many blocks");
        goto done;
    }
    nblocks = (size_t)nblocks64;
    W = (nblocks == 0u) ? 1 : eff;
    if (W > eff) {
        W = eff;
    }
    if (nblocks > 0u && (size_t)W > nblocks) {
        W = (int)nblocks;
    }
    if (W < 1) {
        W = 1;
    }
    if (nblocks > 0u) {
        results = (mtt1_block *)calloc(nblocks, sizeof(mtt1_block));
        if (results == NULL) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            goto done;
        }
        for (i = 0u; i < nblocks; i++) {
            results[i].tmp = out->tmp;
        }
    }

    if (nblocks > 0u && W == 1) {
        lolz_enc_snap snap;
        lolz_enc_evvec chunk_ev;
        uint16_t *hdr_model = NULL;
        memset(&snap, 0, sizeof(snap));
        lolz_enc_evvec_init(&chunk_ev);
        if (!lolz_enc_snap_init(&snap, cfg->rolz_rd >= 0, c)) {
            lolz_enc_evvec_free(&chunk_ev);
            lolz_enc_snap_free(&snap);
            goto done;
        }
        hdr_model = (uint16_t *)malloc((size_t)LOLZ_ENC_HDR_MODEL_WORDS *
                                       sizeof(uint16_t));
        if (hdr_model == NULL) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            lolz_enc_evvec_free(&chunk_ev);
            lolz_enc_snap_free(&snap);
            goto done;
        }
        for (i = 0u; i < nblocks; i++) {
            uint64_t off = (uint64_t)i * block_target;
            size_t blen = (size_t)(((uint64_t)len - off < block_target) ?
                                      ((uint64_t)len - off) : block_target);
            if (!encode_mtt1_view_block(c, view, off, blen, cfg, &snap,
                                        &chunk_ev, hdr_model, &results[i])) {
                free(hdr_model);
                lolz_enc_evvec_free(&chunk_ev);
                lolz_enc_snap_free(&snap);
                goto done;
            }
            if (!lolz_progress(c, LOLY_STAGE_ENCODE)) {
                free(hdr_model);
                lolz_enc_evvec_free(&chunk_ev);
                lolz_enc_snap_free(&snap);
                goto done;
            }
        }
        free(hdr_model);
        lolz_enc_evvec_free(&chunk_ev);
        lolz_enc_snap_free(&snap);
    } else if (nblocks > 0u) {
        enc_mtt1_common common;
        enc_mtt1_worker_arg *wa;
        lolz_thread *pth;
        int created = 0;
        int t;
        memset(&common, 0, sizeof(common));
        wa = (enc_mtt1_worker_arg *)calloc((size_t)W,
                                           sizeof(enc_mtt1_worker_arg));
        pth = (lolz_thread *)calloc((size_t)W, sizeof(lolz_thread));
        if (wa == NULL || pth == NULL) {
            free(wa);
            free(pth);
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            goto done;
        }
        if (!enc_shared_ctl_init(&common.ctl, c)) {
            free(wa);
            free(pth);
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            goto done;
        }
        if (!lolz_mutex_init(&common.next_lock)) {
            enc_shared_ctl_destroy(&common.ctl);
            free(wa);
            free(pth);
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            goto done;
        }
        common.next = 0u;
        common.nblocks = nblocks;
        common.view = view;
        common.block_target = block_target;
        common.cfg = cfg;
        common.results = results;
        for (t = 0; t < W; t++) {
            wa[t].common = &common;
            wa[t].parent = c;
            wa[t].ok = 0;
            if (!lolz_thread_create(&pth[t], enc_mtt1_worker,
                                    &wa[t])) {
                break;
            }
            created++;
        }
        /* The created workers drain the block queue; without any, or for
         * the slots never started, the calling thread does. */
        for (t = created; t < W; t++) {
            wa[t].common = &common;
            wa[t].parent = c;
            (void)enc_mtt1_worker(&wa[t]);
        }
        for (t = 0; t < created; t++) {
            (void)lolz_thread_join(pth[t]);
        }
        {
            int first_fail = -1;
            int noncancel = -1;
            for (t = 0; t < W; t++) {
                int failed = (!wa[t].ok || wa[t].wctx.failed);
                if (failed) {
                    if (first_fail < 0) {
                        first_fail = t;
                    }
                    if (wa[t].wctx.failed &&
                        wa[t].wctx.status != LOLY_ERR_CANCELLED &&
                        noncancel < 0) {
                        noncancel = t;
                    }
                }
            }
            if (first_fail >= 0) {
                int pick = (noncancel >= 0) ? noncancel : first_fail;
                loly_status_t st = wa[pick].wctx.failed ?
                                       wa[pick].wctx.status :
                                       LOLY_ERR_INTERNAL;
                const char *em = (wa[pick].wctx.failed &&
                                  wa[pick].wctx.err[0] != '\0') ?
                                     wa[pick].wctx.err : "encode failed";
                lolz_fail(c, st, "%s", em); /* em points into wa */
                lolz_mutex_destroy(&common.next_lock);
                enc_shared_ctl_destroy(&common.ctl);
                free(wa);
                free(pth);
                goto done;
            }
        }
        lolz_mutex_destroy(&common.next_lock);
        enc_shared_ctl_destroy(&common.ctl);
        free(wa);
        free(pth);
    }

    for (i = 0u; i < nblocks; i++) {
        if (results[i].Hlen > 0xFFFFFFFFu || results[i].reclen > 0xFFFFFFFFu) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "block too large");
            goto done;
        }
        if ((uint64_t)results[i].reclen > max_record) {
            max_record = (uint64_t)results[i].reclen;
        }
        rs_total.chunks += results[i].rs.chunks;
        rs_total.raw_chunks += results[i].rs.raw_chunks;
    }
    {
        uint64_t a16 = (max_record > 0u) ?
                           ((max_record + 0xFFFFu) / 0x10000u) : 0u;
        if (a16 > 0xFFFFu) {
            lolz_fail(c, LOLY_ERR_FILE, "record too large for stream");
            goto done;
        }
        build_settings_header(hdr9, cfg, 1, eff);
        put_le16(a16buf, (uint32_t)a16);
    }
    lolz_progress_complete(c);
    if (!lolz_progress(c, LOLY_STAGE_OUTPUT)) {
        goto done;
    }
    if (!lolz_enc_out_copy(out, hdr9, 9u, c) ||
        !lolz_enc_out_copy(out, a16buf, 2u, c)) {
        goto done;
    }
    for (i = 0u; i < nblocks; i++) {
        put_le32(vbuf, (uint32_t)results[i].Hlen);
        put_le32(lbuf, (uint32_t)results[i].reclen);
        if (!lolz_enc_out_copy(out, vbuf, 4u, c) ||
            !lolz_enc_out_take(out, &results[i].H, results[i].Hlen, c) ||
            !lolz_enc_out_copy(out, lbuf, 4u, c) ||
            !((results[i].rec != NULL)
                  ? lolz_enc_out_take(out, &results[i].rec,
                                      results[i].reclen, c)
                  : lolz_enc_out_spooled(out, results[i].recoff,
                                         results[i].reclen, c))) {
            goto done;
        }
    }
    if (!out_u32(out, 0u, c)) {
        goto done;
    }
    *blocks_out = (uint64_t)nblocks;
    *rs = rs_total;
    ok = 1;

done:
    if (results != NULL) {
        for (i = 0u; i < nblocks; i++) {
            mtt1_block_free(&results[i]);
        }
        free(results);
    }
    if (!ok && !c->failed) {
        lolz_fail(c, LOLY_ERR_INTERNAL, "encode failed");
    }
    return ok;
}

static int encode_core(const lolz_enc_src *src,
                       const lolz_enc_cfg *cfg, lolz_ctx *c,
                       lolz_enc_out *out, uint64_t *blocks_out,
                       enc_run_stats *rs)
{
    /* Without a temporary everything stays in memory: same output.  The
     * results of a failed encode stay in out->tmp until out is freed. */
    if (cfg->stream && out->tmp == NULL) {
        out->tmp = lolz_tmp_create();
    }
    if (cfg->lmode == 1) {
        lolz_enc_view v;
        v.mem = src->data;
        v.len = src->len;
        v.src = src;
        v.stream = 0;
        return encode_mtt1(&v, cfg, c, out, blocks_out, rs);
    }
    return encode_mtt0(src, cfg, c, out, blocks_out, rs);
}

/* One complete candidate encode into out, which stays empty on failure.  It
 * runs on its own context, so that nothing reaches the sink. */
static int capture_run(const lolz_enc_src *src,
                       const lolz_enc_cfg *cfg, lolz_ctx *c,
                       lolz_enc_out *out, uint64_t *blocks_out,
                       enc_run_stats *rs)
{
    lolz_ctx *tc;
    int ok;

    lolz_enc_out_init(out);
    tc = (lolz_ctx *)malloc(sizeof(*tc));
    if (tc == NULL) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    lolz_err_init(tc);
    tc->in = c->in;
    tc->in_len = c->in_len;
    lolz_out_init(tc, NULL, NULL, 0, 0u, c->progress, c->progress_user);
    tc->total_input = c->total_input;
    tc->processed_input = 0u;
    tc->progress_pass = c->progress_pass;
    tc->progress_pass_count = c->progress_pass_count;
    ok = encode_core(src, cfg, tc, out, blocks_out, rs);
    c->degraded |= tc->degraded;
    if (!ok) {
        if (tc->failed) {
            lolz_fail(c, tc->status, "%s", tc->err);
        } else {
            lolz_fail(c, LOLY_ERR_INTERNAL, "encode failed");
        }
        lolz_enc_out_free(out);
        free(tc);
        return 0;
    }
    free(tc);
    return 1;
}

/* ------------------------------------------------------------------------- */
/* Candidate passes of the AUTO mode on helper threads                       */
/*                                                                           */
/* The passes are independent complete encodes.  A helper never calls the    */
/* caller's progress callback: it publishes its position, and the calling    */
/* thread reports it, pass by pass, when it collects the results in the      */
/* serial order.  Anything that cannot run on a helper (no thread, no        */
/* memory) runs on the calling thread instead, with the same result.         */
/* ------------------------------------------------------------------------- */

#define ENC_PAR_MIN_INPUT ((size_t)64u * 1024u)

typedef struct enc_par {
    lolz_mutex lock;
    int enabled;
    uint64_t mem_left;    /* budget for the helpers' working memory */
} enc_par;

typedef struct enc_job {
    lolz_enc_cfg cfg;
    enc_par *par;
    const lolz_enc_src *src;
    lolz_ctx ctx;
    lolz_thread th;
    int running;          /* thread created and not yet joined */
    int finished;         /* a result is waiting in out/blocks/rs */
    int ok;
    int stop;             /* guarded by par->lock */
    int done;             /* guarded by par->lock */
    uint64_t processed;   /* guarded by par->lock */
    lolz_enc_out out;
    uint64_t blocks;
    enc_run_stats rs;
} enc_job;

static void enc_par_init(enc_par *par, const lolz_enc_cfg *cfg,
                         const lolz_enc_src *src)
{
    size_t len = src->len;
    uint64_t mem = lolz_phys_mem() / 4u;
    uint64_t cap = (sizeof(void *) < 8u) ? ((uint64_t)256u << 20)
                                         : ((uint64_t)4u << 30);
    memset(par, 0, sizeof(*par));
    if (!cfg->parallel || len < ENC_PAR_MIN_INPUT || src->streams != 1 ||
        enc_resolve_threads(cfg->threads, len) != 1 || lolz_num_cpus() < 2) {
        return;
    }
    par->mem_left = (mem == 0u || mem > cap) ? cap : mem;
    par->enabled = lolz_mutex_init(&par->lock);
}

static void enc_par_destroy(enc_par *par)
{
    if (par->enabled) {
        lolz_mutex_destroy(&par->lock);
        par->enabled = 0;
    }
}

/* Rough upper estimate of one pass: dictionary ring, match finder, output and
 * the fixed model/event tables. */
static uint64_t enc_pass_memory(const lolz_enc_cfg *cfg, size_t len)
{
    uint64_t dict = (uint64_t)cfg->dict_field * ((uint64_t)16u << 20);
    uint64_t fixed = (uint64_t)96u << 20;
    if (cfg->stream) {
        /* ring, window and match finder chains; records are on disk */
        uint64_t window = dict + ((uint64_t)cfg->blockbyte + 1u) * ENC_TWO_MIB;
        uint64_t chain = dict + (uint64_t)cfg->chunk_max;
        if (window > (uint64_t)len) {
            window = (uint64_t)len;
        }
        if (chain > (uint64_t)len) {
            chain = (uint64_t)len;
        }
        return dict + window + chain * 4u + fixed;
    }
    return dict + (uint64_t)len * 6u + fixed;
}

static int enc_job_progress(void *user_data, const loly_codec_progress_t *p)
{
    enc_job *j = (enc_job *)user_data;
    int stop;
    lolz_mutex_lock(&j->par->lock);
    j->processed = (uint64_t)p->processed_input;
    stop = j->stop;
    lolz_mutex_unlock(&j->par->lock);
    return stop;
}

static void *enc_job_main(void *arg)
{
    enc_job *j = (enc_job *)arg;
    j->ok = capture_run(j->src, &j->cfg, &j->ctx, &j->out,
                        &j->blocks, &j->rs);
    lolz_mutex_lock(&j->par->lock);
    j->done = 1;
    lolz_mutex_unlock(&j->par->lock);
    return NULL;
}

/* Settings of a pass that the calling thread will run itself; a helper that
 * already has them is left alone. */
static void enc_job_config(enc_job *j, const lolz_enc_cfg *cfg)
{
    if (!j->running && !j->finished) {
        j->cfg = *cfg;
    }
}

/* Prepare a pass and, when allowed, start it on a helper thread. */
static void enc_job_start(enc_job *j, enc_par *par,
                          const lolz_enc_src *src, const lolz_enc_cfg *cfg,
                          const lolz_ctx *c)
{
    uint64_t need;
    memset(j, 0, sizeof(*j));
    j->cfg = *cfg;
    if (!par->enabled) {
        return;
    }
    need = enc_pass_memory(cfg, src->len);
    if (need > par->mem_left) {
        return;
    }
    j->par = par;
    j->src = src;
    j->ctx = *c;
    lolz_err_init(&j->ctx);
    j->ctx.progress = enc_job_progress;
    j->ctx.progress_user = j;
    j->running = lolz_thread_create(&j->th, enc_job_main, j);
    if (j->running) {
        par->mem_left -= need;
    }
}

static void enc_job_join(enc_job *j)
{
    if (j->running) {
        (void)lolz_thread_join(j->th);
        j->running = 0;
        j->finished = 1;
        j->par->mem_left += enc_pass_memory(&j->cfg, j->src->len);
    }
}

/* Cancel (if still running) and discard a pass whose result is not needed. */
static void enc_job_drop(enc_job *j)
{
    if (j->running) {
        lolz_mutex_lock(&j->par->lock);
        j->stop = 1;
        lolz_mutex_unlock(&j->par->lock);
        enc_job_join(j);
    }
    if (j->finished) {
        if (j->ok) {
            lolz_enc_out_free(&j->out);
        }
        j->finished = 0;
    }
}

static void enc_jobs_drop(enc_job *jobs, int n)
{
    int i;
    for (i = 0; i < n; i++) {
        enc_job_drop(&jobs[i]);
    }
}

/* Report the helper's progress as pass c->progress_pass until it ends. */
static int enc_job_watch(enc_job *j, lolz_ctx *c)
{
    uint64_t seen = 0u;
    uint64_t last_us = lolz_mono_us();
    uint32_t pause_us = 50u;
    if (!lolz_progress(c, LOLY_STAGE_HEADER)) {
        return 0;
    }
    for (;;) {
        uint64_t processed;
        uint64_t now_us;
        int done;
        lolz_mutex_lock(&j->par->lock);
        processed = j->processed;
        done = j->done;
        lolz_mutex_unlock(&j->par->lock);
        if (done) {
            return 1;
        }
        now_us = lolz_mono_us();
        if (processed != seen || now_us - last_us >= 100000u) {
            seen = processed;
            last_us = now_us;
            c->processed_input = processed;
            if (!lolz_progress(c, LOLY_STAGE_ENCODE)) {
                return 0;
            }
        }
        lolz_thread_pause(j->th, pause_us);
        if (pause_us < 10000u) {
            pause_us *= 2u;
        }
    }
}

/* Result of one pass, from its helper if it has one, else encoded here.
 * jobs/n are all the passes, so that a helper that failed (usually out of
 * memory) can be retried alone. */
static int enc_job_collect(enc_job *j, enc_job *jobs, int n,
                           const lolz_enc_src *src, lolz_ctx *c,
                           lolz_enc_out *out, uint64_t *blocks,
                           enc_run_stats *rs)
{
    c->processed_input = 0u;
    if (j->running) {
        if (!enc_job_watch(j, c)) {
            return 0;
        }
        enc_job_join(j);
    }
    if (j->finished) {
        if (j->ok && !j->ctx.degraded) {
            j->finished = 0;
            *out = j->out;
            *blocks = j->blocks;
            *rs = j->rs;
            c->processed_input = c->total_input;
            if (!lolz_progress(c, LOLY_STAGE_ENCODE)) {
                lolz_enc_out_free(out);
                return 0;
            }
            return 1;
        }
        /* Failed, or squeezed for memory: retry it alone. */
        if (j->ok) {
            lolz_enc_out_free(&j->out);
        }
        j->finished = 0;
        {
            int i;
            for (i = 0; i < n; i++) {
                enc_job_join(&jobs[i]);
            }
        }
        c->processed_input = 0u;
    }
    return capture_run(src, &j->cfg, c, out, blocks, rs);
}

/* A pass run by the calling thread while helpers may be active: if it fails,
 * or had to cut corners, for lack of memory, wait for them to finish and try
 * once more. */
static int enc_main_pass(enc_job *jobs, int n, const lolz_enc_src *src,
                         const lolz_enc_cfg *cfg, lolz_ctx *c,
                         lolz_enc_out *out, uint64_t *blocks, enc_run_stats *rs)
{
    lolz_ctx *probe;
    int i;
    int helpers = 0;
    for (i = 0; i < n; i++) {
        helpers += jobs[i].running;
    }
    probe = (lolz_ctx *)malloc(sizeof(*probe));
    if (probe == NULL) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    *probe = *c;
    probe->degraded = 0;
    if (capture_run(src, cfg, probe, out, blocks, rs)) {
        if (helpers == 0 || !probe->degraded) {
            free(probe);
            return 1;
        }
        lolz_enc_out_free(out);
    } else if (helpers == 0 || probe->status == LOLY_ERR_CANCELLED) {
        (void)lolz_fail(c, probe->status, "%s", probe->err);
        free(probe);
        return 0;
    }
    free(probe);
    for (i = 0; i < n; i++) {
        enc_job_join(&jobs[i]);
    }
    rs->chunks = 0u;
    rs->raw_chunks = 0u;
    c->processed_input = 0u;
    return capture_run(src, cfg, c, out, blocks, rs);
}

static int enc_auto_passes(const lolz_enc_src *src,
                           const lolz_enc_cfg *cfg, lolz_ctx *c,
                           uint64_t *blocks_out, enc_par *par,
                           enc_job jobs[4]);

int lolz_enc_stream_encode(const lolz_enc_src *src,
                           const lolz_enc_cfg *cfg, lolz_ctx *c,
                           uint64_t *blocks_out)
{
    *blocks_out = 0u;
    if (cfg->parser_mode != LOLZ_ENC_PARSER_AUTO) {
        lolz_enc_cfg cw = *cfg;
        enc_run_stats rs;
        rs.chunks = 0u;
        rs.raw_chunks = 0u;
        cw.screen = 0;
        {
            lolz_enc_out out;
            int ok;
            lolz_enc_out_init(&out);
            ok = encode_core(src, &cw, c, &out, blocks_out, &rs) &&
                 lolz_enc_out_emit(&out, c);
            lolz_enc_out_free(&out);
            return ok;
        }
    }
    {
        enc_par par;
        enc_job *jobs; /* each holds a 64 KiB context */
        int ok;
        jobs = (enc_job *)calloc(4u, sizeof(*jobs));
        if (jobs == NULL) {
            return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        }
        enc_par_init(&par, cfg, src);
        ok = enc_auto_passes(src, cfg, c, blocks_out, &par, jobs);
        enc_jobs_drop(jobs, 4);
        enc_par_destroy(&par);
        free(jobs);
        return ok;
    }
}

static int enc_auto_passes(const lolz_enc_src *src,
                           const lolz_enc_cfg *cfg, lolz_ctx *c,
                           uint64_t *blocks_out, enc_par *par,
                           enc_job jobs[4])
{
    size_t len = src->len;
    {
        lolz_enc_cfg cg = *cfg;
        lolz_enc_cfg co = *cfg;
        lolz_enc_cfg ct = *cfg;
        lolz_enc_cfg cs = *cfg;
        lolz_enc_cfg cr;
        lolz_enc_out best;
        lolz_enc_out tmp;
        enc_run_stats best_rs;
        enc_run_stats tmp_rs;
        uint64_t best_blocks = 0u;
        uint64_t tmp_blocks = 0u;
        int best_parser;
        int all_raw;
        int tune_model;
        uint32_t passes;

        lolz_enc_out_init(&best);
        best_rs.chunks = 0u;
        best_rs.raw_chunks = 0u;
        tune_model = cfg->model_pass &&
                     (cfg->bm != 0 || cfg->bc != 0 || cfg->bll != 4 ||
                      cfg->blr != 4 || cfg->blo != 8);
        passes = (tune_model ? 3u : 2u) + (cfg->screen ? 2u : 0u);
        /* Levels 4 and 5: the first passes encode whole chunks without class
         * 0; class 0 and segmented chunks are extra candidates, kept only if
         * smaller. */
        if (cfg->screen) {
            cg.short_rep = 0;
            co.short_rep = 0;
            ct.short_rep = 0;
        }
        cg.screen = 0;
        co.screen = 0;
        ct.screen = 0;
        cg.parser_mode = LOLZ_ENC_PARSER_GREEDY;
        co.parser_mode = LOLZ_ENC_PARSER_OPTIMAL;
        tmp_rs.chunks = 0u;
        tmp_rs.raw_chunks = 0u;
        c->progress_pass = 1u;
        c->progress_pass_count = passes;
        c->processed_input = 0u;
        /* Passes 2 and 3 do not depend on pass 1.  Pass 3 assumes that the
         * optimal parser wins pass 2, which it almost always does. */
        enc_job_start(&jobs[0], par, src, &co, c);
        if (tune_model) {
            ct.parser_mode = LOLZ_ENC_PARSER_OPTIMAL;
            ct.bm = 0;
            ct.bc = 0;
            ct.bll = 4;
            ct.blr = 4;
            ct.blo = 8;
            enc_job_start(&jobs[1], par, src, &ct, c);
        }
        if (!enc_main_pass(jobs, 4, src, &cg, c, &tmp, &tmp_blocks,
                           &tmp_rs)) {
            return 0;
        }
        if (len == 0u ||
            (tmp_rs.chunks > 0u && tmp_rs.raw_chunks == tmp_rs.chunks)) {
            /* Greedy already fell back to raw for every chunk: skip the
             * expensive optimal parse (identical-or-worse guard). */
            enc_jobs_drop(jobs, 4);
            c->progress_pass = 1u;
            c->progress_pass_count = 1u;
            c->processed_input = c->total_input;
            if (!lolz_progress(c, LOLY_STAGE_OUTPUT) ||
                !lolz_enc_out_emit(&tmp, c)) {
                lolz_enc_out_free(&tmp);
                return 0;
            }
            *blocks_out = tmp_blocks;
            lolz_enc_out_free(&tmp);
            return 1;
        }
        best = tmp;
        lolz_enc_out_init(&tmp);
        best_blocks = tmp_blocks;
        best_rs = tmp_rs;
        best_parser = LOLZ_ENC_PARSER_GREEDY;

        tmp_rs.chunks = 0u;
        tmp_rs.raw_chunks = 0u;
        tmp_blocks = 0u;
        c->progress_pass = 2u;
        c->processed_input = 0u;
        if (!enc_job_collect(&jobs[0], jobs, 4, src, c, &tmp,
                             &tmp_blocks, &tmp_rs)) {
            lolz_enc_out_free(&best);
            return 0;
        }
        if (tmp.len <= best.len) {
            lolz_enc_out_free(&best);
            best = tmp;
            lolz_enc_out_init(&tmp);
            best_blocks = tmp_blocks;
            best_rs = tmp_rs;
            best_parser = LOLZ_ENC_PARSER_OPTIMAL;
        } else {
            lolz_enc_out_free(&tmp);
        }

        all_raw = (best_rs.chunks > 0u && best_rs.raw_chunks == best_rs.chunks);
        /* Model-context candidate: fewer context buckets adapt faster on
         * small/medium streams; keep the baseline bytes whenever it is not
         * strictly smaller so output never regresses. */
        if (!all_raw && tune_model) {
            if (best_parser != LOLZ_ENC_PARSER_OPTIMAL) {
                enc_job_drop(&jobs[1]);
                ct.parser_mode = best_parser;
            }
            enc_job_config(&jobs[1], &ct);
            tmp_rs.chunks = 0u;
            tmp_rs.raw_chunks = 0u;
            tmp_blocks = 0u;
            c->progress_pass = 3u;
            c->processed_input = 0u;
            if (!enc_job_collect(&jobs[1], jobs, 4, src, c, &tmp,
                                 &tmp_blocks, &tmp_rs)) {
                lolz_enc_out_free(&best);
                return 0;
            }
            if (tmp.len < best.len) {
                lolz_enc_out_free(&best);
                best = tmp;
                lolz_enc_out_init(&tmp);
                best_blocks = tmp_blocks;
                cs = ct;
            } else {
                lolz_enc_out_free(&tmp);
            }
        }
        /* Both extra candidates take their models from pass 3's outcome. */
        if (!all_raw && cfg->screen) {
            cr = cs;
            cr.parser_mode = LOLZ_ENC_PARSER_OPTIMAL;
            cr.screen = 0;
            cr.short_rep = 1;
            cs.parser_mode = LOLZ_ENC_PARSER_OPTIMAL;
            cs.screen = 1;
            cs.short_rep = 1;
            cs.gm = ENC_SCREEN_GM;
            if (cs.chunk_max > ENC_SCREEN_CHUNK) {
                cs.chunk_max = ENC_SCREEN_CHUNK;
            }
            /* The segmented pass is only wanted if best stays above len/64
             * after the class 0 one; started early, dropped if it is not. */
            if (best.len > len / 64u) {
                enc_job_start(&jobs[3], par, src, &cs, c);
            }
            enc_job_config(&jobs[2], &cr);
            enc_job_config(&jobs[3], &cs);
            /* Class 0 candidate, whole chunks. */
            tmp_rs.chunks = 0u;
            tmp_rs.raw_chunks = 0u;
            tmp_blocks = 0u;
            c->progress_pass = passes - 1u;
            c->processed_input = 0u;
            if (!enc_main_pass(jobs, 4, src, &cr, c, &tmp,
                               &tmp_blocks, &tmp_rs)) {
                lolz_enc_out_free(&best);
                return 0;
            }
            if (tmp.len < best.len) {
                lolz_enc_out_free(&best);
                best = tmp;
                lolz_enc_out_init(&tmp);
                best_blocks = tmp_blocks;
            } else {
                lolz_enc_out_free(&tmp);
            }
        }
        /* Segmented candidate: short chunks, each with its own data model.
         * Not worth its cost when the data already shrinks below 1/64. */
        if (!all_raw && cfg->screen && best.len > len / 64u) {
            tmp_rs.chunks = 0u;
            tmp_rs.raw_chunks = 0u;
            tmp_blocks = 0u;
            c->progress_pass = passes;
            c->processed_input = 0u;
            if (!enc_job_collect(&jobs[3], jobs, 4, src, c, &tmp,
                                 &tmp_blocks, &tmp_rs)) {
                lolz_enc_out_free(&best);
                return 0;
            }
            if (tmp.len < best.len) {
                lolz_enc_out_free(&best);
                best = tmp;
                lolz_enc_out_init(&tmp);
                best_blocks = tmp_blocks;
            } else {
                lolz_enc_out_free(&tmp);
            }
        }
        enc_jobs_drop(jobs, 4);

        c->progress_pass = 1u;
        c->progress_pass_count = 1u;
        c->processed_input = c->total_input;
        if (!lolz_progress(c, LOLY_STAGE_OUTPUT) ||
            !lolz_enc_out_emit(&best, c)) {
            lolz_enc_out_free(&best);
            return 0;
        }
        *blocks_out = best_blocks;
        lolz_enc_out_free(&best);
        return 1;
    }
}
