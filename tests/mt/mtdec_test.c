/* mtdec_test.c -- the threaded decoder must give the same bytes, status and
 * message as the serial one (threads = 1), also on damaged input, limits,
 * cancellation and failing allocations.  Linux only: it uses the GNU linker's
 * --wrap to watch thread creation and to inject failures:
 *   -Wl,--wrap=pthread_create,--wrap=malloc,--wrap=calloc,--wrap=realloc
 */
#define _POSIX_C_SOURCE 200809L
#include "loly.h"

#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

#ifndef MTDEC_SECONDS
#define MTDEC_SECONDS 900 /* raise it for sanitizer builds */
#endif

/* ---- wrapped functions --------------------------------------------------- */

int __real_pthread_create(pthread_t *t, const pthread_attr_t *a,
                          void *(*fn)(void *), void *arg);
void *__real_malloc(size_t n);
void *__real_calloc(size_t n, size_t s);
void *__real_realloc(void *p, size_t n);
int __wrap_pthread_create(pthread_t *t, const pthread_attr_t *a,
                          void *(*fn)(void *), void *arg);
void *__wrap_malloc(size_t n);
void *__wrap_calloc(size_t n, size_t s);
void *__wrap_realloc(void *p, size_t n);

static int threads_made;       /* calls of pthread_create */
static int fail_thread_at;     /* 1-based call to fail, 0 = none */
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static int counting;           /* set while the library runs */
static int allocations;        /* malloc, calloc and realloc calls of it */
static int fail_alloc_at;      /* 1-based allocation to fail, 0 = none */

int __wrap_pthread_create(pthread_t *t, const pthread_attr_t *a,
                          void *(*fn)(void *), void *arg)
{
    threads_made++;
    if (threads_made == fail_thread_at) {
        return 11; /* EAGAIN */
    }
    return __real_pthread_create(t, a, fn, arg);
}

static int alloc_fails(void)
{
    int fail = 0;
    pthread_mutex_lock(&lock);
    if (counting) {
        allocations++;
        fail = allocations == fail_alloc_at;
    }
    pthread_mutex_unlock(&lock);
    return fail;
}

void *__wrap_malloc(size_t n)
{
    return alloc_fails() ? NULL : __real_malloc(n);
}

void *__wrap_calloc(size_t n, size_t s)
{
    return alloc_fails() ? NULL : __real_calloc(n, s);
}

void *__wrap_realloc(void *p, size_t n)
{
    return alloc_fails() ? NULL : __real_realloc(p, n);
}

/* ---- helpers ------------------------------------------------------------- */

static int checks;
static int fails;

#define CHECK(cond, ...)                                  \
    do {                                                  \
        checks++;                                         \
        if (!(cond)) {                                    \
            fails++;                                      \
            fprintf(stderr, "FAIL line %d: ", __LINE__);  \
            fprintf(stderr, __VA_ARGS__);                 \
            fprintf(stderr, "\n");                        \
            if (fails > 20) {                             \
                exit(1);                                  \
            }                                             \
        }                                                 \
    } while (0)

static uint64_t rng = 0x9E3779B97F4A7C15ULL;

static uint32_t rnd(uint32_t n)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return (uint32_t)(rng >> 32) % n;
}

typedef struct buf {
    uint8_t *p;
    size_t n;
    size_t cap;
} buf;

static void buf_add(buf *b, const uint8_t *d, size_t n)
{
    if (b->n + n > b->cap) {
        b->cap = (b->n + n) * 2u + 4096u;
        b->p = (uint8_t *)__real_realloc(b->p, b->cap);
        if (b->p == NULL) {
            exit(2);
        }
    }
    memcpy(b->p + b->n, d, n);
    b->n += n;
}

