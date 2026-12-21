/*
 * loly_dec_stub.c -- bootstrap placeholder for the C codec core.
 *
 * This file exists so that the FreePascal CLI and the build system link before
 * the real codec modules land.  Every codec entry point reports
 * LOLY_ERR_NOT_IMPLEMENTED with a clear message.  When the real decoder or
 * encoder is added (see src/c/README.md), replace or remove this file while
 * keeping the exported symbols and contracts declared in loly_dec.h.
 *
 * Written in the subset shared by C89 and C99; no external dependencies.
 */

#include "loly_dec.h"

#include <string.h>

static void stub_clear_error(loly_error_t *error, loly_status_t status,
                             const char *message)
{
    if (error != NULL) {
        error->status = (loly_u32)status;
        error->code = 0u;
        if (message != NULL) {
            strncpy(error->message, message, sizeof(error->message) - 1u);
            error->message[sizeof(error->message) - 1u] = '\0';
        } else {
            error->message[0] = '\0';
        }
    }
}

const char *loly_codec_version(void)
{
    return "0.0.0-stub";
}

loly_u32 loly_codec_capabilities(void)
{
    return 0u;
}

loly_status_t loly_decode(const loly_input_t *input,
                          const loly_sink_t *sink,
                          const loly_dec_options_t *options,
                          loly_codec_stats_t *stats,
                          loly_error_t *error)
{
    (void)input;
    (void)sink;
    (void)options;
    (void)stats;
    stub_clear_error(error, LOLY_ERR_NOT_IMPLEMENTED,
                     "decoder not implemented yet (bootstrap stub)");
    return LOLY_ERR_NOT_IMPLEMENTED;
}

loly_status_t loly_inspect(const loly_input_t *input,
                           loly_stream_info_t *info,
                           loly_error_t *error)
{
    (void)input;
    (void)info;
    stub_clear_error(error, LOLY_ERR_NOT_IMPLEMENTED,
                     "stream inspection not implemented yet (bootstrap stub)");
    return LOLY_ERR_NOT_IMPLEMENTED;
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
    stub_clear_error(error, LOLY_ERR_NOT_IMPLEMENTED,
                     "encoder not implemented yet (bootstrap stub)");
    return LOLY_ERR_NOT_IMPLEMENTED;
}
