/* lolz_ldmf.h -- ldmf blob rANS decoder, descriptor state machine and VM. */
#ifndef LOLZ_LDMF_H
#define LOLZ_LDMF_H

#include <stddef.h>
#include <stdint.h>

#include "lolz_common.h"

#define LOLZ_LDMF_MODEL_BYTES 0x128A14u
#define LOLZ_LDMF_MODEL_WORDS (LOLZ_LDMF_MODEL_BYTES / 2u)
#define LOLZ_LDMF_VM_PAGE_SIZE 0x800000u
#define LOLZ_LDMF_VM_PAGE_MASK (LOLZ_LDMF_VM_PAGE_SIZE - 1u)

typedef struct lolz_ldmf_blob {
    uint16_t *M;
    int64_t rng;
    const uint8_t *buf;
    size_t pos;
    size_t end;
    int failed;
    lolz_ctx *ctx;
} lolz_ldmf_blob;

typedef struct lolz_ldmf_vmpage {
    uint64_t page;
    uint8_t *data;
} lolz_ldmf_vmpage;

typedef struct lolz_ldmf_entry {
    int64_t next;
    uint64_t val;
    uint64_t lo;
    uint32_t hi;
} lolz_ldmf_entry;

typedef struct lolz_ldmf_outent {
    uint32_t delta;
    uint64_t C;
    uint64_t local50;
} lolz_ldmf_outent;

typedef struct lolz_ldmf_state {
    lolz_ldmf_blob dec;
    uint64_t *hist; /* 0x10000 * 3 */
    uint32_t idx;
    uint64_t LD0;
    uint64_t LD1;
    uint64_t LD2;
    uint64_t LD3;
    uint64_t LD3e;
    uint8_t tab[0x40];
    uint8_t LD6;
    uint64_t base;
    uint32_t count2;
    lolz_ldmf_entry *entries2;
    size_t entries_n;
    size_t entries_cap;
    int64_t best;
    uint64_t shift;
    uint32_t *vm_used;
    size_t vm_used_n;
    lolz_ldmf_vmpage *vmp;
    size_t vmp_n;
    size_t vmp_cap;
    uint32_t *bucket; /* 0x10000 */
    uint32_t cnt_values;
    uint64_t *values;
    size_t values_n;
    size_t values_cap;
    uint64_t LD40;
    uint64_t LD41;
    uint64_t run;
    int64_t rep;
    uint64_t dict_size;
    int in_call;
    uint64_t max_high;
    uint64_t seg_base;
    uint64_t max_u24;
    uint32_t max_u24_idx;
    uint64_t cnt_out;
    uint64_t pending_local58;
    uint64_t pending_u24;
    lolz_ldmf_outent *out;
    size_t out_n;
    size_t out_cap;
    uint64_t out_dummy;
} lolz_ldmf_state;

/* Build the immutable ldmf model template (words, calloc-zeroed by caller). */
void lolz_ldmf_template_build(uint16_t *M);

int lolz_ldmf_state_create(const uint16_t *tpl_model, const uint8_t *blob,
                           size_t blob_len, uint64_t dict_size,
                           lolz_ctx *ctx, lolz_ldmf_state **out);
void lolz_ldmf_state_free(lolz_ldmf_state *s);

/* Advance descriptor epochs until LD0 > abs_pos, writing ring history into VM. */
int lolz_ldmf_advance(lolz_ldmf_state *s, lolz_ring *ring, uint64_t abs_pos,
                      lolz_ctx *ctx);

/* Perform one ldmf match copy.  Returns 0 on error (ctx filled). */
int lolz_ldmf_take_match(lolz_ldmf_state *s, lolz_ring *ring,
                         uint64_t *cur, uint64_t *abs_pos,
                         uint8_t *last, int *has_last, uint32_t *nbytes,
                         lolz_ctx *ctx);

#endif /* LOLZ_LDMF_H */
