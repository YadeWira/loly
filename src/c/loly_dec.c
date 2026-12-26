#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif
/* loly_dec.c -- C ABI entry points: loly_decode, loly_inspect and identity. */
#include "loly_dec.h"
#include "lolz_common.h"
#include "lolz_dec_mt.h"
#include "lolz_framing.h"
#include "lolz_lz.h"
#include "lolz_port.h"
#include "lolz_tables.h"

#include <errno.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#if defined(_WIN32)
#include <io.h>
#else
#include <unistd.h>
#endif

static uint64_t now_us(void)
{
    return lolz_mono_us();
}

static void clear_error(loly_error_t *error)
{
    if (error != NULL) {
        error->status = (loly_u32)LOLY_OK;
        error->code = 0u;
        error->message[0] = '\0';
    }
}

static void set_error(loly_error_t *error, loly_status_t st, const char *msg)
{
    if (error != NULL) {
        error->status = (loly_u32)st;
        error->code = 0u;
        if (msg == NULL) {
            error->message[0] = '\0';
        } else {
            strncpy(error->message, msg, sizeof(error->message) - 1u);
            error->message[sizeof(error->message) - 1u] = '\0';
        }
    }
}

static void fill_stats_base(loly_codec_stats_t *stats, uint64_t in_bytes,
                            uint64_t out_bytes, uint64_t blocks,
                            uint64_t elapsed_us)
{
    if (stats == NULL) {
        return;
    }
    stats->input_bytes = (loly_u64)in_bytes;
    stats->output_bytes = (loly_u64)out_bytes;
    stats->blocks = (loly_u64)blocks;
    stats->elapsed_us = (loly_u64)elapsed_us;
    stats->peak_memory_bytes = 0u;
}

static int validate_decode_opts(const loly_sink_t *sink,
                                const loly_dec_options_t *options,
                                loly_codec_stats_t *stats, char *msg)
{
    if (options == NULL) {
        snprintf(msg, 256, "decoder options are NULL");
        return 0;
    }
    if (options->struct_size != (loly_u32)sizeof(loly_dec_options_t)) {
        snprintf(msg, 256, "decoder options struct_size mismatch");
        return 0;
    }
    if ((options->flags & ~(loly_u32)LOLY_DEC_F_TEST_ONLY) != 0u) {
        snprintf(msg, 256, "unsupported decoder flags");
        return 0;
    }
    if (options->reserved[0] != 0u || options->reserved[1] != 0u ||
        options->reserved[2] != 0u) {
        snprintf(msg, 256, "decoder options reserved fields must be zero");
        return 0;
    }
    if (sink != NULL) {
        if (sink->struct_size != (loly_u32)sizeof(loly_sink_t)) {
            snprintf(msg, 256, "sink struct_size mismatch");
            return 0;
        }
        if (sink->reserved != 0u) {
            snprintf(msg, 256, "sink reserved field must be zero");
            return 0;
        }
    }
    if ((options->flags & (loly_u32)LOLY_DEC_F_TEST_ONLY) == 0u) {
        if (sink == NULL || sink->write == NULL) {
            snprintf(msg, 256, "output sink is required");
            return 0;
        }
    }
    if (stats != NULL) {
        if (stats->struct_size != (loly_u32)sizeof(loly_codec_stats_t)) {
            snprintf(msg, 256, "stats struct_size mismatch");
            return 0;
        }
        if (stats->reserved != 0u) {
            snprintf(msg, 256, "stats reserved field must be zero");
            return 0;
        }
    }
    return 1;
}

static int validate_decode_args(const loly_input_t *input,
                                const loly_sink_t *sink,
                                const loly_dec_options_t *options,
                                loly_codec_stats_t *stats, char *msg)
{
    if (!lolz_input_validate(input, msg)) {
        return 0;
    }
    return validate_decode_opts(sink, options, stats, msg);
}

/* ------------------------------------------------------------------------- */
/* Sequential reader abstraction for decode_mtt0 / decode_mtt1              */
/* ------------------------------------------------------------------------- */

struct decode_reader {
    int is_stream;
    /* memory mode (LOLY_IN_BUFFER / fully loaded fd path) */
    const uint8_t *buf;
    size_t len;
    size_t pos;
    /* streaming mode (loly_decode_stream) */
    loly_stream_read_fn read_fn;
    void *read_user;
    uint64_t total;
    uint64_t spos;
    int io_error;
};

static void dr_init_mem(decode_reader *r, const uint8_t *buf, size_t len)
{
    memset(r, 0, sizeof(*r));
    r->is_stream = 0;
    r->buf = buf;
    r->len = len;
    r->pos = 0u;
}

