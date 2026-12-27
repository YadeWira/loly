/*
 * lolz_enc_lz.h -- encoder-side LZ token state, greedy matchfinder and
 * type-0/detection chunk token event encoding (inverse of the decoder core).
 */
#ifndef LOLZ_ENC_LZ_H
#define LOLZ_ENC_LZ_H

#include <stddef.h>
#include <stdint.h>

#include "lolz_common.h"
#include "lolz_enc_rans.h"
#include "lolz_enc_ldmf.h"
#include "lolz_enc_rolz.h"

#define LOLZ_ENC_B50_BYTES 0xE5FE8u
#define LOLZ_ENC_B58_BYTES 0x1B96C0u
#define LOLZ_ENC_B70_BYTES 0x2A7C00u
#define LOLZ_ENC_B78_BYTES 0x207800u

typedef struct lolz_enc_state {
    int cm;
    uint64_t dict_bytes;
    uint32_t block_count;
    lolz_ring ring;
    uint16_t *b50;
    uint16_t *b58;
    uint16_t *b70;
    uint16_t *b78;
    uint16_t *b68;            /* class 11 models; NULL without rolz */
    lolz_enc_rolz_codes rolz_codes;
    uint64_t hist[22];
    int lit_state;
    uint64_t ppos;
    uint64_t abs_pos;
    uint32_t ctx_mask;
    uint32_t predictor_state[3];
    uint64_t raw_last[4];
    int gm;
    int dmX;
    int dmY;
    uint32_t sh_bm;
    uint32_t sh_bc;
    uint32_t sh_bll;
    uint32_t sh_blo;
    uint32_t sh_blr;
} lolz_enc_state;

int lolz_enc_state_init(lolz_enc_state *st, int cm, uint32_t dict_field,
                        int gm, int dmX, int dmY,
                        int bm, int bc, int bll, int blr, int blo,
                        lolz_ctx *c);
void lolz_enc_state_free(lolz_enc_state *st);
/* Add the class 11 models for a stream written with rt=1 and this rd. */
int lolz_enc_state_enable_rolz(lolz_enc_state *st, int rd, lolz_ctx *c);

typedef struct lolz_enc_snap {
    uint16_t *b50;
    uint16_t *b58;
    uint16_t *b70;
    uint16_t *b78;
    uint16_t *b68;
    uint64_t hist[22];
    int lit_state;
    uint64_t ppos;
    uint64_t abs_pos;
    uint32_t ctx_mask;
    uint32_t predictor_state[3];
    uint64_t raw_last[4];
} lolz_enc_snap;

int lolz_enc_snap_init(lolz_enc_snap *snap, int rolz, lolz_ctx *c);
void lolz_enc_snap_free(lolz_enc_snap *snap);
void lolz_enc_state_snapshot(const lolz_enc_state *st, lolz_enc_snap *snap);
/* Restore all adaptive model/history state, leaving the ring untouched. */
void lolz_enc_state_restore(lolz_enc_state *st, const lolz_enc_snap *snap);
void lolz_enc_state_rollback_raw(lolz_enc_state *st,
                                 const lolz_enc_snap *snap, uint64_t clen);

/* Hash-chain matchfinder over one input slice. */
typedef struct lolz_enc_cand {
    uint32_t len;
    uint32_t dm1;
} lolz_enc_cand;

struct lolz_enc_parser;

typedef struct lolz_enc_matcher {
    const uint8_t *data;
    size_t n;
    uint64_t dict_bytes;
    uint32_t max_chain;
    int no_lz;
    uint64_t *hist;
    int32_t *head3;
    int32_t *head2;
    int32_t *prev3;      /* ring of prev_size entries, position mod size */
    size_t prev_size;
    size_t inserted;
    size_t chunk_start;
    size_t chunk_end;
    /* Parser configuration set by lolz_enc_parser_init. */
    int parser_mode;
    uint32_t parser_paths;
    uint32_t parser_oh;
    uint32_t parser_os;
    uint32_t parser_long_skip;
    int parser_short_lens;
    int parser_short_rep;
    struct lolz_enc_parser *parser; /* optimal-parser workspace (lazy) */
    lolz_enc_rolz *rolz;      /* NULL unless class 11 is enabled */
} lolz_enc_matcher;

