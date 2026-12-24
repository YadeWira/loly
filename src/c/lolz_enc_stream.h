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
} lolz_enc_cfg;

/*
 * Encode input[0..len) as a complete lolz v22c4b stream into ctx's sink.
 * Returns 1 on success; on failure records an error in ctx and returns 0.
 * On success *blocks_out receives the number of stream records/blocks.
 */
int lolz_enc_stream_encode(const uint8_t *input, size_t len,
                           const lolz_enc_cfg *cfg, lolz_ctx *c,
                           uint64_t *blocks_out);

#endif /* LOLZ_ENC_STREAM_H */
