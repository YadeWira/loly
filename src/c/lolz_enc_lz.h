/*
 * lolz_enc_lz.h -- encoder-side LZ token state, greedy matchfinder and
 * type-0 token event encoding (inverse of the decoder LZ core).
 */
#ifndef LOLZ_ENC_LZ_H
#define LOLZ_ENC_LZ_H

#include <stddef.h>
#include <stdint.h>

#include "lolz_common.h"
#include "lolz_enc_rans.h"

#define LOLZ_ENC_B50_BYTES 0xE5FE8u
#define LOLZ_ENC_B58_BYTES 0x1B96C0u

typedef struct lolz_enc_state {
    int cm;
    uint64_t dict_bytes;
    uint32_t block_count;
    lolz_ring ring;
    uint16_t *b50;
    uint16_t *b58;
    uint64_t hist[22];
    int lit_state;
    uint64_t ppos;
    uint64_t abs_pos;
    uint32_t ctx_mask; /* type 0: always 0 */
    uint32_t sh_bm;
    uint32_t sh_bc;
    uint32_t sh_bll;
    uint32_t sh_blo;
    uint32_t sh_blr;
} lolz_enc_state;

int lolz_enc_state_init(lolz_enc_state *st, int cm, uint32_t dict_field,
                        lolz_ctx *c);
void lolz_enc_state_free(lolz_enc_state *st);

typedef struct lolz_enc_snap {
    uint16_t *b50;
    uint16_t *b58;
    uint64_t hist[22];
    int lit_state;
    uint64_t ppos;
    uint64_t abs_pos;
} lolz_enc_snap;

int lolz_enc_snap_init(lolz_enc_snap *snap, lolz_ctx *c);
void lolz_enc_snap_free(lolz_enc_snap *snap);
void lolz_enc_state_snapshot(const lolz_enc_state *st, lolz_enc_snap *snap);
void lolz_enc_state_rollback_raw(lolz_enc_state *st,
                                 const lolz_enc_snap *snap, uint64_t clen);

/* Greedy hash-chain matchfinder over one input slice. */
typedef struct lolz_enc_matcher {
    const uint8_t *data;
    size_t n;
    uint64_t dict_bytes;
    uint32_t max_chain;
    int no_lz;
    uint64_t *hist;
    int32_t *head3;
    int32_t *head2;
    int32_t *prev3;
    size_t inserted;
    size_t chunk_start;
    size_t chunk_end;
} lolz_enc_matcher;

#define LOLZ_ENC_H3_BUCKETS 262144u

int lolz_enc_matcher_init(lolz_enc_matcher *m, const uint8_t *data,
                          size_t n, uint64_t dict_bytes, uint32_t max_chain,
                          int no_lz, uint64_t *hist, lolz_ctx *c);
void lolz_enc_matcher_free(lolz_enc_matcher *m);

/* Returns 0 = literal, 1 = new match, 2 = rep match; sets *len and *arg. */
int lolz_enc_matcher_choose(lolz_enc_matcher *m, size_t rel,
                            uint32_t *len, uint64_t *arg);

/*
 * Encode one chunk of bytes as type-0 tokens into ev, updating models,
 * ring, history and lit_state exactly as the decoder would.
 * Returns 1 on success; on failure sets c->failed.
 */
int lolz_enc_state_encode_chunk(lolz_enc_state *st, lolz_enc_matcher *m,
                                lolz_enc_evvec *ev,
                                const uint8_t *sdata, size_t total,
                                lolz_ctx *c);

#endif /* LOLZ_ENC_LZ_H */
