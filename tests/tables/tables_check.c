/* tables_check.c -- the values of src/c/lolz_tables.c.
 *
 * Recomputes the cost table and the adaptation targets independently, and
 * compares every table with the checksum of its values.  `tables_check -p'
 * prints the checksums. */
#include <stdio.h>
#include <string.h>

#include "lolz_tables.h"

static int failures;
static int print_sums;

/* FNV-1a over the values, each as two little-endian bytes. */
static uint32_t sum_add(uint32_t h, uint32_t v)
{
    h = (h ^ (v & 0xFFu)) * 16777619u;
    return (h ^ ((v >> 8) & 0xFFu)) * 16777619u;
}

static void expect(const char *name, uint32_t got, uint32_t want)
{
    if (print_sums) {
        printf("%-28s 0x%08lxu\n", name, (unsigned long)got);
    } else if (got != want) {
        fprintf(stderr, "tables_check: %s: checksum 0x%08lx, want 0x%08lx\n",
                name, (unsigned long)got, (unsigned long)want);
        failures++;
    }
}

static void check8(const char *name, const uint8_t *v, size_t n, uint32_t want)
{
    uint32_t h = 2166136261u;
    size_t i;
    for (i = 0; i < n; i++) {
        h = sum_add(h, v[i]);
    }
    expect(name, h, want);
}

static void check16(const char *name, const uint16_t *v, size_t n,
                    uint32_t want)
{
    uint32_t h = 2166136261u;
    size_t i;
    for (i = 0; i < n; i++) {
        h = sum_add(h, v[i]);
    }
    expect(name, h, want);
}

/* floor(8192 * log2 i) by repeated squaring of a Q31 mantissa: every squaring
   yields one more fraction bit of the logarithm. */
static uint32_t log2_q13(uint32_t i)
{
    uint32_t e = 0u, r, k;
    uint64_t m;
    while ((i >> (e + 1u)) != 0u) {
        e++;
    }
    m = (uint64_t)i << (31u - e);
    r = e;
    for (k = 0; k < 13u; k++) {
        m = (m * m) >> 31;
        r <<= 1;
        if ((m >> 32) != 0u) {
            r |= 1u;
            m >>= 1;
        }
    }
    return r;
}

static void check_price(void)
{
    uint32_t i;
    for (i = 0; i < 8192u; i++) {
        uint32_t want = (i == 0u) ? 65535u
                                  : 13u * 4096u - (log2_q13(i) + 1u) / 2u;
        if (lolz_price_bits[i] != want) {
            fprintf(stderr, "tables_check: price %lu is %u, want %lu\n",
                    (unsigned long)i, (unsigned)lolz_price_bits[i],
                    (unsigned long)want);
            failures++;
            return;
        }
    }
}

/* `rows' rows of `width' slots for a model of `n' symbols. */
static void check_targets(const char *name, const uint16_t *v, unsigned rows,
                          unsigned width, unsigned n, unsigned step,
                          uint32_t want_sum)
{
    unsigned r, k;
    for (r = 0; r < rows; r++) {
        for (k = 0; k < width; k++) {
            unsigned want = 0u;
            if (r < n && k < n) {
                want = step * k + (k > r ? 0x7FFFu : 0u);
            } else if (r < n && k == n) {
                want = 0x8000u;
            }
            if (v[r * width + k] != want) {
                fprintf(stderr, "tables_check: %s[%u][%u] is %u, want %u\n",
                        name, r, k, (unsigned)v[r * width + k], want);
                failures++;
                return;
            }
        }
    }
    check16(name, v, (size_t)rows * width, want_sum);
}

#define TARGETS(t, n, step, sum)                                     \
    check_targets(#t, &t[0][0], (unsigned)(sizeof(t) / sizeof(t[0])), \
                  (unsigned)(sizeof(t[0]) / sizeof(t[0][0])), n, step, sum)
#define BYTES(t, sum) check8(#t, t, sizeof(t), sum)

int main(int argc, char **argv)
{
    print_sums = argc > 1 && strcmp(argv[1], "-p") == 0;

    check_price();
    check16("lolz_price_bits", lolz_price_bits, 8192u, 0xd4db90d2u);

    TARGETS(lolz_targets_sym4_step32, 4u, 32u, 0x71035605u);
    TARGETS(lolz_targets_sym7_step9, 7u, 9u, 0x9376475bu);
    TARGETS(lolz_targets_sym8_step8, 8u, 8u, 0x2afbc4e5u);
    TARGETS(lolz_targets_sym8_step16, 8u, 16u, 0x27dd49a5u);
    TARGETS(lolz_targets_sym8_step32, 8u, 32u, 0x2b634b45u);
    TARGETS(lolz_targets_sym9_step7, 9u, 7u, 0xfe32e285u);
    TARGETS(lolz_targets_sym16_step2, 16u, 2u, 0xadd6d085u);
    TARGETS(lolz_targets_sym16_step4, 16u, 4u, 0xe5e03985u);
    TARGETS(lolz_targets_sym16_step8, 16u, 8u, 0x8918d705u);
    TARGETS(lolz_targets_sym32_step2, 32u, 2u, 0xfef7ba85u);
    TARGETS(lolz_targets_sym32_step4, 32u, 4u, 0x710b3845u);

    BYTES(lolz_next_state_literal, 0x6e9a6993u);
    BYTES(lolz_next_state_new_match, 0x2ef00692u);
    BYTES(lolz_next_state_rep_match, 0x84fa61e0u);
    BYTES(lolz_next_state_rep0_byte, 0x02f0b187u);
    BYTES(lolz_next_state_data, 0x7e8f3285u);
    BYTES(lolz_next_state_ldmf, 0x339fdc05u);
    BYTES(lolz_rep_slot_by_class, 0x1bf880a6u);
    BYTES(lolz_rep_slot_by_symbol, 0xcceca0c7u);
    BYTES(lolz_chunk_type_primary, 0x4c7f4574u);
    BYTES(lolz_chunk_type_escape, 0xea28de81u);
    BYTES(lolz_chunk_type_has_aux, 0xe0f14f34u);
    BYTES(lolz_chunk_pos_mask, 0x642b3695u);
    check8("lolz_ctx_class_rows", &lolz_ctx_class_rows[0][0],
           sizeof(lolz_ctx_class_rows), 0xbfaa89edu);
    BYTES(lolz_ctx_special_model, 0xcfe14db7u);
    BYTES(lolz_len_code_bits, 0x37267483u);
    BYTES(lolz_dist_code_bits, 0xb5f7f192u);
    BYTES(lolz_residual_code_bits, 0xe14ed704u);
    BYTES(lolz_ldmf_code_a_bits, 0x82f15ad6u);
    BYTES(lolz_ldmf_code_b_bits, 0x31e446a4u);
    BYTES(lolz_ldmf_next_state, 0xe7964d9cu);
    BYTES(lolz_rolz_code_params, 0xa21cb17fu);

    if (failures != 0) {
        return 1;
    }
    if (!print_sums) {
        puts("tables_check: OK");
    }
    return 0;
}
