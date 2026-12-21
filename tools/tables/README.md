# Decoder static tables (`tools/tables/`)

Generated from the reference decoder `cls-lolz_x64.exe` (sha256 `d92f7c60256509f74e36d9b5aab041fe44999b1a3910d70aa83c9d01f062ea29`, 343040 bytes). The binary is read-only and is not stored in the repo.

## Files

- `extract_tables.py` - Python 3 stdlib-only extractor (`python3 -I`). Parses PE32+ sections programmatically for VA -> file offset mapping; resolves the binary from positional arg, `--bin`, `$LOLZ_REF_BIN`/`$LOLZ_BIN`, `$LOLY_REF/unpack/cls-lolz_x64.exe`, or the default `/mnt/IA_LAB/agentes/loly/ref/unpack/cls-lolz_x64.exe`. Emits deterministic C and manifest.
- `manifest.json` - one entry per extracted table: source VA, length, raw-byte SHA-256, C symbol/type, shape/unit/endianness, role, doc reference, and alias windows.
- `verify.py` - regenerates into a temp dir, checks byte-for-byte determinism, manifest hashes/sizes against the PE, compiles `src/c/lolz_tables.c` standalone with `gcc -std=c99 -Wall -Wextra`, compiles/runs a C sizeof+dump check, and cross-checks old WP5/WP6/WP7 artifacts.

```sh
python3 -I tools/tables/extract_tables.py
python3 -I tools/tables/verify.py
gcc -std=c99 -Wall -Wextra -c src/c/lolz_tables.c -o /tmp/lolz_tables.o
```

`src/c/lolz_tables.h` declares `extern const` arrays; `src/c/lolz_tables.c` defines them. Multi-byte tables are little-endian interpretations of the original PE bytes. Comment blocks in `lolz_tables.c` carry source VA, length, raw SHA-256, units and role.

## Extracted tables (77 tables, 25898 source bytes)