/* Words, repeats from far back and incompressible runs. */
static void make_data(uint8_t *d, size_t n)
{
    size_t i = 0;
    while (i < n) {
        uint32_t kind = rnd(10);
        size_t len = 16u + rnd(3000);
        size_t k;
        if (len > n - i) {
            len = n - i;
        }
        if (kind < 3u && i > 70000u) {
            size_t from = i - 1u - rnd(65536);
            for (k = 0; k < len; k++) {
                d[i + k] = d[from + k];
            }
        } else if (kind < 4u) {
            for (k = 0; k < len; k++) {
                d[i + k] = (uint8_t)rnd(256);
            }
        } else {
            for (k = 0; k < len; k++) {
                d[i + k] = (uint8_t)("etaoin shrdlu\n"[rnd(14)]);
            }
        }
        i += len;
    }
}

/* ---- encode and decode ---------------------------------------------------- */

static loly_status_t enc_sink(void *u, const loly_u8 *d, size_t n)
{
    buf_add((buf *)u, d, n);
    return LOLY_OK;
}

static void encode(const uint8_t *data, size_t n, int level, int threads,
                   int lmode, unsigned flags, int ldmf, buf *out)
{
    loly_input_t in;
    loly_sink_t sink;
    loly_enc_options_t o;
    loly_error_t err;
    loly_status_t st;
    memset(&in, 0, sizeof(in));
    in.struct_size = (loly_u32)sizeof(in);
    in.kind = LOLY_IN_BUFFER;
    in.data = data;
    in.size = n;
    memset(&sink, 0, sizeof(sink));
    sink.struct_size = (loly_u32)sizeof(sink);
    sink.write = enc_sink;
    sink.user_data = out;
    memset(&o, 0, sizeof(o));
    o.struct_size = (loly_u32)sizeof(o);
    o.flags = flags;
    o.level = level;
    o.threads = threads;
    o.block_size = (loly_u64)2u << 20;
    o.lmode = lmode;
    o.parser_paths = LOLY_AUTO;
    o.ldmf = ldmf;
    o.ldmf_min_len = LOLY_AUTO;
    o.ldmf_memory = LOLY_AUTO;
    o.ldmf_parser = LOLY_AUTO;
    o.detect = LOLY_AUTO;
    o.oh = LOLY_AUTO;
    o.os = LOLY_AUTO;
    o.fba = LOLY_AUTO;
    o.fbb = LOLY_AUTO;
    memset(&err, 0, sizeof(err));
    st = loly_encode(&in, &sink, &o, NULL, &err);
    if (st != LOLY_OK) {
        fprintf(stderr, "encode failed: %s\n", err.message);
        exit(2);
    }
}

typedef struct run_opts {
    unsigned threads;
    int test_only;
    uint64_t max_output;
    uint64_t sink_fail_at; /* the sink fails once it has this much, 0 = off */
    int cancel_after;      /* progress calls before cancelling, -1 = never */
    int cancel_at_out;     /* cancel once this much came out, 0 = off */
    int slow_sink;         /* sleep in the sink: workers must wait for room */
    int slow_progress;     /* sleep in progress: workers post many records */
    int use_stream;        /* loly_decode_stream with short reads */
} run_opts;

typedef struct run_res {
    loly_status_t st;
    char msg[256];
    buf out;
    uint64_t out_bytes;
    int calls;
    int sink_calls;
    int caller_only; /* callbacks ran on the calling thread only */
} run_res;

typedef struct run_state {
    const run_opts *o;
    run_res *r;
    pthread_t caller;
    const uint8_t *in;
    size_t in_len;
    size_t in_pos;
    uint64_t last_processed;
} run_state;

static void sleep_us(long us)
{
    struct timespec ts;
    ts.tv_sec = 0;
    ts.tv_nsec = us * 1000L;
    nanosleep(&ts, NULL);
}

static loly_status_t dec_sink(void *u, const loly_u8 *d, size_t n)
{
    run_state *s = (run_state *)u;
    if (!pthread_equal(pthread_self(), s->caller)) {
        s->r->caller_only = 0;
    }
    buf_add(&s->r->out, d, n);
    s->r->sink_calls++;
    if (s->o->slow_sink && s->r->sink_calls % 4 == 0) {
        sleep_us(3000);
    }
    if (s->o->sink_fail_at != 0u && s->r->out.n >= s->o->sink_fail_at) {
        return LOLY_ERR_FILE;
    }
    return LOLY_OK;
}

