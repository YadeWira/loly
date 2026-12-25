/* lolz_tables.h -- generated table data; do not edit. */
/*
 * Static data tables of the lolz v22c4b reference decoder
 * (cls-lolz_x64.exe, sha256 d92f7c60256509f74e36d9b5aab041fe44999b1a3910d70aa83c9d01f062ea29).
 *
 * All multi-byte values are the little-endian interpretation of the
 * original PE bytes; unit/role/VA are documented per declaration in
 * lolz_tables.c.
 */
#ifndef LOLY_TABLES_H
#define LOLY_TABLES_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* lolz_rep_class_a690: VA 0x14000a690, 7 bytes, const uint8_t[7] (bytes (one per match class k=4..10)) -- Rep-class index table for match classes k=4..10 (a690[10]=0 override; see 0xa697 for classes 11..15). */
extern const uint8_t lolz_rep_class_a690[7];

/* lolz_rep_select_a697: VA 0x14000a697, 16 bytes, const uint8_t[16] (bytes (0..15)) -- Rep/symbol selector table for match class ids 0..15. */
extern const uint8_t lolz_rep_select_a697[16];

/* lolz_type_map_low_a6a7: VA 0x14000a6a7, 16 bytes, const uint8_t[16] (bytes (chunk type ids; 0x3e raw pseudo-type, 0x3f end/raw)) -- Chunk-header primary alphabet symbol s1 (0..14) -> chunk type; index 15 is the escape marker (0x00) and selects the escape map. */
extern const uint8_t lolz_type_map_low_a6a7[16];

/* lolz_type_map_esc_a6b7: VA 0x14000a6b7, 16 bytes, const uint8_t[16] (bytes (chunk type ids)) -- Chunk-header escape alphabet symbol s2 (when s1==15) -> chunk type (0x10..0x13, 0x20..0x24). */
extern const uint8_t lolz_type_map_esc_a6b7[16];

/* lolz_type_has_c_a6c7: VA 0x14000a6c7, 16 bytes, const uint8_t[16] (bool bytes per chunk type 0..15) -- Per-type flag (types 0..15): non-zero means the third header value C is present/decoded (types 1..11). */
extern const uint8_t lolz_type_has_c_a6c7[16];

/* lolz_chunk_mult_a510: VA 0x14000a510, 16 bytes, const uint32_t[4] (uint32 little-endian multipliers) -- Chunk size multipliers used with the width hint (state+0xc50) for chunk types 5..7: {2,4,4,4}. */
extern const uint32_t lolz_chunk_mult_a510[4];

/* lolz_chunk_mask_5a98: VA 0x140005a98, 37 bytes, const uint8_t[37] (bytes (bit masks 0..15)) -- Chunk type 0..0x24 -> position-context bit mask (state+0xc39); types >= 0x25 leave the previous mask unchanged. */
extern const uint8_t lolz_chunk_mask_5a98[37];

/* lolz_ctx_state_5ac0: VA 0x140005ac0, 100 bytes, const uint8_t[100] (bytes (state id or 0x63 sentinel)) -- Context class byte 0..99 -> special-model state 0..13; 0x63 (99) is the 'no special model' sentinel. */
extern const uint8_t lolz_ctx_state_5ac0[100];

/* lolz_ctx_rows_5b40: VA 0x140005b40, 592 bytes, const uint8_t[37][16] (bytes [37 chunk types][16 phases] (context class ids)) -- Chunk type (clamped to 0x24) -> 16-byte context-class row; indexed by output phase (pos-chunk_start)&mask. */
extern const uint8_t lolz_ctx_rows_5b40[37][16];

/* lolz_state_literal_a260: VA 0x14000a260, 16 bytes, const uint8_t[16] (bytes (next slot 0..15)) -- Model-state transition after LITERAL token (state+0x60 slot update). */
extern const uint8_t lolz_state_literal_a260[16];

/* lolz_state_match_123_11_a270: VA 0x14000a270, 16 bytes, const uint8_t[16] (bytes (next slot 0..15)) -- Model-state transition after match classes 1/2/3/11 (0x0a x10, 0x0d x5, 0x0a). */
extern const uint8_t lolz_state_match_123_11_a270[16];

