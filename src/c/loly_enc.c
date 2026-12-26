#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif
/*
 * loly_enc.c -- loly_encode: compressing lolz v22c4b encoder.
 *
 * Algorithm: type-0 chunks with
 * literals + greedy LZ tokens (classes 1, 2, 3, 4..10, 12..15), history MTF /
 * ring simulation, cm=0/cm=1 context mixing, forward model updates with event
 * recording and backward rANS encoding, chunk-header H stream, raw type-0x3f
 * fallback with model/history rollback, and mtt0/mtt1 stream framing.
 *
 * The CLI/ABI options map to concrete stream settings:
 *   - --level selects presets for dictionary, block size and parser paths;
 *   - --dict caps the encoded dictionary window (16 MiB units);
 *   - --block-size controls the block/record layout (2 MiB units);
 *   - --lmode 0 emits mtt0 shared-stream blocks, 1 emits mtt1 independent
 *     blocks;
 *   - --parser-paths maps to the greedy matchfinder hash-chain depth
 *     (16 steps per path, capped at 1024);
 *   - --detect=on selects per-chunk candidate chunk types (type-0, o1
 *     12..15, raw 1..4 / DXT 5..7 special models) and picks the smallest
 *     coded/raw payload conservatively; --detect=off forces type-0/raw;
 *   - --oh/--os, --fba/--fbb map to parser/chunk settings; --threads
 *     (0 = auto, 1..256 capped to 16) drives real workers: mtt0 splits
 *     into per-thread streams (mt in header, round-major records) and
 *     mtt1 encodes independent blocks in parallel; ldmf is implemented
 *     for mtt0 (per-thread blob + long-distance spans; mtt1 forces it off);
 *   - --ldmf=on|off selects the ldmf bit/blob/spans; --ldmf-min-len maps to
 *     minimum match length 1<<N; --ldmf-memory scales the finder hash budget;
 *     --ldmf-parser selects finder grid density (clamped by memory).
 *   - Internal env hooks (LOLY_ENC_FORCE_TYPE/FORCE_AUX/GM/DMX/DMY/
 *     BM/BC/BLL/BLR/BLO/MATCH_MIN/NO_LZ/NO_RAW_FALLBACK/CHUNK_MAX/PARSER/
 *     CHAIN/MATCH_LENS) exist only for verification; library builds
 *     (-DLOLY_NO_ENV_HOOKS) do not have them.
 * cm defaults to 1 for the CLI; the internal stream encoder also supports
 * cm=0 (exercised by the codec test harness).
 */
#include "loly_dec.h"
#include "lolz_common.h"
#include "lolz_enc_parser.h"
#include "lolz_enc_rolz.h"
#include "lolz_enc_stream.h"
#include "lolz_port.h"

#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

#define ENC_MIB ((uint64_t)1024u * 1024u)
#define ENC_MIN_DICT_BYTES (16u * ENC_MIB)
#define ENC_MAX_DICT_BYTES (2032u * ENC_MIB)
#define ENC_MIN_BLOCK_BYTES (2u * ENC_MIB)
#define ENC_MAX_BLOCK_BYTES (512u * ENC_MIB)
#define ENC_TWO_MIB (2u * 1024u * 1024u)
#define ENC_CHUNK_MAX (2u * 1024u * 1024u)

#define ENC_CHUNK_LEVEL1 (256u * 1024u)
#define ENC_CHUNK_LEVEL2 (512u * 1024u)

typedef struct enc_preset {
    uint64_t dict_bytes;
    uint64_t block_bytes;
    int parser_paths;
    int ldmf;
    int ldmf_parser;
    int parser_mode;
    uint32_t max_chain;
    uint32_t chunk_max;
} enc_preset;

/* Inputs from this size on are encoded without holding them in memory. */
#define LOLZ_ENC_STREAM_MIN ((uint64_t)256u << 20)