static void dr_init_stream(decode_reader *r, loly_stream_read_fn read_fn,
                           void *user, uint64_t total)
{
    memset(r, 0, sizeof(*r));
    r->is_stream = 1;
    r->read_fn = read_fn;
    r->read_user = user;
    r->total = total;
    r->spos = 0u;
}

uint64_t lolz_reader_pos(const decode_reader *r)
{
    return r->is_stream ? r->spos : (uint64_t)r->pos;
}

static size_t dr_read_fixed(decode_reader *r, uint8_t *dst, size_t want)
{
    if (!r->is_stream) {
        size_t avail = r->len - r->pos;
        size_t take = (want < avail) ? want : avail;
        if (take != 0u) {
            memcpy(dst, r->buf + r->pos, take);
        }
        r->pos += take;
        return take;
    }
    {
        size_t got = 0u;
        while (got < want) {
            long long n = r->read_fn(r->read_user, dst + got, want - got);
            if (n < 0) {
                r->io_error = 1;
                break;
            }
            if (n == 0) {
                break;
            }
            if ((uint64_t)n > (uint64_t)(want - got)) {
                r->io_error = 1;
                break;
            }
            got += (size_t)n;
            r->spos += (uint64_t)n;
        }
        return got;
    }
}

/* First allocation for a payload whose length claim cannot be checked. */
#define DR_GROW_START ((size_t)1u << 20)

/*
 * Read a payload of `n` bytes into a new buffer of `*got` used bytes.  When
 * the size of the input is unknown the buffer grows as the bytes arrive, so
 * that a damaged length field cannot ask for gigabytes.  NULL: no memory.
 */
static uint8_t *dr_read_alloc(decode_reader *r, size_t n, size_t *got)
{
    size_t cap = (r->total != 0u || n < DR_GROW_START) ? n : DR_GROW_START;
    size_t used = 0u;
    uint8_t *p = (uint8_t *)malloc(cap);
    while (p != NULL) {
        uint8_t *bigger;
        used += dr_read_fixed(r, p + used, cap - used);
        if (r->io_error || used < cap || cap == n) {
            break;
        }
        cap = (cap > n / 2u) ? n : cap * 2u;
        bigger = (uint8_t *)realloc(p, cap);
        if (bigger == NULL) {
            free(p);
        }
        p = bigger;
    }
    *got = used;
    return p;
}

/*
 * Take `n` bytes of payload.  In memory mode returns a pointer into the input
 * buffer.  In streaming mode allocates `n` bytes into `*owned` (caller frees).
 * Returns NULL after calling lolz_fail; `*owned` is always initialised.
 */
static const uint8_t *dr_take(decode_reader *r, size_t n, uint8_t **owned,
                              lolz_ctx *c, const char *trunc_msg)
{
    *owned = NULL;
    if (!r->is_stream) {
        if (n > r->len - r->pos) {
            lolz_fail(c, LOLY_ERR_FILE, "%s", trunc_msg);
            return NULL;
        }
        {
            const uint8_t *p = r->buf + r->pos;
            r->pos += n;
            return p;
        }
    }
    if (r->total != 0u && r->total >= r->spos &&
        (uint64_t)n > r->total - r->spos) {
        lolz_fail(c, LOLY_ERR_FILE, "%s", trunc_msg);
        return NULL;
    }
    if (n == 0u) {
        return (const uint8_t *)"";
    }
    {
        uint8_t *p;
        size_t got = 0u;
        r->io_error = 0;
        p = dr_read_alloc(r, n, &got);
        if (p == NULL) {
            lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
            return NULL;
        }
        if (r->io_error) {
            free(p);
            lolz_fail(c, LOLY_ERR_FILE, "failed to read input");
            return NULL;
        }
        if (got < n) {
            free(p);
            lolz_fail(c, LOLY_ERR_FILE, "%s", trunc_msg);
            return NULL;
        }
        *owned = p;
        return p;
    }
}