/* lolz_state_match_other_a280: VA 0x14000a280, 16 bytes, const uint8_t[16] (bytes (next slot 0..15)) -- Model-state transition after match classes 4..10 and 12..15 (0x0b x10, 0x0e x5, 0x0b). */
extern const uint8_t lolz_state_match_other_a280[16];

/* lolz_state_rep0_a290: VA 0x14000a290, 16 bytes, const uint8_t[16] (bytes (next slot 0..15)) -- Model-state transition after short rep0 (0x0c x10, 0x0e x5, 0x0c). */
extern const uint8_t lolz_state_rep0_a290[16];

/* lolz_state_data_a2a0: VA 0x14000a2a0, 16 bytes, const uint8_t[16] (bytes (next slot 0..15)) -- Model-state transition after data-symbol token (all 0x0f). */
extern const uint8_t lolz_state_data_a2a0[16];

/* lolz_state_ldmf_a2b0: VA 0x14000a2b0, 16 bytes, const uint8_t[16] (bytes (next slot 0..15)) -- Model-state transition after match/LDMF branch (all 0x0d). */
extern const uint8_t lolz_state_ldmf_a2b0[16];

/* lolz_rolz_slots_a2c0: VA 0x14000a2c0, 256 bytes, const uint8_t[256] (bytes, indexed by header rd (ring = (rd+1)*0x800 entries)) -- rolz (class 11) distance-index code, one byte per header rd value: bits 0..4 = codes with the first width, bits 5..7 = widest code - 8. Read as byte (ring size >> 11) at 0x14000a2bf. */
extern const uint8_t lolz_rolz_slots_a2c0[256];

/* lolz_code_len_a6d7: VA 0x14000a6d7, 16 bytes, const uint8_t[16] (bytes: bitlen per slot (2^bitlen = slot range); no terminator) -- Bit lengths for the 16-slot chunk A/value length code table (state+0xbc0 builder); cumulative base sum 0x1058 (builder stops at >=0x1000). */
extern const uint8_t lolz_code_len_a6d7[16];

/* lolz_code_dist_a6e7: VA 0x14000a6e7, 31 bytes, const uint8_t[31] (bytes: bitlen per slot; 31 slots, no terminator) -- Bit lengths for the 31-slot distance code table (state+0xbe0 builder); cumulative base sum 0x80000100 (builder threshold 0x7fffffe0). */
extern const uint8_t lolz_code_dist_a6e7[31];

/* lolz_code_residual_a706: VA 0x14000a706, 16 bytes, const uint8_t[16] (bytes: bitlen per slot; 16 slots, no terminator) -- Bit lengths for the 16-slot residual value/bitlen code table (state+0xc00 builder); cumulative base sum 0x101 (threshold 0x100). */
extern const uint8_t lolz_code_residual_a706[16];

/* lolz_ldmf_map_a_a716: VA 0x14000a716, 15 bytes, const uint8_t[15] (bytes: bitlen per slot (15 slots)) -- LDMF MAP_A code table for FUN_14002eab0: bit length per slot, 15 slots, cumulative range 0x14c (builder limit 0x118). */
extern const uint8_t lolz_ldmf_map_a_a716[15];

/* lolz_ldmf_map_b_a71e: VA 0x14000a71e, 16 bytes, const uint8_t[16] (bytes: bitlen per slot (16 slots)) -- LDMF MAP_B code table for FUN_14002e630: bit length per slot, 16 slots, cumulative range 0x10040. */
extern const uint8_t lolz_ldmf_map_b_a71e[16];

/* lolz_ldmf_state_a72e: VA 0x14000a72e, 24 bytes, const uint8_t[24] (bytes (next state index 0..7 per 8-byte row)) -- LDMF descriptor model-state transition table (3x8): offsets 0/8/16 for regular/run/copy-B entry kinds; stored at state+0x8f8. */
extern const uint8_t lolz_ldmf_state_a72e[24];

/* lolz_price_table_5e60: VA 0x140005e60, 16384 bytes, const uint16_t[8192] (uint16 little-endian values; index 0..8191 (freq>>2)) -- Price/cost lookup table indexed by (frequency delta >> 2) (u16 at 0x140005e60 + 2*index); used by DXT/raw predictor cost comparison routines. */
extern const uint16_t lolz_price_table_5e60[8192];