static int dec_progress(void *u, const loly_codec_progress_t *p)
{
    run_state *s = (run_state *)u;
    if (!pthread_equal(pthread_self(), s->caller)) {
        s->r->caller_only = 0;
    }
    s->r->calls++;
    if (p->processed_input < s->last_processed) {
        s->r->caller_only = 0; /* reported as a callback fault */
    }
    s->last_processed = p->processed_input;
    if (s->o->slow_progress) {
        sleep_us(20000);
    }
    if (s->o->cancel_after >= 0 && s->r->calls > s->o->cancel_after) {
        return 1;
    }
    if (s->o->cancel_at_out != 0 &&
        p->output_bytes >= (loly_u64)s->o->cancel_at_out) {
        return 1;
    }
    return 0;
}

static long long dec_read(void *u, loly_u8 *data, size_t len)
{
    run_state *s = (run_state *)u;
    size_t n = s->in_len - s->in_pos;
    if (!pthread_equal(pthread_self(), s->caller)) {
        s->r->caller_only = 0;
    }
    if (n > len) {
        n = len;
    }
    if (n > 3u) {
        n = 3u + rnd(100000);
        if (n > len) {
            n = len;
        }
        if (n > s->in_len - s->in_pos) {
            n = s->in_len - s->in_pos;
        }
    }
    memcpy(data, s->in + s->in_pos, n);
    s->in_pos += n;
    return (long long)n;
}

static run_opts opts_for(unsigned threads)
{
    run_opts o;
    memset(&o, 0, sizeof(o));
    o.threads = threads;
    o.cancel_after = -1;
    return o;
}

static void decode(const uint8_t *in, size_t n, const run_opts *o, run_res *r)
{
    loly_input_t input;
    loly_sink_t sink;
    loly_dec_options_t d;
    loly_codec_stats_t stats;
    loly_error_t err;
    run_state s;
    free(r->out.p);
    memset(r, 0, sizeof(*r));
    r->caller_only = 1;
    memset(&s, 0, sizeof(s));
    s.o = o;
    s.r = r;
    s.caller = pthread_self();
    s.in = in;
    s.in_len = n;
    memset(&input, 0, sizeof(input));
    input.struct_size = (loly_u32)sizeof(input);
    input.kind = LOLY_IN_BUFFER;
    input.data = in;
    input.size = n;
    memset(&sink, 0, sizeof(sink));
    sink.struct_size = (loly_u32)sizeof(sink);
    sink.write = dec_sink;
    sink.user_data = &s;
    memset(&d, 0, sizeof(d));
    d.struct_size = (loly_u32)sizeof(d);
    d.flags = o->test_only ? LOLY_DEC_F_TEST_ONLY : LOLY_DEC_F_NONE;
    d.max_output = o->max_output;
    d.threads = o->threads;
    d.progress = dec_progress;
    d.progress_user = &s;
    memset(&stats, 0, sizeof(stats));
    stats.struct_size = (loly_u32)sizeof(stats);
    memset(&err, 0, sizeof(err));
    threads_made = 0;
    allocations = 0;
    counting = 1;
    if (o->use_stream) {
        r->st = loly_decode_stream(dec_read, &s, (loly_u64)n, &sink, &d,
                                   &stats, &err);
    } else {
        r->st = loly_decode(&input, &sink, &d, &stats, &err);
    }
    counting = 0;
    r->out_bytes = stats.output_bytes;
    memcpy(r->msg, err.message, sizeof(r->msg));
    CHECK(r->caller_only, "a callback ran off the calling thread or went back");
}

/* Same status and message; the outputs agree as far as both go (after an
   error either one may have written a little more). */
