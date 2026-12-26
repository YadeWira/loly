/* lolz_lz.h -- decoder templates, per-thread state and LZ core API. */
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

int lolz_templates_build(lolz_templates *t, lolz_ctx *c);
void lolz_templates_free(lolz_templates *t);

typedef struct lolz_rolz lolz_rolz;

/* rolz (match class 11): layout of its model buffer (b68 of the original),
   as byte offsets, and the 16 age codes selected by the header rd. */
#define ROLZ_LEN_ESC 0x9b200u   /* ctx*0x2200 + state*0x22 below this */
#define ROLZ_SLOT    0x9bbb2u   /* 8 rows of 16 symbols */
#define ROLZ_BITS    0x9c4c2u   /* binary probabilities of the extra bits */
#define ROLZ_BYTES   (ROLZ_BITS + 0x200u)

void lolz_rolz_codes(int rd, uint32_t base[16], uint8_t bits[16]);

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

int lolz_state_init(lolz_dec_state *st, const lolz_params *p,
                    const lolz_templates *tpl, lolz_ctx *c);
void lolz_state_free(lolz_dec_state *st);
int lolz_state_start_hdr(lolz_dec_state *st, const uint8_t *h, size_t hlen,
                         lolz_ctx *c);
int lolz_state_init_ldmf(lolz_dec_state *st, const uint8_t *blob, size_t len,
                         lolz_ctx *c);
/* The data records are over: fail unless this stream reached the end mark
   that closes its header stream.  Returns 0 after lolz_fail. */
int lolz_state_check_end(lolz_dec_state *st, lolz_ctx *c);
int lolz_decode_block(lolz_dec_state *st, const uint8_t *record,
                      size_t record_len, uint64_t block_size, lolz_ctx *c);

#endif /* LOLZ_LZ_H */
