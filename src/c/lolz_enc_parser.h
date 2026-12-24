/*
 * lolz_enc_parser.h -- encoder-side token selection: exact pre-update price
 * model and greedy / lazy / receding-horizon optimal parser (port of
 * tools/ref/lolz_refenc_opt.py).
 */
#ifndef LOLZ_ENC_PARSER_H
#define LOLZ_ENC_PARSER_H

#include <stddef.h>
#include <stdint.h>

#include "lolz_common.h"
#include "lolz_enc_lz.h"

#define LOLZ_ENC_TOKEN_LITERAL 0
#define LOLZ_ENC_TOKEN_NEW     1
#define LOLZ_ENC_TOKEN_REP     2
#define LOLZ_ENC_TOKEN_ROLZ    3 /* class 11 */

/* Parser modes (config + matcher parser_mode).  AUTO is resolved at stream
 * level by encoding the greedy and optimal tokenisations and keeping the
 * smaller complete stream; the matcher itself only sees GREEDY/LAZY/OPTIMAL. */
#define LOLZ_ENC_PARSER_GREEDY  0
#define LOLZ_ENC_PARSER_LAZY    1
#define LOLZ_ENC_PARSER_OPTIMAL 2
#define LOLZ_ENC_PARSER_AUTO    3

typedef struct lolz_enc_tok {
    uint32_t arg;  /* literal byte, new/rolz dm1, or rep slot index  */
    uint16_t len;  /* token length (1 for literals)                  */
    uint8_t kind;  /* LOLZ_ENC_TOKEN_*                              */
    uint8_t age;   /* rolz: age of the history entry               */
} lolz_enc_tok;

/* Configure the parser workspace attached to a matchfinder. */
int lolz_enc_parser_init(lolz_enc_matcher *m, int mode, uint32_t paths,
                         uint32_t oh, uint32_t os_exp, uint32_t long_skip,
                         int match_lens_short);
/* Drop queued tokens (called at chunk boundaries / candidate trials). */
void lolz_enc_parser_reset(lolz_enc_matcher *m);
/* Release workspace (called from lolz_enc_matcher_free). */
void lolz_enc_parser_free(lolz_enc_matcher *m);

/*
 * Choose the next token at chunk-relative position rel.  Returns 0 for a
 * literal, 1 for a new match (*len_out, *arg_out = dm1), 2 for a rep match
 * (*len_out, *arg_out = history slot index), 3 for a rolz match (*len_out,
 * *arg_out = age << 32 | dm1), or -1 on error (ctx failed).
 */
int lolz_enc_parser_choose(lolz_enc_state *st, lolz_enc_matcher *m,
                           int typ, size_t rel, int lit_state,
                           uint32_t *len_out, uint64_t *arg_out,
                           lolz_ctx *c);

/* Exact pre-update token prices from the live encoder models (ctx is the
 * type-0/12..15/0x3e context row value at the token position; 0 for type 0).
 * They mirror the model offsets/updates of lolz_enc_lz.c and clash with no
 * encoder state during planning.  mc is a caller-owned uint32_t[16], zeroed
 * whenever st_i/ctx/last/rep0 change. */
uint32_t lolz_enc_price_literal(const lolz_enc_state *st, uint32_t ctx,
                                int st_i, uint8_t last, uint32_t rep0s,
                                uint8_t byte);
uint32_t lolz_enc_price_new_match(const lolz_enc_state *st, uint32_t ctx,
                                  int st_i, uint8_t last, uint32_t rep0s,
                                  uint64_t rep0_dist, uint32_t length,
                                  uint64_t dm1, uint32_t *mc);
uint32_t lolz_enc_price_rep_match(const lolz_enc_state *st, uint32_t ctx,
                                  int st_i, uint8_t last, uint32_t rep0s,
                                  uint64_t rep0_dist, uint32_t length,
                                  int idx, uint64_t dm1, uint32_t *mc);

#endif /* LOLZ_ENC_PARSER_H */