static uint64_t enc_stream_min(void)
{
#ifndef LOLY_NO_ENV_HOOKS
    const char *v = getenv("LOLY_ENC_STREAM"); /* tests: 0 never, 1 always */
    if (v != NULL && *v != '\0') {
        return (atoi(v) != 0) ? 0u : UINT64_MAX;
    }
#endif
    return LOLZ_ENC_STREAM_MIN;
}

static const enc_preset enc_presets[5] = {
    /* level 1: greedy, fast hash chain, small chunks */
    { 16u * ENC_MIB, 16u * ENC_MIB, 1, 0, 0,
      LOLZ_ENC_PARSER_GREEDY, 16u, ENC_CHUNK_LEVEL1 },
    /* level 2: lazy lookahead */
    { 32u * ENC_MIB, 32u * ENC_MIB, 2, 0, 0,
      LOLZ_ENC_PARSER_LAZY, 32u, ENC_CHUNK_LEVEL2 },
    /* level 3 (default): auto greedy/optimal, tt=4, chain=64 */
    { 64u * ENC_MIB, 32u * ENC_MIB, 4, 1, 0,
      LOLZ_ENC_PARSER_AUTO, 64u, ENC_CHUNK_MAX },
    /* level 4: auto, tt=8, chain=128 */
    { 256u * ENC_MIB, 64u * ENC_MIB, 8, 1, 1,
      LOLZ_ENC_PARSER_AUTO, 128u, ENC_CHUNK_MAX },
    /* level 5: auto, tt=16, chain=192 */
    { 1024u * ENC_MIB, 128u * ENC_MIB, 16, 1, 2,
      LOLZ_ENC_PARSER_AUTO, 192u, ENC_CHUNK_MAX }
};