static void same(const run_res *a, const run_res *b, const char *what,
                 long arg)
{
    size_t n = a->out.n < b->out.n ? a->out.n : b->out.n;
    CHECK(a->st == b->st && strcmp(a->msg, b->msg) == 0,
          "%s %ld: serial %d \"%s\", threaded %d \"%s\"", what, arg,
          (int)a->st, a->msg, (int)b->st, b->msg);
    CHECK(n == 0u || memcmp(a->out.p, b->out.p, n) == 0,
          "%s %ld: output differs", what, arg);
    if (a->st == LOLY_OK) {
        CHECK(a->out.n == b->out.n && a->out_bytes == b->out_bytes,
              "%s %ld: size %zu/%zu, %llu/%llu", what, arg, a->out.n,
              b->out.n, (unsigned long long)a->out_bytes,
              (unsigned long long)b->out_bytes);
    }
}

/* ---- tests ---------------------------------------------------------------- */

/* `jobs' is what can be decoded side by side: the streams, or -1 for the
   independent-block layout.  The library starts one thread per stream at
   most, and none for a single one. */
static int threads_for(unsigned count, int jobs)
{
    int cpus = (int)sysconf(_SC_NPROCESSORS_ONLN);
    int n = (count == 0u || (int)count > cpus) ? cpus : (int)count;
    if (n > jobs) {
        n = jobs;
    }
    return n > 1 ? n : 0;
}

static void test_stream(const char *name, const uint8_t *data, size_t n,
                        const buf *z, int jobs, int heavy)
{
    static const unsigned counts[] = { 2u, 3u, 8u, 0u };
    run_res ref;
    run_res got;
    run_opts o;
    size_t i;
    long k;
    memset(&ref, 0, sizeof(ref));
    memset(&got, 0, sizeof(got));
    fprintf(stderr, "  %s: %zu -> %zu B, %d stream(s)\n", name, n, z->n,
            jobs);

    o = opts_for(1u);
    decode(z->p, z->n, &o, &ref);
    CHECK(ref.st == LOLY_OK && ref.out.n == n && ref.out_bytes == n &&
              memcmp(ref.out.p, data, n) == 0,
          "%s: serial decode: %s", name, ref.msg);
    CHECK(threads_made == 0, "%s: threads=1 made %d threads", name,
          threads_made);

    for (i = 0; i < sizeof(counts) / sizeof(counts[0]); i++) {
        o = opts_for(counts[i]);
        decode(z->p, z->n, &o, &got);
        same(&ref, &got, "full", (long)counts[i]);
        if (jobs < 0) {
            /* independent blocks: their number is not known in advance */
            CHECK(threads_made <= threads_for(counts[i] ? counts[i] : 4u,
                                              1 << 20) &&
                      (threads_made > 0 ||
                       threads_for(counts[i], 1 << 20) == 0),
                  "%s: threads=%u made %d threads", name, counts[i],
                  threads_made);
        } else {
            CHECK(threads_made == threads_for(counts[i], jobs),
                  "%s: threads=%u made %d threads, want %d", name, counts[i],
                  threads_made, threads_for(counts[i], jobs));
        }
        o.use_stream = 1;
        decode(z->p, z->n, &o, &got);
        same(&ref, &got, "read callback", (long)counts[i]);
        o.use_stream = 0;
        o.test_only = 1;
        decode(z->p, z->n, &o, &got);
        CHECK(got.st == LOLY_OK && got.out.n == 0u && got.out_bytes == n,
              "%s: test only, threads=%u: %s", name, counts[i], got.msg);
    }

    /* backpressure: full rings, then full queues of end marks */
    o = opts_for(8u);
    o.slow_sink = 1;
    decode(z->p, z->n, &o, &got);
    same(&ref, &got, "slow sink", 0);
    o = opts_for(2u);
    o.test_only = 1;
    o.slow_progress = 1;
    decode(z->p, z->n, &o, &got);
    CHECK(got.st == LOLY_OK && got.out_bytes == n, "%s: slow progress: %s",
          name, got.msg);

    if (!heavy) {
        free(ref.out.p);
        free(got.out.p);
        return;
    }

    /* max_output */
    for (k = 0; k < 12; k++) {
        uint64_t lim = (k == 0) ? 1u : (k == 1) ? n - 1u
                       : (k == 2) ? n : 1u + rnd((uint32_t)n);
        run_res s1;
        int t;
        memset(&s1, 0, sizeof(s1));
        for (t = 0; t < 2; t++) {
            o = opts_for(1u);
            o.max_output = lim;
            o.test_only = t;
            decode(z->p, z->n, &o, &s1);
            o.threads = 4u;
            decode(z->p, z->n, &o, &got);
            same(&s1, &got, t ? "max_output (test)" : "max_output",
                 (long)lim);
        }
        free(s1.out.p);
    }

    /* a failing sink */
    for (k = 0; k < 6; k++) {
        run_res s1;
        memset(&s1, 0, sizeof(s1));
        o = opts_for(1u);
        o.sink_fail_at = 1u + rnd((uint32_t)n);
        decode(z->p, z->n, &o, &s1);
        o.threads = 4u;
        decode(z->p, z->n, &o, &got);
        same(&s1, &got, "failing sink", (long)o.sink_fail_at);
        free(s1.out.p);
    }

    /* cancel: at once, after a few calls, in the middle of the output, while
       the workers wait for room */
    for (k = 0; k < 16; k++) {
        o = opts_for((k & 1) ? 2u : 8u);
        o.test_only = (k & 2) != 0;
        o.slow_sink = (k & 4) != 0;
        if (k < 8) {
            o.cancel_after = (int)rnd(40);
        } else {
            o.cancel_at_out = 1 + (int)rnd((uint32_t)(n / 2u));
        }
        decode(z->p, z->n, &o, &got);
        CHECK(got.st == LOLY_ERR_CANCELLED ||
                  (got.st == LOLY_OK && k < 8),
              "%s: cancel %ld: %d %s", name, k, (int)got.st, got.msg);
    }

    free(ref.out.p);
    free(got.out.p);
}