/* lolz_jump_cm1_dispatch_a880: VA 0x14000a880, 18 bytes, const uint16_t[9] (uint16 little-endian offsets relative to 0x14002a08a) -- Switch jump table (9 u16 offsets) for special-model dispatch in the cm=1 main decoder 0x140029700 at 0x14002a077; target = 0x14002a08a + offset. */
extern const uint16_t lolz_jump_cm1_dispatch_a880[9];

/* lolz_jump_cm1_match_a894: VA 0x14000a894, 24 bytes, const uint16_t[12] (uint16 little-endian offsets relative to 0x140035aca) -- Switch jump table (12 u16 offsets) for match-class dispatch in 0x140035820 at 0x140035ab7; target = 0x140035aca + offset. */
extern const uint16_t lolz_jump_cm1_match_a894[12];

/* lolz_jump_cm0_dispatch_a8ac: VA 0x14000a8ac, 18 bytes, const uint16_t[9] (uint16 little-endian offsets relative to 0x1400380d1) -- Switch jump table (9 u16 offsets) for special-model dispatch in the cm=0 main decoder 0x140037790 at 0x1400380be; target = 0x1400380d1 + offset. */
extern const uint16_t lolz_jump_cm0_dispatch_a8ac[9];

/* lolz_jump_cm0_match_a8c0: VA 0x14000a8c0, 24 bytes, const uint16_t[12] (uint16 little-endian offsets relative to 0x140039c1d) -- Switch jump table (12 u16 offsets) for match-class dispatch in the cm=0 helper 0x140039ae0 at 0x140039c0a; target = 0x140039c1d + offset. */
extern const uint16_t lolz_jump_cm0_match_a8c0[12];

/* lolz_tpl_uniform7_10a0: VA 0x1400010a0, 16 bytes, const uint16_t[8] (uint16 little-endian thresholds (sum 0x8000 with sentinel)) -- Uniform 7-symbol CDF thresholds 0..6 (floor(k*32768/7)) plus sentinel word7=0x8000; 7-symbol model init. */
extern const uint16_t lolz_tpl_uniform7_10a0[8];

/* lolz_tpl_uniform8_1160: VA 0x140001160, 16 bytes, const uint16_t[8] (uint16 little-endian thresholds) -- Uniform 8-symbol thresholds 0,0x1000..0x7000 (sentinel word8=0x8000 written separately by reset code). */
extern const uint16_t lolz_tpl_uniform8_1160[8];

/* lolz_tpl_uniform32_1220: VA 0x140001220, 64 bytes, const uint16_t[32] (uint16 little-endian thresholds) -- Uniform 32-symbol thresholds 0,0x400..0x7c00 (sentinel word32=0x8000 separate). */
extern const uint16_t lolz_tpl_uniform32_1220[32];

/* lolz_tpl_uniform9_1a60: VA 0x140001a60, 32 bytes, const uint16_t[16] (uint16 little-endian 16-word slot) -- Uniform 9-symbol model slot: thresholds floor(k*32768/9) k=0..8, sentinel word9=0x8000, words10..15 zero padding. */
extern const uint16_t lolz_tpl_uniform9_1a60[16];

/* lolz_tpl_uniform16_1bc0: VA 0x140001bc0, 32 bytes, const uint16_t[16] (uint16 little-endian thresholds) -- Uniform 16-symbol thresholds 0,0x800..0x7800 (sentinel word16=0x8000 separate); used by b78/b70 resets. */
extern const uint16_t lolz_tpl_uniform16_1bc0[16];
/* alias 0x140001bd0 (16 bytes): lolz_tpl_uniform16_1bc0 + element 8 -- upper 8-word vector alias (0x140001bd0/1bd8) */

/* lolz_tpl_uniform8_1e00: VA 0x140001e00, 16 bytes, const uint16_t[8] (uint16 little-endian thresholds) -- Uniform 8-symbol thresholds 0,0x1000..0x7000 (copy of 0x1160 values); b78 8-symbol sections. */
extern const uint16_t lolz_tpl_uniform8_1e00[8];

