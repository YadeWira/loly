/*
 * examples/loly_c_api_demo.c -- minimal public C API roundtrip example.
 *
 * Exercises the documented API in src/c/loly_dec.h (via src/c/loly.h):
 * one-shot loly_encode from a memory buffer into a memory sink, loly_inspect
 * on the encoded stream, loly_decode back into a memory buffer with exact
 * comparison, test-only decoding, and clean error/usage paths.
 *
 * Build:  make examples   (or link against build/lib-linux-x64/libloly.a)
 * Run:    build/examples/loly_c_api_demo
 */
#include "loly.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct mem_buf {
    unsigned char *data;
    size_t len;
    size_t cap;
} mem_buf;

static loly_status_t mem_write(void *user_data, const loly_u8 *data,
                               size_t len)
{
    mem_buf *buf = (mem_buf *)user_data;
    size_t need;
    unsigned char *p;
    if (len == 0u) {
        return LOLY_OK;
    }
    if (buf->len > (size_t)-1 - len) {
        return LOLY_ERR_FILE;
    }
    need = buf->len + len;
    if (need > buf->cap) {
        size_t ncap = (buf->cap == 0u) ? 4096u : buf->cap;
        while (ncap < need) {
            if (ncap > (size_t)-1 / 2u) {
                return LOLY_ERR_FILE;
            }
            ncap *= 2u;
        }
        p = (unsigned char *)realloc(buf->data, ncap);
        if (p == NULL) {
            return LOLY_ERR_FILE;
        }
        buf->data = p;
        buf->cap = ncap;
    }
    memcpy(buf->data + buf->len, data, len);
    buf->len += len;
    return LOLY_OK;
}

static void mem_free(mem_buf *buf)
{
    free(buf->data);
    buf->data = NULL;
    buf->len = 0u;
    buf->cap = 0u;
}

static void init_input_buffer(loly_input_t *in, const unsigned char *data,
                              size_t len)
{
    memset(in, 0, sizeof(*in));
    in->struct_size = (loly_u32)sizeof(*in);
    in->kind = LOLY_IN_BUFFER;
    in->data = (const loly_u8 *)data;
    in->size = len;
    in->offset = 0u;
    in->fd = -1;
}

static void init_sink(loly_sink_t *sink, loly_write_fn fn, void *user)
{
    memset(sink, 0, sizeof(*sink));
    sink->struct_size = (loly_u32)sizeof(*sink);
    sink->write = fn;
    sink->user_data = user;
}

static void init_dec_options(loly_dec_options_t *opt)
{
    memset(opt, 0, sizeof(*opt));
    opt->struct_size = (loly_u32)sizeof(*opt);
    opt->flags = LOLY_DEC_F_NONE;
    opt->max_output = 0u;
    opt->block_size_hint = 0u;
    opt->threads = 1u;
}

static void init_enc_options(loly_enc_options_t *opt)
{
    memset(opt, 0, sizeof(*opt));
    opt->struct_size = (loly_u32)sizeof(*opt);
    opt->flags = LOLY_ENC_F_NONE;
    opt->dict_size = 0u;
    opt->block_size = 0u;
    opt->level = 1;          /* fast greedy preset for the demo */
    opt->threads = 1;
    opt->lmode = LOLY_AUTO;
    opt->parser_paths = LOLY_AUTO;
    opt->ldmf = 0;           /* off: small demo does not need ldmf */
    opt->ldmf_min_len = LOLY_AUTO;
    opt->ldmf_memory = LOLY_AUTO;
    opt->ldmf_parser = LOLY_AUTO;
    opt->detect = 0;         /* plain type-0/raw chunks */
    opt->oh = LOLY_AUTO;
    opt->os = LOLY_AUTO;
    opt->fba = LOLY_AUTO;
    opt->fbb = LOLY_AUTO;
}

static void init_stats(loly_codec_stats_t *st)
{
    memset(st, 0, sizeof(*st));
    st->struct_size = (loly_u32)sizeof(*st);
}

static void init_error(loly_error_t *err)
{
    memset(err, 0, sizeof(*err));
}

