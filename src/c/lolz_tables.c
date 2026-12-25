/*
 * lolz_tables.c -- constant tables of the lolz stream format.
 *
 * Two kinds of data:
 *  - tables that follow a formula, produced here from that formula (the cost
 *    table comes from tools/gen_price_table.py);
 *  - small format parameters with no formula: constants taken from the
 *    original lolz v22c4b programs, which a compatible codec has to share.
 * tests/tables/tables_check.c checks the values of all of them.
 */
#include "lolz_tables.h"

/* 16 entries F(0)..F(15). */
#define SEQ16(F) \
    F(0), F(1), F(2), F(3), F(4), F(5), F(6), F(7), \
    F(8), F(9), F(10), F(11), F(12), F(13), F(14), F(15)

/* ---- Cost of a probability ------------------------------------------- */

const uint16_t lolz_price_bits[8192] = {
#include "lolz_price_table.h"
};

/* ---- Adaptation targets ---------------------------------------------- */

/* A model of N symbols keeps N cumulative frequencies out of 0x8000.  After
   symbol r, frequency k moves towards step*k if k <= r and towards
   0x8000 + step*k - 1 if k > r; row r holds those N targets. */
#define TV(r, k, s) \
    ((uint16_t)((k) <= (r) ? (s) * (k) : 0x8000 + (s) * (k) - 1))
/* A slot of a row that is wider than the alphabet: the targets, the total
   0x8000, then zeros. */
#define TS(r, k, s, n) \
    ((uint16_t)((k) < (n) ? TV(r, k, s) : (k) == (n) ? 0x8000 : 0))

#define SYM7_STEP9(r) \
    { \
      TS(r, 0, 9, 7), TS(r, 1, 9, 7), TS(r, 2, 9, 7), TS(r, 3, 9, 7), \
      TS(r, 4, 9, 7), TS(r, 5, 9, 7), TS(r, 6, 9, 7), TS(r, 7, 9, 7) }
const uint16_t lolz_targets_sym7_step9[8][8] = {
    SYM7_STEP9(0), SYM7_STEP9(1), SYM7_STEP9(2), SYM7_STEP9(3),
    SYM7_STEP9(4), SYM7_STEP9(5), SYM7_STEP9(6),
};

#define SYM9_STEP7(r) \
    { \
      TS(r, 0, 7, 9), TS(r, 1, 7, 9), TS(r, 2, 7, 9), TS(r, 3, 7, 9), \
      TS(r, 4, 7, 9), TS(r, 5, 7, 9), TS(r, 6, 7, 9), TS(r, 7, 7, 9), \
      TS(r, 8, 7, 9), TS(r, 9, 7, 9), TS(r, 10, 7, 9), TS(r, 11, 7, 9), \
      TS(r, 12, 7, 9), TS(r, 13, 7, 9), TS(r, 14, 7, 9), TS(r, 15, 7, 9) }
const uint16_t lolz_targets_sym9_step7[9][16] = {
    SYM9_STEP7(0), SYM9_STEP7(1), SYM9_STEP7(2), SYM9_STEP7(3),
    SYM9_STEP7(4), SYM9_STEP7(5), SYM9_STEP7(6), SYM9_STEP7(7),
    SYM9_STEP7(8),
};

#define SYM4_STEP32(r) \
    { \
      TS(r, 0, 32, 4), TS(r, 1, 32, 4), TS(r, 2, 32, 4), TS(r, 3, 32, 4), \
      TS(r, 4, 32, 4), TS(r, 5, 32, 4), TS(r, 6, 32, 4), TS(r, 7, 32, 4) }
const uint16_t lolz_targets_sym4_step32[4][8] = {
    SYM4_STEP32(0), SYM4_STEP32(1), SYM4_STEP32(2), SYM4_STEP32(3),
};

#define SYM8_STEP8(r) \
    { \
      TV(r, 0, 8), TV(r, 1, 8), TV(r, 2, 8), TV(r, 3, 8), \
      TV(r, 4, 8), TV(r, 5, 8), TV(r, 6, 8), TV(r, 7, 8) }
const uint16_t lolz_targets_sym8_step8[8][8] = {
    SYM8_STEP8(0), SYM8_STEP8(1), SYM8_STEP8(2), SYM8_STEP8(3),
    SYM8_STEP8(4), SYM8_STEP8(5), SYM8_STEP8(6), SYM8_STEP8(7),
};