/* lolz_tpl_uniform16_1ec0: VA 0x140001ec0, 32 bytes, const uint16_t[16] (uint16 little-endian thresholds) -- Uniform 16-symbol thresholds 0,0x800..0x7800; used by b70/b78/b68/b58/b60 init. */
extern const uint16_t lolz_tpl_uniform16_1ec0[16];
/* alias 0x140001ed0 (16 bytes): lolz_tpl_uniform16_1ec0 + element 8 -- upper 8-word vector alias (0x140001ed0/1ed8) */

/* lolz_tpl_uniform32_2100: VA 0x140002100, 64 bytes, const uint16_t[32] (uint16 little-endian thresholds) -- Uniform 32-symbol thresholds 0,0x400..0x7c00; LDMF 32-symbol models. */
extern const uint16_t lolz_tpl_uniform32_2100[32];

/* lolz_tpl_uniform4_2d00: VA 0x140002d00, 16 bytes, const uint16_t[8] (uint16 little-endian 8-word slot) -- Uniform 4-symbol CDF template: thresholds 0,0x2000,0x4000,0x6000, sentinel 0x8000, then 3 zero words; copied by 0x14003db50 into DXT color-index selector models. */
extern const uint16_t lolz_tpl_uniform4_2d00[8];

/* lolz_tpl_uniform16_2940: VA 0x140002940, 32 bytes, const uint16_t[16] (uint16 little-endian thresholds) -- Uniform 16-symbol CDF thresholds 0,0x800..0x7800 (sentinel 0x8000 written separately); chunk-header and value models. */
extern const uint16_t lolz_tpl_uniform16_2940[16];
/* alias 0x140002950 (16 bytes): lolz_tpl_uniform16_2940 + element 8 -- upper 8-word vector alias (0x140002950/2950) */

/* lolz_tpl_uniform8_2ee0: VA 0x140002ee0, 16 bytes, const uint16_t[8] (uint16 little-endian thresholds) -- Uniform 8-symbol thresholds 0,0x1000..0x7000; b50 8-symbol regions. */
extern const uint16_t lolz_tpl_uniform8_2ee0[8];

/* lolz_tpl_bin14_2000_a4a0: VA 0x14000a4a0, 16 bytes, const uint16_t[8] (uint16 little-endian probabilities) -- Eight u16 copies of 0x2000: initial probability template for 14-bit binary models (M=0x4000). */
extern const uint16_t lolz_tpl_bin14_2000_a4a0[8];
/* alias 0x14000a4a8 (8 bytes): lolz_tpl_bin14_2000_a4a0 + element 4 -- u16[4] upper half alias used by resets */

/* lolz_tpl_bin16_8000_a4b0: VA 0x14000a4b0, 16 bytes, const uint16_t[8] (uint16 little-endian probabilities) -- Eight u16 copies of 0x8000: initial probability template for 16-bit binary models (M=0x10000). */
extern const uint16_t lolz_tpl_bin16_8000_a4b0[8];
/* alias 0x14000a4b8 (8 bytes): lolz_tpl_bin16_8000_a4b0 + element 4 -- u16[4] upper half alias used by resets */

/* lolz_tpl_bin15_4000_a4c0: VA 0x14000a4c0, 16 bytes, const uint16_t[8] (uint16 little-endian probabilities) -- Eight u16 copies of 0x4000: initial probability template for 15-bit binary models (M=0x8000). */
extern const uint16_t lolz_tpl_bin15_4000_a4c0[8];
/* alias 0x14000a4c8 (8 bytes): lolz_tpl_bin15_4000_a4c0 + element 4 -- u16[4] upper half alias used by header/LDMF resets */

/* lolz_target7_step9_10e0: VA 0x1400010e0, 128 bytes, const uint16_t[8][8] (uint16 little-endian targets, [8 rows][8 words]) -- Target rows for 7-symbol 15-bit models (predictor table-A rec0): row r<7 has 9*k if k<=r else 0x8000+9*k-1; col7 preserves sentinel 0x8000; row7 zero filler. */
extern const uint16_t lolz_target7_step9_10e0[8][8];

/* lolz_target8_step8_11a0: VA 0x1400011a0, 128 bytes, const uint16_t[8][8] (uint16 little-endian targets, [8 rows][8 words]) -- Target rows for 8-symbol 15-bit models (DXT/Predictor table-A & DXT5 alpha indices): row r has 8*k if k<=r else 0x8000+8*k-1. */
extern const uint16_t lolz_target8_step8_11a0[8][8];

