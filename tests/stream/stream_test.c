/*
 * The streaming encoder and the encoder's failure paths, through the library.
 * Writes one temporary of 256 MiB (sparse) under TMPDIR, or /tmp.
 */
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

/* A large file is read as it is encoded: same stream as from memory, the
 * descriptor left at the end, and a change noticed. */
static void large_file(void)
{
    const char *dir = getenv("TMPDIR");
    char path[4096];
    unsigned char *data = (unsigned char *)calloc(1u, BIG);
    out_buf from_fd = { NULL, 0u, 0u };
    out_buf from_mem = { NULL, 0u, 0u };
    loly_input_t in;
    loly_error_t err;
    watch w = { 0, -1, -1, -1 };
    loly_status_t r;
    size_t i;
    int fd;

    (void)snprintf(path, sizeof(path), "%s/loly-stream-XXXXXX",
                   (dir != NULL && dir[0] != '\0') ? dir : "/tmp");
    fd = mkstemp(path);
    check(data != NULL && fd >= 0, "large: setup", path);
    if (data == NULL || fd < 0) {
        free(data);
        return;
    }
    (void)unlink(path);
    /* a marker every 3 MiB, so that the pieces differ */
    for (i = 0u; i + 8u <= BIG; i += (size_t)3u << 20) {
        memcpy(data + i, &i, sizeof(i));
        check(pwrite(fd, &i, sizeof(i), (off_t)i) == (ssize_t)sizeof(i),
              "large: write", path);
    }
    check(ftruncate(fd, (off_t)BIG) == 0, "large: size", path);

    memset(&in, 0, sizeof(in));
    in.struct_size = (loly_u32)sizeof(in);
    in.kind = LOLY_IN_FD;
    in.fd = fd;
    r = encode(&in, 2, 0, &w, &from_fd, &err);
    check(r == LOLY_OK, "large: from a descriptor", err.message);
    check(lseek(fd, 0, SEEK_CUR) == (off_t)BIG, "large: position", "not at end");

    in.kind = LOLY_IN_BUFFER;
    in.fd = 0;
    in.data = data;
    in.size = BIG;
    r = encode(&in, 2, 0, &w, &from_mem, &err);
    check(r == LOLY_OK, "large: from memory", err.message);
    check(from_fd.len == from_mem.len &&
              memcmp(from_fd.p, from_mem.p, from_fd.len) == 0,
          "large: same stream", "differs");

    memset(&in, 0, sizeof(in));
    in.struct_size = (loly_u32)sizeof(in);
    in.kind = LOLY_IN_FD;
    in.fd = fd;
    check(lseek(fd, 0, SEEK_SET) == 0, "large: rewind", path);
    w.poke_fd = fd;
    r = encode(&in, 1, 0, &w, &from_fd, &err);
    check(r == LOLY_ERR_FILE, "large: rewritten while read", err.message);

    check(lseek(fd, 0, SEEK_SET) == 0, "large: rewind", path);
    w.truncate_fd = fd;
    r = encode(&in, 1, 0, &w, &from_fd, &err);
    check(r == LOLY_ERR_FILE, "large: shrunk while read", err.message);

    free(from_fd.p);
    free(from_mem.p);
    free(data);
    (void)close(fd);
}

int main(void)
{
#ifdef __GLIBC__
    (void)mallopt(M_PERTURB, 0x5a); /* freed memory does not keep its text */
#endif
    cancel_blocks();
    large_file();
    if (fails != 0) {
        return 1;
    }
    printf("stream_test: ok\n");
    return 0;
}