#define SYM8_STEP16(r) \
    { \
      TV(r, 0, 16), TV(r, 1, 16), TV(r, 2, 16), TV(r, 3, 16), \
      TV(r, 4, 16), TV(r, 5, 16), TV(r, 6, 16), TV(r, 7, 16) }
const uint16_t lolz_targets_sym8_step16[8][8] = {
    SYM8_STEP16(0), SYM8_STEP16(1), SYM8_STEP16(2), SYM8_STEP16(3),
    SYM8_STEP16(4), SYM8_STEP16(5), SYM8_STEP16(6), SYM8_STEP16(7),
};

#define SYM8_STEP32(r) \
    { \
      TV(r, 0, 32), TV(r, 1, 32), TV(r, 2, 32), TV(r, 3, 32), \
      TV(r, 4, 32), TV(r, 5, 32), TV(r, 6, 32), TV(r, 7, 32) }
const uint16_t lolz_targets_sym8_step32[8][8] = {
    SYM8_STEP32(0), SYM8_STEP32(1), SYM8_STEP32(2), SYM8_STEP32(3),
    SYM8_STEP32(4), SYM8_STEP32(5), SYM8_STEP32(6), SYM8_STEP32(7),
};

#define SYM16_STEP2(r) \
    { \
      TV(r, 0, 2), TV(r, 1, 2), TV(r, 2, 2), TV(r, 3, 2), \
      TV(r, 4, 2), TV(r, 5, 2), TV(r, 6, 2), TV(r, 7, 2), \
      TV(r, 8, 2), TV(r, 9, 2), TV(r, 10, 2), TV(r, 11, 2), \
      TV(r, 12, 2), TV(r, 13, 2), TV(r, 14, 2), TV(r, 15, 2) }
const uint16_t lolz_targets_sym16_step2[16][16] = {
    SYM16_STEP2(0), SYM16_STEP2(1), SYM16_STEP2(2), SYM16_STEP2(3),
    SYM16_STEP2(4), SYM16_STEP2(5), SYM16_STEP2(6), SYM16_STEP2(7),
    SYM16_STEP2(8), SYM16_STEP2(9), SYM16_STEP2(10), SYM16_STEP2(11),
    SYM16_STEP2(12), SYM16_STEP2(13), SYM16_STEP2(14), SYM16_STEP2(15),
};

#define SYM16_STEP4(r) \
    { \
      TV(r, 0, 4), TV(r, 1, 4), TV(r, 2, 4), TV(r, 3, 4), \
      TV(r, 4, 4), TV(r, 5, 4), TV(r, 6, 4), TV(r, 7, 4), \
      TV(r, 8, 4), TV(r, 9, 4), TV(r, 10, 4), TV(r, 11, 4), \
      TV(r, 12, 4), TV(r, 13, 4), TV(r, 14, 4), TV(r, 15, 4) }
const uint16_t lolz_targets_sym16_step4[16][16] = {
    SYM16_STEP4(0), SYM16_STEP4(1), SYM16_STEP4(2), SYM16_STEP4(3),
    SYM16_STEP4(4), SYM16_STEP4(5), SYM16_STEP4(6), SYM16_STEP4(7),
    SYM16_STEP4(8), SYM16_STEP4(9), SYM16_STEP4(10), SYM16_STEP4(11),
    SYM16_STEP4(12), SYM16_STEP4(13), SYM16_STEP4(14), SYM16_STEP4(15),
};

#define SYM16_STEP8(r) \
    { \
      TV(r, 0, 8), TV(r, 1, 8), TV(r, 2, 8), TV(r, 3, 8), \
      TV(r, 4, 8), TV(r, 5, 8), TV(r, 6, 8), TV(r, 7, 8), \
      TV(r, 8, 8), TV(r, 9, 8), TV(r, 10, 8), TV(r, 11, 8), \
      TV(r, 12, 8), TV(r, 13, 8), TV(r, 14, 8), TV(r, 15, 8) }
const uint16_t lolz_targets_sym16_step8[16][16] = {
    SYM16_STEP8(0), SYM16_STEP8(1), SYM16_STEP8(2), SYM16_STEP8(3),
    SYM16_STEP8(4), SYM16_STEP8(5), SYM16_STEP8(6), SYM16_STEP8(7),
    SYM16_STEP8(8), SYM16_STEP8(9), SYM16_STEP8(10), SYM16_STEP8(11),
    SYM16_STEP8(12), SYM16_STEP8(13), SYM16_STEP8(14), SYM16_STEP8(15),
};

