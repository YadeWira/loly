/*
 * shared_test.c -- loads libloly.so or loly.dll at run time and uses it.
 *
 *   shared_test LIBRARY STREAM.lolz ORIGINAL full|decoder [PACKED_OUT]
 *
 * Decodes STREAM.lolz (memory buffer and read callback) and compares it with
 * ORIGINAL.  "full" also round-trips generated data through the library's
 * encoder, with several streams, and checks that a LOLY_ENC_* variable set by
 * the caller changes nothing.  "decoder" checks that loly_encode refuses.
 */
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif
#include "loly.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
typedef HMODULE lib_t;
#else
#include <dlfcn.h>
typedef void *lib_t;
#endif

#define GEN_BYTES (3u * 1024u * 1024u)

typedef const char *(*version_fn)(void);
typedef loly_u32 (*caps_fn)(void);
typedef loly_status_t (*decode_fn)(const loly_input_t *, const loly_sink_t *,
                                   const loly_dec_options_t *,
                                   loly_codec_stats_t *, loly_error_t *);
typedef loly_status_t (*decode_stream_fn)(
    loly_stream_read_fn, void *, loly_u64, const loly_sink_t *,
    const loly_dec_options_t *, loly_codec_stats_t *, loly_error_t *);
typedef loly_status_t (*inspect_fn)(const loly_input_t *, loly_stream_info_t *,
                                    loly_error_t *);
typedef loly_status_t (*inspect_stream_fn)(loly_stream_read_fn, void *,
                                           loly_u64, loly_stream_info_t *,
                                           loly_error_t *);
typedef loly_status_t (*encode_fn)(const loly_input_t *, const loly_sink_t *,
                                   const loly_enc_options_t *,
                                   loly_codec_stats_t *, loly_error_t *);

static struct {
    version_fn version;
    caps_fn caps;
    decode_fn decode;
    decode_stream_fn decode_stream;
    inspect_fn inspect;
    inspect_stream_fn inspect_stream;
    encode_fn encode;
} api;

typedef struct buf {
    unsigned char *p;
    size_t len;
    size_t cap;
    size_t pos;
} buf;

static void die(const char *what, const char *detail)
{
    fprintf(stderr, "shared_test: %s%s%s\n", what, detail[0] ? ": " : "",
            detail);
    exit(1);
}

static void find(lib_t lib, const char *name, void *out, size_t size)
{
#ifdef _WIN32
    FARPROC s = GetProcAddress(lib, name);
#else
    void *s = dlsym(lib, name);
#endif
    if (s == NULL || size != sizeof(s)) {
        die("missing export", name);
    }
    memcpy(out, &s, size);
}

static int exported(lib_t lib, const char *name)
{
#ifdef _WIN32
    return GetProcAddress(lib, name) != NULL;
#else
    return dlsym(lib, name) != NULL;
#endif
}

static loly_status_t put(void *user, const loly_u8 *data, size_t len)
{
    buf *b = (buf *)user;
    if (len > b->cap - b->len) {
        size_t cap = (b->len + len) * 2u;
        unsigned char *p = (unsigned char *)realloc(b->p, cap);
        if (p == NULL) {
            return LOLY_ERR_FILE;
        }
        b->p = p;
        b->cap = cap;
    }
    memcpy(b->p + b->len, data, len);
    b->len += len;
    return LOLY_OK;
}

static long long get(void *user, loly_u8 *data, size_t len)
{
    buf *b = (buf *)user;
    size_t n = b->len - b->pos;
    if (n > len) {
        n = len;
    }
    if (n > 7777u) {
        n = 7777u; /* short reads are allowed */
    }
    memcpy(data, b->p + b->pos, n);
    b->pos += n;
    return (long long)n;
}

static void load_file(const char *path, buf *b)
{
    unsigned char chunk[65536];
    size_t n;
    FILE *f = fopen(path, "rb");
    if (f == NULL) {
        die("cannot open", path);
    }
    while ((n = fread(chunk, 1u, sizeof(chunk), f)) != 0u) {
        if (put(b, chunk, n) != LOLY_OK) {
            die("out of memory", path);
        }
    }
    (void)fclose(f);
}

static void same(const buf *a, const buf *b, const char *what)
{
    if (a->len != b->len ||
        (a->len != 0u && memcmp(a->p, b->p, a->len) != 0)) {
        die("data differs", what);
    }
}

static void decode_check(const buf *packed, const buf *plain)
{
    loly_input_t in;
    loly_sink_t sink;
    loly_dec_options_t opt;
    loly_stream_info_t info;
    loly_codec_stats_t stats;
    loly_error_t err;
    buf out = {NULL, 0u, 0u, 0u};
    buf src = *packed;

    memset(&in, 0, sizeof(in));
    in.struct_size = (loly_u32)sizeof(in);
    in.kind = LOLY_IN_BUFFER;
    in.data = packed->p;
    in.size = packed->len;
    in.fd = -1;
    memset(&sink, 0, sizeof(sink));
    sink.struct_size = (loly_u32)sizeof(sink);
    sink.write = put;
    sink.user_data = &out;
    memset(&opt, 0, sizeof(opt));
    opt.struct_size = (loly_u32)sizeof(opt);
    memset(&stats, 0, sizeof(stats));
    stats.struct_size = (loly_u32)sizeof(stats);
    memset(&err, 0, sizeof(err));
    memset(&info, 0, sizeof(info));
    info.struct_size = (loly_u32)sizeof(info);

    if (api.inspect(&in, &info, &err) != LOLY_OK) {
        die("loly_inspect", err.message);
    }
    if (api.decode(&in, &sink, &opt, &stats, &err) != LOLY_OK) {
        die("loly_decode", err.message);
    }
    same(&out, plain, "loly_decode");

    src.pos = 0u;
    if (api.inspect_stream(get, &src, src.len, &info, &err) != LOLY_OK) {
        die("loly_inspect_stream", err.message);
    }
    src.pos = 0u;
    out.len = 0u;
    if (api.decode_stream(get, &src, src.len, &sink, &opt, &stats, &err) !=
        LOLY_OK) {
        die("loly_decode_stream", err.message);
    }
    same(&out, plain, "loly_decode_stream");
    free(out.p);
}