int lolz_mt0_record(decode_reader *rd, uint64_t idx, uint32_t a16,
                    const uint8_t **rec, uint8_t **owned, size_t *len,
                    lolz_ctx *c)
{
    uint32_t L;
    uint8_t tmp[4];
    size_t got;
    *owned = NULL;
    rd->io_error = 0;
    got = dr_read_fixed(rd, tmp, 4u);
    if (rd->io_error) {
        lolz_fail(c, LOLY_ERR_FILE, "failed to read input");
        return -1;
    }
    if (got < 4u) {
        size_t rem = got;
        size_t k;
        int ok = (idx > 0u && rem >= 1u && rem <= 3u);
        if (ok) {
            for (k = 0; k < rem; k++) {
                if (tmp[k] != 0u) {
                    ok = 0;
                    break;
                }
            }
        }
        if (ok) {
            return 0;
        }
        lolz_fail(c, LOLY_ERR_FILE, "truncated stream terminator");
        return -1;
    }
    L = lolz_le32(tmp);
    if (L == 0u) {
        return 0;
    }
    /* A record that is present but too long: do not read it in first. */
    if (rd->is_stream && (uint64_t)L > ((uint64_t)a16 << 16) &&
        rd->total >= rd->spos && (uint64_t)L <= rd->total - rd->spos) {
        lolz_fail(c, LOLY_ERR_FILE, "data record exceeds thread buffer");
        return -1;
    }
    *rec = dr_take(rd, (size_t)L, owned, c, "truncated data record");
    if (*rec == NULL) {
        return -1;
    }
    if ((uint64_t)L > ((uint64_t)a16 << 16)) {
        free(*owned);
        *owned = NULL;
        lolz_fail(c, LOLY_ERR_FILE, "data record exceeds thread buffer");
        return -1;
    }
    *len = (size_t)L;
    return 1;
}

/* ------------------------------------------------------------------------- */
/* fd / FILE / path inputs: read in order, never loaded whole                */
/* ------------------------------------------------------------------------- */

typedef struct file_source {
    FILE *fp;       /* LOLY_IN_FILE, else NULL and `fd` is used */
    FILE *own;      /* LOLY_IN_PATH: opened here */
    int fd;
    int eof;
    uint64_t size;  /* bytes left in a regular file; 0 = unknown */
} file_source;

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

static int file_source_open(file_source *s, const loly_input_t *in)
{
    memset(s, 0, sizeof(*s));
    s->fd = in->fd;
    if (in->kind == LOLY_IN_PATH) {
        s->own = fopen(in->path, "rb");
        if (s->own == NULL) {
            return 0;
        }
#if defined(_WIN32)
        s->fd = _fileno(s->own);
#else
        s->fd = fileno(s->own);
#endif
    } else if (in->kind == LOLY_IN_FILE) {
        /* its buffer makes the position of the fd meaningless: size unknown */
        s->fp = in->fp;
        return 1;
    }
    s->size = fd_size_left(s->fd);
    return 1;
}

static void file_source_close(file_source *s)
{
    if (s->own != NULL) {
        fclose(s->own);
    }
}

static long long file_source_read(void *user, loly_u8 *data, size_t len)
{
    file_source *s = (file_source *)user;
    if (s->eof || len == 0u) {
        return 0;
    }
    if (len > (size_t)0x40000000u) {
        len = (size_t)0x40000000u;
    }
    if (s->fp != NULL) {
        size_t n = fread(data, 1u, len, s->fp);
        if (n < len) {
            if (ferror(s->fp)) {
                return -1;
            }
            s->eof = 1;
        }
        return (long long)n;
    }
    for (;;) {
#if defined(_WIN32)
        int n = _read(s->fd, data, (unsigned int)len);
#else
        ssize_t n = read(s->fd, data, len);
#endif
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (n == 0) {
            s->eof = 1;
        }
        return (long long)n;
    }
}

