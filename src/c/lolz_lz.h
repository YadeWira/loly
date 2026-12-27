/* lolz_lz.h -- the model state and rolz layout that the encoder's cost models
   work on. */
#ifndef LOLZ_LZ_H
#define LOLZ_LZ_H

#include <stddef.h>
#include <stdint.h>

#include "lolz_common.h"
#include "lolz_framing.h"
#include "lolz_ldmf.h"
#include "lolz_rans.h"

typedef struct lolz_templates {
    uint16_t *b50;
    uint16_t *b58;
    uint16_t *b70;
    uint16_t *b78;
    uint16_t *b90;
    uint16_t *ldmf;
    int built;
} lolz_templates;

typedef struct lolz_rolz lolz_rolz;

/* rolz (match class 11): layout of its model buffer (b68 of the original),
   as byte offsets. */
#define ROLZ_LEN_ESC 0x9b200u   /* ctx*0x2200 + state*0x22 below this */
#define ROLZ_SLOT    0x9bbb2u   /* 8 rows of 16 symbols */
#define ROLZ_BITS    0x9c4c2u   /* binary probabilities of the extra bits */
#define ROLZ_BYTES   (ROLZ_BITS + 0x200u)

typedef struct lolz_dec_state {
    const lolz_params *p;
    uint64_t dict_bytes;
    uint32_t block_count;
    lolz_ring ring;
    const lolz_templates *tpl;
    uint16_t *b50;
    uint16_t *b58;
    uint16_t *b70;
    uint16_t *b78;
    uint16_t *b90;
    lolz_rans hdr_r;
    int hdr_flagctx;
    int hdr_prev_type;
    lolz_ldmf_state *ldmf;
    lolz_rolz *rolz;          /* NULL unless the stream declares rt=1 */
    uint64_t hist[22];
    uint64_t abs_pos;
    uint64_t ppos;
    int lit_state;
    uint8_t last_byte;
    uint64_t produced_total;
    uint32_t ctx_mask;
    uint32_t predictor_state[3];
    uint64_t raw_last[4];
    uint32_t sh_bm;
    uint32_t sh_bc;
    uint32_t sh_bll;
    uint32_t sh_blo;
    uint32_t sh_blr;
    int ended;                /* the H stream's end mark was read */
    lolz_ctx *ctx;
} lolz_dec_state;

#endif /* LOLZ_LZ_H */
