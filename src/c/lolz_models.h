/* lolz_models.h -- detection special-model decoders (DXT, raw graphics). */
#ifndef LOLZ_MODELS_H
#define LOLZ_MODELS_H

#include <stdint.h>

#include "lolz_common.h"
#include "lolz_rans.h"

struct lolz_dec_state;

int lolz_special_decode(struct lolz_dec_state *st, lolz_rans *r, int sid,
                        int64_t cur, uint32_t pos_block, int64_t c50,
                        uint8_t *out, int *nb_out, uint8_t *last_out);

#endif /* LOLZ_MODELS_H */