static int decode_mtt0(lolz_ctx *c, const lolz_params *p,
                       const lolz_templates *tpl, uint64_t block_size,
                       uint32_t threads, decode_reader *rd)
{
    int S = p->mt;
    int t;
    lolz_dec_state *states;
    uint32_t *A16;
    uint8_t **h_bufs;
    uint8_t **blob_bufs;
    int inited = 0;
    int ret = 0;
    uint64_t idx;

    states = (lolz_dec_state *)calloc((size_t)S, sizeof(lolz_dec_state));
    A16 = (uint32_t *)calloc((size_t)S, sizeof(uint32_t));
    h_bufs = (uint8_t **)calloc((size_t)S, sizeof(uint8_t *));
    blob_bufs = (uint8_t **)calloc((size_t)S, sizeof(uint8_t *));
    if (states == NULL || A16 == NULL || h_bufs == NULL || blob_bufs == NULL) {
        free(states);
        free(A16);
        free(h_bufs);
        free(blob_bufs);
        lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        return 0;
    }
    for (t = 0; t < S; t++) {
        const uint8_t *blob = NULL;
        size_t blob_len = 0u;
        uint32_t V;
        const uint8_t *H;
        uint32_t a16;
        uint8_t tmp[6];
        size_t got;
        if (p->ldmf) {
            uint32_t N;
            uint8_t *blob_owned = NULL;
            rd->io_error = 0;
            got = dr_read_fixed(rd, tmp, 4u);
            if (rd->io_error) {
                lolz_fail(c, LOLY_ERR_FILE, "failed to read input");
                goto done;
            }
            if (got < 4u) {
                lolz_fail(c, LOLY_ERR_FILE, "truncated blob length");
                goto done;
            }
            N = lolz_le32(tmp);
            blob = dr_take(rd, (size_t)N, &blob_owned, c, "truncated blob");
            if (blob == NULL) {
                goto done;
            }
            blob_bufs[t] = blob_owned;
            blob_len = (size_t)N;
        }
        rd->io_error = 0;
        got = dr_read_fixed(rd, tmp, 6u);
        if (rd->io_error) {
            lolz_fail(c, LOLY_ERR_FILE, "failed to read input");
            goto done;
        }
        if (got < 6u) {
            lolz_fail(c, LOLY_ERR_FILE, "truncated stream header");
            goto done;
        }
        a16 = lolz_le16(tmp);
        V = lolz_le32(tmp + 2u);
        {
            uint8_t *h_owned = NULL;
            H = dr_take(rd, (size_t)V, &h_owned, c, "truncated H stream");
            if (H == NULL) {
                goto done;
            }
            h_bufs[t] = h_owned;
        }
        A16[t] = a16;
        if (!lolz_state_init(&states[t], p, tpl, c)) {
            goto done;
        }
        inited++;
        if (!lolz_state_start_hdr(&states[t], H, (size_t)V, c)) {
            goto done;
        }
        if (p->ldmf) {
            if (!lolz_state_init_ldmf(&states[t], blob, blob_len, c)) {
                goto done;
            }
        }
    }
    {
        int mt = lolz_mt0_decode(c, states, A16, S, block_size, rd, threads);
        if (mt == 0) {
            goto done;
        }
        if (mt > 0) {
            goto check_end;
        }
    }
    for (idx = 0u;; idx++) {
        const uint8_t *rec = NULL;
        uint8_t *rec_owned = NULL;
        size_t L = 0u;
        uint32_t th = (uint32_t)(idx % (uint64_t)S);
        int r = lolz_mt0_record(rd, idx, A16[th], &rec, &rec_owned, &L, c);
        if (r < 0) {
            goto done;
        }
        if (r == 0) {
            break;
        }
        if (!lolz_decode_block(&states[th], rec, L, block_size, c)) {
            free(rec_owned);
            goto done;
        }
        free(rec_owned);
        lolz_progress_set_processed(c, lolz_reader_pos(rd));
        if (!lolz_progress(c, LOLY_STAGE_DECODE)) {
            goto done;
        }
    }
check_end:
    for (t = 0; t < S; t++) {
        if (!lolz_state_check_end(&states[t], c)) {
            goto done;
        }
    }
    ret = 1;
done:
    for (t = 0; t < inited; t++) {
        lolz_state_free(&states[t]);
    }
    for (t = 0; t < S; t++) {
        free(h_bufs[t]);
        free(blob_bufs[t]);
    }
    free(states);
    free(A16);
    free(h_bufs);
    free(blob_bufs);
    return ret;
}