#define SYM32_STEP2(r) \
    { \
      TV(r, 0, 2), TV(r, 1, 2), TV(r, 2, 2), TV(r, 3, 2), \
      TV(r, 4, 2), TV(r, 5, 2), TV(r, 6, 2), TV(r, 7, 2), \
      TV(r, 8, 2), TV(r, 9, 2), TV(r, 10, 2), TV(r, 11, 2), \
      TV(r, 12, 2), TV(r, 13, 2), TV(r, 14, 2), TV(r, 15, 2), \
      TV(r, 16, 2), TV(r, 17, 2), TV(r, 18, 2), TV(r, 19, 2), \
      TV(r, 20, 2), TV(r, 21, 2), TV(r, 22, 2), TV(r, 23, 2), \
      TV(r, 24, 2), TV(r, 25, 2), TV(r, 26, 2), TV(r, 27, 2), \
      TV(r, 28, 2), TV(r, 29, 2), TV(r, 30, 2), TV(r, 31, 2) }
const uint16_t lolz_targets_sym32_step2[32][32] = {
    SYM32_STEP2(0), SYM32_STEP2(1), SYM32_STEP2(2), SYM32_STEP2(3),
    SYM32_STEP2(4), SYM32_STEP2(5), SYM32_STEP2(6), SYM32_STEP2(7),
    SYM32_STEP2(8), SYM32_STEP2(9), SYM32_STEP2(10), SYM32_STEP2(11),
    SYM32_STEP2(12), SYM32_STEP2(13), SYM32_STEP2(14), SYM32_STEP2(15),
    SYM32_STEP2(16), SYM32_STEP2(17), SYM32_STEP2(18), SYM32_STEP2(19),
    SYM32_STEP2(20), SYM32_STEP2(21), SYM32_STEP2(22), SYM32_STEP2(23),
    SYM32_STEP2(24), SYM32_STEP2(25), SYM32_STEP2(26), SYM32_STEP2(27),
    SYM32_STEP2(28), SYM32_STEP2(29), SYM32_STEP2(30), SYM32_STEP2(31),
};

#define SYM32_STEP4(r) \
    { \
      TV(r, 0, 4), TV(r, 1, 4), TV(r, 2, 4), TV(r, 3, 4), \
      TV(r, 4, 4), TV(r, 5, 4), TV(r, 6, 4), TV(r, 7, 4), \
      TV(r, 8, 4), TV(r, 9, 4), TV(r, 10, 4), TV(r, 11, 4), \
      TV(r, 12, 4), TV(r, 13, 4), TV(r, 14, 4), TV(r, 15, 4), \
      TV(r, 16, 4), TV(r, 17, 4), TV(r, 18, 4), TV(r, 19, 4), \
      TV(r, 20, 4), TV(r, 21, 4), TV(r, 22, 4), TV(r, 23, 4), \
      TV(r, 24, 4), TV(r, 25, 4), TV(r, 26, 4), TV(r, 27, 4), \
      TV(r, 28, 4), TV(r, 29, 4), TV(r, 30, 4), TV(r, 31, 4) }
const uint16_t lolz_targets_sym32_step4[32][32] = {
    SYM32_STEP4(0), SYM32_STEP4(1), SYM32_STEP4(2), SYM32_STEP4(3),
    SYM32_STEP4(4), SYM32_STEP4(5), SYM32_STEP4(6), SYM32_STEP4(7),
    SYM32_STEP4(8), SYM32_STEP4(9), SYM32_STEP4(10), SYM32_STEP4(11),
    SYM32_STEP4(12), SYM32_STEP4(13), SYM32_STEP4(14), SYM32_STEP4(15),
    SYM32_STEP4(16), SYM32_STEP4(17), SYM32_STEP4(18), SYM32_STEP4(19),
    SYM32_STEP4(20), SYM32_STEP4(21), SYM32_STEP4(22), SYM32_STEP4(23),
    SYM32_STEP4(24), SYM32_STEP4(25), SYM32_STEP4(26), SYM32_STEP4(27),
    SYM32_STEP4(28), SYM32_STEP4(29), SYM32_STEP4(30), SYM32_STEP4(31),
};

/* ---- Token history ---------------------------------------------------- */

