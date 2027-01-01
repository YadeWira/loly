#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#endif
#endif
/* loly_dec.c -- the decoding side of the public C ABI (loly_dec.h) on top of
   the decoder core in dec/ (lzdec.h): input sources, output sink, progress
   and cancellation, error texts and stream inspection. */
#include "loly_dec.h"
#include "dec/lzdec.h"

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#if defined(_WIN32)
#include <io.h>
#include <windows.h>
#else
#include <time.h>
#include <unistd.h>
#endif

#define MSG_CANCELLED "cancelled by progress callback"
#define MSG_READ "failed to read input"
#define MSG_SHORT "stream too short"

/* Threads for independent blocks when the caller leaves the choice (0): each
   one holds a whole block, so more of them mostly cost memory. */
#define AUTO_BLOCK_THREADS 4u

/* ------------------------------------------------------------------------- */
/* Platform                                                                  */
/* ------------------------------------------------------------------------- */

static uint64_t now_us(void)
{
#if defined(_WIN32)
    LARGE_INTEGER freq, count;
    uint64_t f, c;
    if (!QueryPerformanceFrequency(&freq) || freq.QuadPart <= 0 ||
        !QueryPerformanceCounter(&count)) {
        return 0u;
    }
    f = (uint64_t)freq.QuadPart;
    c = (uint64_t)count.QuadPart;
    return (c / f) * 1000000u + (c % f) * 1000000u / f;
#else
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0u;
    }
    return (uint64_t)ts.tv_sec * 1000000u + (uint64_t)ts.tv_nsec / 1000u;
#endif
}

static unsigned cpu_count(void)
{
#if defined(_WIN32)
    SYSTEM_INFO si;
    GetSystemInfo(&si);
    return si.dwNumberOfProcessors > 0 ? (unsigned)si.dwNumberOfProcessors
                                       : 1u;
#else
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return n > 0 ? (unsigned)n : 1u;
#endif
}

/* ------------------------------------------------------------------------- */
/* Errors and statistics                                                     */
/* ------------------------------------------------------------------------- */

static loly_status_t report(loly_error_t *error, loly_status_t st,
                            const char *msg)
{
    if (error != NULL) {
        error->status = (loly_u32)st;
        error->code = 0u;
        strncpy(error->message, msg, sizeof(error->message) - 1u);
        error->message[sizeof(error->message) - 1u] = '\0';
    }
    return st;
}

static void fill_stats(loly_codec_stats_t *stats, uint64_t in_bytes,
                       uint64_t out_bytes, uint64_t elapsed_us)
{
    if (stats == NULL) {
        return;
    }
    stats->input_bytes = (loly_u64)in_bytes;
    stats->output_bytes = (loly_u64)out_bytes;
    stats->blocks = 0u;
    stats->elapsed_us = (loly_u64)elapsed_us;
    stats->peak_memory_bytes = 0u;
}

/* ------------------------------------------------------------------------- */
/* Argument checks: NULL when the argument is fine                           */
/* ------------------------------------------------------------------------- */

static const char *check_input(const loly_input_t *in)
{
    if (in == NULL) {
        return "input is NULL";
    }
    if (in->struct_size != (loly_u32)sizeof(loly_input_t)) {
        return "input struct_size mismatch";
    }
    switch (in->kind) {
    case LOLY_IN_BUFFER:
        if (in->size < in->offset) {
            return "input buffer offset exceeds size";
        }
        if (in->size > in->offset && in->data == NULL) {
            return "input buffer data is NULL";
        }
        return NULL;
    case LOLY_IN_FD:
        return in->fd < 0 ? "input fd is invalid" : NULL;
    case LOLY_IN_FILE:
        return in->fp == NULL ? "input FILE* is NULL" : NULL;
    case LOLY_IN_PATH:
        return in->path == NULL ? "input path is NULL" : NULL;
    default:
        return "unknown input kind";
    }
}