static int decode_mtt1(lolz_ctx *c, const lolz_params *p,
                       const lolz_templates *tpl, uint64_t block_size,
                       decode_reader *rd)
{
    uint8_t tmp[4];
    size_t got;
    uint64_t blocks;
    uint32_t a16;
    rd->io_error = 0;
    got = dr_read_fixed(rd, tmp, 2u);
    if (rd->io_error) {
        lolz_fail(c, LOLY_ERR_FILE, "failed to read input");
        return 0;
    }
    if (got < 2u) {
        return lolz_fail(c, LOLY_ERR_FILE, "truncated mtt1 global A");
    }
    a16 = lolz_le16(tmp);
    blocks = 0u;
    while (1) {
        uint32_t V;
        const uint8_t *H;
        uint8_t *h_owned = NULL;
        uint32_t L;
        const uint8_t *rec;
        uint8_t *rec_owned = NULL;
        lolz_dec_state st;
        rd->io_error = 0;
        got = dr_read_fixed(rd, tmp, 4u);
        if (rd->io_error) {
            lolz_fail(c, LOLY_ERR_FILE, "failed to read input");
            return 0;
        }
        if (got < 4u) {
            /* As in mtt0: a partial zero terminator is tolerated after a
               block, a missing one is a cut file. */
            size_t k = 0u;
            while (k < got && tmp[k] == 0u) {
                k++;
            }
            if (blocks > 0u && got > 0u && k == got) {
                break;
            }
            return lolz_fail(c, LOLY_ERR_FILE, "truncated stream terminator");
        }
        V = lolz_le32(tmp);
        if (V == 0u) {
            /* only an empty file, whose header says so, has no block */
            if (blocks == 0u && a16 != 0u) {
                return lolz_fail(c, LOLY_ERR_FILE,
                                 "truncated stream: data blocks are missing");
            }
            break;
        }
        H = dr_take(rd, (size_t)V, &h_owned, c, "truncated mtt1 H");
        if (H == NULL) {
            return 0;
        }
        rd->io_error = 0;
        got = dr_read_fixed(rd, tmp, 4u);
        if (rd->io_error) {
            free(h_owned);
            lolz_fail(c, LOLY_ERR_FILE, "failed to read input");
            return 0;
        }
        if (got < 4u) {
            free(h_owned);
            return lolz_fail(c, LOLY_ERR_FILE, "truncated mtt1 L");
        }
        L = lolz_le32(tmp);
        rec = dr_take(rd, (size_t)L, &rec_owned, c, "truncated mtt1 data");
        if (rec == NULL) {
            free(h_owned);
            return 0;
        }
        if (!lolz_state_init(&st, p, tpl, c)) {
            free(h_owned);
            free(rec_owned);
            return 0;
        }
        if (!lolz_state_start_hdr(&st, H, (size_t)V, c)) {
            lolz_state_free(&st);
            free(h_owned);
            free(rec_owned);
            return 0;
        }
        if (!lolz_decode_block(&st, rec, (size_t)L, block_size, c)) {
            lolz_state_free(&st);
            free(h_owned);
            free(rec_owned);
            return 0;
        }
        lolz_state_free(&st);
        free(h_owned);
        free(rec_owned);
        blocks++;
        lolz_progress_set_processed(c, lolz_reader_pos(rd));
        if (!lolz_progress(c, LOLY_STAGE_DECODE)) {
            return 0;
        }
    }
    return 1;
}

const char *loly_codec_version(void)
{
    return "0.10.0";
}

loly_u32 loly_codec_capabilities(void)
{
#ifdef LOLY_DECODER_ONLY
    /* Decoder-only build: encoder modules are not linked (see
       loly_dec_only.c for the loly_encode stub). */
    return (loly_u32)(LOLY_CAP_DECODE | LOLY_CAP_INSPECT);
#else
    return (loly_u32)(LOLY_CAP_DECODE | LOLY_CAP_ENCODE | LOLY_CAP_INSPECT);
#endif
}

/*
 * Decode from a read callback; arguments are already validated.  `total_size`
 * bounds what can be read (0 = unknown) and `progress_total` is what progress
 * reports.  With `drain` the input is read to its end after the last record.
 */
