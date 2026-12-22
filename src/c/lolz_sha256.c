/* lolz_sha256.c -- SHA-256 compression function, written from FIPS 180-4.
 * SPDX-License-Identifier: MIT
 *
 * The portable C code is the default and has no CPU or OS requirements.  On
 * x86-64 a second path using the SHA instructions is selected at run time when
 * CPUID reports them.
 */
#include "lolz_sha256.h"

#include <stddef.h>

/* The accelerated path is only built where it can be executed and tested. */
#if defined(__x86_64__) && defined(__linux__) && \
    (defined(__clang__) || (defined(__GNUC__) && __GNUC__ >= 5))
#define LOLZ_SHA256_X86 1
#include <cpuid.h>
#include <immintrin.h>
#endif

static const uint32_t K[64] = {
    0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u,
    0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
    0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u,
    0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
    0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu,
    0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
    0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u,
    0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
    0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u,
    0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
    0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u,
    0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
    0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u,
    0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
    0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
    0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u
};

#define ROTR(x, n) (((x) >> (n)) | ((x) << (32 - (n))))
#define BSIG0(x) (ROTR(x, 2) ^ ROTR(x, 13) ^ ROTR(x, 22))
#define BSIG1(x) (ROTR(x, 6) ^ ROTR(x, 11) ^ ROTR(x, 25))
#define SSIG0(x) (ROTR(x, 7) ^ ROTR(x, 18) ^ ((x) >> 3))
#define SSIG1(x) (ROTR(x, 17) ^ ROTR(x, 19) ^ ((x) >> 10))
#define CH(x, y, z) ((z) ^ ((x) & ((y) ^ (z))))
#define MAJ(x, y, z) (((x) & (y)) | ((z) & ((x) | (y))))

/* One round; the caller rotates the roles of the eight variables instead of
 * moving their values. */
#define ROUND(a, b, c, d, e, f, g, h, i, w)                      \
    do {                                                         \
        uint32_t t1 = (h) + BSIG1(e) + CH(e, f, g) + K[i] + (w); \
        (d) += t1;                                               \
        (h) = t1 + BSIG0(a) + MAJ(a, b, c);                      \
    } while (0)

/* Message schedule kept in a 16-word ring. */
#define LOAD(i)                                                       \
    (w[i] = ((uint32_t)data[4 * (i)] << 24) |                         \
            ((uint32_t)data[4 * (i) + 1] << 16) |                     \
            ((uint32_t)data[4 * (i) + 2] << 8) |                      \
            (uint32_t)data[4 * (i) + 3])
#define EXPAND(i)                                                     \
    (w[(i) & 15] += SSIG1(w[((i) + 14) & 15]) + w[((i) + 9) & 15] +   \
                    SSIG0(w[((i) + 1) & 15]))

#define ROUNDS8(i, W)                                  \
    do {                                               \
        ROUND(a, b, c, d, e, f, g, h, (i) + 0, W((i) + 0)); \
        ROUND(h, a, b, c, d, e, f, g, (i) + 1, W((i) + 1)); \
        ROUND(g, h, a, b, c, d, e, f, (i) + 2, W((i) + 2)); \
        ROUND(f, g, h, a, b, c, d, e, (i) + 3, W((i) + 3)); \
        ROUND(e, f, g, h, a, b, c, d, (i) + 4, W((i) + 4)); \
        ROUND(d, e, f, g, h, a, b, c, (i) + 5, W((i) + 5)); \
        ROUND(c, d, e, f, g, h, a, b, (i) + 6, W((i) + 6)); \
        ROUND(b, c, d, e, f, g, h, a, (i) + 7, W((i) + 7)); \
    } while (0)

static void blocks_portable(uint32_t state[8], const uint8_t *data,
                            uint64_t nblocks)
{
    uint32_t w[16];
    uint32_t a, b, c, d, e, f, g, h;
    int i;

    for (; nblocks != 0; --nblocks, data += 64) {
        a = state[0];
        b = state[1];
        c = state[2];
        d = state[3];
        e = state[4];
        f = state[5];
        g = state[6];
        h = state[7];

        ROUNDS8(0, LOAD);
        ROUNDS8(8, LOAD);
        for (i = 16; i < 64; i += 8) {
            ROUNDS8(i, EXPAND);
        }

        state[0] += a;
        state[1] += b;
        state[2] += c;
        state[3] += d;
        state[4] += e;
        state[5] += f;
        state[6] += g;
        state[7] += h;
    }
}