static uint64_t enc_now_us(void)
{
    return lolz_mono_us();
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
    if ((options->flags & ~(loly_u32)LOLY_ENC_F_ROLZ) != 0u) {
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
    if (options->threads != LOLY_AUTO &&
        (options->threads < 0 || options->threads > 256)) {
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

static int resolve_enc_cfg(const loly_enc_options_t *options, size_t len,
                           lolz_enc_cfg *cfg)
{
    int level = (options->level == LOLY_AUTO) ? 3 : options->level;
    const enc_preset *ps = &enc_presets[level - 1];
    uint64_t dict_bytes = (options->dict_size != 0u) ? options->dict_size
                                                      : ps->dict_bytes;
    uint64_t block_bytes = (options->block_size != 0u) ? options->block_size
                                                        : ps->block_bytes;
    int parser_paths = (options->parser_paths != LOLY_AUTO) ?
                           options->parser_paths : ps->parser_paths;
    int lmode = (options->lmode != LOLY_AUTO) ? options->lmode : 0;
    int ldmf = (options->ldmf != LOLY_AUTO) ? options->ldmf : ps->ldmf;
    int ldmf_min_exp = (options->ldmf_min_len != LOLY_AUTO) ?
                           options->ldmf_min_len : 8;
    int ldmf_memory = (options->ldmf_memory != LOLY_AUTO) ?
                          options->ldmf_memory : 1;
    int ldmf_parser = (options->ldmf_parser != LOLY_AUTO) ?
                          options->ldmf_parser : ps->ldmf_parser;
    int oh = (options->oh != LOLY_AUTO) ? options->oh : 12;
    int os_exp = (options->os != LOLY_AUTO) ? options->os : 8;
    int fba = (options->fba != LOLY_AUTO) ? options->fba :
              ((options->fbb != LOLY_AUTO) ? 0 : 256);
    int fbb = (options->fbb != LOLY_AUTO) ? options->fbb : 0;
    uint32_t long_skip;
    int parser_mode = ps->parser_mode;
    uint32_t max_chain = ps->max_chain;
    uint32_t chunk_max = ps->chunk_max;
    uint64_t dict_units;
    uint64_t block_units;

    if (len == 0u) {
        dict_units = 1u;
        block_units = 1u;
    } else {
        uint64_t need_dict = ((uint64_t)len + (16u * ENC_MIB - 1u)) /
                             (16u * ENC_MIB);
        uint64_t max_dict = dict_bytes / (16u * ENC_MIB);
        if (need_dict < 1u) {
            need_dict = 1u;
        }
        if (max_dict < 1u) {
            max_dict = 1u;
        }
        if (max_dict > 127u) {
            max_dict = 127u;
        }
        dict_units = (need_dict < max_dict) ? need_dict : max_dict;
        if (dict_units < 1u) {
            dict_units = 1u;
        }
        if (dict_units > 127u) {
            dict_units = 127u;
        }

        {
            uint64_t need_block = ((uint64_t)len + (ENC_TWO_MIB - 1u)) /
                                  ENC_TWO_MIB;
            uint64_t max_block = block_bytes / ENC_TWO_MIB;
            if (need_block < 1u) {
                need_block = 1u;
            }
            if (max_block < 1u) {
                max_block = 1u;
            }
            if (max_block > 255u) {
                max_block = 255u;
            }
            block_units = (need_block < max_block) ? need_block : max_block;
            if (block_units < 1u) {
                block_units = 1u;
            }
            if (block_units > 255u) {
                block_units = 255u;
            }
        }
    }
    /* Original mtt0 validation: block size <= dictionary/2 (blockbyte <=
     * 4*dict_units - 1).  Larger blocks are rejected/mis-decoded by the
     * original decoder; apply the same cap here. */
    if (lmode == 0 && block_units > 4u * dict_units) {
        block_units = 4u * dict_units;
    }
    /* mtt1: a block larger than the dictionary makes the original decoder
     * write wrong data (block units are 2 MiB, dictionary units 16 MiB). */
    if (lmode == 1 && block_units > 8u * dict_units) {
        block_units = 8u * dict_units;
    }
    if (os_exp > oh) {
        os_exp = oh;
    }
    if (os_exp < 0) {
        os_exp = 0;
    }
    if (oh < 8) {
        oh = 8;
    }
    if (oh > 14) {
        oh = 14;
    }
    long_skip = (uint32_t)((fbb > fba) ? fbb : fba);
    if (ldmf_min_exp < 5) {
        ldmf_min_exp = 5;
    }
    if (ldmf_min_exp > 12) {
        ldmf_min_exp = 12;
    }
    if (ldmf_memory < 0) {
        ldmf_memory = 0;
    }
    if (ldmf_memory > 9) {
        ldmf_memory = 9;
    }
    if (ldmf_parser < 0) {
        ldmf_parser = 0;
    }
    if (ldmf_parser > 2) {
        ldmf_parser = 2;
    }
    if (lmode == 1) {
        /* mtt1 independent blocks have no ldmf init path; forces ldmf off. */
        ldmf = 0;
    }
    cfg->cm = 1;
    cfg->dict_field = (uint32_t)dict_units;
    cfg->blockbyte = (uint32_t)(block_units - 1u);
    cfg->max_chain = max_chain;
    cfg->parser_mode = parser_mode;
    cfg->parser_paths = (uint32_t)parser_paths;
    cfg->parser_oh = (uint32_t)oh;
    cfg->parser_os = (uint32_t)os_exp;
    cfg->parser_long_skip = long_skip;
    cfg->parser_short_lens = 0;
    cfg->short_rep = 1;
    cfg->chunk_max = chunk_max;
    cfg->raw_fallback = 1;
    cfg->lmode = lmode;
    cfg->detect = (options->detect == 0) ? 0 : 1;
    /* Levels 4 and 5 with detection also try a segmented encode and keep
       it only when smaller (see lolz_enc_stream_encode). */
    cfg->screen = (cfg->detect && level >= 4) ? 1 : 0;
    /* The model-context candidate costs a third full pass and gains about
       0.05 %: only levels 4 and 5 run it. */
    cfg->model_pass = (level >= 4) ? 1 : 0;
    /* Raw graphics/sample models: run both record models and adapt which one
       is coded (X = 2), no warm-up.  About 4 % smaller on raw pictures than
       the fixed second model (X = 1), at about the same cost. */
    cfg->gm = 4;
    /* Raw picture/sample candidates with a detected row width.  Level 1 skips
       them: they cost up to 80 % more time there on pictures and audio. */
    cfg->raw_detect = (cfg->detect && level >= 2) ? 1 : 0;
    cfg->dmX = 0;
    cfg->dmY = 0;
    cfg->bm = 4;
    cfg->bc = 4;
    cfg->bll = 8;
    cfg->blr = 4;
    cfg->blo = 8;
    cfg->force_type = -1;
    cfg->force_aux = -1;
    cfg->match_min = -1;
    cfg->no_lz = 0;
    cfg->ldmf = ldmf ? 1 : 0;
    cfg->ldmf_min_len = (uint32_t)1u << (uint32_t)ldmf_min_exp;
    cfg->ldmf_memory = (uint32_t)ldmf_memory;
    cfg->ldmf_parser = (uint32_t)ldmf_parser;
    /* LOLY_AUTO (the default) is auto streams at levels 1-3, where speed
     * matters, and one stream at levels 4-5, where ratio does.  An explicit 1
     * is strictly serial: one stream and no helper threads at all. */
    cfg->threads = (options->threads == LOLY_AUTO) ? ((level <= 3) ? 0 : 1)
                                                   : options->threads;
    cfg->parallel = (options->threads != 1) ? 1 : 0;
    cfg->rolz_rd = ((options->flags & LOLY_ENC_F_ROLZ) != 0u)
                       ? LOLZ_ENC_ROLZ_RD : -1;
    /* Small inputs stay in memory.  Either way gives the same output. */
    cfg->stream = ((uint64_t)len >= enc_stream_min()) ? 1 : 0;
    /* Internal verification hooks (not part of the public CLI/ABI).  The
       libraries are built without them: a caller's environment must not
       change what they write. */
#ifndef LOLY_NO_ENV_HOOKS
    {
        const char *v;
        v = getenv("LOLY_ENC_FORCE_TYPE");
        if (v != NULL && *v != '\0') {
            cfg->force_type = atoi(v);
        }
        v = getenv("LOLY_ENC_FORCE_AUX");
        if (v != NULL && *v != '\0') {
            cfg->force_aux = atoi(v);
        }
        v = getenv("LOLY_ENC_GM");
        if (v != NULL && *v != '\0') {
            cfg->gm = atoi(v);
        }
        v = getenv("LOLY_ENC_DMX");
        if (v != NULL && *v != '\0') {
            cfg->dmX = atoi(v);
        }
        v = getenv("LOLY_ENC_DMY");
        if (v != NULL && *v != '\0') {
            cfg->dmY = atoi(v);
        }
        v = getenv("LOLY_ENC_BM");
        if (v != NULL && *v != '\0') {
            int x = atoi(v);
            cfg->bm = (x < 0) ? 0 : ((x > 6) ? 6 : x);
        }
        v = getenv("LOLY_ENC_BC");
        if (v != NULL && *v != '\0') {
            int x = atoi(v);
            cfg->bc = (x < 0) ? 0 : ((x > 6) ? 6 : x);
        }
        v = getenv("LOLY_ENC_BLL");
        if (v != NULL && *v != '\0') {
            int x = atoi(v);
            cfg->bll = (x < 0) ? 0 : ((x > 8) ? 8 : x);
        }
        v = getenv("LOLY_ENC_BLR");
        if (v != NULL && *v != '\0') {
            int x = atoi(v);
            cfg->blr = (x < 0) ? 0 : ((x > 6) ? 6 : x);
        }
        v = getenv("LOLY_ENC_BLO");
        if (v != NULL && *v != '\0') {
            int x = atoi(v);
            cfg->blo = (x < 0) ? 0 : ((x > 8) ? 8 : x);
        }
        v = getenv("LOLY_ENC_MATCH_MIN");
        if (v != NULL && *v != '\0') {
            cfg->match_min = atoi(v);
        }
        v = getenv("LOLY_ENC_NO_LZ");
        if (v != NULL && *v != '\0') {
            cfg->no_lz = atoi(v);
        }
        v = getenv("LOLY_ENC_NO_RAW_FALLBACK");
        if (v != NULL && *v != '\0') {
            cfg->raw_fallback = (atoi(v) == 0) ? 1 : 0;
        }
        v = getenv("LOLY_ENC_CHUNK_MAX");
        if (v != NULL && *v != '\0') {
            int cm = atoi(v);
            if (cm > 0) {
                cfg->chunk_max = (uint32_t)cm;
            }
        }
        v = getenv("LOLY_ENC_PARSER");
        if (v != NULL && *v != '\0') {
            int pm = atoi(v);
            if (pm >= 0 && pm <= 3) {
                cfg->parser_mode = pm;
            }
        }
        v = getenv("LOLY_ENC_CHAIN");
        if (v != NULL && *v != '\0') {
            int ch = atoi(v);
            if (ch >= 1 && ch <= 1024) {
                cfg->max_chain = (uint32_t)ch;
            }
        }
        v = getenv("LOLY_ENC_ROLZ_RD"); /* other history sizes, when on */
        if (v != NULL && *v != '\0' && cfg->rolz_rd >= 0) {
            int rd = atoi(v);
            if (rd >= 0 && rd <= 255) {
                cfg->rolz_rd = rd;
            }
        }
        v = getenv("LOLY_ENC_MATCH_LENS");
        if (v != NULL && *v != '\0') {
            cfg->parser_short_lens = (strcmp(v, "short") == 0) ? 1 : 0;
        }
    }
#endif
    return 1;
}

static int read_file_input(void *user, uint8_t *dst, size_t len)
{
    return lolz_input_file_read((lolz_input_file *)user, dst, len);
}

static int read_memory_input(void *user, uint8_t *dst, size_t len)
{
    const uint8_t **p = (const uint8_t **)user;
    memcpy(dst, *p, len);
    *p += len;
    return 1;
}

/*
 * Takes the input in and keeps one copy of it: per-stream buffers when the
 * settings split it, else one whole buffer.  A regular file is read straight
 * into the stream buffers; a pipe, or a file that changes under us, is loaded
 * whole, split, and the whole buffer released.
 */
static int load_source(const loly_input_t *input,
                       const loly_enc_options_t *options, lolz_enc_cfg *cfg,
                       lolz_enc_src *src, uint8_t **buf, int *allocated,
                       lolz_ctx *c, loly_status_t *st, char *msg)
{
    lolz_input_file file;
    size_t len = 0u;
    int regular = 0; /* a file whose size is known */

    if (lolz_input_file_open(input, &file)) {
        int r = 0;
        regular = 1;
        resolve_enc_cfg(options, file.len, cfg);
        lolz_enc_src_init(src, cfg, file.len);
        if (cfg->stream) {
            /* The file stays open and is read as the encoder goes. */
            r = lolz_enc_src_page(src, &file, c);
            if (r == 1 && !lolz_input_file_at_end(&src->file)) {
                /* longer than it said: take it whole, as below */
                src->paged = 0;
                free(src->sums);
                src->sums = NULL;
                r = 0;
            }
            if (r == 1) {
                return lolz_enc_src_map(src, cfg, c);
            }
        } else if (src->streams > 1) {
            r = lolz_enc_src_split(src, cfg, read_file_input, &file, c);
            if (r == 1 && !lolz_input_file_at_end(&file)) {
                lolz_enc_src_free(src);
                r = 0;
            }
        }
        if (!lolz_input_file_close(&file, r != 1) && r == 0) {
            snprintf(msg, 256, "failed to read input");
            *st = LOLY_ERR_FILE;
            return 0;
        }
        if (r != 0) {
            return r == 1;
        }
    }
    if (!regular &&
        (input->kind == LOLY_IN_FD || input->kind == LOLY_IN_FILE ||
         input->kind == LOLY_IN_PATH)) {
        /* length unknown: a large one goes to a temporary as it comes */
        lolz_tmp *spool = NULL;
        if (!lolz_enc_src_spool(input, enc_stream_min(), buf, &spool, &len,
                                st, msg)) {
            return 0;
        }
        *allocated = (*buf != NULL) ? 1 : 0;
        if (spool != NULL) {
            resolve_enc_cfg(options, len, cfg);
            lolz_enc_src_init(src, cfg, len);
            src->spool = spool;
            src->paged = 1;
            cfg->stream = 1;
            return lolz_enc_src_map(src, cfg, c);
        }
    } else if (!lolz_input_load(input, buf, &len, allocated, st, msg)) {
        return 0;
    }
    resolve_enc_cfg(options, len, cfg);
    lolz_enc_src_init(src, cfg, len);
    if (cfg->stream && !*allocated) {
        /* the caller's buffer serves every stream: no copies */
        src->data = *buf;
        return lolz_enc_src_map(src, cfg, c);
    }
    if (src->streams > 1) {
        const uint8_t *p = *buf;
        if (lolz_enc_src_split(src, cfg, read_memory_input, &p, c) != 1) {
            return 0;
        }
        lolz_input_free(*buf, *allocated);
        *buf = NULL;
        *allocated = 0;
    } else {
        src->data = *buf;
    }
    return 1;
}

loly_status_t loly_encode(const loly_input_t *input,
                          const loly_sink_t *sink,
                          const loly_enc_options_t *options,
                          loly_codec_stats_t *stats,
                          loly_error_t *error)
{
    char msg[256];
    uint8_t *buf = NULL;
    int allocated = 0;
    lolz_enc_src src;
    loly_status_t st = LOLY_OK;
    lolz_ctx c;
    lolz_enc_cfg cfg;
    uint64_t start_us;
    uint64_t elapsed;
    uint64_t in_bytes = 0u;
    uint64_t blocks_done = 0u;
    int ok;

    enc_set_error(error, LOLY_OK, "");
    memset(&src, 0, sizeof(src));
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
    lolz_progress_set_total(&c, lolz_input_size_hint(input));

    if (!lolz_progress(&c, LOLY_STAGE_INPUT)) {
        goto done;
    }
    if (!load_source(input, options, &cfg, &src, &buf, &allocated, &c, &st,
                     msg)) {
        if (c.failed) {
            goto done;
        }
        enc_fill_stats(stats, 0u, 0u, 0u, enc_now_us() - start_us);
        enc_set_error(error, st, msg);
        lolz_input_free(buf, allocated);
        return st;
    }
    c.in_len = src.len;
    in_bytes = (uint64_t)src.len;
    lolz_progress_set_total(&c, in_bytes);
    if (!lolz_progress(&c, LOLY_STAGE_INPUT)) {
        goto done;
    }
    ok = lolz_enc_stream_encode(&src, &cfg, &c, &blocks_done);
    if (ok) {
        if (!lolz_out_flush(&c)) {
            ok = 0;
        }
    }
    if (ok) {
        lolz_progress_complete(&c);
        if (!lolz_progress(&c, LOLY_STAGE_DONE)) {
            ok = 0;
        }
    }
    if (ok) {
        elapsed = enc_now_us() - start_us;
        enc_fill_stats(stats, in_bytes, c.out_total, blocks_done, elapsed);
        lolz_enc_src_free(&src);
        lolz_input_free(buf, allocated);
        enc_set_error(error, LOLY_OK, "");
        return LOLY_OK;
    }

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
    lolz_enc_src_free(&src);
    lolz_input_free(buf, allocated);
    return st;
}
