/* lolz_framing.c -- settings block parse/validation and block-size helper. */
#include "lolz_framing.h"
#include "lolz_common.h"

#include <stdio.h>

void lolz_parse_settings(const uint8_t hdr9[9], lolz_params *p)
{
    uint32_t w0 = lolz_le32(hdr9);
    uint32_t w1 = lolz_le32(hdr9 + 4);
    uint8_t b8 = hdr9[8];
    p->w0 = w0;
    p->w1 = w1;
    p->b8 = b8;
    p->bm = (int)(w0 & 0xFu);
    p->bc = (int)((w0 >> 4) & 0xFu);
    p->bll = (int)((w0 >> 8) & 0xFu);
    p->blr = (int)((w0 >> 12) & 0xFu);
    p->blo = (int)((w0 >> 16) & 0xFu);
    p->pc = (int)((w0 >> 20) & 7u);
    p->dmY = (int)((w0 >> 23) & 7u);
    p->dmX = (int)((w0 >> 26) & 7u);
    p->bit29 = (int)((w0 >> 29) & 1u);
    p->cm = (int)((w0 >> 30) & 1u);
    p->mtt = (int)((w0 >> 31) & 1u);
    p->rd = (int)(w1 & 0xFFu);
    p->lm = (int)((w1 >> 8) & 7u);
    p->rt = (int)((w1 >> 11) & 3u);
    p->dict = (int)((w1 >> 13) & 0x7Fu);
    p->mt = (int)(((w1 >> 20) & 0xFu) + 1u);
    p->blockbyte = (int)((w1 >> 24) & 0xFFu);
    p->ldmf = (int)(b8 & 1u);
    p->gm = (int)((b8 >> 1) & 7u);
}

int lolz_settings_validate(const lolz_params *p, char *msg)
{
    /* Reserved/constant bits of the v22c4b settings block. */
    /* rd sizes the rolz history; only an rt=1 stream may change it */
    if (p->rd != 0x1f && p->rt != 1) {
        snprintf(msg, 256, "invalid stream header (reserved byte 4)");
        return 0;
    }
    if (((p->w0 >> 28) & 3u) != 2u) {
        snprintf(msg, 256, "invalid stream header (reserved bits 28-29)");
        return 0;
    }
    if ((p->b8 >> 4) != 0u) {
        snprintf(msg, 256, "invalid stream header (reserved byte 8 bits)");
        return 0;
    }
    if (p->dict == 0) {
        snprintf(msg, 256, "zero dictionary size");
        return 0;
    }
    if (p->bm > 6 || p->bc > 6 || p->bll > 8 || p->blr > 6 ||
        p->blo > 8 || p->pc > 4 || p->dmY > 4 || p->dmX > 3 ||
        p->gm > 5 || p->lm > 4 || p->rt > 2) {
        snprintf(msg, 256, "invalid stream header parameters");
        return 0;
    }
    return 1;
}

uint64_t lolz_block_size(const lolz_params *p)
{
    return ((uint64_t)p->blockbyte + 1u) * 0x200000u;
}