static int expect_ok(loly_status_t st, const loly_error_t *err,
                     const char *what)
{
    if (st == LOLY_OK) {
        return 1;
    }
    fprintf(stderr, "FAIL: %s: status %u: %s\n", what, (unsigned)st,
            err->message[0] != '\0' ? err->message : "(no message)");
    return 0;
}

int main(void)
{
    const size_t plain_len = 16384u;
    unsigned char *plain;
    size_t i;
    mem_buf encoded;
    mem_buf decoded;
    loly_input_t in;
    loly_sink_t sink;
    loly_enc_options_t encopt;
    loly_dec_options_t decopt;
    loly_codec_stats_t stats;
    loly_error_t err;
    loly_stream_info_t info;
    loly_status_t st;
    const char *version;
    loly_u32 caps;
    int failed = 0;

    version = loly_codec_version();
    caps = loly_codec_capabilities();
    if (version == NULL || version[0] == '\0') {
        fprintf(stderr, "FAIL: loly_codec_version is empty\n");
        return 1;
    }
    if ((caps & LOLY_CAP_DECODE) == 0u || (caps & LOLY_CAP_INSPECT) == 0u) {
        fprintf(stderr, "FAIL: build lacks decode/inspect capabilities\n");
        return 1;
    }
    if ((caps & LOLY_CAP_ENCODE) == 0u) {
        fprintf(stderr,
                "FAIL: this demo needs the encoder (full libloly.a build)\n");
        return 1;
    }

    plain = (unsigned char *)malloc(plain_len);
    if (plain == NULL) {
        fprintf(stderr, "FAIL: out of memory\n");
        return 1;
    }
    for (i = 0u; i < plain_len; i++) {
        static const char line[] = "loly public C API demo line\n";
        plain[i] = (unsigned char)line[i % (sizeof(line) - 1u)];
    }

    memset(&encoded, 0, sizeof(encoded));
    memset(&decoded, 0, sizeof(decoded));

    /* 1. Encode the plain buffer into a memory sink. */
    init_input_buffer(&in, plain, plain_len);
    init_sink(&sink, mem_write, &encoded);
    init_enc_options(&encopt);
    init_stats(&stats);
    init_error(&err);
    st = loly_encode(&in, &sink, &encopt, &stats, &err);
    if (!expect_ok(st, &err, "loly_encode")) {
        failed = 1;
    }
    if (!failed &&
        (encoded.len == 0u || stats.input_bytes != (loly_u64)plain_len ||
         stats.output_bytes != (loly_u64)encoded.len)) {
        fprintf(stderr, "FAIL: loly_encode stats/size mismatch\n");
        failed = 1;
    }

    /* 2. Inspect the encoded stream header. */
    if (!failed) {
        memset(&info, 0, sizeof(info));
        info.struct_size = (loly_u32)sizeof(info);
        init_input_buffer(&in, encoded.data, encoded.len);
        init_error(&err);
        st = loly_inspect(&in, &info, &err);
        if (!expect_ok(st, &err, "loly_inspect")) {
            failed = 1;
        } else if (info.format_version != 22u ||
                   info.stored_bytes != (loly_u64)encoded.len ||
                   info.preview[0] == '\0') {
            fprintf(stderr, "FAIL: loly_inspect fields mismatch\n");
            failed = 1;
        }
    }

    /* 3. Decode the stream back and compare every byte. */
    if (!failed) {
        init_input_buffer(&in, encoded.data, encoded.len);
        init_sink(&sink, mem_write, &decoded);
        init_dec_options(&decopt);
        decopt.max_output = (loly_u64)plain_len + 1u;
        init_stats(&stats);
        init_error(&err);
        st = loly_decode(&in, &sink, &decopt, &stats, &err);
        if (!expect_ok(st, &err, "loly_decode")) {
            failed = 1;
        } else if (decoded.len != plain_len ||
                   memcmp(decoded.data, plain, plain_len) != 0 ||
                   stats.output_bytes != (loly_u64)plain_len) {
            fprintf(stderr, "FAIL: loly_decode roundtrip mismatch\n");
            failed = 1;
        }
    }

    /* 4. Validate the stream without delivering output (TEST_ONLY). */
    if (!failed) {
        init_input_buffer(&in, encoded.data, encoded.len);
        init_dec_options(&decopt);
        decopt.flags = LOLY_DEC_F_TEST_ONLY;
        init_stats(&stats);
        init_error(&err);
        st = loly_decode(&in, NULL, &decopt, &stats, &err);
        if (!expect_ok(st, &err, "loly_decode TEST_ONLY")) {
            failed = 1;
        } else if (stats.output_bytes != (loly_u64)plain_len) {
            fprintf(stderr, "FAIL: TEST_ONLY output_bytes mismatch\n");
            failed = 1;
        }
    }

    /* 5. Malformed input must fail cleanly with a populated error. */
    if (!failed) {
        const unsigned char bad[3] = { 0x00, 0x01, 0x02 };
        init_input_buffer(&in, bad, sizeof(bad));
        init_sink(&sink, mem_write, &decoded);
        init_dec_options(&decopt);
        init_stats(&stats);
        init_error(&err);
        st = loly_decode(&in, &sink, &decopt, &stats, &err);
        if (st != LOLY_ERR_FILE || err.status != (loly_u32)LOLY_ERR_FILE ||
            err.message[0] == '\0') {
            fprintf(stderr, "FAIL: malformed input error contract\n");
            failed = 1;
        }
    }

    /* 6. Missing sink on a normal decode is a usage error (exit 2). */
    if (!failed) {
        init_input_buffer(&in, encoded.data, encoded.len);
        init_dec_options(&decopt);
        init_stats(&stats);
        init_error(&err);
        st = loly_decode(&in, NULL, &decopt, &stats, &err);
        if (st != LOLY_ERR_USAGE || err.status != (loly_u32)LOLY_ERR_USAGE ||
            err.message[0] == '\0') {
            fprintf(stderr, "FAIL: missing-sink usage contract\n");
            failed = 1;
        }
    }

    /* 7. Optional encoder flag: rolz matches.  Unknown flags are refused. */
    if (!failed) {
        mem_free(&encoded);
        mem_free(&decoded);
        memset(&encoded, 0, sizeof(encoded));
        memset(&decoded, 0, sizeof(decoded));
        init_input_buffer(&in, plain, plain_len);
        init_sink(&sink, mem_write, &encoded);
        init_enc_options(&encopt);
        encopt.flags = LOLY_ENC_F_ROLZ;
        init_stats(&stats);
        init_error(&err);
        st = loly_encode(&in, &sink, &encopt, &stats, &err);
        if (!expect_ok(st, &err, "loly_encode ROLZ")) {
            failed = 1;
        }
    }
    if (!failed) {
        init_input_buffer(&in, encoded.data, encoded.len);
        init_sink(&sink, mem_write, &decoded);
        init_dec_options(&decopt);
        init_stats(&stats);
        init_error(&err);
        st = loly_decode(&in, &sink, &decopt, &stats, &err);
        if (!expect_ok(st, &err, "loly_decode ROLZ")) {
            failed = 1;
        } else if (decoded.len != plain_len ||
                   memcmp(decoded.data, plain, plain_len) != 0) {
            fprintf(stderr, "FAIL: ROLZ roundtrip mismatch\n");
            failed = 1;
        }
    }
    if (!failed) {
        init_input_buffer(&in, plain, plain_len);
        init_sink(&sink, mem_write, &encoded);
        init_enc_options(&encopt);
        encopt.flags = 0x80000000u;
        init_stats(&stats);
        init_error(&err);
        st = loly_encode(&in, &sink, &encopt, &stats, &err);
        if (st != LOLY_ERR_USAGE) {
            fprintf(stderr, "FAIL: unknown encoder flag accepted\n");
            failed = 1;
        }
    }

    if (!failed) {
        printf("PASS: loly C API demo (codec %s, ABI %u): %lu B -> %lu B -> %lu B\n",
               version, (unsigned)LOLY_ABI_VERSION, (unsigned long)plain_len,
               (unsigned long)encoded.len, (unsigned long)decoded.len);
    }

    mem_free(&encoded);
    mem_free(&decoded);
    free(plain);
    return failed ? 1 : 0;
}