/* lolz_target32_step4_1260: VA 0x140001260, 2048 bytes, const uint16_t[32][32] (uint16 little-endian targets, [32 rows][32 words]) -- Target rows for 32-symbol 15-bit predictor models (table-A rec1/2): 4*k if k<=r else 0x8000+4*k-1; stride 0x40. */
extern const uint16_t lolz_target32_step4_1260[32][32];

/* lolz_target9_step7_1aa0: VA 0x140001aa0, 288 bytes, const uint16_t[9][16] (uint16 little-endian targets, [9 rows][16-word slot]) -- Target rows for 9-symbol 15-bit models (table-B rec0): cols0..8 are 7*k if k<=r else 0x8000+7*k-1; col9 sentinel 0x8000; cols10..15 zero; stride 0x20. */
extern const uint16_t lolz_target9_step7_1aa0[9][16];

/* lolz_target16_step8_1c00: VA 0x140001c00, 512 bytes, const uint16_t[16][16] (uint16 little-endian targets, [16 rows][16 words]) -- Target rows for 16-symbol 15-bit models updated with shift 7 (raw-graphic models and table-B rec1..3): 8*k if k<=r else 0x8000+8*k-1. */
extern const uint16_t lolz_target16_step8_1c00[16][16];

/* lolz_target8_step32_1e40: VA 0x140001e40, 128 bytes, const uint16_t[8][8] (uint16 little-endian targets, [8 rows][8 words]) -- Target rows for 8-symbol 15-bit models with step 0x20: 0x20*k if k<=r else 0x8000+0x20*k-1; used by raw/DXT predictor routines. */
extern const uint16_t lolz_target8_step32_1e40[8][8];

/* lolz_target16_step4_1f00: VA 0x140001f00, 512 bytes, const uint16_t[16][16] (uint16 little-endian targets, [16 rows][16 words]) -- Target rows for 16-symbol 15-bit models updated with shift 6 (DXT3 explicit alpha, value decoder 0x14002eab0/0x14002e630, match helpers): 4*k if k<=r else 0x8000+4*k-1. */
extern const uint16_t lolz_target16_step4_1f00[16][16];

/* lolz_target32_step2_2140: VA 0x140002140, 2048 bytes, const uint16_t[32][32] (uint16 little-endian targets, [32 rows][32 words]) -- Target rows for 32-symbol 15-bit LDMF models (0x14002dc90/0x14002e160), shift 6: 2*k if k<=r else 0x8000+2*k-1. */
extern const uint16_t lolz_target32_step2_2140[32][32];

/* lolz_target16_step2_2980: VA 0x140002980, 512 bytes, const uint16_t[16][16] (uint16 little-endian targets, [16 rows][16 words]) -- Shared target rows for 16-symbol 15-bit models (chunk header, value trees, LDMF first-level): 2*k if k<=r else 0x8000+2*k-1. */
extern const uint16_t lolz_target16_step2_2980[16][16];

/* lolz_target4_step32_2d40: VA 0x140002d40, 64 bytes, const uint16_t[4][8] (uint16 little-endian 8-word row slots, [4 rows][8 words]) -- Target rows for 4-symbol 15-bit DXT color-index selector (0x140033060/0x1400319f0), shift 7: cols0..3 are 0x20*k if k<=r else 0x8000+0x20*k-1; col4 sentinel 0x8000; rest zero; row stride 0x10. */
extern const uint16_t lolz_target4_step32_2d40[4][8];

/* lolz_target8_step16_2f20: VA 0x140002f20, 128 bytes, const uint16_t[8][8] (uint16 little-endian targets, [8 rows][8 words]) -- Target rows for 8-symbol 15-bit match-class/rep models (0x140035820 and cm=0 0x140039ae0): 0x10*k if k<=r else 0x8000+0x10*k-1. */
extern const uint16_t lolz_target8_step16_2f20[8][8];

/* lolz_ptr_raw_predictors_2b80: VA 0x140002b80, 384 bytes, const uint64_t[8][6] (uint64 little-endian original-image function VAs (map to loly code)) -- Raw-graphic predictor records (8 records x 0x30 bytes = 6 qwords): each record is {cost_va,0,0,0,decA_va,decB_va}; records 0..7 cover raw 8/16/24/32-bit model records 0/1. */
extern const uint64_t lolz_ptr_raw_predictors_2b80[8][6];