/* Next history state (0..15) after each kind of token. */
#define NEXT_LITERAL(s) ((s) < 4 ? 0 : (s) < 13 ? (s) - 3 : (s) < 15 ? (s) - 6 : 0)
#define NEXT_NEW_MATCH(s) ((s) < 10 || (s) == 15 ? 10 : 13)
#define NEXT_REP_MATCH(s) ((s) < 10 || (s) == 15 ? 11 : 14)
#define NEXT_REP0_BYTE(s) ((s) < 10 || (s) == 15 ? 12 : 14)
#define NEXT_DATA(s) 15
#define NEXT_LDMF(s) 13

const uint8_t lolz_next_state_literal[16] = { SEQ16(NEXT_LITERAL) };
/* Match classes 1, 2, 3 and 11. */
const uint8_t lolz_next_state_new_match[16] = { SEQ16(NEXT_NEW_MATCH) };
/* Match classes 4..10 and 12..15. */
const uint8_t lolz_next_state_rep_match[16] = { SEQ16(NEXT_REP_MATCH) };
const uint8_t lolz_next_state_rep0_byte[16] = { SEQ16(NEXT_REP0_BYTE) };
const uint8_t lolz_next_state_data[16] = { SEQ16(NEXT_DATA) };
const uint8_t lolz_next_state_ldmf[16] = { SEQ16(NEXT_LDMF) };

/* History slot used by match classes 4..10 (class 10 selects a slot with a
   symbol instead, so its entry is unused). */
#define SLOT_OF_CLASS(i) ((i) < 4 ? (i) : (i) < 6 ? (i) + 13 : 0)
const uint8_t lolz_rep_slot_by_class[7] = {
    SLOT_OF_CLASS(0), SLOT_OF_CLASS(1), SLOT_OF_CLASS(2), SLOT_OF_CLASS(3),
    SLOT_OF_CLASS(4), SLOT_OF_CLASS(5), SLOT_OF_CLASS(6)
};
/* History slot of each class 10 selector symbol: the slots that the other
   classes do not reach. */
#define SLOT_OF_SYMBOL(i) ((i) < 13 ? (i) + 4 : (i) + 6)
const uint8_t lolz_rep_slot_by_symbol[16] = { SEQ16(SLOT_OF_SYMBOL) };

/* ---- Chunk types ------------------------------------------------------ */

/* Header symbol -> chunk type.  Primary symbol 15 escapes to the second
   alphabet and has no type of its own. */
#define TYPE_PRIMARY(s) \
    ((s) < 9 ? (s) : (s) < 13 ? (s) + 3 : (s) == 13 ? 0x3F : (s) == 14 ? 0x3E : 0)
#define TYPE_ESCAPE(s) ((s) < 4 ? (s) + 0x10 : (s) < 9 ? (s) + 0x1C : 0)
/* Chunk types 1..11 carry a third header value. */
#define TYPE_HAS_AUX(t) ((t) >= 1 && (t) <= 11)

const uint8_t lolz_chunk_type_primary[16] = { SEQ16(TYPE_PRIMARY) };
const uint8_t lolz_chunk_type_escape[16] = { SEQ16(TYPE_ESCAPE) };
const uint8_t lolz_chunk_type_has_aux[16] = { SEQ16(TYPE_HAS_AUX) };

/* Next ldmf descriptor state; three rows of 8 for the three entry kinds. */
#define LDMF_A(s) ((s) < 2 ? 0 : (s) - 2)
#define LDMF_B(s) ((s) < 4 ? 4 : 6)
#define LDMF_C(s) ((s) < 4 ? 5 : 7)
#define SEQ8(F) F(0), F(1), F(2), F(3), F(4), F(5), F(6), F(7)
const uint8_t lolz_ldmf_next_state[24] = { SEQ8(LDMF_A), SEQ8(LDMF_B), SEQ8(LDMF_C) };

/* Bit length of each slot of the 16-slot residual code. */
#define RESIDUAL_BITS(s) ((s) < 6 ? (s) / 3 : (s) / 2 - 1)
const uint8_t lolz_residual_code_bits[16] = { SEQ16(RESIDUAL_BITS) };

/* ---- Format constants taken from the original -------------------------- */