static loly_status_t decode_from_reader(
    loly_stream_read_fn read_fn, void *user_data, uint64_t total_size,
    uint64_t progress_total, int drain, const loly_sink_t *sink,
    const loly_dec_options_t *options, loly_codec_stats_t *stats,
    loly_error_t *error)
{
    char msg[256];
    lolz_ctx c;
    lolz_params params;
    lolz_templates tpl;
    decode_reader rd;
    uint64_t start_us;
    uint64_t elapsed;
    uint64_t in_bytes;
    uint64_t block_size;
    int test_only;
    int tpl_built = 0;
    loly_status_t st = LOLY_OK;

    start_us = now_us();
    test_only = ((options->flags & (loly_u32)LOLY_DEC_F_TEST_ONLY) != 0u);
    lolz_err_init(&c);
    c.in = NULL;
    c.in_len = (progress_total <= (uint64_t)SIZE_MAX) ? (size_t)progress_total
                                                      : (size_t)SIZE_MAX;
    lolz_out_init(&c, sink != NULL ? sink->write : NULL,
                  sink != NULL ? sink->user_data : NULL, test_only,
                  (uint64_t)options->max_output, options->progress,
                  options->progress_user);
    lolz_progress_set_total(&c, progress_total);
    if (!lolz_progress(&c, LOLY_STAGE_INPUT)) {
        set_error(error, c.status, c.err);
        fill_stats_base(stats, 0u, 0u, 0u, now_us() - start_us);
        return c.status;
    }
    dr_init_stream(&rd, read_fn, user_data, total_size);
    {
        uint8_t hdr9[9];
        size_t got = dr_read_fixed(&rd, hdr9, 9u);
        if (rd.io_error) {
            lolz_fail(&c, LOLY_ERR_FILE, "failed to read input");
            goto fail;
        }
        if (got < 9u) {
            lolz_fail(&c, LOLY_ERR_FILE, "stream too short");
            goto fail;
        }
        lolz_parse_settings(hdr9, &params);
    }
    if (!lolz_settings_validate(&params, msg)) {
        lolz_fail(&c, LOLY_ERR_FILE, "%s", msg);
        goto fail;
    }
    lolz_progress_set_total(&c, progress_total);
    if (!lolz_progress(&c, LOLY_STAGE_INPUT)) {
        goto fail;
    }
    lolz_progress_set_processed(&c, 9u);
    if (!lolz_progress(&c, LOLY_STAGE_HEADER)) {
        goto fail;
    }
    if (!lolz_templates_build(&tpl, &c)) {
        goto fail;
    }
    tpl_built = 1;
    block_size = lolz_block_size(&params);
    if (!lolz_progress(&c, LOLY_STAGE_DECODE)) {
        goto fail;
    }
    if (params.mtt == 0) {
        if (!decode_mtt0(&c, &params, &tpl, block_size,
                             options->threads, &rd)) {
            goto fail;
        }
    } else {
        if (!decode_mtt1(&c, &params, &tpl, block_size, &rd)) {
            goto fail;
        }
    }
    lolz_templates_free(&tpl);
    tpl_built = 0;
    if (drain && total_size == 0u) {
        uint8_t tmp[4096];
        rd.io_error = 0;
        while (dr_read_fixed(&rd, tmp, sizeof(tmp)) == sizeof(tmp)) {
        }
        if (rd.io_error) {
            lolz_fail(&c, LOLY_ERR_FILE, "failed to read input");
            goto fail;
        }
    }
    if (!lolz_out_flush(&c)) {
        goto fail;
    }
    lolz_progress_complete(&c);
    if (!lolz_progress(&c, LOLY_STAGE_DONE)) {
        goto fail;
    }
    elapsed = now_us() - start_us;
    in_bytes = (total_size != 0u) ? total_size : lolz_reader_pos(&rd);
    if (stats != NULL) {
        c.in_len = (in_bytes <= (uint64_t)SIZE_MAX) ? (size_t)in_bytes
                                                     : (size_t)SIZE_MAX;
    }
    fill_stats_base(stats, in_bytes, c.out_total, c.blocks, elapsed);
    clear_error(error);
    return LOLY_OK;

fail:
    elapsed = now_us() - start_us;
    in_bytes = (total_size != 0u) ? total_size : lolz_reader_pos(&rd);
    fill_stats_base(stats, in_bytes, c.out_total, c.blocks, elapsed);
    if (tpl_built) {
        lolz_templates_free(&tpl);
    }
    if (c.failed) {
        set_error(error, c.status, c.err);
        st = c.status;
    } else {
        set_error(error, LOLY_ERR_INTERNAL, "decode failed");
        st = LOLY_ERR_INTERNAL;
    }
    return st;
}

loly_status_t loly_decode_stream(loly_stream_read_fn read_fn, void *user_data,
                                 loly_u64 total_size, const loly_sink_t *sink,
                                 const loly_dec_options_t *options,
                                 loly_codec_stats_t *stats,
                                 loly_error_t *error)
{
    char msg[256];

    clear_error(error);
    if (read_fn == NULL) {
        set_error(error, LOLY_ERR_USAGE, "input reader is NULL");
        return LOLY_ERR_USAGE;
    }
    if (!validate_decode_opts(sink, options, stats, msg)) {
        set_error(error, LOLY_ERR_USAGE, msg);
        return LOLY_ERR_USAGE;
    }
    return decode_from_reader(read_fn, user_data, total_size, total_size, 0,
                              sink, options, stats, error);
}

