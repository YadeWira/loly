/*
 * loly_dec_only.c -- encoder stub for decoder-only builds.
 *
 * This file is compiled only by decoder-only targets (-DLOLY_DECODER_ONLY);
 * the full build compiles loly_enc.c and the lolz_enc_*.c modules instead.
 * It keeps the C ABI in loly_dec.h complete while making it explicit that
 * the encoder is not present in this binary.
 */
#include "loly_dec.h"
#include "lolz_tmp.h"

#include <string.h>

/* The loly program calls this whatever it was built with. */
void lolz_tmp_set_dir(const char *dir)
{
    (void)dir;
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
    if (stats != NULL &&
        stats->struct_size == (loly_u32)sizeof(loly_codec_stats_t)) {
        stats->input_bytes = 0u;
        stats->output_bytes = 0u;
        stats->blocks = 0u;
        stats->elapsed_us = 0u;
        stats->peak_memory_bytes = 0u;
    }
    if (error != NULL) {
        error->status = (loly_u32)LOLY_ERR_NOT_IMPLEMENTED;
        error->code = 0u;
        strncpy(error->message,
                "encoder is not available in this decoder-only build",
                sizeof(error->message) - 1u);
        error->message[sizeof(error->message) - 1u] = '\0';
    }
    return LOLY_ERR_NOT_IMPLEMENTED;
}
