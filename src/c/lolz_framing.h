/* lolz_framing.h -- 9-byte settings header parsing for lolz v22c4b. */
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

void lolz_parse_settings(const uint8_t hdr9[9], lolz_params *p);
int lolz_settings_validate(const lolz_params *p, char *msg);
uint64_t lolz_block_size(const lolz_params *p);

#endif /* LOLZ_FRAMING_H */
