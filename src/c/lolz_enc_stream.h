/*
 * lolz_enc_stream.h -- stream-level encoder orchestration: block/chunk
 * partitioning, settings header, mtt0/mtt1 framing, raw fallback and H stream.
 */
#ifndef LOLZ_ENC_STREAM_H
#define LOLZ_ENC_STREAM_H

#include <stddef.h>
#include <stdint.h>

#include "lolz_common.h"

typedef struct lolz_enc_cfg {
    int cm;               /* context mixing model (1 default)            */
    uint32_t dict_field;  /* settings dictionary units (1..127, *16 MiB) */
    uint32_t blockbyte;   /* settings blockbyte (block = (v+1)*2 MiB)    */
    uint32_t max_chain;   /* matchfinder hash-chain depth                */
    int parser_mode;      /* LOLZ_ENC_PARSER_* (AUTO resolved here)      */
    uint32_t parser_paths;/* optimal-parser DP arrivals per row (-tt)    */
    uint32_t parser_oh;   /* hard lookahead exponent 8..14 (-oh)         */
    uint32_t parser_os;   /* soft slice exponent 0..oh (-os)             */
    uint32_t parser_long_skip; /* long-match jump threshold (fba/fbb)    */
    int parser_short_lens;/* relax truncated match lengths (internal)    */
    int short_rep;        /* optimal parser may emit class 0 tokens      */
    uint32_t chunk_max;   /* max uncompressed bytes per coded chunk      */
    int raw_fallback;     /* emit raw type-0x3f chunk if coded not smaller */
    int lmode;            /* 0 = mtt0 shared stream, 1 = mtt1 blocks     */
    int detect;           /* 1 = automatic data-type selection           */
    int gm;               /* raw model gm byte (0..5)                    */
    int dmX;              /* DXT colour endpoint model selector (0..3)   */
    int dmY;              /* DXT5 alpha endpoint selector (0..4)         */
    int bm;               /* match class rep0lit context shift (0..6)    */
    int bc;               /* mixer o1 context shift (0..6)               */
    int bll;              /* literal low o1 context shift (0..8)         */
    int blr;              /* literal high rep0lit context shift (0..6)   */
    int blo;              /* literal high o1 context shift (0..8)        */
    int screen;           /* 1 = also try short chunks with all types  */
    int force_type;       /* internal test hook: -1 auto, else chunk type */
    int force_aux;        /* internal test hook: forced aux (when >=0)   */
    int match_min;        /* internal test hook: -1 default guard        */
    int no_lz;            /* internal test hook: disable match tokens     */
    int ldmf;             /* 1 = emit ldmf bit/blob/spans (mtt0 only)    */
    uint32_t ldmf_min_len;/* minimum long-match length (1<<ldmf-min-len) */
    uint32_t ldmf_memory; /* ldmf memory ratio 0..9 (hash budget)        */
    uint32_t ldmf_parser; /* ldmf parser level 0..2 (grid density)       */
    int threads;          /* 0 = auto, 1..256 requested (effective <=16) */
    int parallel;         /* 1 = independent AUTO passes may use threads */
    int model_pass;       /* 1 = AUTO also tries fewer model contexts     */
    int raw_detect;       /* 1 = also try raw models and row widths      */
    int rolz_rd;          /* -1 = off, else header rd with rt=1           */
    int stream;           /* 1 = keep what grows with the input on disk  */
} lolz_enc_cfg;

#define LOLZ_ENC_MAX_STREAMS 16

/*
 * The input as the encoder holds it: one copy.  mtt0 with several streams
 * deals the blocks out to one buffer per stream (lolz_enc_src_split) and the
 * whole input is then no longer needed; everything else encodes from data.
 */
typedef struct lolz_enc_src {
    const uint8_t *data;  /* whole input, not owned; NULL once split */
    size_t len;
    int streams;          /* mtt0 streams; 1 means no split */
    uint8_t *stream[LOLZ_ENC_MAX_STREAMS]; /* owned, when streams > 1 */
} lolz_enc_src;

/* Fills dst with the next len input bytes; returns 0 when it cannot. */
typedef int (*lolz_enc_read_fn)(void *user, uint8_t *dst, size_t len);

/* Fixes the stream count for an input of len bytes; data is left NULL. */
void lolz_enc_src_init(lolz_enc_src *src, const lolz_enc_cfg *cfg,
                       size_t len);

/*
 * Builds the per-stream buffers (src->streams > 1), taking the input in order
 * from read.  Returns 1 on success, 0 when read failed, -1 out of memory
 * (recorded in ctx only in the last case).
 */
int lolz_enc_src_split(lolz_enc_src *src, const lolz_enc_cfg *cfg,
                       lolz_enc_read_fn read, void *user, lolz_ctx *c);

void lolz_enc_src_free(lolz_enc_src *src);

/*
 * Encode src as a complete lolz v22c4b stream into ctx's sink.
 * Returns 1 on success; on failure records an error in ctx and returns 0.
 * On success *blocks_out receives the number of stream records/blocks.
 */
int lolz_enc_stream_encode(const lolz_enc_src *src,
                           const lolz_enc_cfg *cfg, lolz_ctx *c,
                           uint64_t *blocks_out);

#endif /* LOLZ_ENC_STREAM_H */