#ifdef LOLZ_SHA256_X86

/* The SHA instructions keep the state as two vectors, ABEF and CDGH, and run
 * two rounds per SHA256RNDS2; w[] is a ring of four 4-word schedule blocks. */
__attribute__((target("sha,sse4.1,ssse3")))
static void blocks_shani(uint32_t state[8], const uint8_t *data,
                         uint64_t nblocks)
{
    const __m128i bswap =
        _mm_set_epi8(12, 13, 14, 15, 8, 9, 10, 11, 4, 5, 6, 7, 0, 1, 2, 3);
    __m128i abef, cdgh, abef_in, cdgh_in, lo, hi, wk, t, w[4];
    int i;

    lo = _mm_loadu_si128((const __m128i *)(const void *)&state[0]);
    hi = _mm_loadu_si128((const __m128i *)(const void *)&state[4]);
    lo = _mm_shuffle_epi32(lo, 0xB1);
    hi = _mm_shuffle_epi32(hi, 0x1B);
    abef = _mm_alignr_epi8(lo, hi, 8);
    cdgh = _mm_blend_epi16(hi, lo, 0xF0);

    for (; nblocks != 0; --nblocks, data += 64) {
        abef_in = abef;
        cdgh_in = cdgh;

        for (i = 0; i < 16; ++i) {
            if (i < 4) {
                t = _mm_loadu_si128(
                    (const __m128i *)(const void *)(data + 16 * i));
                t = _mm_shuffle_epi8(t, bswap);
            } else {
                t = _mm_sha256msg1_epu32(w[i & 3], w[(i + 1) & 3]);
                t = _mm_add_epi32(
                    t, _mm_alignr_epi8(w[(i + 3) & 3], w[(i + 2) & 3], 4));
                t = _mm_sha256msg2_epu32(t, w[(i + 3) & 3]);
            }
            w[i & 3] = t;
            wk = _mm_add_epi32(
                t, _mm_loadu_si128((const __m128i *)(const void *)&K[4 * i]));
            cdgh = _mm_sha256rnds2_epu32(cdgh, abef, wk);
            wk = _mm_shuffle_epi32(wk, 0x0E);
            abef = _mm_sha256rnds2_epu32(abef, cdgh, wk);
        }

        abef = _mm_add_epi32(abef, abef_in);
        cdgh = _mm_add_epi32(cdgh, cdgh_in);
    }

    lo = _mm_shuffle_epi32(abef, 0x1B);
    hi = _mm_shuffle_epi32(cdgh, 0xB1);
    abef = _mm_blend_epi16(lo, hi, 0xF0);
    cdgh = _mm_alignr_epi8(hi, lo, 8);
    _mm_storeu_si128((__m128i *)(void *)&state[0], abef);
    _mm_storeu_si128((__m128i *)(void *)&state[4], cdgh);
}

static int cpu_has_shani(void)
{
    unsigned int a, b, c, d;

    if (__get_cpuid_max(0, NULL) < 7) {
        return 0;
    }
    __cpuid(1, a, b, c, d);
    if ((c & (1u << 9)) == 0 || (c & (1u << 19)) == 0) { /* SSSE3, SSE4.1 */
        return 0;
    }
    __cpuid_count(7, 0, a, b, c, d);
    return (b & (1u << 29)) != 0; /* SHA */
}

#endif /* LOLZ_SHA256_X86 */

int lolz_sha256_accelerated(void)
{
#ifdef LOLZ_SHA256_X86
    /* 0 = not probed, 1 = portable, 2 = SHA instructions.  Racing callers
     * compute the same value. */
    static int cached;
    int v = __atomic_load_n(&cached, __ATOMIC_RELAXED);

    if (v == 0) {
        v = cpu_has_shani() ? 2 : 1;
        __atomic_store_n(&cached, v, __ATOMIC_RELAXED);
    }
    return v == 2;
#else
    return 0;
#endif
}

void lolz_sha256_blocks(uint32_t state[8], const uint8_t *data,
                        uint64_t nblocks)
{
#ifdef LOLZ_SHA256_X86
    if (lolz_sha256_accelerated()) {
        blocks_shani(state, data, nblocks);
        return;
    }
#endif
    blocks_portable(state, data, nblocks);
}
