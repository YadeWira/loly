/* lolz_enc_stream.c -- lolz v22c4b stream assembly: settings, framing,
 * blocks/chunks, raw fallback and chunk-header H stream. */
#include "lolz_enc_stream.h"
#include "lolz_enc_lz.h"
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

/* Pack the 9-byte settings header (default v22c4b parameters, ldmf off). */
static void build_settings_header(uint8_t hdr9[9], uint32_t dict_units,
                                  uint32_t blockbyte, int cm, int mtt)
{
    uint32_t w0 = 4u | (4u << 4) | (8u << 8) | (4u << 12) | (8u << 16) |
                  (2u << 20) | (4u << 23) | (3u << 26) | (1u << 29) |
                  (((uint32_t)(cm ? 1 : 0)) << 30) |
                  (((uint32_t)(mtt ? 1 : 0)) << 31);
    uint32_t w1 = 0x1Fu | ((dict_units & 0x7Fu) << 13) |
                  ((blockbyte & 0xFFu) << 24);

    put_le32(hdr9, w0);
    put_le32(hdr9 + 4u, w1);
    hdr9[8] = 0u; /* ldmf=0, gm=0 */
}

static int fail_buf(lolz_ctx *c, enc_buf *b, const char *what)
{
    if (b->failed) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    return lolz_fail(c, LOLY_ERR_INTERNAL, "%s", what);
}

/*
 * Encode one chunk of input bytes into chunk_events/payload, choosing the
 * type-0 coded chunk or raw type-0x3f fallback, and record its header events.
 */
static int encode_one_chunk(enc_buf *rec, lolz_enc_state *st,
                            lolz_enc_matcher *m, lolz_enc_snap *snap,
                            lolz_enc_evvec *chunk_ev, lolz_enc_evvec *hdr_ev,
                            lolz_enc_hdr_state *hs, const uint8_t *sdata,
                            uint32_t clen, int raw_fallback, lolz_ctx *c)
{
    uint8_t *payload = NULL;
    size_t plen;
    int use_raw;

    if (clen == 0u) {
        return 1;
    }
    lolz_enc_evvec_reset(chunk_ev);
    lolz_enc_state_snapshot(st, snap);
    if (!lolz_enc_state_encode_chunk(st, m, chunk_ev, sdata, (size_t)clen,
                                     c)) {
        if (!c->failed) {
            return lolz_fail(c, LOLY_ERR_INTERNAL, "token encoding failed");
        }
        return 0;
    }
    if (chunk_ev->failed) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "token event failed");
    }
    plen = lolz_enc_rans_flush(chunk_ev, &payload);
    if (payload == NULL || plen == 0u || plen > 0xFFFFFFFFu) {
        free(payload);
        return lolz_fail(c, LOLY_ERR_INTERNAL, "payload rANS flush failed");
    }
    use_raw = (raw_fallback && plen >= (size_t)clen);
    if (use_raw) {
        /* Roll back models/history; ring already holds the raw bytes. */
        lolz_enc_state_rollback_raw(st, snap, (uint64_t)clen);
        lolz_enc_hdr_chunk(hdr_ev, hs, 0x3Fu, clen, 0u, 0u);
        if (hdr_ev->failed) {
            free(payload);
            return lolz_fail(c, LOLY_ERR_INTERNAL, "chunk header event failed");
        }
        if (!buf_append(rec, sdata, (size_t)clen)) {
            free(payload);
            return fail_buf(c, rec, "record allocation failed");
        }
    } else {
        lolz_enc_hdr_chunk(hdr_ev, hs, 0x00u, clen, (uint32_t)plen, 0u);
        if (hdr_ev->failed) {
            free(payload);
            return lolz_fail(c, LOLY_ERR_INTERNAL, "chunk header event failed");
        }
        if (!buf_append(rec, payload, plen)) {
            free(payload);
            return fail_buf(c, rec, "record allocation failed");
        }
    }
    free(payload);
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

/* ------------------------------------------------------------------------- */
/* mtt0: single shared stream/state, one record per block                    */
/* ------------------------------------------------------------------------- */

