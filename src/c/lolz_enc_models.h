/*
 * lolz_enc_models.h -- encoder-side detection special models (DXT1/3/5 and
 * raw 8/16/24/32 graphics), exact inverses of the decoder models.
 */
#ifndef LOLZ_ENC_MODELS_H
#define LOLZ_ENC_MODELS_H

#include <stdint.h>

#include "lolz_enc_lz.h"
#include "lolz_enc_rans.h"

/*
 * Encode one special-model token of state sid (0..8) at ring position cur.
 * pos_block is the chunk-relative block position ((ppos_start & 0xffffff) +
 * rel) & 0xffffff; stride/c50 is the signed row stride (-aux*unit); outbytes
 * holds the known width review bytes.  Appends events to ev and updates the
 * model buffers/predictor state exactly as the decoder would.
 * Returns 1 on success, 0 on internal failure (sets ev->failed).
 */
int lolz_enc_models_encode_special(lolz_enc_state *st, lolz_enc_evvec *ev,
                                   lolz_ctx *c, int sid, int64_t cur,
                                   uint32_t pos_block, int64_t stride,
                                   const uint8_t *outbytes, uint32_t width);

#endif /* LOLZ_ENC_MODELS_H */