| C symbol | Source VA | Bytes | C type | Role |
|---|---|---:|---|---|
| `lolz_rep_class_a690` | `0x14000a690` | 7 | `uint8_t[7]` | Rep-class index table for match classes k=4..10 (a690[10]=0 override; see 0xa697 for classes 11..15). |
| `lolz_rep_select_a697` | `0x14000a697` | 16 | `uint8_t[16]` | Rep/symbol selector table for match class ids 0..15. |
| `lolz_type_map_low_a6a7` | `0x14000a6a7` | 16 | `uint8_t[16]` | Chunk-header primary alphabet symbol s1 (0..14) -> chunk type; index 15 is the escape marker (0x00) and selects the escape map. |
| `lolz_type_map_esc_a6b7` | `0x14000a6b7` | 16 | `uint8_t[16]` | Chunk-header escape alphabet symbol s2 (when s1==15) -> chunk type (0x10..0x13, 0x20..0x24). |
| `lolz_type_has_c_a6c7` | `0x14000a6c7` | 16 | `uint8_t[16]` | Per-type flag (types 0..15): non-zero means the third header value C is present/decoded (types 1..11). |
| `lolz_chunk_mult_a510` | `0x14000a510` | 16 | `uint32_t[4]` | Chunk size multipliers used with the width hint (state+0xc50) for chunk types 5..7: {2,4,4,4}. |
| `lolz_chunk_mask_5a98` | `0x140005a98` | 37 | `uint8_t[37]` | Chunk type 0..0x24 -> position-context bit mask (state+0xc39); types >= 0x25 leave the previous mask unchanged. |
| `lolz_ctx_state_5ac0` | `0x140005ac0` | 100 | `uint8_t[100]` | Context class byte 0..99 -> special-model state 0..13; 0x63 (99) is the 'no special model' sentinel. |
| `lolz_ctx_rows_5b40` | `0x140005b40` | 592 | `uint8_t[37][16]` | Chunk type (clamped to 0x24) -> 16-byte context-class row; indexed by output phase (pos-chunk_start)&mask. |
| `lolz_state_literal_a260` | `0x14000a260` | 16 | `uint8_t[16]` | Model-state transition after LITERAL token (state+0x60 slot update). |
| `lolz_state_match_123_11_a270` | `0x14000a270` | 16 | `uint8_t[16]` | Model-state transition after match classes 1/2/3/11 (0x0a x10, 0x0d x5, 0x0a). |
| `lolz_state_match_other_a280` | `0x14000a280` | 16 | `uint8_t[16]` | Model-state transition after match classes 4..10 and 12..15 (0x0b x10, 0x0e x5, 0x0b). |
| `lolz_state_rep0_a290` | `0x14000a290` | 16 | `uint8_t[16]` | Model-state transition after short rep0 (0x0c x10, 0x0e x5, 0x0c). |
| `lolz_state_data_a2a0` | `0x14000a2a0` | 16 | `uint8_t[16]` | Model-state transition after data-symbol token (all 0x0f). |
| `lolz_state_ldmf_a2b0` | `0x14000a2b0` | 16 | `uint8_t[16]` | Model-state transition after match/LDMF branch (all 0x0d). |
| `lolz_code_len_a6d7` | `0x14000a6d7` | 16 | `uint8_t[16]` | Bit lengths for the 16-slot chunk A/value length code table (state+0xbc0 builder); cumulative base sum 0x1058 (builder stops at >=0x1000). |
| `lolz_code_dist_a6e7` | `0x14000a6e7` | 31 | `uint8_t[31]` | Bit lengths for the 31-slot distance code table (state+0xbe0 builder); cumulative base sum 0x80000100 (builder threshold 0x7fffffe0). |
| `lolz_code_residual_a706` | `0x14000a706` | 16 | `uint8_t[16]` | Bit lengths for the 16-slot residual value/bitlen code table (state+0xc00 builder); cumulative base sum 0x101 (threshold 0x100). |
| `lolz_ldmf_map_a_a716` | `0x14000a716` | 15 | `uint8_t[15]` | LDMF MAP_A code table for FUN_14002eab0: bit length per slot, 15 slots, cumulative range 0x14c (builder limit 0x118). |
| `lolz_ldmf_map_b_a71e` | `0x14000a71e` | 16 | `uint8_t[16]` | LDMF MAP_B code table for FUN_14002e630: bit length per slot, 16 slots, cumulative range 0x10040. |
| `lolz_ldmf_state_a72e` | `0x14000a72e` | 24 | `uint8_t[24]` | LDMF descriptor model-state transition table (3x8): offsets 0/8/16 for regular/run/copy-B entry kinds; stored at state+0x8f8. |
| `lolz_price_table_5e60` | `0x140005e60` | 16384 | `uint16_t[8192]` | Price/cost lookup table indexed by (frequency delta >> 2) (u16 at 0x140005e60 + 2*index); used by DXT/raw predictor cost comparison routines. |
| `lolz_jump_cm1_dispatch_a880` | `0x14000a880` | 18 | `uint16_t[9]` | Switch jump table (9 u16 offsets) for special-model dispatch in the cm=1 main decoder 0x140029700 at 0x14002a077; target = 0x14002a08a + offset. |
| `lolz_jump_cm1_match_a894` | `0x14000a894` | 24 | `uint16_t[12]` | Switch jump table (12 u16 offsets) for match-class dispatch in 0x140035820 at 0x140035ab7; target = 0x140035aca + offset. |
| `lolz_jump_cm0_dispatch_a8ac` | `0x14000a8ac` | 18 | `uint16_t[9]` | Switch jump table (9 u16 offsets) for special-model dispatch in the cm=0 main decoder 0x140037790 at 0x1400380be; target = 0x1400380d1 + offset. |
| `lolz_jump_cm0_match_a8c0` | `0x14000a8c0` | 24 | `uint16_t[12]` | Switch jump table (12 u16 offsets) for match-class dispatch in the cm=0 helper 0x140039ae0 at 0x140039c0a; target = 0x140039c1d + offset. |
| `lolz_tpl_uniform7_10a0` | `0x1400010a0` | 16 | `uint16_t[8]` | Uniform 7-symbol CDF thresholds 0..6 (floor(k*32768/7)) plus sentinel word7=0x8000; 7-symbol model init. |
| `lolz_tpl_uniform8_1160` | `0x140001160` | 16 | `uint16_t[8]` | Uniform 8-symbol thresholds 0,0x1000..0x7000 (sentinel word8=0x8000 written separately by reset code). |
| `lolz_tpl_uniform32_1220` | `0x140001220` | 64 | `uint16_t[32]` | Uniform 32-symbol thresholds 0,0x400..0x7c00 (sentinel word32=0x8000 separate). |
| `lolz_tpl_uniform9_1a60` | `0x140001a60` | 32 | `uint16_t[16]` | Uniform 9-symbol model slot: thresholds floor(k*32768/9) k=0..8, sentinel word9=0x8000, words10..15 zero padding. |
| `lolz_tpl_uniform16_1bc0` | `0x140001bc0` | 32 | `uint16_t[16]` | Uniform 16-symbol thresholds 0,0x800..0x7800 (sentinel word16=0x8000 separate); used by b78/b70 resets. |
| `lolz_tpl_uniform8_1e00` | `0x140001e00` | 16 | `uint16_t[8]` | Uniform 8-symbol thresholds 0,0x1000..0x7000 (copy of 0x1160 values); b78 8-symbol sections. |
| `lolz_tpl_uniform16_1ec0` | `0x140001ec0` | 32 | `uint16_t[16]` | Uniform 16-symbol thresholds 0,0x800..0x7800; used by b70/b78/b68/b58/b60 init. |
| `lolz_tpl_uniform32_2100` | `0x140002100` | 64 | `uint16_t[32]` | Uniform 32-symbol thresholds 0,0x400..0x7c00; LDMF 32-symbol models. |
| `lolz_tpl_uniform4_2d00` | `0x140002d00` | 16 | `uint16_t[8]` | Uniform 4-symbol CDF template: thresholds 0,0x2000,0x4000,0x6000, sentinel 0x8000, then 3 zero words; copied by 0x14003db50 into DXT color-index selector models. |
| `lolz_tpl_uniform16_2940` | `0x140002940` | 32 | `uint16_t[16]` | Uniform 16-symbol CDF thresholds 0,0x800..0x7800 (sentinel 0x8000 written separately); chunk-header and value models. |
| `lolz_tpl_uniform8_2ee0` | `0x140002ee0` | 16 | `uint16_t[8]` | Uniform 8-symbol thresholds 0,0x1000..0x7000; b50 8-symbol regions. |
| `lolz_tpl_bin14_2000_a4a0` | `0x14000a4a0` | 16 | `uint16_t[8]` | Eight u16 copies of 0x2000: initial probability template for 14-bit binary models (M=0x4000). |
| `lolz_tpl_bin16_8000_a4b0` | `0x14000a4b0` | 16 | `uint16_t[8]` | Eight u16 copies of 0x8000: initial probability template for 16-bit binary models (M=0x10000). |
| `lolz_tpl_bin15_4000_a4c0` | `0x14000a4c0` | 16 | `uint16_t[8]` | Eight u16 copies of 0x4000: initial probability template for 15-bit binary models (M=0x8000). |
| `lolz_target7_step9_10e0` | `0x1400010e0` | 128 | `uint16_t[8][8]` | Target rows for 7-symbol 15-bit models (predictor table-A rec0): row r<7 has 9*k if k<=r else 0x8000+9*k-1; col7 preserves sentinel 0x8000; row7 zero filler. |
| `lolz_target8_step8_11a0` | `0x1400011a0` | 128 | `uint16_t[8][8]` | Target rows for 8-symbol 15-bit models (DXT/Predictor table-A & DXT5 alpha indices): row r has 8*k if k<=r else 0x8000+8*k-1. |
| `lolz_target32_step4_1260` | `0x140001260` | 2048 | `uint16_t[32][32]` | Target rows for 32-symbol 15-bit predictor models (table-A rec1/2): 4*k if k<=r else 0x8000+4*k-1; stride 0x40. |
| `lolz_target9_step7_1aa0` | `0x140001aa0` | 288 | `uint16_t[9][16]` | Target rows for 9-symbol 15-bit models (table-B rec0): cols0..8 are 7*k if k<=r else 0x8000+7*k-1; col9 sentinel 0x8000; cols10..15 zero; stride 0x20. |
| `lolz_target16_step8_1c00` | `0x140001c00` | 512 | `uint16_t[16][16]` | Target rows for 16-symbol 15-bit models updated with shift 7 (raw-graphic models and table-B rec1..3): 8*k if k<=r else 0x8000+8*k-1. |
| `lolz_target8_step32_1e40` | `0x140001e40` | 128 | `uint16_t[8][8]` | Target rows for 8-symbol 15-bit models with step 0x20: 0x20*k if k<=r else 0x8000+0x20*k-1; used by raw/DXT predictor routines. |
| `lolz_target16_step4_1f00` | `0x140001f00` | 512 | `uint16_t[16][16]` | Target rows for 16-symbol 15-bit models updated with shift 6 (DXT3 explicit alpha, value decoder 0x14002eab0/0x14002e630, match helpers): 4*k if k<=r else 0x8000+4*k-1. |
| `lolz_target32_step2_2140` | `0x140002140` | 2048 | `uint16_t[32][32]` | Target rows for 32-symbol 15-bit LDMF models (0x14002dc90/0x14002e160), shift 6: 2*k if k<=r else 0x8000+2*k-1. |
| `lolz_target16_step2_2980` | `0x140002980` | 512 | `uint16_t[16][16]` | Shared target rows for 16-symbol 15-bit models (chunk header, value trees, LDMF first-level): 2*k if k<=r else 0x8000+2*k-1. |
| `lolz_target4_step32_2d40` | `0x140002d40` | 64 | `uint16_t[4][8]` | Target rows for 4-symbol 15-bit DXT color-index selector (0x140033060/0x1400319f0), shift 7: cols0..3 are 0x20*k if k<=r else 0x8000+0x20*k-1; col4 sentinel 0x8000; rest zero; row stride 0x10. |
| `lolz_target8_step16_2f20` | `0x140002f20` | 128 | `uint16_t[8][8]` | Target rows for 8-symbol 15-bit match-class/rep models (0x140035820 and cm=0 0x140039ae0): 0x10*k if k<=r else 0x8000+0x10*k-1. |
| `lolz_ptr_raw_predictors_2b80` | `0x140002b80` | 384 | `uint64_t[8][6]` | Raw-graphic predictor records (8 records x 0x30 bytes = 6 qwords): each record is {cost_va,0,0,0,decA_va,decB_va}; records 0..7 cover raw 8/16/24/32-bit model records 0/1. |
| `lolz_ptr_dxt_color_2d80` | `0x140002d80` | 144 | `uint64_t[3][6]` | DXT color-endpoint predictor records (3 records x 0x30 bytes): {cost_va,0,0,0,decA_va,decB_va} for table A (dmX 0..2). |
| `lolz_ptr_dxt_alpha_2e20` | `0x140002e20` | 192 | `uint64_t[4][6]` | DXT alpha-endpoint predictor records (4 records x 0x30 bytes): {cost_a_va,0,0,0,decA_va,decB_va} for table B (dmY 0..3). |
| `lolz_bitpat_1f0b0_a060` | `0x14000a060` | 64 | `uint8_t[64]` | Predictor context bit-pattern table used by raw-model decA 0x14001f0b0. |
| `lolz_bitpat_1f5a0_a0a0` | `0x14000a0a0` | 64 | `uint8_t[64]` | Predictor context bit-pattern table used by raw-model decB 0x14001f5a0. |
| `lolz_bitpat_21b40_a0e0` | `0x14000a0e0` | 64 | `uint8_t[64]` | Predictor context bit-pattern table used by raw-model decA 0x140021b40. |
| `lolz_bitpat_220b0_a120` | `0x14000a120` | 64 | `uint8_t[64]` | Predictor context bit-pattern table used by raw-model decB 0x1400220b0. |
| `lolz_bitpat_24520_a160` | `0x14000a160` | 64 | `uint8_t[64]` | Predictor context bit-pattern table used by raw-model decA 0x140024520. |
| `lolz_bitpat_24a60_a1a0` | `0x14000a1a0` | 64 | `uint8_t[64]` | Predictor context bit-pattern table used by raw-model decB 0x140024a60. |
| `lolz_bitpat_27870_a1e0` | `0x14000a1e0` | 64 | `uint8_t[64]` | Predictor context bit-pattern table used by raw-model decA 0x140027870. |
| `lolz_bitpat_27e60_a220` | `0x14000a220` | 64 | `uint8_t[64]` | Predictor context bit-pattern table used by raw-model decB 0x140027e60. |
| `lolz_pred_mask_a3c0` | `0x14000a3c0` | 16 | `uint8_t[16]` | SIMD byte mask (16 x 0x01) used by table-A cost/dec routines. |
| `lolz_pred_mask_a3d0` | `0x14000a3d0` | 16 | `uint32_t[4]` | SIMD lane mask 0x001f3f1f repeated 4 times (used when packing predictor context bytes in table-A routines). |
| `lolz_pred_ones_a3e0` | `0x14000a3e0` | 16 | `uint32_t[4]` | SIMD lanes all 1 (4 x uint32 1) used by table-B predictor routines. |
| `lolz_pred_mask_a3f0` | `0x14000a3f0` | 16 | `uint16_t[8]` | SIMD mask for raw predictor updates: u16 lanes {0xffff x4, 0, 0xffff x3}. |
| `lolz_pred_mask_a400` | `0x14000a400` | 16 | `uint16_t[8]` | SIMD mask of u16 lanes all 1 used by raw predictor weight updates. |
| `lolz_pred_mask_a410` | `0x14000a410` | 16 | `uint16_t[8]` | SIMD mask of u16 lanes all 0x00ff (low-byte mask) for predictor delta clipping. |
| `lolz_pred_mask_a420` | `0x14000a420` | 16 | `uint16_t[8]` | SIMD mask: 6 u16 lanes 0xffff then 2 zero lanes, used by raw 24-bit predictors. |
| `lolz_color_mul_a430` | `0x14000a430` | 16 | `uint16_t[8]` | DXT color interpolation multiplier: 8 u16 lanes of 0x56 (86/256). |
| `lolz_alpha_coeff_a440` | `0x14000a440` | 16 | `uint16_t[8]` | DXT5 alpha endpoint blend coefficients A (branch c0<c1): {7,0,6,5,4,3,2,1}. |
| `lolz_alpha_coeff_a450` | `0x14000a450` | 16 | `uint16_t[8]` | DXT5 alpha endpoint blend coefficients B: {0,7,1,2,3,4,5,6}. |
| `lolz_alpha_coeff_a460` | `0x14000a460` | 16 | `uint16_t[8]` | DXT5 alpha endpoint blend multiplier: 8 u16 lanes of 0x24 (36/256). |
| `lolz_alpha_coeff_a470` | `0x14000a470` | 16 | `uint16_t[8]` | DXT5 alpha endpoint blend coefficients C (other branch): {5,0,4,3,2,1,0,0}. |
| `lolz_alpha_coeff_a480` | `0x14000a480` | 16 | `uint16_t[8]` | DXT5 alpha endpoint blend coefficients D: {0,5,1,2,3,4,0,0}. |
| `lolz_alpha_coeff_a490` | `0x14000a490` | 16 | `uint16_t[8]` | DXT5 alpha endpoint blend multiplier: 8 u16 lanes of 0x33 (51/256). |
| `lolz_pred_pack_a4d0` | `0x14000a4d0` | 64 | `uint32_t[16]` | Two copies of the 8-entry predictor context packing table used by DXT table-A routines (index*4 read as int). |

