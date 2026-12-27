/* lolz_framing.h -- the fields of the 9-byte settings header. */
#ifndef LOLZ_FRAMING_H
#define LOLZ_FRAMING_H

#include <stdint.h>

typedef struct lolz_params {
    uint32_t w0;
    uint32_t w1;
    uint8_t b8;
    int bm;
    int bc;
    int bll;
    int blr;
    int blo;
    int pc;
    int dmY;
    int dmX;
    int bit29;
    int cm;
    int mtt;
    int rd;
    int lm;
    int rt;
    int dict;
    int mt;
    int blockbyte;
    int ldmf;
    int gm;
} lolz_params;

#endif /* LOLZ_FRAMING_H */