static void enc_defaults(loly_enc_options_t *o)
{
    memset(o, 0, sizeof(*o));
    o->struct_size = (loly_u32)sizeof(*o);
    o->level = 1;
    o->threads = 4;
    o->lmode = o->parser_paths = o->ldmf = o->ldmf_min_len = LOLY_AUTO;
    o->ldmf_memory = o->ldmf_parser = o->detect = o->oh = LOLY_AUTO;
    o->os = o->fba = o->fbb = LOLY_AUTO;
}

static void encode(const buf *plain, buf *packed)
{
    loly_input_t in;
    loly_sink_t sink;
    loly_enc_options_t opt;
    loly_error_t err;

    memset(&in, 0, sizeof(in));
    in.struct_size = (loly_u32)sizeof(in);
    in.kind = LOLY_IN_BUFFER;
    in.data = plain->p;
    in.size = plain->len;
    in.fd = -1;
    memset(&sink, 0, sizeof(sink));
    sink.struct_size = (loly_u32)sizeof(sink);
    sink.write = put;
    sink.user_data = packed;
    enc_defaults(&opt);
    memset(&err, 0, sizeof(err));
    packed->len = 0u;
    if (api.encode(&in, &sink, &opt, NULL, &err) != LOLY_OK) {
        die("loly_encode", err.message);
    }
}

static void generate(buf *b)
{
    static const char *const words[] = {
        "stream ", "ring ", "model ", "match ", "literal ", "chunk ", "\n"
    };
    unsigned int seed = 12345u;
    while (b->len < GEN_BYTES) {
        const char *w;
        seed = seed * 1103515245u + 12345u;
        w = words[(seed >> 16) % 7u];
        if (put(b, (const loly_u8 *)w, strlen(w)) != LOLY_OK) {
            die("out of memory", "generate");
        }
    }
}

int main(int argc, char **argv)
{
    lib_t lib;
    buf packed = {NULL, 0u, 0u, 0u};
    buf plain = {NULL, 0u, 0u, 0u};
    int full;
    loly_u32 want;

    if (argc < 5) {
        die("usage", "LIBRARY STREAM ORIGINAL full|decoder [PACKED_OUT]");
    }
    full = strcmp(argv[4], "full") == 0;
#ifdef _WIN32
    lib = LoadLibraryA(argv[1]);
#else
    lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
#endif
    if (lib == NULL) {
        die("cannot load", argv[1]);
    }
    find(lib, "loly_codec_version", &api.version, sizeof(api.version));
    find(lib, "loly_codec_capabilities", &api.caps, sizeof(api.caps));
    find(lib, "loly_decode", &api.decode, sizeof(api.decode));
    find(lib, "loly_decode_stream", &api.decode_stream,
         sizeof(api.decode_stream));
    find(lib, "loly_inspect", &api.inspect, sizeof(api.inspect));
    find(lib, "loly_inspect_stream", &api.inspect_stream,
         sizeof(api.inspect_stream));
    find(lib, "loly_encode", &api.encode, sizeof(api.encode));
    if (exported(lib, "lolz_sha256_blocks") ||
        exported(lib, "lolz_input_load")) {
        die("internal symbol exported", "");
    }
    want = LOLY_CAP_DECODE | LOLY_CAP_INSPECT;
    if (full) {
        want |= LOLY_CAP_ENCODE;
    }
    if (api.caps() != want) {
        die("wrong capabilities", "");
    }

    load_file(argv[2], &packed);
    load_file(argv[3], &plain);
    decode_check(&packed, &plain);

    if (full) {
        buf gen = {NULL, 0u, 0u, 0u};
        buf one = {NULL, 0u, 0u, 0u};
        buf two = {NULL, 0u, 0u, 0u};
        generate(&gen);
        encode(&gen, &one);
        /* would force raw chunks if the hook were compiled in */
#ifdef _WIN32
        (void)_putenv("LOLY_ENC_NO_LZ=1");
#else
        (void)setenv("LOLY_ENC_NO_LZ", "1", 1);
#endif
        encode(&gen, &two);
        same(&one, &two, "output changed by LOLY_ENC_NO_LZ");
        decode_check(&one, &gen);
        if (argc > 5) {
            FILE *f = fopen(argv[5], "wb");
            if (f == NULL || fwrite(one.p, 1u, one.len, f) != one.len ||
                fclose(f) != 0) {
                die("cannot write", argv[5]);
            }
        }
        free(gen.p);
        free(one.p);
        free(two.p);
    } else {
        loly_error_t err;
        memset(&err, 0, sizeof(err));
        if (api.encode(NULL, NULL, NULL, NULL, &err) !=
            LOLY_ERR_NOT_IMPLEMENTED) {
            die("loly_encode must refuse in a decoder-only library", "");
        }
    }

    printf("shared_test: %s OK (%s, %s)\n", argv[1], api.version(), argv[4]);
    free(packed.p);
    free(plain.p);
#ifdef _WIN32
    (void)FreeLibrary(lib);
#else
    (void)dlclose(lib);
#endif
    return 0;
}