loly_status_t loly_decode(const loly_input_t *input,
                          const loly_sink_t *sink,
                          const loly_dec_options_t *options,
                          loly_codec_stats_t *stats,
                          loly_error_t *error)
{
    char msg[256];
    const uint8_t *buf;
    size_t len;
    loly_status_t st = LOLY_OK;
    lolz_ctx c;
    uint64_t start_us;
    uint64_t elapsed;
    lolz_params params;
    lolz_templates tpl;
    uint64_t block_size;
    int test_only;

    clear_error(error);
    if (!validate_decode_args(input, sink, options, stats, msg)) {
        set_error(error, LOLY_ERR_USAGE, msg);
        return LOLY_ERR_USAGE;
    }
    if (input->kind != LOLY_IN_BUFFER) {
        file_source src;
        if (!file_source_open(&src, input)) {
            set_error(error, LOLY_ERR_FILE, "cannot open input file");
            fill_stats_base(stats, 0u, 0u, 0u, 0u);
            return LOLY_ERR_FILE;
        }
        st = decode_from_reader(file_source_read, &src, src.size,
                                src.size != 0u ? src.size
                                               : lolz_input_size_hint(input),
                                1, sink, options, stats, error);
        file_source_close(&src);
        return st;
    }
    start_us = now_us();
    test_only = ((options->flags & (loly_u32)LOLY_DEC_F_TEST_ONLY) != 0u);
    lolz_err_init(&c);
    c.in = NULL;
    c.in_len = 0u;
    lolz_out_init(&c, sink != NULL ? sink->write : NULL,
                  sink != NULL ? sink->user_data : NULL, test_only,
                  (uint64_t)options->max_output, options->progress,
                  options->progress_user);
    lolz_progress_set_total(&c, lolz_input_size_hint(input));
    if (!lolz_progress(&c, LOLY_STAGE_INPUT)) {
        set_error(error, c.status, c.err);
        fill_stats_base(stats, 0u, 0u, 0u, now_us() - start_us);
        return c.status;
    }
    buf = (input->data != NULL) ? input->data + input->offset : NULL;
    len = input->size - input->offset;
    c.in = buf;
    c.in_len = len;
    lolz_progress_set_total(&c, (uint64_t)len);
    if (!lolz_progress(&c, LOLY_STAGE_INPUT)) {
        goto fail;
    }
    if (len < 9u) {
        lolz_fail(&c, LOLY_ERR_FILE, "stream too short");
        goto fail;
    }
    lolz_parse_settings(buf, &params);
    if (!lolz_settings_validate(&params, msg)) {
        lolz_fail(&c, LOLY_ERR_FILE, "%s", msg);
        goto fail;
    }
    lolz_progress_set_processed(&c, 9u);
    if (!lolz_progress(&c, LOLY_STAGE_HEADER)) {
        goto fail;
    }
    if (!lolz_templates_build(&tpl, &c)) {
        goto fail;
    }
    block_size = lolz_block_size(&params);
    if (!lolz_progress(&c, LOLY_STAGE_DECODE)) {
        lolz_templates_free(&tpl);
        goto fail;
    }
    {
        decode_reader rd;
        dr_init_mem(&rd, buf, len);
        rd.pos = 9u;
        if (params.mtt == 0) {
            if (!decode_mtt0(&c, &params, &tpl, block_size,
                             options->threads, &rd)) {
                lolz_templates_free(&tpl);
                goto fail;
            }
        } else {
            if (!decode_mtt1(&c, &params, &tpl, block_size, &rd)) {
                lolz_templates_free(&tpl);
                goto fail;
            }
        }
    }
    lolz_templates_free(&tpl);
    if (!lolz_out_flush(&c)) {
        goto fail;
    }
    lolz_progress_complete(&c);
    if (!lolz_progress(&c, LOLY_STAGE_DONE)) {
        goto fail;
    }
    elapsed = now_us() - start_us;
    fill_stats_base(stats, len, c.out_total, c.blocks, elapsed);
    clear_error(error);
    return LOLY_OK;

fail:
    elapsed = now_us() - start_us;
    fill_stats_base(stats, len, c.out_total, c.blocks, elapsed);
    if (c.failed) {
        set_error(error, c.status, c.err);
        st = c.status;
    } else {
        set_error(error, LOLY_ERR_INTERNAL, "decode failed");
        st = LOLY_ERR_INTERNAL;
    }
    return st;
}

loly_status_t loly_inspect(const loly_input_t *input,
                           loly_stream_info_t *info,
                           loly_error_t *error)
{
    char msg[256];
    const uint8_t *buf;
    size_t len;
    lolz_params p;
    uint64_t dict_size;
    uint64_t block_size;

    clear_error(error);
    if (info == NULL) {
        set_error(error, LOLY_ERR_USAGE, "stream info is NULL");
        return LOLY_ERR_USAGE;
    }
    if (info->struct_size != (loly_u32)sizeof(loly_stream_info_t)) {
        set_error(error, LOLY_ERR_USAGE, "stream info struct_size mismatch");
        return LOLY_ERR_USAGE;
    }
    if (!lolz_input_validate(input, msg)) {
        set_error(error, LOLY_ERR_USAGE, msg);
        return LOLY_ERR_USAGE;
    }
    if (input->kind != LOLY_IN_BUFFER) {
        file_source src;
        loly_status_t st;
        if (!file_source_open(&src, input)) {
            set_error(error, LOLY_ERR_FILE, "cannot open input file");
            return LOLY_ERR_FILE;
        }
        st = loly_inspect_stream(file_source_read, &src, src.size, info,
                                 error);
        file_source_close(&src);
        return st;
    }
    buf = (input->data != NULL) ? input->data + input->offset : NULL;
    len = input->size - input->offset;
    if (len < 9u) {
        set_error(error, LOLY_ERR_FILE, "stream too short");
        return LOLY_ERR_FILE;
    }
    lolz_parse_settings(buf, &p);
    if (!lolz_settings_validate(&p, msg)) {
        set_error(error, LOLY_ERR_FILE, msg);
        return LOLY_ERR_FILE;
    }
    dict_size = ((uint64_t)(p.dict & 0x7F)) << 24;
    block_size = lolz_block_size(&p);
    info->format_version = 22u;
    info->original_size = 0u;
    info->stored_bytes = (loly_u64)len;
    info->block_size = (loly_u64)block_size;
    info->dict_size = (loly_u64)dict_size;
    info->flags = 0u;
    info->ldmf = (loly_u32)(p.ldmf ? 1 : 0);
    info->lmode = (loly_u32)(p.mtt ? 1 : 0);
    info->threads = (loly_u32)p.mt;
    snprintf(info->preview, sizeof(info->preview),
             "lolz v22c4b: dict=%uM block=%uM ldmf=%s mode=%d threads=%d "
             "cm=%d gm=%d",
             (unsigned)(dict_size >> 20),     /* MiB: fits 32 bits; %ll */
             (unsigned)(block_size >> 20),    /* crashes XP's msvcrt   */
             p.ldmf ? "on" : "off", p.mtt ? 1 : 0, p.mt, p.cm, p.gm);
    info->preview[sizeof(info->preview) - 1u] = '\0';
    clear_error(error);
    return LOLY_OK;
}