#define LOLZ_ENC_H3_BUCKETS 262144u
#define LOLZ_ENC_MAX_CANDS 1026u

int lolz_enc_matcher_init(lolz_enc_matcher *m, const uint8_t *data,
                          size_t n, uint64_t dict_bytes, uint32_t chunk_max,
                          uint32_t max_chain, int no_lz, uint64_t *hist,
                          lolz_ctx *c);
void lolz_enc_matcher_free(lolz_enc_matcher *m);
/* Take in everything before limit, so that the data before it may go. */
void lolz_enc_matcher_advance(lolz_enc_matcher *m, size_t limit);
int lolz_enc_matcher_enable_rolz(lolz_enc_matcher *m, lolz_ctx *c);

/*
 * Fill out[0..cap) with new-match candidates (length, dm1) with strictly
 * increasing lengths, mirroring the original MatchList / WP22 MatchFinder:
 * a 2-byte class-1 candidate first when available, then chain matches that
 * strictly improve the best length.  Positions are inserted monotonically up
 * to (but not including) pos.  Returns the candidate count.
 */
int lolz_enc_matcher_candidates(lolz_enc_matcher *m, size_t pos,
                                uint32_t maxlen_cap, lolz_enc_cand *out,
                                int cap);

/* Snapshot of matcher hash-chain state for candidate model trials. */
typedef struct lolz_enc_msnap {
    int32_t *head3;
    int32_t *head2;
    size_t n;
    size_t inserted;
    lolz_enc_rolz *rolz;
} lolz_enc_msnap;

int lolz_enc_msnap_init(lolz_enc_msnap *snap, const lolz_enc_matcher *m,
                        lolz_ctx *c);
void lolz_enc_msnap_free(lolz_enc_msnap *snap);
void lolz_enc_msnap_take(const lolz_enc_matcher *m, lolz_enc_msnap *snap);
void lolz_enc_msnap_restore(lolz_enc_matcher *m, const lolz_enc_msnap *snap);
/* Only the rolz history, which unlike the hash chains depends on how the
 * bytes were coded: needed even when there is a single trial. */
void lolz_enc_msnap_take_rolz(const lolz_enc_matcher *m,
                              lolz_enc_msnap *snap);
void lolz_enc_msnap_restore_rolz(lolz_enc_matcher *m,
                                 const lolz_enc_msnap *snap);

/* Returns 0 = literal, 1 = new match, 2 = rep match; sets *len and *arg. */
int lolz_enc_matcher_choose(lolz_enc_matcher *m, size_t rel,
                            uint32_t *len, uint64_t *arg);

/*
 * Encode one chunk of bytes as tokens of chunk type typ (0, 1..7, 12..15)
 * into ev, updating models, ring, history and lit_state exactly as the
 * decoder would.  aux is the chunk header C width hint (used by types
 * 1..7).  Returns 1 on success; on failure sets c->failed.
 */
int lolz_enc_state_encode_chunk(lolz_enc_state *st, lolz_enc_matcher *m,
                                lolz_enc_evvec *ev,
                                const uint8_t *sdata, size_t total,
                                int typ, uint32_t aux, int match_min,
                                lolz_ctx *c);

/*
 * ldmf-aware variant: spans (if any) are absolute output skip ranges inside
 * this chunk that must be copied without emitting LZ events, mirroring the
 * decoder's ldmf take_match branch (ring write, lit_state ldmf transition,
 * last byte update).  Only LZ chunk types are supported with spans.
 */
int lolz_enc_state_encode_chunk_ldmf(lolz_enc_state *st,
                                     lolz_enc_matcher *m,
                                     lolz_enc_evvec *ev,
                                     const uint8_t *sdata, size_t total,
                                     int typ, uint32_t aux, int match_min,
                                     const lolz_enc_ldmf_span *spans,
                                     size_t nspans, lolz_ctx *c);

#endif /* LOLZ_ENC_LZ_H */
