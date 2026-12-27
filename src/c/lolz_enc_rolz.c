/* lolz_enc_rolz.c -- encoder-side rolz history and matchfinder. */
#include "lolz_enc_rolz.h"
#include "lolz_tables.h"

#include <string.h>

/* Code 0 is index 0; then `count' codes of each width, one fewer per wider
   step until the widest one. */
static void rolz_codes(int rd, uint32_t code_base[16], uint8_t code_bits[16])
{
    uint32_t b = lolz_rolz_code_params[rd & 0xFF];
    uint32_t count = b & 0x1Fu;
    uint32_t max_bits = (b >> 5) + 8u;
    uint32_t bits = 1u;
    uint32_t step = 2u;
    uint32_t base = 1u;
    uint32_t idx = 1u;
    uint32_t i;
    code_base[0] = 0u;
    code_bits[0] = 0u;
    while (idx < 16u) {
        for (i = 0; i < count && idx < 16u; i++) {
            code_base[idx] = base;
            code_bits[idx] = (uint8_t)bits;
            idx++;
            base += step;
        }
        if (bits < max_bits) {
            count = (count >= 2u) ? count - 1u : 1u;
            bits++;
            step *= 2u;
        }
    }
}

int lolz_enc_rolz_codes_init(lolz_enc_rolz_codes *k, int rd)
{
    rolz_codes(rd, k->base, k->bits);
    k->umax = k->base[15] + (1u << k->bits[15]) - 1u;
    return k->umax < LOLZ_ENC_ROLZ_DEPTH &&
           LOLZ_ENC_ROLZ_DEPTH <= LOLZ_ENC_ROLZ_MAX_CANDS;
}

int lolz_enc_rolz_slot(const lolz_enc_rolz_codes *k, uint32_t u)
{
    int s = 15;
    while (s > 0 && u < k->base[s]) {
        s--;
    }
    return s;
}

void lolz_enc_rolz_reset(lolz_enc_rolz *z)
{
    z->upto = 0u;
    memset(z->count, 0, sizeof(z->count));
}

void lolz_enc_rolz_sync(lolz_enc_rolz *z, const uint8_t *data, size_t end)
{
    size_t p;
    for (p = z->upto; p < end; p++) {
        uint32_t key = (p != 0u) ? data[p - 1u] : 0u;
        uint32_t n = z->count[key];
        z->pos[key][n & (LOLZ_ENC_ROLZ_DEPTH - 1u)] = (uint32_t)p;
        /* keep the count bounded without moving the write index */
        n++;
        if (n >= 2u * LOLZ_ENC_ROLZ_DEPTH) {
            n -= LOLZ_ENC_ROLZ_DEPTH;
        }
        z->count[key] = n;
    }
    if (end > z->upto) {
        z->upto = end;
    }
}

void lolz_enc_rolz_skip(lolz_enc_rolz *z, const uint8_t *data, size_t from,
                        size_t to)
{
    lolz_enc_rolz_sync(z, data, from);
    if (to > z->upto) {
        z->upto = to;
    }
}

int lolz_enc_rolz_candidates(lolz_enc_rolz *z, const lolz_enc_rolz_codes *k,
                             const uint8_t *data, size_t pos, size_t maxlen,
                             uint64_t window,
                             lolz_enc_rcand out[LOLZ_ENC_ROLZ_MAX_CANDS])
{
    uint32_t key;
    uint32_t n;
    uint32_t avail;
    uint32_t u;
    size_t best = 1u;
    int nres = 0;

    if (maxlen > (size_t)LOLZ_ENC_ROLZ_LEN_MAX) {
        maxlen = (size_t)LOLZ_ENC_ROLZ_LEN_MAX;
    }
    if (maxlen < 2u) {
        return 0;
    }
    lolz_enc_rolz_sync(z, data, pos);
    /* The history never runs ahead of the parser; if it did, ages counted
     * from it would not be the decoder's. */
    if (z->upto != pos) {
        return 0;
    }
    key = (pos != 0u) ? data[pos - 1u] : 0u;
    n = z->count[key];
    avail = (n < LOLZ_ENC_ROLZ_DEPTH) ? n : LOLZ_ENC_ROLZ_DEPTH;
    if (avail > k->umax + 1u) {
        avail = k->umax + 1u;
    }
    for (u = 0u; u < avail; u++) {
        size_t src = z->pos[key][(n - 1u - u) & (LOLZ_ENC_ROLZ_DEPTH - 1u)];
        size_t l;
        if ((uint64_t)(pos - src) > window) {
            break;
        }
        if (data[src + best] != data[pos + best]) {
            continue;
        }
        l = 0u;
        while (l + 8u <= maxlen) {
            uint64_t a;
            uint64_t b;
            memcpy(&a, data + src + l, 8u);
            memcpy(&b, data + pos + l, 8u);
            if (a != b) {
                break;
            }
            l += 8u;
        }
        while (l < maxlen && data[src + l] == data[pos + l]) {
            l++;
        }
        if (l > best) {
            best = l;
            out[nres].len = (uint32_t)l;
            out[nres].u = u;
            out[nres].dm1 = (uint32_t)(pos - src - 1u);
            nres++;
            if (l >= maxlen) {
                break;
            }
        }
    }
    return nres;
}