static const char *check_options(const loly_sink_t *sink,
                                 const loly_dec_options_t *options,
                                 const loly_codec_stats_t *stats)
{
    if (options == NULL) {
        return "decoder options are NULL";
    }
    if (options->struct_size != (loly_u32)sizeof(loly_dec_options_t)) {
        return "decoder options struct_size mismatch";
    }
    if ((options->flags & ~(loly_u32)LOLY_DEC_F_TEST_ONLY) != 0u) {
        return "unsupported decoder flags";
    }
    if (options->reserved[0] != 0u || options->reserved[1] != 0u ||
        options->reserved[2] != 0u) {
        return "decoder options reserved fields must be zero";
    }
    if (sink != NULL) {
        if (sink->struct_size != (loly_u32)sizeof(loly_sink_t)) {
            return "sink struct_size mismatch";
        }
        if (sink->reserved != 0u) {
            return "sink reserved field must be zero";
        }
    }
    if ((options->flags & (loly_u32)LOLY_DEC_F_TEST_ONLY) == 0u &&
        (sink == NULL || sink->write == NULL)) {
        return "output sink is required";
    }
    if (stats != NULL) {
        if (stats->struct_size != (loly_u32)sizeof(loly_codec_stats_t)) {
            return "stats struct_size mismatch";
        }
        if (stats->reserved != 0u) {
            return "stats reserved field must be zero";
        }
    }
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Input: one sequential reader for every kind of source                     */
/* ------------------------------------------------------------------------- */

typedef struct source {
    /* exactly one of mem (buffer), fn (callback), fp (FILE) or fd */
    const uint8_t *mem;
    size_t mem_len;
    int is_mem;
    loly_stream_read_fn fn;
    void *user;
    FILE *fp;
    FILE *own;          /* path input: opened here */
    int fd;

    uint64_t consumed;  /* bytes delivered */
    int eof;            /* fd and FILE only */
    int failed;
} source;

/* Bytes left in a regular file behind fd; 0 = unknown. */
static uint64_t fd_size_left(int fd)
{
#if defined(_WIN32)
    struct _stati64 sb;
    __int64 pos;
    if (_fstati64(fd, &sb) != 0 || (sb.st_mode & _S_IFMT) != _S_IFREG) {
        return 0u;
    }
    pos = _telli64(fd);
#else
    struct stat sb;
    off_t pos;
    if (fstat(fd, &sb) != 0 || !S_ISREG(sb.st_mode)) {
        return 0u;
    }
    pos = lseek(fd, 0, SEEK_CUR);
#endif
    if (pos < 0 || sb.st_size <= pos) {
        return 0u;
    }
    return (uint64_t)(sb.st_size - pos);
}

/* Open a checked loly_input_t; *size_left gets the size of a regular file
   read through fd or path, else 0.  Returns 0 when the path cannot be
   opened. */
static int source_open(source *s, const loly_input_t *in, uint64_t *size_left)
{
    memset(s, 0, sizeof(*s));
    *size_left = 0u;
    s->fd = -1;
    switch (in->kind) {
    case LOLY_IN_BUFFER:
        s->is_mem = 1;
        s->mem = in->data != NULL ? in->data + in->offset : NULL;
        s->mem_len = in->size - in->offset;
        return 1;
    case LOLY_IN_FILE:
        /* the stdio buffer hides the position: size unknown */
        s->fp = in->fp;
        return 1;
    case LOLY_IN_PATH:
        s->own = fopen(in->path, "rb");
        if (s->own == NULL) {
            return 0;
        }
#if defined(_WIN32)
        s->fd = _fileno(s->own);
#else
        s->fd = fileno(s->own);
#endif
        break;
    default:
        s->fd = in->fd;
        break;
    }
    *size_left = fd_size_left(s->fd);
    return 1;
}

static void source_close(source *s)
{
    if (s->own != NULL) {
        fclose(s->own);
        s->own = NULL;
    }
}

/* Up to len bytes; 0 at the end of the input, -1 on failure. */
static long long source_read(source *s, uint8_t *dst, size_t len)
{
    long long n = 0;
    if (s->failed) {
        return -1;
    }
    if (len > (size_t)0x40000000u) {
        len = (size_t)0x40000000u;
    }
    if (len == 0u) {
        return 0;
    }
    if (s->is_mem) {
        size_t avail = s->mem_len - (size_t)s->consumed;
        if (len > avail) {
            len = avail;
        }
        if (len != 0u) {
            memcpy(dst, s->mem + (size_t)s->consumed, len);
        }
        n = (long long)len;
    } else if (s->fn != NULL) {
        n = s->fn(s->user, dst, len);
        if (n < 0 || (uint64_t)n > (uint64_t)len) {
            n = -1;
        }
    } else if (s->eof) {
        return 0;
    } else if (s->fp != NULL) {
        size_t got = fread(dst, 1u, len, s->fp);
        if (got < len) {
            if (ferror(s->fp)) {
                n = -1;
            } else {
                s->eof = 1;
            }
        }
        if (n == 0) {
            n = (long long)got;
        }
    } else {
        for (;;) {
#if defined(_WIN32)
            n = _read(s->fd, dst, (unsigned int)len);
#else
            n = read(s->fd, dst, len);
#endif
            if (n >= 0 || errno != EINTR) {
                break;
            }
        }
        if (n == 0) {
            s->eof = 1;
        }
    }
    if (n < 0) {
        s->failed = 1;
        return -1;
    }
    s->consumed += (uint64_t)n;
    return n;
}

/* Read until `want' bytes or the end of the input. */
static size_t source_fill(source *s, uint8_t *dst, size_t want)
{
    size_t got = 0u;
    while (got < want) {
        long long n = source_read(s, dst + got, want - got);
        if (n <= 0) {
            break;
        }
        got += (size_t)n;
    }
    return got;
}

/* Read to the end, discarding; 0 on a read failure. */
static int source_drain(source *s)
{
    uint8_t tmp[4096];
    while (source_fill(s, tmp, sizeof(tmp)) == sizeof(tmp)) {
    }
    return !s->failed;
}

/* The independent blocks of a buffer input, counted up to `most'.  Only the
   four length fields are looked at; a short or odd tail ends the count. */
static unsigned count_blocks(const uint8_t *p, size_t len, unsigned most)
{
    size_t pos = LZDEC_HEADER_SIZE + 2u; /* header, largest record */
    unsigned n = 0u, field;

    while (n < most) {
        for (field = 0u; field < 2u; field++) { /* side stream, record */
            uint32_t size;
            if (len < pos || len - pos < 4u) {
                return n;
            }
            size = (uint32_t)p[pos] | (uint32_t)p[pos + 1u] << 8 |
                   (uint32_t)p[pos + 2u] << 16 | (uint32_t)p[pos + 3u] << 24;
            pos += 4u;
            if ((field == 0u && size == 0u) || size > len - pos) {
                return n;
            }
            pos += size;
        }
        n++;
    }
    return n;
}

/* ------------------------------------------------------------------------- */
/* One decode                                                                */
/* ------------------------------------------------------------------------- */

typedef struct job {
    source *src;
    uint8_t head[LZDEC_HEADER_SIZE]; /* read ahead, handed to the core first */
    size_t head_pos;

    const loly_sink_t *sink;
    int test_only;
    uint64_t out_bytes;
    loly_status_t sink_status;

    loly_progress_fn progress;
    void *progress_user;
    uint64_t input_bytes;            /* as reported to progress */
    uint64_t total_input;            /* 0 = unknown */
    uint64_t processed;
    int cancelled;
} job;

/* 0 when the callback asks to stop. */
static int notify(job *j, uint32_t stage)
{
    loly_codec_progress_t p;
    if (j->progress == NULL) {
        return 1;
    }
    memset(&p, 0, sizeof(p));
    p.input_bytes = (loly_u64)j->input_bytes;
    p.output_bytes = (loly_u64)j->out_bytes;
    p.stage = (loly_u32)stage;
    p.total_input = (loly_u64)(j->total_input != 0u ? j->total_input
                                                    : j->input_bytes);
    p.processed_input = (loly_u64)j->processed;
    p.pass = 1u;
    p.pass_count = 1u;
    if (j->progress(j->progress_user, &p) != 0) {
        j->cancelled = 1;
        return 0;
    }
    return 1;
}

static void set_processed(job *j, uint64_t n)
{
    if (j->total_input != 0u && n > j->total_input) {
        n = j->total_input;
    }
    if (n > j->processed) {
        j->processed = n;
    }
}

static ptrdiff_t core_read(void *ctx, uint8_t *buf, size_t cap)
{
    job *j = (job *)ctx;
    if (j->head_pos < sizeof(j->head)) {
        size_t n = sizeof(j->head) - j->head_pos;
        if (n > cap) {
            n = cap;
        }
        memcpy(buf, j->head + j->head_pos, n);
        j->head_pos += n;
        return (ptrdiff_t)n;
    }
    return (ptrdiff_t)source_read(j->src, buf, cap);
}

static int core_write(void *ctx, const uint8_t *buf, size_t len)
{
    job *j = (job *)ctx;
    j->out_bytes += (uint64_t)len;
    if (j->test_only || len == 0u) {
        return 0;
    }
    j->sink_status = j->sink->write(j->sink->user_data, buf, len);
    return j->sink_status == LOLY_OK ? 0 : -1;
}

static int core_progress(void *ctx, uint64_t in_done)
{
    job *j = (job *)ctx;
    set_processed(j, in_done);
    return notify(j, LOLY_STAGE_DECODE) ? 0 : 1;
}

/* The loly status and message for a failure of the core. */
static loly_status_t core_failure(const job *j, lzdec_status rc,
                                  const char *core_msg, loly_error_t *error)
{
    switch (rc) {
    case LZDEC_E_ARG:
        return report(error, LOLY_ERR_USAGE, core_msg);
    case LZDEC_E_CORRUPT:
    case LZDEC_E_UNSUPPORTED:
        return report(error, LOLY_ERR_FILE, core_msg);
    case LZDEC_E_MEMORY:
        return report(error, LOLY_ERR_INTERNAL, "out of memory");
    case LZDEC_E_READ:
        return report(error, LOLY_ERR_FILE, MSG_READ);
    case LZDEC_E_WRITE:
        return report(error, j->sink_status, "output sink failed");
    case LZDEC_E_LIMIT:
        return report(error, LOLY_ERR_FILE,
                      "decoded output exceeds max_output limit");
    case LZDEC_E_CANCELLED:
        return report(error, LOLY_ERR_CANCELLED, MSG_CANCELLED);
    case LZDEC_OK:
        break;
    }
    return report(error, LOLY_ERR_INTERNAL, "decode failed");
}

static loly_status_t run(job *j, const loly_dec_options_t *options, int drain,
                         loly_error_t *error)
{
    lzdec_params params;
    lzdec_info info;
    lzdec_status rc;
    char msg[256];
    size_t got;
    unsigned cpus;
    source *s = j->src;

    if (!notify(j, LOLY_STAGE_INPUT)) {
        return report(error, LOLY_ERR_CANCELLED, MSG_CANCELLED);
    }
    if (s->is_mem) {
        j->input_bytes = (uint64_t)s->mem_len;
        j->total_input = (uint64_t)s->mem_len;
        if (!notify(j, LOLY_STAGE_INPUT)) {
            return report(error, LOLY_ERR_CANCELLED, MSG_CANCELLED);
        }
    }
    got = source_fill(s, j->head, sizeof(j->head));
    if (s->failed) {
        return report(error, LOLY_ERR_FILE, MSG_READ);
    }
    if (got < sizeof(j->head)) {
        return report(error, LOLY_ERR_FILE, MSG_SHORT);
    }
    msg[0] = '\0';
    rc = lzdec_inspect(j->head, got, &info, msg, sizeof(msg));
    if (rc != LZDEC_OK) {
        return core_failure(j, rc, msg, error);
    }
    if (!s->is_mem && !notify(j, LOLY_STAGE_INPUT)) {
        return report(error, LOLY_ERR_CANCELLED, MSG_CANCELLED);
    }
    set_processed(j, LZDEC_HEADER_SIZE);
    if (!notify(j, LOLY_STAGE_HEADER) || !notify(j, LOLY_STAGE_DECODE)) {
        return report(error, LOLY_ERR_CANCELLED, MSG_CANCELLED);
    }

    memset(&params, 0, sizeof(params));
    params.read = core_read;
    params.read_ctx = j;
    params.write = core_write;
    params.write_ctx = j;
    params.max_output = (uint64_t)options->max_output;
    cpus = cpu_count();
    params.threads = (options->threads == 0u || options->threads > cpus)
                         ? cpus : (unsigned)options->threads;
    if (options->threads == 0u && info.lay == 1u) {
        unsigned most = AUTO_BLOCK_THREADS;
        if (s->is_mem) { /* the whole input is here to be counted */
            most = count_blocks(s->mem, s->mem_len, most);
        }
        if (params.threads > most) {
            params.threads = most;
        }
    }
    if (j->progress != NULL) {
        params.progress = core_progress;
        params.progress_ctx = j;
    }
    rc = lzdec_run(&params, msg, sizeof(msg));
    if (rc != LZDEC_OK) {
        return core_failure(j, rc, msg, error);
    }
    if (drain && !source_drain(s)) {
        return report(error, LOLY_ERR_FILE, MSG_READ);
    }
    set_processed(j, j->total_input);
    if (!notify(j, LOLY_STAGE_DONE)) {
        return report(error, LOLY_ERR_CANCELLED, MSG_CANCELLED);
    }
    return report(error, LOLY_OK, "");
}

/* Arguments are checked and `src' is open.  `total' is the size of the input
   if known (it goes into the statistics), `expected' what progress reports.
   With `drain' the input is read to its end after the last record. */
static loly_status_t decode(source *src, uint64_t total, uint64_t expected,
                            int drain, const loly_sink_t *sink,
                            const loly_dec_options_t *options,
                            loly_codec_stats_t *stats, loly_error_t *error)
{
    job j;
    loly_status_t st;
    uint64_t start = now_us();

    memset(&j, 0, sizeof(j));
    j.src = src;
    j.sink = sink;
    j.test_only = (options->flags & (loly_u32)LOLY_DEC_F_TEST_ONLY) != 0u;
    j.sink_status = LOLY_OK;
    j.progress = options->progress;
    j.progress_user = options->progress_user;
    if (!src->is_mem) {
        j.input_bytes = expected;
        j.total_input = expected;
    }
    st = run(&j, options, drain, error);
    fill_stats(stats, total != 0u ? total : src->consumed, j.out_bytes,
               now_us() - start);
    return st;
}

loly_status_t loly_decode_stream(loly_stream_read_fn read_fn, void *user_data,
                                 loly_u64 total_size, const loly_sink_t *sink,
                                 const loly_dec_options_t *options,
                                 loly_codec_stats_t *stats,
                                 loly_error_t *error)
{
    source src;
    const char *bad;

    (void)report(error, LOLY_OK, "");
    if (read_fn == NULL) {
        return report(error, LOLY_ERR_USAGE, "input reader is NULL");
    }
    bad = check_options(sink, options, stats);
    if (bad != NULL) {
        return report(error, LOLY_ERR_USAGE, bad);
    }
    memset(&src, 0, sizeof(src));
    src.fn = read_fn;
    src.user = user_data;
    return decode(&src, total_size, total_size, 0, sink, options, stats,
                  error);
}

loly_status_t loly_decode(const loly_input_t *input,
                          const loly_sink_t *sink,
                          const loly_dec_options_t *options,
                          loly_codec_stats_t *stats,
                          loly_error_t *error)
{
    source src;
    uint64_t left, total, expected;
    const char *bad;
    loly_status_t st;

    (void)report(error, LOLY_OK, "");
    bad = check_input(input);
    if (bad == NULL) {
        bad = check_options(sink, options, stats);
    }
    if (bad != NULL) {
        return report(error, LOLY_ERR_USAGE, bad);
    }
    if (!source_open(&src, input, &left)) {
        fill_stats(stats, 0u, 0u, 0u);
        return report(error, LOLY_ERR_FILE, "cannot open input file");
    }
    if (src.is_mem) {
        total = expected = (uint64_t)src.mem_len;
    } else {
        total = left;
        /* `size' is a hint when the file cannot tell */
        expected = left != 0u ? left : (uint64_t)input->size;
    }
    st = decode(&src, total, expected, !src.is_mem && total == 0u, sink,
                options, stats, error);
    source_close(&src);
    return st;
}

/* ------------------------------------------------------------------------- */
/* Stream inspection                                                         */
/* ------------------------------------------------------------------------- */

static const char *check_info(const loly_stream_info_t *info)
{
    if (info == NULL) {
        return "stream info is NULL";
    }
    if (info->struct_size != (loly_u32)sizeof(loly_stream_info_t)) {
        return "stream info struct_size mismatch";
    }
    return NULL;
}

/* total = 0: count the input by reading it to its end. */
static loly_status_t inspect(source *s, uint64_t total,
                             loly_stream_info_t *info, loly_error_t *error)
{
    uint8_t head[LZDEC_HEADER_SIZE];
    lzdec_info hd;
    lzdec_status rc;
    char msg[256];
    uint64_t dict;
    unsigned ldmf, streams;
    size_t got = source_fill(s, head, sizeof(head));

    if (s->failed) {
        return report(error, LOLY_ERR_FILE, MSG_READ);
    }
    if (got < sizeof(head)) {
        return report(error, LOLY_ERR_FILE, MSG_SHORT);
    }
    msg[0] = '\0';
    rc = lzdec_inspect(head, got, &hd, msg, sizeof(msg));
    if (rc != LZDEC_OK) {
        return report(error, LOLY_ERR_FILE, msg);
    }
    if (total == 0u) {
        if (!source_drain(s)) {
            return report(error, LOLY_ERR_FILE, MSG_READ);
        }
        total = s->consumed;
    }
    /* The fields `info' shows are those stored in the header, also the ones
       the independent-block layout ignores (FORMAT, stream header: SC is the
       high half of byte 6, FAR bit 0 of byte 8). */
    streams = (unsigned)(head[6] >> 4) + 1u;
    ldmf = head[8] & 1u;
    dict = (uint64_t)hd.du << 24;
    info->format_version = 22u;
    info->original_size = 0u;
    info->stored_bytes = (loly_u64)total;
    info->block_size = (loly_u64)hd.block_size;
    info->dict_size = (loly_u64)dict;
    info->flags = 0u;
    info->ldmf = (loly_u32)ldmf;
    info->lmode = (loly_u32)hd.lay;
    info->threads = (loly_u32)streams;
    snprintf(info->preview, sizeof(info->preview),
             "lolz v22c4b: dict=%uM block=%uM ldmf=%s mode=%u threads=%u "
             "cm=%u gm=%u",
             (unsigned)(dict >> 20),          /* MiB: fits 32 bits; %ll */
             (unsigned)(hd.block_size >> 20), /* crashes XP's msvcrt   */
             ldmf ? "on" : "off", hd.lay, streams, hd.mix, hd.raw);
    info->preview[sizeof(info->preview) - 1u] = '\0';
    return report(error, LOLY_OK, "");
}

loly_status_t loly_inspect(const loly_input_t *input,
                           loly_stream_info_t *info,
                           loly_error_t *error)
{
    source src;
    uint64_t left;
    const char *bad;
    loly_status_t st;

    (void)report(error, LOLY_OK, "");
    bad = check_info(info);
    if (bad == NULL) {
        bad = check_input(input);
    }
    if (bad != NULL) {
        return report(error, LOLY_ERR_USAGE, bad);
    }
    if (!source_open(&src, input, &left)) {
        return report(error, LOLY_ERR_FILE, "cannot open input file");
    }
    if (src.is_mem) {
        left = (uint64_t)src.mem_len;
    }
    st = inspect(&src, left, info, error);
    source_close(&src);
    return st;
}

loly_status_t loly_inspect_stream(loly_stream_read_fn read_fn,
                                  void *user_data, loly_u64 total_size,
                                  loly_stream_info_t *info,
                                  loly_error_t *error)
{
    source src;
    const char *bad;

    (void)report(error, LOLY_OK, "");
    bad = check_info(info);
    if (bad == NULL && read_fn == NULL) {
        bad = "input reader is NULL";
    }
    if (bad != NULL) {
        return report(error, LOLY_ERR_USAGE, bad);
    }
    memset(&src, 0, sizeof(src));
    src.fn = read_fn;
    src.user = user_data;
    return inspect(&src, total_size, info, error);
}

/* ------------------------------------------------------------------------- */
/* Identity                                                                  */
/* ------------------------------------------------------------------------- */

const char *loly_codec_version(void)
{
    return "0.10.2";
}

loly_u32 loly_codec_capabilities(void)
{
#ifdef LOLY_DECODER_ONLY
    /* The encoder is not linked: loly_dec_only.c has the loly_encode stub. */
    return (loly_u32)(LOLY_CAP_DECODE | LOLY_CAP_INSPECT);
#else
    return (loly_u32)(LOLY_CAP_DECODE | LOLY_CAP_ENCODE | LOLY_CAP_INSPECT);
#endif
}