/* Independent blocks with automatic threads: at most 4, and from a buffer no
   more than there are blocks; an explicit count is kept. */
static void test_block_threads(const uint8_t *data)
{
    static const struct {
        unsigned blocks, threads;
        int use_stream;
        int want; /* threads the decoder may use */
    } cases[] = { { 9u, 0u, 0, 4 }, { 9u, 0u, 1, 4 }, { 2u, 0u, 0, 2 },
                  { 1u, 0u, 0, 1 }, { 9u, 8u, 0, 8 }, { 9u, 8u, 1, 8 },
                  { 2u, 6u, 0, 6 } };
    const size_t block = (size_t)2u << 20;
    int cpus = (int)sysconf(_SC_NPROCESSORS_ONLN);
    run_res got;
    size_t i;
    memset(&got, 0, sizeof(got));
    fprintf(stderr, "  threads for independent blocks\n");
    for (i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        size_t n = (size_t)cases[i].blocks * block;
        int want = cases[i].want < cpus ? cases[i].want : cpus;
        run_opts o = opts_for(cases[i].threads);
        buf z;
        memset(&z, 0, sizeof(z));
        encode(data, n, 1, 1, 1, 0u, 0, &z);
        o.use_stream = cases[i].use_stream;
        decode(z.p, z.n, &o, &got);
        CHECK(got.st == LOLY_OK && got.out.n == n &&
                  memcmp(got.out.p, data, n) == 0,
              "blocks %zu: %s", i, got.msg);
        CHECK(threads_made == (want > 1 ? want : 0),
              "%u blocks, threads=%u: made %d threads, want %d",
              cases[i].blocks, cases[i].threads, threads_made,
              want > 1 ? want : 0);
        free(z.p);
    }
    free(got.out.p);
}