/* Bit length of each slot of the length, distance and ldmf codes. */
const uint8_t lolz_len_code_bits[16] = {
    3u, 3u, 3u, 3u, 3u, 4u, 4u, 4u, 5u, 5u, 6u, 7u, 8u, 9u, 10u, 11u,
};
const uint8_t lolz_dist_code_bits[31] = {
    5u, 5u, 5u, 6u, 7u, 8u, 9u, 10u, 11u, 12u, 13u, 14u, 15u, 16u, 17u, 18u,
    5u, 6u, 7u, 19u, 20u, 21u, 22u, 23u, 24u, 25u, 26u, 27u, 28u, 29u, 30u,
};
const uint8_t lolz_ldmf_code_a_bits[15] = {
    2u, 2u, 2u, 3u, 3u, 4u, 5u, 6u, 4u, 4u, 4u, 4u, 5u, 5u, 6u,
};
const uint8_t lolz_ldmf_code_b_bits[16] = {
    4u, 4u, 4u, 4u, 5u, 5u, 6u, 7u, 8u, 9u, 10u, 11u, 12u, 13u, 14u, 15u,
};

/* Chunk type -> position context mask. */
const uint8_t lolz_chunk_pos_mask[37] = {
    0u, 0u, 1u, 0u, 3u, 7u, 15u, 15u,
    15u, 0u, 0u, 0u, 1u, 3u, 7u, 15u,
    0u, 1u, 1u, 3u, 0u, 0u, 0u, 0u,
    0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
    3u, 3u, 7u, 3u, 15u,
};

/* Chunk type and position phase -> context class; unlisted entries are 0. */
const uint8_t lolz_ctx_class_rows[37][16] = {
    [1] = { 0x37u },
    [2] = { 0x38u, 0x39u },
    [3] = { 0x3au, 0x3bu, 0x3cu },
    [4] = { 0x3du, 0x3eu, 0x3fu, 0x40u },
    [5] = { 0x1fu, 0x20u, 0x21u, 0x22u, 0x23u, 0x24u, 0x25u, 0x26u },
    [6] = {
        0x27u, 0x28u, 0x29u, 0x2au, 0x2bu, 0x2cu, 0x2du, 0x2eu,
        0x1fu, 0x20u, 0x21u, 0x22u, 0x23u, 0x24u, 0x25u, 0x26u
    },
    [7] = {
        0x2fu, 0x30u, 0x31u, 0x32u, 0x33u, 0x34u, 0x35u, 0x36u,
        0x1fu, 0x20u, 0x21u, 0x22u, 0x23u, 0x24u, 0x25u, 0x26u
    },
    [12] = { 0x01u, 0x02u },
    [13] = { 0x03u, 0x04u, 0x05u, 0x06u },
    [14] = { 0x07u, 0x08u, 0x09u, 0x0au, 0x0bu, 0x0cu, 0x0du, 0x0eu },
    [15] = {
        0x0fu, 0x10u, 0x11u, 0x12u, 0x13u, 0x14u, 0x15u, 0x16u,
        0x17u, 0x18u, 0x19u, 0x1au, 0x1bu, 0x1cu, 0x1du, 0x1eu
    },
    [32] = { 0x41u, 0x42u, 0x43u, 0x44u },
    [33] = { 0x45u, 0x42u, 0x43u, 0x44u },
    [34] = { 0x46u, 0x42u, 0x43u, 0x44u },
    [35] = { 0x47u, 0x42u, 0x43u, 0x44u },
    [36] = { 0x48u, 0x42u, 0x43u, 0x44u },
};

/* Context class -> special data model, 99 for none.  Classes above 72 never
   occur. */
#define NO_MODEL 99
#define NONE4 NO_MODEL, NO_MODEL, NO_MODEL, NO_MODEL
const uint8_t lolz_ctx_special_model[100] = {
    NONE4, NONE4, NONE4, NONE4, NONE4, NONE4, NONE4, NO_MODEL, NO_MODEL,
    NO_MODEL, 2u, NO_MODEL, NO_MODEL, NO_MODEL, 3u, NO_MODEL, NO_MODEL,
    NO_MODEL, 4u, NONE4, NO_MODEL, NO_MODEL, NO_MODEL, 0u, NO_MODEL, 1u,
    NO_MODEL, NO_MODEL, NO_MODEL, NO_MODEL, NO_MODEL, 5u, 6u, NO_MODEL, 7u,
    NO_MODEL, NO_MODEL, 8u, NO_MODEL, NO_MODEL, NO_MODEL, 9u, NO_MODEL,
    NO_MODEL, NO_MODEL, 10u, 11u, 12u, 13u,
};