/* lolz_ptr_dxt_color_2d80: VA 0x140002d80, 144 bytes, const uint64_t[3][6] (uint64 little-endian original-image function VAs) -- DXT color-endpoint predictor records (3 records x 0x30 bytes): {cost_va,0,0,0,decA_va,decB_va} for table A (dmX 0..2). */
extern const uint64_t lolz_ptr_dxt_color_2d80[3][6];

/* lolz_ptr_dxt_alpha_2e20: VA 0x140002e20, 192 bytes, const uint64_t[4][6] (uint64 little-endian original-image function VAs) -- DXT alpha-endpoint predictor records (4 records x 0x30 bytes): {cost_a_va,0,0,0,decA_va,decB_va} for table B (dmY 0..3). */
extern const uint64_t lolz_ptr_dxt_alpha_2e20[4][6];

/* lolz_bitpat_1f0b0_a060: VA 0x14000a060, 64 bytes, const uint8_t[64] (bytes (0/1 entries; 64-byte table)) -- Predictor context bit-pattern table used by raw-model decA 0x14001f0b0. */
extern const uint8_t lolz_bitpat_1f0b0_a060[64];

/* lolz_bitpat_1f5a0_a0a0: VA 0x14000a0a0, 64 bytes, const uint8_t[64] (bytes (0/1 entries; 64-byte table)) -- Predictor context bit-pattern table used by raw-model decB 0x14001f5a0. */
extern const uint8_t lolz_bitpat_1f5a0_a0a0[64];

/* lolz_bitpat_21b40_a0e0: VA 0x14000a0e0, 64 bytes, const uint8_t[64] (bytes (0/1 entries; 64-byte table)) -- Predictor context bit-pattern table used by raw-model decA 0x140021b40. */
extern const uint8_t lolz_bitpat_21b40_a0e0[64];

/* lolz_bitpat_220b0_a120: VA 0x14000a120, 64 bytes, const uint8_t[64] (bytes (0/1 entries; 64-byte table)) -- Predictor context bit-pattern table used by raw-model decB 0x1400220b0. */
extern const uint8_t lolz_bitpat_220b0_a120[64];

/* lolz_bitpat_24520_a160: VA 0x14000a160, 64 bytes, const uint8_t[64] (bytes (0/1 entries; 64-byte table)) -- Predictor context bit-pattern table used by raw-model decA 0x140024520. */
extern const uint8_t lolz_bitpat_24520_a160[64];

/* lolz_bitpat_24a60_a1a0: VA 0x14000a1a0, 64 bytes, const uint8_t[64] (bytes (0/1 entries; 64-byte table)) -- Predictor context bit-pattern table used by raw-model decB 0x140024a60. */
extern const uint8_t lolz_bitpat_24a60_a1a0[64];

/* lolz_bitpat_27870_a1e0: VA 0x14000a1e0, 64 bytes, const uint8_t[64] (bytes (0/1 entries; 64-byte table)) -- Predictor context bit-pattern table used by raw-model decA 0x140027870. */
extern const uint8_t lolz_bitpat_27870_a1e0[64];

/* lolz_bitpat_27e60_a220: VA 0x14000a220, 64 bytes, const uint8_t[64] (bytes (0/1 entries; 64-byte table)) -- Predictor context bit-pattern table used by raw-model decB 0x140027e60. */
extern const uint8_t lolz_bitpat_27e60_a220[64];

/* lolz_pred_mask_a3c0: VA 0x14000a3c0, 16 bytes, const uint8_t[16] (bytes (16-byte vector mask)) -- SIMD byte mask (16 x 0x01) used by table-A cost/dec routines. */
extern const uint8_t lolz_pred_mask_a3c0[16];

/* lolz_pred_mask_a3d0: VA 0x14000a3d0, 16 bytes, const uint32_t[4] (uint32 little-endian lanes) -- SIMD lane mask 0x001f3f1f repeated 4 times (used when packing predictor context bytes in table-A routines). */
extern const uint32_t lolz_pred_mask_a3d0[4];

