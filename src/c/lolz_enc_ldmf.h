/*
 * lolz_enc_ldmf.h -- encoder-side ldmf (long-distance match finder): blob
 * encoder inverse of lolz_ldmf.c, long-distance match finder and descriptor
 * piece/skip planner (port of tools/ref/lolz_refenc_ldmf.py).
 */
#ifndef LOLZ_ENC_LDMF_H
#define LOLZ_ENC_LDMF_H

#include <stddef.h>
#include <stdint.h>

#include "lolz_common.h"

/* Longest descriptor piece.  The format allows 65535, but the original
 * decoder reads pieces it has swapped out to its temp file through a 32 KiB
 * buffer and crashes on longer ones; the original packer stays <= 32767. */
#define LOLZ_ENC_LDMF_MAX_PIECE 32767u

/* A single ldmf descriptor piece (destination, source, length).  Length is
 * 1..LOLZ_ENC_LDMF_MAX_PIECE; source spans advance monotonically without
 * overlap and stay
 * before their destination. */
typedef struct lolz_enc_ldmf_piece {
    uint64_t dest;
    uint64_t src;
    uint32_t len;
} lolz_enc_ldmf_piece;

/* Half-open byte span [start, end) covered by an ldmf match (skip span in the
 * LZ token stream / raw-fallback safety intervals). */
typedef struct lolz_enc_ldmf_span {
    uint64_t start;
    uint64_t end;
} lolz_enc_ldmf_span;

/* Raw long-distance match before splitting at chunk boundaries / 65535. */
typedef struct lolz_enc_ldmf_match {
    uint64_t dest;
    uint64_t src;
    uint64_t len;
} lolz_enc_ldmf_match;

typedef struct lolz_enc_ldmf_plan {
    lolz_enc_ldmf_piece *pieces;
    size_t npieces;
    /* Per-chunk merged skip spans, flattened; chunk k owns
     * spans[chunk_off[k] .. chunk_off[k+1]). */
    lolz_enc_ldmf_span *spans;
    size_t nspans;
    size_t *chunk_off;
    size_t nchunks;
} lolz_enc_ldmf_plan;

void lolz_enc_ldmf_plan_init(lolz_enc_ldmf_plan *plan);
void lolz_enc_ldmf_plan_free(lolz_enc_ldmf_plan *plan);

/*
 * Long-distance match finder: returns non-overlapping matches sorted by
 * destination whose source is outside the dictionary window
 * (dest - src > dict_bytes), whose source spans advance monotonically without
 * overlap and whose length is at least min_len.  parser_level 0..2 selects
 * the hash grid step (16/8/4 bytes, clamped coarser when the memory budget
 * cannot hold the table); memory_level 0..9 scales the hash-table memory
 * budget (16 MiB << min(level,4)).  Work and memory are bounded.  Returns 1 on
 * success (possibly zero matches) and 0 on error/cancel (ctx filled).
 */
int lolz_enc_ldmf_find_matches(const uint8_t *data, size_t len,
                               uint64_t dict_bytes, uint32_t min_len,
                               uint32_t parser_level, uint32_t memory_level,
                               lolz_enc_ldmf_match **out,
                               size_t *out_count, lolz_ctx *ctx);

/*
 * Build the complete pieces and per-chunk skip spans for the given chunk
 * layout (chunk_starts/ends sorted, contiguous, covering [0, len)).
 */
int lolz_enc_ldmf_plan_build(const uint8_t *data, size_t len,
                             uint64_t dict_bytes, uint32_t min_len,
                             uint32_t parser_level, uint32_t memory_level,
                             const uint64_t *chunk_starts,
                             const uint64_t *chunk_ends, size_t nchunks,
                             lolz_enc_ldmf_plan *plan, lolz_ctx *ctx);

/*
 * Encode a complete ldmf blob (forward adaptive rANS, exact inverse of the
 * decoder LdmfBlobDecoder): fields f1..f4, regular/copy-B/run/flush descriptor
 * commands, closing entry and final flush command.  The planner uses regular
 * entries plus the flush command (matching the WP25 prototype); the copy-B
 * and run command encoders are included for completeness.  Returns 1 on
 * success and stores a malloc'd blob in *out_blob (caller frees).
 */
int lolz_enc_ldmf_encode_blob(uint64_t total_size,
                              const lolz_enc_ldmf_piece *pieces,
                              size_t npieces, uint64_t dict_bytes,
                              uint8_t **out_blob, size_t *out_len,
                              lolz_ctx *ctx);

#endif /* LOLZ_ENC_LDMF_H */