/* Truncated and bit-flipped copies. */
static void test_damage(const char *name, const buf *z, int rounds)
{
    uint8_t *bad = (uint8_t *)malloc(z->n);
    run_res a;
    run_res b;
    int k;
    memset(&a, 0, sizeof(a));
    memset(&b, 0, sizeof(b));
    fprintf(stderr, "  %s: %d damaged copies\n", name, rounds);
    for (k = 0; k < rounds; k++) {
        size_t len = z->n;
        run_opts o = opts_for(1u);
        int f;
        memcpy(bad, z->p, z->n);
        if (k % 3 == 0) {
            /* near the end, anywhere, and on the terminator */
            len = (k % 2 == 0) ? rnd((uint32_t)z->n)
                               : z->n - 1u - rnd(9);
        } else {
            for (f = 1 + (int)rnd(3); f > 0; f--) {
                size_t at = 9u + rnd((uint32_t)(z->n - 9u));
                bad[at] ^= (uint8_t)(1u + rnd(255));
            }
        }
        o.max_output = (loly_u64)64u << 20; /* a flip may declare anything */
        o.test_only = (k % 4 == 1);
        decode(bad, len, &o, &a);
        o.threads = (k % 2) ? 4u : 8u;
        o.use_stream = (k % 5 == 0);
        decode(bad, len, &o, &b);
        same(&a, &b, name, (long)k);
    }
    free(a.out.p);
    free(b.out.p);
    free(bad);
}

/* Failures to start threads or allocate. */
static void test_faults(const buf *z)
{
    run_res ref;
    run_res got;
    run_opts o;
    int k;
    int total;
    unsigned t;
    int cpus = (int)sysconf(_SC_NPROCESSORS_ONLN);
    memset(&ref, 0, sizeof(ref));
    memset(&got, 0, sizeof(got));
    fprintf(stderr, "  failing threads and allocations\n");
    o = opts_for(1u);
    decode(z->p, z->n, &o, &ref);
    CHECK(ref.st == LOLY_OK && allocations > 4, "reference: %s", ref.msg);

    /* a thread that does not start: fewer threads, same result */
    for (k = 1; k <= 4 && cpus > 1; k++) {
        o = opts_for(4u);
        fail_thread_at = k;
        decode(z->p, z->n, &o, &got);
        fail_thread_at = 0;
        same(&ref, &got, "thread start", k);
        CHECK(threads_made >= k, "thread start %d: %d tries", k,
              threads_made);
    }

    /* a failing allocation: "out of memory", or the whole correct result
       when the library can do without it */
    for (t = 1u; t <= 4u; t += 3u) {
        o = opts_for(t);
        decode(z->p, z->n, &o, &got);
        total = allocations;
        for (k = 1; k <= total && k <= 200; k++) {
            o = opts_for(t);
            fail_alloc_at = k;
            decode(z->p, z->n, &o, &got);
            fail_alloc_at = 0;
            if (got.st == LOLY_OK) {
                same(&ref, &got, "allocation", (long)k);
            } else {
                CHECK(got.st == LOLY_ERR_INTERNAL &&
                          strcmp(got.msg, "out of memory") == 0,
                      "allocation %d, threads=%u: %d \"%s\"", k, t,
                      (int)got.st, got.msg);
            }
        }
    }
    free(ref.out.p);
    free(got.out.p);
}

/* Bytes of address space (field 0) or of data (field 5) in use. */
static uint64_t mem_in_use(int field)
{
    unsigned long long v[6] = { 0 };
    FILE *f = fopen("/proc/self/statm", "r");
    if (f == NULL || fscanf(f, "%llu %llu %llu %llu %llu %llu", &v[0], &v[1],
                            &v[2], &v[3], &v[4], &v[5]) != 6) {
        fprintf(stderr, "cannot read /proc/self/statm\n");
        exit(2);
    }
    fclose(f);
    return (uint64_t)v[field] * (uint64_t)sysconf(_SC_PAGESIZE);
}

/* Under ulimit -v or -d: whatever threads are used, the result is that of
   the calling thread alone.  With plenty of room all of them start. */