static int encode_mtt0(const uint8_t *input, size_t len,
                       const lolz_enc_cfg *cfg, lolz_ctx *c,
                       uint64_t *blocks_out)
{
    lolz_enc_state st;
    lolz_enc_snap snap;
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

    buf_init(&all);
    lolz_enc_evvec_init(&chunk_ev);
    lolz_enc_evvec_init(&hdr_ev);
    memset(&m, 0, sizeof(m));
    memset(&st, 0, sizeof(st));
    memset(&snap, 0, sizeof(snap));

    if (!lolz_progress(c, LOLY_STAGE_HEADER)) {
        goto done;
    }
    if (!lolz_enc_state_init(&st, cfg->cm, cfg->dict_field, c)) {
        goto done;
    }
    if (!lolz_enc_snap_init(&snap, c)) {
        goto done;
    }
    if (!lolz_enc_matcher_init(&m, input, len, st.dict_bytes,
                               cfg->max_chain, 0, st.hist, c)) {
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
            m.chunk_start = abs_off;
            m.chunk_end = abs_off + (size_t)clen;
            if (!encode_one_chunk(&rec, &st, &m, &snap, &chunk_ev, &hdr_ev,
                                  &hs, input + abs_off, clen,
                                  cfg->raw_fallback, c)) {
                buf_free(&rec);
                goto done;
            }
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
    {
        uint64_t a16 = (max_record > 0u) ?
                           ((max_record + 0xFFFFu) / 0x10000u) : 0u;
        if (a16 > 0xFFFFu) {
            lolz_fail(c, LOLY_ERR_FILE, "record too large for stream");
            goto done;
        }
        build_settings_header(hdr9, cfg->dict_field, cfg->blockbyte,
                              cfg->cm, 0);
        put_le16(a16buf, (uint32_t)a16);
        put_le32(vbuf, (uint32_t)Hlen);
    }
    if (!lolz_progress(c, LOLY_STAGE_OUTPUT)) {
        goto done;
    }
    if (!lolz_out_bytes(c, hdr9, 9u) ||
        !lolz_out_bytes(c, a16buf, 2u) ||
        !lolz_out_bytes(c, vbuf, 4u) ||
        !lolz_out_bytes(c, H, Hlen) ||
        !lolz_out_bytes(c, all.p, all.len) ||
        !emit_u32_bytes(c, 0u)) {
        goto done;
    }
    ok = 1;
    *blocks_out = blocks_done;

done:
    free(H);
    free(hdr_model);
    buf_free(&all);
    lolz_enc_evvec_free(&chunk_ev);
    lolz_enc_evvec_free(&hdr_ev);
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
                       uint64_t *blocks_out)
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
        lolz_enc_hdr_state hs;
        enc_buf rec;
        uint8_t *H = NULL;
        size_t Hlen = 0u;
        size_t pos = 0u;
        int chunk_ok = 1;

        memset(&st, 0, sizeof(st));
        memset(&m, 0, sizeof(m));
        buf_init(&rec);
        lolz_enc_evvec_reset(&hdr_ev);
        lolz_enc_hdr_model_init(hdr_model);
        lolz_enc_hdr_state_init(&hs, hdr_model);

        if (!lolz_enc_state_init(&st, cfg->cm, cfg->dict_field, c)) {
            buf_free(&rec);
            goto done;
        }
        if (!lolz_enc_matcher_init(&m, bdata, blen, st.dict_bytes,
                                   cfg->max_chain, 0, st.hist, c)) {
            lolz_enc_state_free(&st);
            buf_free(&rec);
            goto done;
        }
        while (pos < blen) {
            size_t left = blen - pos;
            uint32_t clen = (uint32_t)((left < (size_t)cfg->chunk_max) ?
                                           left :
                                           (size_t)cfg->chunk_max);
            m.chunk_start = pos;
            m.chunk_end = pos + (size_t)clen;
            if (!encode_one_chunk(&rec, &st, &m, &snap, &chunk_ev, &hdr_ev,
                                  &hs, bdata + pos, clen,
                                  cfg->raw_fallback, c)) {
                chunk_ok = 0;
                break;
            }
            pos += (size_t)clen;
        }
        if (!chunk_ok) {
            lolz_enc_matcher_free(&m);
            lolz_enc_state_free(&st);
            buf_free(&rec);
            goto done;
        }
        lolz_enc_hdr_chunk(&hdr_ev, &hs, 0x3Fu, 0u, 0u, 0u);
        if (!flush_hstream(&hdr_ev, &H, &Hlen, c)) {
            lolz_enc_matcher_free(&m);
            lolz_enc_state_free(&st);
            buf_free(&rec);
            goto done;
        }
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
        build_settings_header(hdr9, cfg->dict_field, cfg->blockbyte,
                              cfg->cm, 1);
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

int lolz_enc_stream_encode(const uint8_t *input, size_t len,
                           const lolz_enc_cfg *cfg, lolz_ctx *c,
                           uint64_t *blocks_out)
{
    *blocks_out = 0u;
    if (cfg->lmode == 1) {
        return encode_mtt1(input, len, cfg, c, blocks_out);
    }
    return encode_mtt0(input, len, cfg, c, blocks_out);
}