### Alias windows

- `lolz_tpl_uniform16_1bc0` + element 8: source `0x140001bd0`, 16 bytes, sha256 `3282806af9a5fdfc` (upper 8-word vector alias (0x140001bd0/1bd8))
- `lolz_tpl_uniform16_1ec0` + element 8: source `0x140001ed0`, 16 bytes, sha256 `3282806af9a5fdfc` (upper 8-word vector alias (0x140001ed0/1ed8))
- `lolz_tpl_uniform16_2940` + element 8: source `0x140002950`, 16 bytes, sha256 `3282806af9a5fdfc` (upper 8-word vector alias (0x140002950/2950))
- `lolz_tpl_bin14_2000_a4a0` + element 4: source `0x14000a4a8`, 8 bytes, sha256 `571c2442b51cf6df` (u16[4] upper half alias used by resets)
- `lolz_tpl_bin16_8000_a4b0` + element 4: source `0x14000a4b8`, 8 bytes, sha256 `ca48b1fec35bc33d` (u16[4] upper half alias used by resets)
- `lolz_tpl_bin15_4000_a4c0` + element 4: source `0x14000a4c8`, 8 bytes, sha256 `5f334a616ea0a4a7` (u16[4] upper half alias used by header/LDMF resets)
- `lolz_pred_pack_a4d0` + element 8: source `0x14000a4f0`, 32 bytes, sha256 `31f61cab5513b834` (0x14000a4f0 window = second copy (8 u32) used by 0x1400179b0)

