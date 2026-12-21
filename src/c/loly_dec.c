#define _POSIX_C_SOURCE 200809L
/* loly_dec.c -- C ABI entry points: loly_decode, loly_inspect and identity. */
#include "loly_dec.h"
#include "lolz_common.h"
#include "lolz_framing.h"
#include "lolz_lz.h"
#include "lolz_tables.h"

#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static uint64_t now_us(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0u;
    }
    return (uint64_t)ts.tv_sec * 1000000u + (uint64_t)ts.tv_nsec / 1000u;
}

static void clear_error(loly_error_t *error)
{
    if (error != NULL) {
        error->status = (loly_u32)LOLY_OK;
        error->code = 0u;
        error->message[0] = '\0';
    }
}

static void set_error(loly_error_t *error, loly_status_t st, const char *msg)
{
    if (error != NULL) {
        error->status = (loly_u32)st;
        error->code = 0u;
        if (msg == NULL) {
            error->message[0] = '\0';
        } else {
            strncpy(error->message, msg, sizeof(error->message) - 1u);
            error->message[sizeof(error->message) - 1u] = '\0';
        }
    }
}

static void fill_stats_base(loly_codec_stats_t *stats, uint64_t in_bytes,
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

static int validate_decode_args(const loly_input_t *input,
                                const loly_sink_t *sink,
                                const loly_dec_options_t *options,
                                loly_codec_stats_t *stats, char *msg)
{
    if (!lolz_input_validate(input, msg)) {
        return 0;
    }
    if (options == NULL) {
        snprintf(msg, 256, "decoder options are NULL");
        return 0;
    }
    if (options->struct_size != (loly_u32)sizeof(loly_dec_options_t)) {
        snprintf(msg, 256, "decoder options struct_size mismatch");
        return 0;
    }
    if ((options->flags & ~(loly_u32)LOLY_DEC_F_TEST_ONLY) != 0u) {
        snprintf(msg, 256, "unsupported decoder flags");
        return 0;
    }
    if (options->reserved[0] != 0u || options->reserved[1] != 0u ||
        options->reserved[2] != 0u) {
        snprintf(msg, 256, "decoder options reserved fields must be zero");
        return 0;
    }
    if (sink != NULL) {
        if (sink->struct_size != (loly_u32)sizeof(loly_sink_t)) {
            snprintf(msg, 256, "sink struct_size mismatch");
            return 0;
        }
        if (sink->reserved != 0u) {
            snprintf(msg, 256, "sink reserved field must be zero");
            return 0;
        }
    }
    if ((options->flags & (loly_u32)LOLY_DEC_F_TEST_ONLY) == 0u) {
        if (sink == NULL || sink->write == NULL) {
            snprintf(msg, 256, "output sink is required");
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
    return 1;
}

static int decode_mtt0(lolz_ctx *c, const lolz_params *p,
                       const lolz_templates *tpl, uint64_t block_size,
                       loly_codec_stats_t *stats_unused)
{
    const uint8_t *in = c->in;
    size_t n = c->in_len;
    size_t pos = 9u;
    int S = p->mt;
    int t;
    lolz_dec_state *states;
    uint32_t *A16;
    int inited = 0;
    int ret = 0;
    uint64_t idx;
    (void)stats_unused;

    states = (lolz_dec_state *)calloc((size_t)S, sizeof(lolz_dec_state));
    A16 = (uint32_t *)calloc((size_t)S, sizeof(uint32_t));
    if (states == NULL || A16 == NULL) {
        free(states);
        free(A16);
        lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        return 0;
    }
    for (t = 0; t < S; t++) {
        const uint8_t *blob = NULL;
        size_t blob_len = 0u;
        uint32_t V;
        const uint8_t *H;
        uint32_t a16;
        if (p->ldmf) {
            uint32_t N;
            if (pos + 4u > n) {
                lolz_fail(c, LOLY_ERR_FILE, "truncated blob length");
                goto done;
            }
            N = lolz_le32(in + pos);
            pos += 4u;
            if ((size_t)N > n - pos) {
                lolz_fail(c, LOLY_ERR_FILE, "truncated blob");
                goto done;
            }
            blob = in + pos;
            blob_len = (size_t)N;
            pos += (size_t)N;
        }
        if (pos + 6u > n) {
            lolz_fail(c, LOLY_ERR_FILE, "truncated stream header");
            goto done;
        }
        a16 = lolz_le16(in + pos);
        V = lolz_le32(in + pos + 2u);
        pos += 6u;
        if ((size_t)V > n - pos) {
            lolz_fail(c, LOLY_ERR_FILE, "truncated H stream");
            goto done;
        }
        H = in + pos;
        pos += (size_t)V;
        A16[t] = a16;
        if (!lolz_state_init(&states[t], p, tpl, c)) {
            goto done;
        }
        inited++;
        if (!lolz_state_start_hdr(&states[t], H, (size_t)V, c)) {
            goto done;
        }
        if (p->ldmf) {
            if (!lolz_state_init_ldmf(&states[t], blob, blob_len, c)) {
                goto done;
            }
        }
    }
    idx = 0u;
    while (1) {
        uint32_t L;
        const uint8_t *rec;
        uint32_t th;
        if (pos + 4u > n) {
            size_t rem = n - pos;
            size_t k;
            int ok = 1;
            if (!(idx > 0u && rem >= 1u && rem <= 3u)) {
                ok = 0;
            } else {
                for (k = 0; k < rem; k++) {
                    if (in[pos + k] != 0u) {
                        ok = 0;
                    }
                }
            }
            if (ok) {
                break;
            }
            lolz_fail(c, LOLY_ERR_FILE, "truncated stream terminator");
            goto done;
        }
        L = lolz_le32(in + pos);
        pos += 4u;
        if (L == 0u) {
            break;
        }
        if ((size_t)L > n - pos) {
            lolz_fail(c, LOLY_ERR_FILE, "truncated data record");
            goto done;
        }
        rec = in + pos;
        pos += (size_t)L;
        th = (uint32_t)(idx % (uint64_t)S);
        if ((uint64_t)L > ((uint64_t)A16[th] << 16)) {
            lolz_fail(c, LOLY_ERR_FILE, "data record exceeds thread buffer");
            goto done;
        }
        if (!lolz_decode_block(&states[th], rec, (size_t)L, block_size, c)) {
            goto done;
        }
        idx++;
        if (!lolz_progress(c, LOLY_STAGE_DECODE)) {
            goto done;
        }
    }
    ret = 1;
done:
    for (t = 0; t < inited; t++) {
        lolz_state_free(&states[t]);
    }
    free(states);
    free(A16);
    return ret;
}

static int decode_mtt1(lolz_ctx *c, const lolz_params *p,
                       const lolz_templates *tpl, uint64_t block_size)
{
    const uint8_t *in = c->in;
    size_t n = c->in_len;
    size_t pos = 9u;
    if (pos + 2u > n) {
        return lolz_fail(c, LOLY_ERR_FILE, "truncated mtt1 global A");
    }
    pos += 2u;
    while (1) {
        uint32_t V;
        const uint8_t *H;
        uint32_t L;
        const uint8_t *rec;
        lolz_dec_state st;
        if (pos + 4u > n) {
            break;
        }
        V = lolz_le32(in + pos);
        pos += 4u;
        if (V == 0u) {
            break;
        }
        if ((size_t)V > n - pos) {
            return lolz_fail(c, LOLY_ERR_FILE, "truncated mtt1 H");
        }
        H = in + pos;
        pos += (size_t)V;
        if (pos + 4u > n) {
            return lolz_fail(c, LOLY_ERR_FILE, "truncated mtt1 L");
        }
        L = lolz_le32(in + pos);
        pos += 4u;
        if ((size_t)L > n - pos) {
            return lolz_fail(c, LOLY_ERR_FILE, "truncated mtt1 data");
        }
        rec = in + pos;
        pos += (size_t)L;
        if (!lolz_state_init(&st, p, tpl, c)) {
            return 0;
        }
        if (!lolz_state_start_hdr(&st, H, (size_t)V, c)) {
            lolz_state_free(&st);
            return 0;
        }
        if (!lolz_decode_block(&st, rec, (size_t)L, block_size, c)) {
            lolz_state_free(&st);
            return 0;
        }
        lolz_state_free(&st);
        if (!lolz_progress(c, LOLY_STAGE_DECODE)) {
            return 0;
        }
    }
    return 1;
}

const char *loly_codec_version(void)
{
    return "0.1.0";
}

loly_u32 loly_codec_capabilities(void)
{
    return (loly_u32)(LOLY_CAP_DECODE | LOLY_CAP_INSPECT);
}

loly_status_t loly_decode(const loly_input_t *input,
                          const loly_sink_t *sink,
                          const loly_dec_options_t *options,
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
    lolz_params params;
    lolz_templates tpl;
    uint64_t block_size;
    int test_only;

    clear_error(error);
    if (!validate_decode_args(input, sink, options, stats, msg)) {
        set_error(error, LOLY_ERR_USAGE, msg);
        return LOLY_ERR_USAGE;
    }
    start_us = now_us();
    test_only = ((options->flags & (loly_u32)LOLY_DEC_F_TEST_ONLY) != 0u);
    lolz_err_init(&c);
    c.in = NULL;
    c.in_len = 0u;
    lolz_out_init(&c, sink != NULL ? sink->write : NULL,
                  sink != NULL ? sink->user_data : NULL, test_only,
                  (uint64_t)options->max_output, options->progress,
                  options->progress_user);
    if (!lolz_progress(&c, LOLY_STAGE_INPUT)) {
        set_error(error, c.status, c.err);
        fill_stats_base(stats, 0u, 0u, 0u, now_us() - start_us);
        return c.status;
    }
    if (!lolz_input_load(input, &buf, &len, &allocated, &st, msg)) {
        fill_stats_base(stats, 0u, 0u, 0u, now_us() - start_us);
        set_error(error, st, msg);
        return st;
    }
    c.in = buf;
    c.in_len = len;
    if (!lolz_progress(&c, LOLY_STAGE_INPUT)) {
        goto fail;
    }
    if (len < 9u) {
        lolz_fail(&c, LOLY_ERR_FILE, "stream too short");
        goto fail;
    }
    lolz_parse_settings(buf, &params);
    if (!lolz_settings_validate(&params, msg)) {
        lolz_fail(&c, LOLY_ERR_FILE, "%s", msg);
        goto fail;
    }
    if (!lolz_progress(&c, LOLY_STAGE_HEADER)) {
        goto fail;
    }
    if (!lolz_templates_build(&tpl, &c)) {
        goto fail;
    }
    block_size = lolz_block_size(&params);
    if (!lolz_progress(&c, LOLY_STAGE_DECODE)) {
        lolz_templates_free(&tpl);
        goto fail;
    }
    if (params.mtt == 0) {
        if (!decode_mtt0(&c, &params, &tpl, block_size, stats)) {
            lolz_templates_free(&tpl);
            goto fail;
        }
    } else {
        if (!decode_mtt1(&c, &params, &tpl, block_size)) {
            lolz_templates_free(&tpl);
            goto fail;
        }
    }
    lolz_templates_free(&tpl);
    if (!lolz_out_flush(&c)) {
        goto fail;
    }
    if (!lolz_progress(&c, LOLY_STAGE_DONE)) {
        goto fail;
    }
    elapsed = now_us() - start_us;
    fill_stats_base(stats, len, c.out_total, c.blocks, elapsed);
    lolz_input_free(buf, allocated);
    clear_error(error);
    return LOLY_OK;

fail:
    elapsed = now_us() - start_us;
    fill_stats_base(stats, len, c.out_total, c.blocks, elapsed);
    if (c.failed) {
        set_error(error, c.status, c.err);
        st = c.status;
    } else {
        set_error(error, LOLY_ERR_INTERNAL, "decode failed");
        st = LOLY_ERR_INTERNAL;
    }
    lolz_input_free(buf, allocated);
    return st;
}

loly_status_t loly_inspect(const loly_input_t *input,
                           loly_stream_info_t *info,
                           loly_error_t *error)
{
    char msg[256];
    uint8_t *buf = NULL;
    size_t len = 0u;
    int allocated = 0;
    loly_status_t st = LOLY_OK;
    lolz_params p;
    uint64_t dict_size;
    uint64_t block_size;

    clear_error(error);
    if (info == NULL) {
        set_error(error, LOLY_ERR_USAGE, "stream info is NULL");
        return LOLY_ERR_USAGE;
    }
    if (info->struct_size != (loly_u32)sizeof(loly_stream_info_t)) {
        set_error(error, LOLY_ERR_USAGE, "stream info struct_size mismatch");
        return LOLY_ERR_USAGE;
    }
    if (!lolz_input_validate(input, msg)) {
        set_error(error, LOLY_ERR_USAGE, msg);
        return LOLY_ERR_USAGE;
    }
    if (!lolz_input_load(input, &buf, &len, &allocated, &st, msg)) {
        set_error(error, st, msg);
        return st;
    }
    if (len < 9u) {
        set_error(error, LOLY_ERR_FILE, "stream too short");
        lolz_input_free(buf, allocated);
        return LOLY_ERR_FILE;
    }
    lolz_parse_settings(buf, &p);
    if (!lolz_settings_validate(&p, msg)) {
        set_error(error, LOLY_ERR_FILE, msg);
        lolz_input_free(buf, allocated);
        return LOLY_ERR_FILE;
    }
    dict_size = ((uint64_t)(p.dict & 0x7F)) << 24;
    block_size = lolz_block_size(&p);
    info->format_version = 22u;
    info->original_size = 0u;
    info->stored_bytes = (loly_u64)len;
    info->block_size = (loly_u64)block_size;
    info->dict_size = (loly_u64)dict_size;
    info->flags = 0u;
    info->ldmf = (loly_u32)(p.ldmf ? 1 : 0);
    info->lmode = (loly_u32)(p.mtt ? 1 : 0);
    info->threads = (loly_u32)p.mt;
    snprintf(info->preview, sizeof(info->preview),
             "lolz v22c4b: dict=%lluM block=%lluM ldmf=%s mode=%d threads=%d "
             "cm=%d gm=%d",
             (unsigned long long)(dict_size >> 20),
             (unsigned long long)(block_size >> 20),
             p.ldmf ? "on" : "off", p.mtt ? 1 : 0, p.mt, p.cm, p.gm);
    info->preview[sizeof(info->preview) - 1u] = '\0';
    lolz_input_free(buf, allocated);
    clear_error(error);
    return LOLY_OK;
}

loly_status_t loly_encode(const loly_input_t *input,
                          const loly_sink_t *sink,
                          const loly_enc_options_t *options,
                          loly_codec_stats_t *stats,
                          loly_error_t *error)
{
    (void)input;
    (void)sink;
    (void)options;
    (void)stats;
    set_error(error, LOLY_ERR_NOT_IMPLEMENTED,
              "encoder not implemented yet");
    return LOLY_ERR_NOT_IMPLEMENTED;
}
