#define _POSIX_C_SOURCE 200809L
/*
 * loly_enc.c -- loly_encode: minimal compatible lolz v22c4b encoder.
 *
 * Wave 5 E0-E1 raw/store mode: the input is written as raw-copy chunks
 * (chunk type 0x3f, B=A, payload bytes copied verbatim into the data records)
 * with the chunk headers correctly rANS-encoded into the single H stream.
 * Valid mtt0 settings (one stream, ldmf off, default model parameters) are
 * emitted so both loly and the original decoder reconstruct the input.
 * Options are validated and accepted; real compression/level presets are not
 * applied yet in this raw mode.
 */
#include "loly_dec.h"
#include "lolz_common.h"
#include "lolz_enc_rans.h"

#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define ENC_MIB ((uint64_t)1024u * 1024u)
#define ENC_MIN_DICT_BYTES (16u * ENC_MIB)
#define ENC_MAX_DICT_BYTES (2032u * ENC_MIB)
#define ENC_MIN_BLOCK_BYTES (2u * ENC_MIB)
#define ENC_MAX_BLOCK_BYTES (512u * ENC_MIB)
#define ENC_TWO_MIB (2u * 1024u * 1024u)
#define ENC_MAX_RAW_BLOCK (8u * 1024u * 1024u)

static uint64_t enc_now_us(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0u;
    }
    return (uint64_t)ts.tv_sec * 1000000u + (uint64_t)ts.tv_nsec / 1000u;
}

static void enc_set_error(loly_error_t *error, loly_status_t st,
                          const char *msg)
{
    if (error == NULL) {
        return;
    }
    error->status = (loly_u32)st;
    error->code = 0u;
    if (msg == NULL) {
        error->message[0] = '\0';
    } else {
        strncpy(error->message, msg, sizeof(error->message) - 1u);
        error->message[sizeof(error->message) - 1u] = '\0';
    }
}

static void enc_fill_stats(loly_codec_stats_t *stats, uint64_t in_bytes,
                           uint64_t out_bytes, uint64_t blocks,
                           uint64_t elapsed_us)
{
    if (stats == NULL) {
        return;
    }
    stats->input_bytes = (loly_u64)in_bytes;
    stats->output_bytes = (loly_u64)out_bytes;
    stats->blocks = (loly_u64)blocks;
    stats->elapsed_us = (loly_u64)elapsed_us;
    stats->peak_memory_bytes = 0u;
}