/* lolz_pred_ones_a3e0: VA 0x14000a3e0, 16 bytes, const uint32_t[4] (uint32 little-endian lanes) -- SIMD lanes all 1 (4 x uint32 1) used by table-B predictor routines. */
extern const uint32_t lolz_pred_ones_a3e0[4];

/* lolz_pred_mask_a3f0: VA 0x14000a3f0, 16 bytes, const uint16_t[8] (uint16 little-endian lanes) -- SIMD mask for raw predictor updates: u16 lanes {0xffff x4, 0, 0xffff x3}. */
extern const uint16_t lolz_pred_mask_a3f0[8];

/* lolz_pred_mask_a400: VA 0x14000a400, 16 bytes, const uint16_t[8] (uint16 little-endian lanes) -- SIMD mask of u16 lanes all 1 used by raw predictor weight updates. */
extern const uint16_t lolz_pred_mask_a400[8];

/* lolz_pred_mask_a410: VA 0x14000a410, 16 bytes, const uint16_t[8] (uint16 little-endian lanes) -- SIMD mask of u16 lanes all 0x00ff (low-byte mask) for predictor delta clipping. */
extern const uint16_t lolz_pred_mask_a410[8];

/* lolz_pred_mask_a420: VA 0x14000a420, 16 bytes, const uint16_t[8] (uint16 little-endian lanes) -- SIMD mask: 6 u16 lanes 0xffff then 2 zero lanes, used by raw 24-bit predictors. */
extern const uint16_t lolz_pred_mask_a420[8];

/* lolz_color_mul_a430: VA 0x14000a430, 16 bytes, const uint16_t[8] (uint16 little-endian lanes) -- DXT color interpolation multiplier: 8 u16 lanes of 0x56 (86/256). */
extern const uint16_t lolz_color_mul_a430[8];

/* lolz_alpha_coeff_a440: VA 0x14000a440, 16 bytes, const uint16_t[8] (uint16 little-endian coefficients) -- DXT5 alpha endpoint blend coefficients A (branch c0<c1): {7,0,6,5,4,3,2,1}. */
extern const uint16_t lolz_alpha_coeff_a440[8];

/* lolz_alpha_coeff_a450: VA 0x14000a450, 16 bytes, const uint16_t[8] (uint16 little-endian coefficients) -- DXT5 alpha endpoint blend coefficients B: {0,7,1,2,3,4,5,6}. */
extern const uint16_t lolz_alpha_coeff_a450[8];

/* lolz_alpha_coeff_a460: VA 0x14000a460, 16 bytes, const uint16_t[8] (uint16 little-endian lanes) -- DXT5 alpha endpoint blend multiplier: 8 u16 lanes of 0x24 (36/256). */
extern const uint16_t lolz_alpha_coeff_a460[8];

/* lolz_alpha_coeff_a470: VA 0x14000a470, 16 bytes, const uint16_t[8] (uint16 little-endian coefficients) -- DXT5 alpha endpoint blend coefficients C (other branch): {5,0,4,3,2,1,0,0}. */
extern const uint16_t lolz_alpha_coeff_a470[8];

/* lolz_alpha_coeff_a480: VA 0x14000a480, 16 bytes, const uint16_t[8] (uint16 little-endian coefficients) -- DXT5 alpha endpoint blend coefficients D: {0,5,1,2,3,4,0,0}. */
extern const uint16_t lolz_alpha_coeff_a480[8];

/* lolz_alpha_coeff_a490: VA 0x14000a490, 16 bytes, const uint16_t[8] (uint16 little-endian lanes) -- DXT5 alpha endpoint blend multiplier: 8 u16 lanes of 0x33 (51/256). */
extern const uint16_t lolz_alpha_coeff_a490[8];

/* lolz_pred_pack_a4d0: VA 0x14000a4d0, 64 bytes, const uint32_t[16] (uint32 little-endian values (8-entry pattern repeated twice)) -- Two copies of the 8-entry predictor context packing table used by DXT table-A routines (index*4 read as int). */
extern const uint32_t lolz_pred_pack_a4d0[16];
/* alias 0x14000a4f0 (32 bytes): lolz_pred_pack_a4d0 + element 8 -- 0x14000a4f0 window = second copy (8 u32) used by 0x1400179b0 */

#ifdef __cplusplus
}
#endif

#endif /* LOLY_TABLES_H */
