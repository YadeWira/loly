/* The failure path of an encode of independent blocks on several threads. */
#define _XOPEN_SOURCE 700
#define _FILE_OFFSET_BITS 64

#include "loly.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#ifdef __GLIBC__
#include <malloc.h>
#endif

#define BIG ((size_t)257u << 20) /* over the streaming threshold */

typedef struct out_buf {
    unsigned char *p;
    size_t len;
    size_t cap;
} out_buf;

typedef struct watch {
    long calls;
    long cancel_at;      /* -1: never */
    int truncate_fd;     /* -1: none; cut short at the first encode call */
    int poke_fd;         /* -1: none; one byte near the end rewritten then */
} watch;

static loly_status_t take(void *user, const loly_u8 *data, size_t len)
{
    out_buf *o = (out_buf *)user;
    if (len > o->cap - o->len) {
        size_t cap = (o->len + len) * 2u;
        unsigned char *p = (unsigned char *)realloc(o->p, cap);
        if (p == NULL) {
            return LOLY_ERR_INTERNAL;
        }
        o->p = p;
        o->cap = cap;
    }
    memcpy(o->p + o->len, data, len);
    o->len += len;
    return LOLY_OK;
}

static int progress(void *user, const loly_codec_progress_t *p)
{
    watch *w = (watch *)user;
    w->calls++;
    if (w->truncate_fd >= 0 && p->stage == LOLY_STAGE_ENCODE) {
        if (ftruncate(w->truncate_fd, 1000) != 0) {
            return 1;
        }
        w->truncate_fd = -1;
    }
    if (w->poke_fd >= 0 && p->stage == LOLY_STAGE_ENCODE) {
        if (pwrite(w->poke_fd, "x", 1u, (off_t)(BIG - 100u)) != 1) {
            return 1;
        }
        w->poke_fd = -1;
    }
    return w->cancel_at >= 0 && w->calls >= w->cancel_at;
}

static loly_status_t encode(const loly_input_t *in, int threads, int lmode,
                            watch *w, out_buf *out, loly_error_t *err)
{
    loly_sink_t sink;
    loly_enc_options_t o;
    loly_codec_stats_t st;

    memset(&sink, 0, sizeof(sink));
    memset(&o, 0, sizeof(o));
    memset(&st, 0, sizeof(st));
    memset(err, 0, sizeof(*err));
    sink.struct_size = (loly_u32)sizeof(sink);
    sink.write = take;
    sink.user_data = out;
    st.struct_size = (loly_u32)sizeof(st);
    o.struct_size = (loly_u32)sizeof(o);
    o.level = 1;
    o.threads = threads;
    o.lmode = lmode;
    o.block_size = (lmode == 1) ? (loly_u64)2u << 20 : 0u; /* several */
    o.parser_paths = o.ldmf = o.ldmf_min_len = o.ldmf_memory = LOLY_AUTO;
    o.ldmf_parser = o.detect = o.oh = o.os = o.fba = o.fbb = LOLY_AUTO;
    o.progress = progress;
    o.progress_user = w;
    out->len = 0u;
    return loly_encode(in, &sink, &o, &st, err);
}

static int fails;

static void check(int ok, const char *what, const char *detail)
{
    if (!ok) {
        fails++;
        fprintf(stderr, "stream_test: FAIL: %s (%s)\n", what, detail);
    }
}

/* A cancelled encode of independent blocks on several threads reports the
 * cancellation; its message used to be read from freed memory. */
static void cancel_blocks(void)
{
    size_t len = (size_t)9u << 20;
    unsigned char *data = (unsigned char *)calloc(1u, len);
    out_buf out = { NULL, 0u, 0u };
    loly_input_t in;
    loly_error_t err;
    long at;

    check(data != NULL, "cancel: allocation", "");
    if (data == NULL) {
        return;
    }
    memset(&in, 0, sizeof(in));
    in.struct_size = (loly_u32)sizeof(in);
    in.kind = LOLY_IN_BUFFER;
    in.data = data;
    in.size = len;
    for (at = 2; at <= 20; at += 3) {
        watch w = { 0, at, -1, -1 };
        loly_status_t r = encode(&in, 8, 1, &w, &out, &err);
        check(r == LOLY_ERR_CANCELLED, "cancel: status", err.message);
        check(strcmp(err.message, "cancelled by progress callback") == 0,
              "cancel: message", err.message);
    }
    free(out.p);
    free(data);
}

int main(void)
{
    cancel_blocks();
    puts("cancel_test: OK");
    return 0;
}