loly_status_t loly_inspect_stream(loly_stream_read_fn read_fn,
                                  void *user_data, loly_u64 total_size,
                                  loly_stream_info_t *info,
                                  loly_error_t *error)
{
    char msg[256];
    decode_reader rd;
    lolz_params p;
    uint64_t dict_size;
    uint64_t block_size;
    uint64_t stored;
    uint8_t hdr9[9];
    size_t got;

    clear_error(error);
    if (info == NULL) {
        set_error(error, LOLY_ERR_USAGE, "stream info is NULL");
        return LOLY_ERR_USAGE;
    }
    if (info->struct_size != (loly_u32)sizeof(loly_stream_info_t)) {
        set_error(error, LOLY_ERR_USAGE, "stream info struct_size mismatch");
        return LOLY_ERR_USAGE;
    }
    if (read_fn == NULL) {
        set_error(error, LOLY_ERR_USAGE, "input reader is NULL");
        return LOLY_ERR_USAGE;
    }
    dr_init_stream(&rd, read_fn, user_data, total_size);
    got = dr_read_fixed(&rd, hdr9, 9u);
    if (rd.io_error) {
        set_error(error, LOLY_ERR_FILE, "failed to read input");
        return LOLY_ERR_FILE;
    }
    if (got < 9u) {
        set_error(error, LOLY_ERR_FILE, "stream too short");
        return LOLY_ERR_FILE;
    }
    lolz_parse_settings(hdr9, &p);
    if (!lolz_settings_validate(&p, msg)) {
        set_error(error, LOLY_ERR_FILE, msg);
        return LOLY_ERR_FILE;
    }
    stored = total_size;
    if (stored == 0u) {
        uint8_t tmp[65536];
        stored = 9u;
        while (1) {
            size_t n;
            rd.io_error = 0;
            n = dr_read_fixed(&rd, tmp, sizeof(tmp));
            if (rd.io_error) {
                set_error(error, LOLY_ERR_FILE, "failed to read input");
                return LOLY_ERR_FILE;
            }
            if (n == 0u) {
                break;
            }
            stored += (uint64_t)n;
            if (n < sizeof(tmp)) {
                break;
            }
        }
    }
    dict_size = ((uint64_t)(p.dict & 0x7F)) << 24;
    block_size = lolz_block_size(&p);
    info->format_version = 22u;
    info->original_size = 0u;
    info->stored_bytes = (loly_u64)stored;
    info->block_size = (loly_u64)block_size;
    info->dict_size = (loly_u64)dict_size;
    info->flags = 0u;
    info->ldmf = (loly_u32)(p.ldmf ? 1 : 0);
    info->lmode = (loly_u32)(p.mtt ? 1 : 0);
    info->threads = (loly_u32)p.mt;
    snprintf(info->preview, sizeof(info->preview),
             "lolz v22c4b: dict=%uM block=%uM ldmf=%s mode=%d threads=%d "
             "cm=%d gm=%d",
             (unsigned)(dict_size >> 20),     /* MiB: fits 32 bits; %ll */
             (unsigned)(block_size >> 20),    /* crashes XP's msvcrt   */
             p.ldmf ? "on" : "off", p.mtt ? 1 : 0, p.mt, p.cm, p.gm);
    info->preview[sizeof(info->preview) - 1u] = '\0';
    clear_error(error);
    return LOLY_OK;
}
