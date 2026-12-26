/* loly_encode and loly_decode on a thread with a small stack: a library
   caller's threads often have 1 MiB or less.  The output must not depend on
   the stack size. */
#define _POSIX_C_SOURCE 200809L
#include "loly.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define STACK_BYTES (384u * 1024u)
#define INPUT_BYTES (3u * 1024u * 1024u)

typedef struct buf {
    unsigned char *p;
    size_t len;
    size_t cap;
} buf;

typedef struct job {
    const unsigned char *in;
    int level;
    int threads;
    int lmode;
    buf packed;
    buf plain;
    int ok;
} job;

static loly_status_t put(void *user, const loly_u8 *data, size_t len)
{
    buf *b = (buf *)user;
    if (len > b->cap - b->len) {
        return LOLY_ERR_FILE;
    }
    memcpy(b->p + b->len, data, len);
    b->len += len;
    return LOLY_OK;
}

static void run(job *j)
{
    loly_input_t in;
    loly_sink_t sink;
    loly_enc_options_t enc;
    loly_dec_options_t dec;
    loly_error_t err;

    memset(&in, 0, sizeof(in));
    in.struct_size = (loly_u32)sizeof(in);
    in.kind = LOLY_IN_BUFFER;
    in.data = j->in;
    in.size = INPUT_BYTES;
    memset(&sink, 0, sizeof(sink));
    sink.struct_size = (loly_u32)sizeof(sink);
    sink.write = put;
    sink.user_data = &j->packed;
    memset(&enc, 0, sizeof(enc));
    enc.struct_size = (loly_u32)sizeof(enc);
    enc.level = j->level;
    enc.threads = j->threads;
    enc.lmode = j->lmode;
    enc.parser_paths = enc.ldmf = enc.ldmf_min_len = LOLY_AUTO;
    enc.ldmf_memory = enc.ldmf_parser = enc.detect = LOLY_AUTO;
    enc.oh = enc.os = enc.fba = enc.fbb = LOLY_AUTO;
    j->ok = 0;
    if (loly_encode(&in, &sink, &enc, NULL, &err) != LOLY_OK) {
        fprintf(stderr, "encode: %s\n", err.message);
        return;
    }
    in.data = j->packed.p;
    in.size = j->packed.len;
    sink.user_data = &j->plain;
    memset(&dec, 0, sizeof(dec));
    dec.struct_size = (loly_u32)sizeof(dec);
    if (loly_decode(&in, &sink, &dec, NULL, &err) != LOLY_OK) {
        fprintf(stderr, "decode: %s\n", err.message);
        return;
    }
    j->ok = j->plain.len == INPUT_BYTES &&
            memcmp(j->plain.p, j->in, INPUT_BYTES) == 0;
}

static void *thread_main(void *arg)
{
    run((job *)arg);
    return NULL;
}

int main(void)
{
    static const int cases[][3] = {
        { 1, 1, 0 }, { 1, 4, 0 }, { 1, 4, 1 }, { 3, 1, 0 }, { 3, 4, 0 }
    };
    unsigned char *input = (unsigned char *)malloc(INPUT_BYTES);
    size_t cap = INPUT_BYTES + INPUT_BYTES / 2u;
    size_t i;
    unsigned x = 1u;
    int fails = 0;

    if (input == NULL) {
        return 1;
    }
    for (i = 0; i < INPUT_BYTES; i++) {
        x = x * 1103515245u + 12345u;
        input[i] = (unsigned char)('a' + ((x >> 16) % ((i & 4096u) ? 5u : 20u)));
    }
    for (i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        job small;
        job big;
        pthread_attr_t attr;
        pthread_t th;
        memset(&small, 0, sizeof(small));
        small.in = input;
        small.level = cases[i][0];
        small.threads = cases[i][1];
        small.lmode = cases[i][2];
        small.packed.cap = small.plain.cap = cap;
        big = small;
        small.packed.p = (unsigned char *)malloc(cap);
        small.plain.p = (unsigned char *)malloc(cap);
        big.packed.p = (unsigned char *)malloc(cap);
        big.plain.p = (unsigned char *)malloc(cap);
        if (small.packed.p == NULL || small.plain.p == NULL ||
            big.packed.p == NULL || big.plain.p == NULL ||
            pthread_attr_init(&attr) != 0 ||
            pthread_attr_setstacksize(&attr, STACK_BYTES) != 0 ||
            pthread_create(&th, &attr, thread_main, &small) != 0) {
            return 1;
        }
        pthread_join(th, NULL);
        pthread_attr_destroy(&attr);
        run(&big);
        if (!small.ok || !big.ok || small.packed.len != big.packed.len ||
            memcmp(small.packed.p, big.packed.p, big.packed.len) != 0) {
            fprintf(stderr, "stack_test: level %d threads %d lmode %d failed\n",
                    small.level, small.threads, small.lmode);
            fails++;
        }
        free(small.packed.p);
        free(small.plain.p);
        free(big.packed.p);
        free(big.plain.p);
    }
    free(input);
    if (fails == 0) {
        printf("stack_test: OK (%u KiB stack)\n", STACK_BYTES / 1024u);
    }
    return fails != 0;
}
