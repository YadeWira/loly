/* SPDX-License-Identifier: MIT */
/* Every symbol the objects share carries the reserved prefix lzdec_i_, so the
   static library cannot clash with the program it is linked into. */
#ifndef LZ_NAMES_H
#define LZ_NAMES_H

#define lz_alloc        lzdec_i_alloc
#define lz_grow         lzdec_i_grow
#define lz_free         lzdec_i_free
#define lz_fail         lzdec_i_fail
#define lz_heap_release lzdec_i_heap_release
#define lz_win_grow     lzdec_i_win_grow
#define lz_tick         lzdec_i_tick
#define lz_report       lzdec_i_report
#define lz_model_init   lzdec_i_lz_model_init
#define lz_literal      lzdec_i_literal
#define lz_match        lzdec_i_match
#define tex_model_init  lzdec_i_tex_model_init
#define smp_model_init  lzdec_i_smp_model_init
#define tok_colour_ends     lzdec_i_tok_colour_ends
#define tok_colour_indices  lzdec_i_tok_colour_indices
#define tok_alpha4          lzdec_i_tok_alpha4
#define tok_alpha_ends      lzdec_i_tok_alpha_ends
#define tok_alpha_indices   lzdec_i_tok_alpha_indices
#define tok_sample          lzdec_i_tok_sample
#define selector_update     lzdec_i_selector_update
#define far_new         lzdec_i_far_new
#define far_step_save   lzdec_i_far_step_save
#define far_step_copy   lzdec_i_far_step_copy
#define far_room        lzdec_i_far_room
#define pool_new        lzdec_i_pool_new
#define pool_slot       lzdec_i_pool_slot
#define pool_submit     lzdec_i_pool_submit
#define pool_drain      lzdec_i_pool_drain
#define pool_free       lzdec_i_pool_free
#define pool_emit       lzdec_i_pool_emit
#define pool_cancelled  lzdec_i_pool_cancelled

#endif
