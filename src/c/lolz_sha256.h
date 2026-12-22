/* lolz_sha256.h -- SHA-256 compression function (FIPS 180-4) used by the
 * loly_sha256 Pascal unit, which keeps buffering and padding.
 * SPDX-License-Identifier: MIT
 */
#ifndef LOLZ_SHA256_H
#define LOLZ_SHA256_H

#include <stdint.h>

/* Fold nblocks consecutive 64-byte blocks into state[0..7].  data needs no
 * particular alignment; nblocks may be 0. */
void lolz_sha256_blocks(uint32_t state[8], const uint8_t *data,
                        uint64_t nblocks);

/* 1 when lolz_sha256_blocks runs on the x86 SHA instructions, 0 when it runs
 * the portable C code. */
int lolz_sha256_accelerated(void);

#endif
