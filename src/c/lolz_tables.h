/* lolz_tables.h -- constant tables of the lolz stream format. */
#ifndef LOLY_TABLES_H
#define LOLY_TABLES_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Cost in 1/4096 bit of probability i/8192; entry 0 is 65535. */
extern const uint16_t lolz_price_bits[8192];

/* Adaptation targets of models with N symbols: [symbol][cumulative slot]. */
extern const uint16_t lolz_targets_sym7_step9[8][8];
extern const uint16_t lolz_targets_sym9_step7[9][16];
extern const uint16_t lolz_targets_sym4_step32[4][8];
extern const uint16_t lolz_targets_sym8_step8[8][8];
extern const uint16_t lolz_targets_sym8_step16[8][8];
extern const uint16_t lolz_targets_sym8_step32[8][8];
extern const uint16_t lolz_targets_sym16_step2[16][16];
extern const uint16_t lolz_targets_sym16_step4[16][16];
extern const uint16_t lolz_targets_sym16_step8[16][16];
extern const uint16_t lolz_targets_sym32_step2[32][32];
extern const uint16_t lolz_targets_sym32_step4[32][32];

/* Token history transitions and repeat-match slots. */
extern const uint8_t lolz_next_state_literal[16];
extern const uint8_t lolz_next_state_new_match[16];
extern const uint8_t lolz_next_state_rep_match[16];
extern const uint8_t lolz_next_state_rep0_byte[16];
extern const uint8_t lolz_next_state_data[16];
extern const uint8_t lolz_next_state_ldmf[16];
extern const uint8_t lolz_rep_slot_by_class[7];
extern const uint8_t lolz_rep_slot_by_symbol[16];

/* Chunk types and contexts. */
extern const uint8_t lolz_chunk_type_primary[16];
extern const uint8_t lolz_chunk_type_escape[16];
extern const uint8_t lolz_chunk_type_has_aux[16];
extern const uint8_t lolz_chunk_pos_mask[37];
extern const uint8_t lolz_ctx_class_rows[37][16];
extern const uint8_t lolz_ctx_special_model[100];

/* Code layouts. */
extern const uint8_t lolz_len_code_bits[16];
extern const uint8_t lolz_dist_code_bits[31];
extern const uint8_t lolz_residual_code_bits[16];
extern const uint8_t lolz_ldmf_code_a_bits[15];
extern const uint8_t lolz_ldmf_code_b_bits[16];
extern const uint8_t lolz_ldmf_next_state[24];
extern const uint8_t lolz_rolz_code_params[256];

#ifdef __cplusplus
}
#endif

#endif /* LOLY_TABLES_H */