static void test_limits(const buf *z, int streams)
{
    static const struct {
        int resource;
        int field;
        const char *name;
    } kinds[] = { { RLIMIT_AS, 0, "ulimit -v" },
                  { RLIMIT_DATA, 5, "ulimit -d" } };
    static const uint64_t rooms[] = { (uint64_t)96u << 20,
                                      (uint64_t)512u << 20,
                                      (uint64_t)32u << 30 };
    run_res ref;
    run_res got;
    run_opts o;
    size_t i;
    size_t r;
    memset(&ref, 0, sizeof(ref));
    memset(&got, 0, sizeof(got));
    fprintf(stderr, "  memory limits\n");
    o = opts_for(1u);
    decode(z->p, z->n, &o, &ref);
    for (i = 0; i < sizeof(kinds) / sizeof(kinds[0]); i++) {
        for (r = 0; r < sizeof(rooms) / sizeof(rooms[0]); r++) {
            struct rlimit old;
            struct rlimit lim;
            if (getrlimit(kinds[i].resource, &old) != 0 ||
                old.rlim_max != RLIM_INFINITY) {
                continue; /* already limited from outside */
            }
            lim = old;
            lim.rlim_cur = (rlim_t)(mem_in_use(kinds[i].field) + rooms[r]);
            if (setrlimit(kinds[i].resource, &lim) != 0) {
                CHECK(0, "%s: cannot set", kinds[i].name);
                continue;
            }
            o = opts_for(0u);
            decode(z->p, z->n, &o, &got);
            (void)setrlimit(kinds[i].resource, &old);
            same(&ref, &got, kinds[i].name, (long)(rooms[r] >> 20));
            CHECK(rooms[r] < ((uint64_t)1u << 30) ||
                      threads_made == threads_for(0u, streams),
                  "%s: %d threads with plenty of room", kinds[i].name,
                  threads_made);
        }
    }
    free(ref.out.p);
    free(got.out.p);
}

int main(void)
{
    const size_t n = (size_t)18u << 20;
    uint8_t *data = (uint8_t *)malloc(n);
    buf z4;
    buf z3;
    buf zs;
    buf z1;
    buf zm;
    memset(&z4, 0, sizeof(z4));
    memset(&z3, 0, sizeof(z3));
    memset(&zs, 0, sizeof(zs));
    memset(&z1, 0, sizeof(z1));
    memset(&zm, 0, sizeof(zm));
    if (data == NULL) {
        return 2;
    }
    alarm(MTDEC_SECONDS); /* a deadlock must not hang the test run */
    make_data(data, n);

    /* several records per stream: 2 MiB blocks */
    encode(data, n, 1, 4, 0, 0u, 0, &z4);
    test_stream("4 streams", data, n, &z4, 4, 1);
    test_damage("4 streams", &z4, 30);
    test_faults(&z4);
    test_limits(&z4, 4);
    encode(data, n / 2u, 2, 3, 0, LOLY_ENC_F_ROLZ, 1, &z3);
    test_stream("3 streams, ldmf, rolz", data, n / 2u, &z3, 3, 0);
    test_damage("3 streams, ldmf, rolz", &z3, 15);
    /* more streams than run slots or records */
    encode(data, (size_t)3u << 20, 1, 16, 0, 0u, 0, &zs);
    test_stream("16 streams, short", data, (size_t)3u << 20, &zs, 16, 0);
    test_damage("16 streams, short", &zs, 15);
    /* one stream stays serial; independent blocks do not */
    encode(data, (size_t)5u << 20, 1, 1, 0, 0u, 0, &z1);
    test_stream("1 stream", data, (size_t)5u << 20, &z1, 1, 0);
    encode(data, (size_t)5u << 20, 1, 4, 1, 0u, 0, &zm);
    test_stream("independent blocks", data, (size_t)5u << 20, &zm, -1, 0);

    test_block_threads(data);

    free(data);
    free(z4.p);
    free(z3.p);
    free(zs.p);
    free(z1.p);
    free(zm.p);
    if (fails != 0) {
        fprintf(stderr, "mtdec: %d of %d checks failed\n", fails, checks);
        return 1;
    }
    printf("mtdec: %d checks passed\n", checks);
    return 0;
}