static int validate_encode_args(const loly_input_t *input,
                                const loly_sink_t *sink,
                                const loly_enc_options_t *options,
                                loly_codec_stats_t *stats, char *msg)
{
    int i;
    int eff_oh;

    if (!lolz_input_validate(input, msg)) {
        return 0;
    }
    if (sink == NULL) {
        snprintf(msg, 256, "output sink is required");
        return 0;
    }
    if (sink->struct_size != (loly_u32)sizeof(loly_sink_t)) {
        snprintf(msg, 256, "sink struct_size mismatch");
        return 0;
    }
    if (sink->reserved != 0u) {
        snprintf(msg, 256, "sink reserved field must be zero");
        return 0;
    }
    if (sink->write == NULL) {
        snprintf(msg, 256, "output sink write callback is NULL");
        return 0;
    }
    if (options == NULL) {
        snprintf(msg, 256, "encoder options are NULL");
        return 0;
    }
    if (options->struct_size != (loly_u32)sizeof(loly_enc_options_t)) {
        snprintf(msg, 256, "encoder options struct_size mismatch");
        return 0;
    }
    if (options->flags != (loly_u32)LOLY_ENC_F_NONE) {
        snprintf(msg, 256, "unsupported encoder flags");
        return 0;
    }
    for (i = 0; i < 8; i++) {
        if (options->reserved[i] != 0u) {
            snprintf(msg, 256, "encoder options reserved fields must be zero");
            return 0;
        }
    }
    if (stats != NULL) {
        if (stats->struct_size != (loly_u32)sizeof(loly_codec_stats_t)) {
            snprintf(msg, 256, "stats struct_size mismatch");
            return 0;
        }
        if (stats->reserved != 0u) {
            snprintf(msg, 256, "stats reserved field must be zero");
            return 0;
        }
    }
    if (options->level != LOLY_AUTO &&
        (options->level < 1 || options->level > 5)) {
        snprintf(msg, 256, "encoder level out of range (1..5)");
        return 0;
    }
    if (options->dict_size != 0u &&
        (options->dict_size < ENC_MIN_DICT_BYTES ||
         options->dict_size > ENC_MAX_DICT_BYTES)) {
        snprintf(msg, 256, "encoder dict_size out of range (16M..2032M)");
        return 0;
    }
    if (options->block_size != 0u &&
        (options->block_size < ENC_MIN_BLOCK_BYTES ||
         options->block_size > ENC_MAX_BLOCK_BYTES)) {
        snprintf(msg, 256, "encoder block_size out of range (2M..512M)");
        return 0;
    }
    if (options->threads < 0 || options->threads > 256) {
        snprintf(msg, 256, "encoder threads out of range (0 or 1..256)");
        return 0;
    }
    if (options->lmode != LOLY_AUTO &&
        (options->lmode < 0 || options->lmode > 1)) {
        snprintf(msg, 256, "encoder lmode out of range (0..1)");
        return 0;
    }
    if (options->parser_paths != LOLY_AUTO &&
        (options->parser_paths < 1 || options->parser_paths > 256)) {
        snprintf(msg, 256, "encoder parser_paths out of range (1..256)");
        return 0;
    }
    if (options->ldmf != LOLY_AUTO &&
        (options->ldmf < 0 || options->ldmf > 1)) {
        snprintf(msg, 256, "encoder ldmf out of range (0..1)");
        return 0;
    }
    if (options->ldmf_min_len != LOLY_AUTO &&
        (options->ldmf_min_len < 5 || options->ldmf_min_len > 12)) {
        snprintf(msg, 256, "encoder ldmf_min_len out of range (5..12)");
        return 0;
    }
    if (options->ldmf_memory != LOLY_AUTO &&
        (options->ldmf_memory < 0 || options->ldmf_memory > 9)) {
        snprintf(msg, 256, "encoder ldmf_memory out of range (0..9)");
        return 0;
    }
    if (options->ldmf_parser != LOLY_AUTO &&
        (options->ldmf_parser < 0 || options->ldmf_parser > 2)) {
        snprintf(msg, 256, "encoder ldmf_parser out of range (0..2)");
        return 0;
    }
    if (options->detect != LOLY_AUTO &&
        (options->detect < 0 || options->detect > 1)) {
        snprintf(msg, 256, "encoder detect out of range (0..1)");
        return 0;
    }
    if (options->oh != LOLY_AUTO &&
        (options->oh < 8 || options->oh > 14)) {
        snprintf(msg, 256, "encoder oh out of range (8..14)");
        return 0;
    }
    eff_oh = (options->oh != LOLY_AUTO) ? options->oh : 12;
    if (options->os != LOLY_AUTO &&
        (options->os < 0 || options->os > eff_oh)) {
        snprintf(msg, 256, "encoder os out of range (0..oh)");
        return 0;
    }
    if (options->fba != LOLY_AUTO &&
        (options->fba < 0 || options->fba > 4096)) {
        snprintf(msg, 256, "encoder fba out of range (0..4096)");
        return 0;
    }
    if (options->fbb != LOLY_AUTO &&
        (options->fbb < 0 || options->fbb > 4096)) {
        snprintf(msg, 256, "encoder fbb out of range (0..4096)");
        return 0;
    }
    return 1;
}

