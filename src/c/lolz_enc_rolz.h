/*
 * lolz_enc_rolz.h -- encoder side of rolz (match class 11, header rt=1).
 *
 * The decoder keeps, for each value of the previous byte, the dictionary
 * positions produced after that byte and lets a token name one by its age
 * (see docs/re/lz-core.md).  Every byte of a stream is recorded except ldmf
 * copies and predictor tokens (states 5..8).  The encoder only needs the
 * newest umax+1 entries per byte, so its whole state is a small fixed block
 * that candidate trials save and restore by value.
 */
#ifndef LOLZ_ENC_ROLZ_H
#define LOLZ_ENC_ROLZ_H

#include <stddef.h>
#include <stdint.h>

#include "lolz_common.h"

/* Header rd of the streams written with rolz: 27 has the widest distance
 * code (age 0..114) with the smallest history ring. */
#define LOLZ_ENC_ROLZ_RD 27
/* Entries kept per byte value: a power of two above the largest age. */
#define LOLZ_ENC_ROLZ_DEPTH 128u
/* Longest rolz match the encoder emits (the length code reaches further). */
#define LOLZ_ENC_ROLZ_LEN_MAX 4096u

/* The 16 age codes selected by rd. */
typedef struct lolz_enc_rolz_codes {
    uint32_t base[16];
    uint8_t bits[16];
    uint32_t umax;
} lolz_enc_rolz_codes;

/* History; positions are offsets in the stream's own data. */
typedef struct lolz_enc_rolz {
    size_t upto;              /* every earlier position has been handled */
    uint32_t count[256];      /* entries recorded, per previous byte     */
    uint32_t pos[256][LOLZ_ENC_ROLZ_DEPTH];
} lolz_enc_rolz;

typedef struct lolz_enc_rcand {
    uint32_t len;
    uint32_t u;               /* age: 0 = newest entry */
    uint32_t dm1;             /* distance - 1 it stands for */
} lolz_enc_rcand;

#define LOLZ_ENC_ROLZ_MAX_CANDS 128

int lolz_enc_rolz_codes_init(lolz_enc_rolz_codes *k, int rd);
int lolz_enc_rolz_slot(const lolz_enc_rolz_codes *k, uint32_t u);
void lolz_enc_rolz_reset(lolz_enc_rolz *z);
/* Record every position from z->upto up to (not including) end. */
void lolz_enc_rolz_sync(lolz_enc_rolz *z, const uint8_t *data, size_t end);
/* Positions [from, to) are not recorded (ldmf copy, predictor token). */
void lolz_enc_rolz_skip(lolz_enc_rolz *z, const uint8_t *data, size_t from,
                        size_t to);
/*
 * Matches at pos: strictly increasing lengths >= 2, each with its newest
 * entry.  maxlen must not exceed the readable bytes at pos.  Entries farther
 * back than window are ignored.
 */
int lolz_enc_rolz_candidates(lolz_enc_rolz *z, const lolz_enc_rolz_codes *k,
                             const uint8_t *data, size_t pos, size_t maxlen,
                             uint64_t window,
                             lolz_enc_rcand out[LOLZ_ENC_ROLZ_MAX_CANDS]);

#endif /* LOLZ_ENC_ROLZ_H */
