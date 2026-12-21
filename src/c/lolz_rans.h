/* lolz_rans.h -- adaptive byte-renormalised rANS primitives for lolz v22c4b. */
#ifndef LOLZ_RANS_H
#define LOLZ_RANS_H

#include <stddef.h>
#include <stdint.h>

typedef struct lolz_rans {
    uint32_t x;
    const uint8_t *buf;
    size_t pos;
    size_t end;
    int error;
} lolz_rans;

void lolz_rans_init(lolz_rans *r, const uint8_t *buf, size_t len);
void lolz_rans_renorm(lolz_rans *r);
int lolz_rans_bin(lolz_rans *r, uint16_t *mv, uint32_t off, int k, int shift);
int lolz_rans_bin_price(lolz_rans *r, uint16_t *mv, uint32_t off, int bits,
                        int shift, int pshift, uint32_t *price);
uint32_t lolz_rans_low_bits(lolz_rans *r, int k);

int lolz_rans_sym7_lo_hi(lolz_rans *r, uint16_t *mv, uint32_t off,
                         uint32_t *lo, uint32_t *hi);
int lolz_rans_sym8(lolz_rans *r, uint16_t *mv, uint32_t off,
                       const uint16_t *tgt8, int shift, int *ctz_out);
int lolz_rans_sym8_lo_hi(lolz_rans *r, uint16_t *mv, uint32_t off,
                         const uint16_t *tgt8, int shift,
                         uint32_t *lo, uint32_t *hi);
int lolz_rans_sym16(lolz_rans *r, uint16_t *mv, uint32_t off,
                        const uint16_t *tgt16, int shift, int *ctz_out);
int lolz_rans_sym16_lo_hi(lolz_rans *r, uint16_t *mv, uint32_t off,
                          const uint16_t *tgt16, int shift,
                          uint32_t *lo, uint32_t *hi);
int lolz_rans_sym32_lo_hi(lolz_rans *r, uint16_t *mv, uint32_t off,
                          const uint16_t *tgt32, int shift,
                          uint32_t *lo, uint32_t *hi);

int lolz_rans_sym9_price(lolz_rans *r, uint16_t *mv, uint32_t off,
                         int *ctz_out, uint32_t *price);
int lolz_rans_sym8_price(lolz_rans *r, uint16_t *mv, uint32_t off,
                         const uint16_t *tgt8, int shift,
                         int *ctz_out, uint32_t *price);
int lolz_rans_sym16_price(lolz_rans *r, uint16_t *mv, uint32_t off,
                          const uint16_t *tgt16, int shift,
                          int raw_price, int *ctz_out, uint32_t *price);
int lolz_rans_mixed16(lolz_rans *r, uint16_t *A, uint32_t aoff,
                      uint16_t *B, uint32_t boff, uint16_t w,
                      const uint16_t *tgt16, int shift,
                      int *ctz_out, uint16_t *neww);

void lolz_model_update(uint16_t *mv, uint32_t off, int sym,
                       const uint16_t *tgt, int nwords, int shift);
uint32_t lolz_price_diff(uint32_t lo, uint32_t hi);
uint32_t lolz_price_at(uint16_t *mv, uint32_t off, int sym);
uint32_t lolz_model_price(uint16_t *mv, uint32_t off, int sym, int bits);
uint32_t lolz_alpha_price(uint32_t idx);
int lolz_code_to_raw_sym(uint32_t code);
uint32_t lolz_raw_bits(int sym);
uint32_t lolz_raw_base(int sym);
int lolz_rans_bin16_cost(uint16_t *mv, uint32_t off, int bit,
                         uint32_t *price);

#endif /* LOLZ_RANS_H */