static uint64_t preset_block_bytes(int level)
{
    switch (level) {
    case 1:
        return 16u * ENC_MIB;
    case 2:
        return 32u * ENC_MIB;
    case 4:
        return 64u * ENC_MIB;
    case 5:
        return 128u * ENC_MIB;
    case 3:
    default:
        return 32u * ENC_MIB;
    }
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

/*
 * Pack the 9-byte settings header (mtt0, single stream, ldmf off, gm=0,
 * default v22c4b model parameters and cm=1 decoder variant).
 */
static void build_settings_header(uint8_t hdr[9], uint32_t dict_units,
                                  uint32_t blockbyte)
{
    uint32_t w0 = 4u | (4u << 4) | (8u << 8) | (4u << 12) | (8u << 16) |
                  (2u << 20) | (4u << 23) | (3u << 26) | (1u << 29) |
                  (1u << 30);
    uint32_t w1 = 0x1Fu | ((dict_units & 0x7Fu) << 13) |
                  ((blockbyte & 0xFFu) << 24);

    put_le32(hdr, w0);
    put_le32(hdr + 4u, w1);
    hdr[8] = 0u; /* ldmf=0, gm=0 */
}

loly_status_t loly_encode(const loly_input_t *input,
                          const loly_sink_t *sink,
                          const loly_enc_options_t *options,
                          loly_codec_stats_t *stats,
                          loly_error_t *error)
{
    char msg[256];
    uint8_t *buf = NULL;
    size_t len = 0u;
    int allocated = 0;
    loly_status_t st = LOLY_OK;
    lolz_ctx c;
    uint64_t start_us;
    uint64_t elapsed;
    uint64_t in_bytes = 0u;
    uint64_t blocks_done = 0u;

    uint64_t desired_block;
    uint64_t block_target;
    uint64_t nchunks;
    uint64_t dict_units;
    uint64_t max_chunk;
    uint32_t blockbyte;
    uint32_t a16;

    uint16_t *model = NULL;
    lolz_enc_hdr_state hs;
    lolz_enc_evvec ev;
    uint8_t *Hbuf = NULL;
    size_t Hlen = 0u;
    uint64_t i;
    uint8_t hdr9[9];
    uint8_t a16buf[2];
    uint8_t vbuf[4];
    uint8_t lbuf[4];
    uint8_t term[4];

    enc_set_error(error, LOLY_OK, "");
    if (!validate_encode_args(input, sink, options, stats, msg)) {
        enc_set_error(error, LOLY_ERR_USAGE, msg);
        return LOLY_ERR_USAGE;
    }
    start_us = enc_now_us();
    lolz_err_init(&c);
    c.in = NULL;
    c.in_len = 0u;
    lolz_out_init(&c, sink->write, sink->user_data, 0, 0u,
                  options->progress, options->progress_user);
    lolz_enc_evvec_init(&ev);

    if (!lolz_progress(&c, LOLY_STAGE_INPUT)) {
        goto done;
    }
    if (!lolz_input_load(input, &buf, &len, &allocated, &st, msg)) {
        enc_fill_stats(stats, 0u, 0u, 0u, enc_now_us() - start_us);
        enc_set_error(error, st, msg);
        lolz_input_free(buf, allocated);
        return st;
    }
    c.in = buf;
    c.in_len = len;
    in_bytes = (uint64_t)len;
    if (!lolz_progress(&c, LOLY_STAGE_INPUT)) {
        goto done;
    }

    /* Choose safe header parameters: raw blocks capped at 8 MiB (2 MiB
     * units) and dictionary units covering the input in 16 MiB units. */
    if (options->block_size != 0u) {
        desired_block = options->block_size;
    } else {
        int level = (options->level == LOLY_AUTO) ? 3 : options->level;
        desired_block = preset_block_bytes(level);
    }
    if (desired_block > ENC_MAX_RAW_BLOCK) {
        desired_block = ENC_MAX_RAW_BLOCK;
    }
    desired_block = (desired_block / ENC_TWO_MIB) * ENC_TWO_MIB;
    if (desired_block < ENC_TWO_MIB) {
        desired_block = ENC_TWO_MIB;
    }
    if (len == 0u) {
        blockbyte = 0u;
        block_target = ENC_TWO_MIB;
        nchunks = 0u;
        max_chunk = 0u;
    } else {
        uint64_t need_units =
            ((uint64_t)len + ((uint64_t)ENC_TWO_MIB - 1u)) /
            (uint64_t)ENC_TWO_MIB;
        uint64_t max_units = desired_block / (uint64_t)ENC_TWO_MIB;
        uint64_t units = (need_units < max_units) ? need_units : max_units;
        if (units < 1u) {
            units = 1u;
        }
        if (units > 255u) {
            units = 255u;
        }
        blockbyte = (uint32_t)(units - 1u);
        block_target = units * (uint64_t)ENC_TWO_MIB;
        nchunks = ((uint64_t)len + block_target - 1u) / block_target;
        max_chunk = ((uint64_t)len < block_target) ?
                        (uint64_t)len : block_target;
    }
    if (len == 0u) {
        dict_units = 1u;
    } else {
        dict_units = ((uint64_t)len + (16u * ENC_MIB - 1u)) /
                     (16u * ENC_MIB);
        if (dict_units < 1u) {
            dict_units = 1u;
        }
        if (dict_units > 127u) {
            dict_units = 127u;
        }
    }
    a16 = (uint32_t)((max_chunk + 0xFFFFu) >> 16);
    if (a16 < 1u) {
        a16 = 1u;
    }
    if (a16 > 0xFFFFu || nchunks > 0xFFFFFFFFu) {
        lolz_fail(&c, LOLY_ERR_FILE, "input too large for raw stream");
        goto done;
    }
    build_settings_header(hdr9, (uint32_t)dict_units, blockbyte);
    if (!lolz_progress(&c, LOLY_STAGE_HEADER)) {
        goto done;
    }

    model = (uint16_t *)malloc((size_t)LOLZ_ENC_HDR_MODEL_WORDS *
                               sizeof(uint16_t));
    if (model == NULL) {
        lolz_fail(&c, LOLY_ERR_INTERNAL, "out of memory");
        goto done;
    }
    lolz_enc_hdr_model_init(model);
    lolz_enc_hdr_state_init(&hs, model);

    for (i = 0u; i < nchunks; i++) {
        uint64_t off = i * block_target;
        uint64_t remain = (uint64_t)len - off;
        uint32_t clen = (uint32_t)((remain < block_target) ?
                                       remain : block_target);
        lolz_enc_hdr_chunk(&ev, &hs, 0x3Fu, clen, 0u, 0u);
        if (ev.failed) {
            lolz_fail(&c, LOLY_ERR_INTERNAL, "chunk header event failed");
            goto done;
        }
        if ((i & 63u) == 63u && !lolz_progress(&c, LOLY_STAGE_ENCODE)) {
            goto done;
        }
    }
    /* Explicit end-of-block chunk marker: type 0x3f, length 0. */
    lolz_enc_hdr_chunk(&ev, &hs, 0x3Fu, 0u, 0u, 0u);
    if (ev.failed) {
        lolz_fail(&c, LOLY_ERR_INTERNAL, "chunk header event failed");
        goto done;
    }
    Hlen = lolz_enc_rans_flush(&ev, &Hbuf);
    if (Hbuf == NULL || Hlen == 0u || Hlen > 0xFFFFFFFFu) {
        lolz_fail(&c, LOLY_ERR_INTERNAL, "H stream rANS flush failed");
        goto done;
    }
    if (!lolz_progress(&c, LOLY_STAGE_ENCODE)) {
        goto done;
    }

    /* Emit settings, stream header [u16 A16][u32 V][V H], data records,
     * and the u32 0 terminator. */
    put_le16(a16buf, a16);
    put_le32(vbuf, (uint32_t)Hlen);
    if (!lolz_out_bytes(&c, hdr9, 9u) ||
        !lolz_out_bytes(&c, a16buf, 2u) ||
        !lolz_out_bytes(&c, vbuf, 4u) ||
        !lolz_out_bytes(&c, Hbuf, Hlen)) {
        goto done;
    }
    for (i = 0u; i < nchunks; i++) {
        uint64_t off = i * block_target;
        uint64_t remain = (uint64_t)len - off;
        size_t clen = (size_t)((remain < block_target) ?
                                   remain : block_target);
        size_t done = 0u;
        put_le32(lbuf, (uint32_t)clen);
        if (!lolz_out_bytes(&c, lbuf, 4u)) {
            goto done;
        }
        while (done < clen) {
            size_t take = clen - done;
            if (take > (size_t)(1024u * 1024u)) {
                take = (size_t)(1024u * 1024u);
            }
            if (!lolz_out_bytes(&c, buf + (size_t)off + done, take)) {
                goto done;
            }
            done += take;
            if (done < clen &&
                !lolz_progress(&c, LOLY_STAGE_ENCODE)) {
                goto done;
            }
        }
        blocks_done++;
        if (!lolz_progress(&c, LOLY_STAGE_ENCODE)) {
            goto done;
        }
    }
    put_le32(term, 0u);
    if (!lolz_out_bytes(&c, term, 4u)) {
        goto done;
    }
    if (!lolz_progress(&c, LOLY_STAGE_OUTPUT)) {
        goto done;
    }
    if (!lolz_out_flush(&c)) {
        goto done;
    }
    if (!lolz_progress(&c, LOLY_STAGE_DONE)) {
        goto done;
    }
    elapsed = enc_now_us() - start_us;
    enc_fill_stats(stats, in_bytes, c.out_total, blocks_done, elapsed);
    lolz_enc_evvec_free(&ev);
    free(Hbuf);
    free(model);
    lolz_input_free(buf, allocated);
    enc_set_error(error, LOLY_OK, "");
    return LOLY_OK;

done:
    elapsed = enc_now_us() - start_us;
    enc_fill_stats(stats, in_bytes, c.out_total, blocks_done, elapsed);
    if (c.failed) {
        st = c.status;
        enc_set_error(error, c.status, c.err);
    } else {
        st = LOLY_ERR_INTERNAL;
        enc_set_error(error, LOLY_ERR_INTERNAL, "encode failed");
    }
    lolz_enc_evvec_free(&ev);
    free(Hbuf);
    free(model);
    lolz_input_free(buf, allocated);
    return st;
}