## Cross-check notes vs Wave-2 scratch artifacts

Matches: WP5 raw dumps (`raw_targets_all_10e0.bin`, `raw_templates_10a0.bin`, `raw_freq_price_5e60.bin`, `raw_ctx_class_5b40.bin`, `raw_header_tables_a690.bin`), WP6 `codetables_human.txt` slot counts, and WP7 decoder dumps all match the binary (the WP7 files are byte-identical prefixes of the measured ranges).

Flagged (historical artifacts left unmodified):

- WP5 `tables.json`: `TREE_LEN_A6F7/A707/A717` are spurious 16-byte slices inside other tables; `TREE_LEN_A6E7` stores only 16 bytes although the 0xa6e7 distance table is 31 bytes. `PRED_CONSTS_A3C0` (0xd0 bytes) omits the final 16-byte 0xa490 row and is not split into typed arrays.

- WP6 `extract_all.py`: fixed 48/64-byte windows over-read adjacent code tables; `codetables.py` slot counts are correct (a6d7=16, a6e7=31, a706=16, a716=15, a71e=16).

- WP7: `0x14000a200` is mislabeled as float constants (it is 0/1 predictor bit-pattern data; 8 copies span 0xa060..0xa25f); `dec_target_1aa0.bin` over-reads (actual table 288 B); `dec_target_10e0.bin` is a 1024 B composite; `dec_chunk_tables_a6a7.bin` (128 B) spans several tables; `dec_chunk_header_tables_a260_anext.bin` does not match one binary range; `dec_ctx_a270.bin` spans 3 tables; `dec_ptr_2e10.bin` starts 16 B before the real table at 0x2e20; `dec_simdconst_a3c0.bin` over-reads to 0xa51f; `0x140001940` is not a table start. Missing: 0x140001e40, 0x140002d00, 0x140002d40, 0x140002f20, 0x14000a880..0xa8d7 jump tables, and the 0x14000a060..0xa25f bit-pattern copies.

- Documentation correction: lz-core §6.2's 64-byte 0xa6c7 list concatenates the 16-byte a6c7 table with a6d7/a6e7 bytes; ldmf-blocks' MAP_A "range 0x118" is the decoder builder threshold, while the extracted 15-byte encoding sums to 0x14c; detect-models' 0x2d40 description is a 4-row target slot with 4 target values + sentinel per 8-word row.

## Unresolved

- 0x14000a2c0..0x14000a3bf (256 bytes): 0x40..0xb0 value data embedded between the state transitions and SIMD constants; no reference from any decompiled decoder function or objdump RIP-relative operand was found. Not extracted as a decoder table (likely unused/encoder-side or dead data).
- 0x140005a80..0x140005a97 (24 zero bytes): compiler-generated zero-store constant used by 0x140028a40 to clear the tail of the ldmf history ring; not a data table.
- 0x140001000..0x14000109f (CRT _initterm pointer lists), 0x140002fa0..0x140005a97 CRT/runtime strings and pointers, and 0x14000a8e0.. CPUID feature-name data are not codec tables.
- Encoder-side tables in lolz_x64.exe (.rdata around 0x14008e000 and .data around 0x1400a2000) are out of scope for this decoder manifest.