/* rolz code layout for each ring size setting: bits 0..4 = codes of the first
   width, bits 5..7 = widest code - 8. */
const uint8_t lolz_rolz_code_params[256] = {
    0x49u, 0x4du, 0x48u, 0x4cu, 0x4cu, 0x6cu, 0x8cu, 0x4bu,
    0x4bu, 0x6bu, 0x4au, 0x4au, 0x4au, 0x6bu, 0x6bu, 0x49u,
    0x49u, 0x8bu, 0x48u, 0x48u, 0x48u, 0x6au, 0x6au, 0x6au,
    0x8bu, 0x8bu, 0x8bu, 0x45u, 0x45u, 0x45u, 0x69u, 0x91u,
    0x4du, 0x70u, 0x91u, 0xb1u, 0x4cu, 0xb1u, 0xb1u, 0xb1u,
    0x4bu, 0xb1u, 0x6fu, 0x4au, 0x4au, 0x90u, 0x49u, 0x49u,
    0x49u, 0x6eu, 0x6eu, 0x6eu, 0x48u, 0x90u, 0x90u, 0x47u,
    0x6du, 0x46u, 0x46u, 0x6du, 0x6du, 0x8fu, 0x8fu, 0x8fu,
    0x6cu, 0x6cu, 0x6cu, 0x6cu, 0x6cu, 0x6cu, 0x8fu, 0x8fu,
    0x8fu, 0x8fu, 0x8fu, 0xb0u, 0x6bu, 0x6bu, 0x6bu, 0xb0u,
    0xb0u, 0xb0u, 0xb0u, 0xb0u, 0xb0u, 0xb0u, 0xb0u, 0x6au,
    0x8eu, 0x8eu, 0x8eu, 0x8eu, 0x8eu, 0x8eu, 0x8eu, 0x69u,
    0x69u, 0x68u, 0x68u, 0x68u, 0x68u, 0x68u, 0x68u, 0x68u,
    0x68u, 0x8du, 0x8du, 0x8du, 0x67u, 0x67u, 0x67u, 0x67u,
    0x8du, 0x8du, 0x8du, 0xafu, 0xafu, 0xafu, 0xafu, 0xafu,
    0xafu, 0xafu, 0xafu, 0xafu, 0xafu, 0xafu, 0xafu, 0xafu,
    0xafu, 0xafu, 0xafu, 0x8cu, 0x8cu, 0x8cu, 0x8cu, 0x8bu,
    0x8bu, 0x8bu, 0x8bu, 0x8bu, 0x8bu, 0x8bu, 0x8bu, 0x8bu,
    0x8bu, 0x8bu, 0x8bu, 0x8bu, 0x8bu, 0x8bu, 0x8bu, 0x8bu,
    0x8bu, 0x8bu, 0x8bu, 0xaeu, 0xaeu, 0xaeu, 0xaeu, 0xaeu,
    0xaeu, 0xaeu, 0xaeu, 0xaeu, 0xaeu, 0xaeu, 0xaeu, 0xaeu,
    0xaeu, 0xaeu, 0x8au, 0xaeu, 0x8au, 0x8au, 0xaeu, 0x89u,
    0x89u, 0x89u, 0x89u, 0x89u, 0x89u, 0x89u, 0x89u, 0x89u,
    0x89u, 0x89u, 0x89u, 0x89u, 0x89u, 0x89u, 0x89u, 0x89u,
    0xadu, 0xadu, 0x88u, 0xadu, 0x88u, 0x88u, 0x88u, 0x88u,
    0x88u, 0x88u, 0x88u, 0x88u, 0x88u, 0x88u, 0x88u, 0x88u,
    0xadu, 0xadu, 0xadu, 0xadu, 0xadu, 0xadu, 0xadu, 0xadu,
    0xadu, 0xadu, 0xadu, 0xacu, 0xacu, 0xacu, 0xacu, 0xacu,
    0xacu, 0xacu, 0xacu, 0xacu, 0xacu, 0xacu, 0xacu, 0xacu,
    0xacu, 0xacu, 0xacu, 0xacu, 0xacu, 0xacu, 0xacu, 0xacu,
    0xacu, 0xacu, 0xacu, 0xacu, 0xacu, 0xacu, 0xacu, 0xacu,
    0xacu, 0xacu, 0xacu, 0xacu, 0xacu, 0xacu, 0xacu, 0x92u,
};
