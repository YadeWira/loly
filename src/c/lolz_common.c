#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif
/* lolz_common.c -- shared helpers for the lolz v22c4b decoder core. */
#include "lolz_common.h"

#include <errno.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#if defined(_WIN32)
#include <io.h>
#include <sys/types.h>
#include <sys/stat.h>
#else
#include <sys/types.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

void lolz_err_init(lolz_ctx *c)
{
    c->status = LOLY_OK;
    c->failed = 0;
    c->err[0] = '\0';
    c->degraded = 0;
}

int lolz_fail(lolz_ctx *c, loly_status_t st, const char *fmt, ...)
{
    va_list ap;
    if (c->failed) {
        return 0;
    }
    c->failed = 1;
    c->status = st;
    va_start(ap, fmt);
    vsnprintf(c->err, sizeof(c->err), fmt, ap);
    va_end(ap);
    c->err[sizeof(c->err) - 1u] = '\0';
    return 0;
}

void lolz_err_message(loly_error_t *error, loly_status_t st, const char *msg)
{
    if (error == NULL) {
        return;
    }
    error->status = (loly_u32)st;
    error->code = 0u;
    if (msg == NULL) {
        error->message[0] = '\0';
    } else {
        strncpy(error->message, msg, sizeof(error->message) - 1u);
        error->message[sizeof(error->message) - 1u] = '\0';
    }
}

/* ------------------------------------------------------------------------- */
/* Ring buffer                                                               */
/* ------------------------------------------------------------------------- */

#define RING_PAGE_SHIFT 16u
#define RING_PAGE_SIZE (1u << RING_PAGE_SHIFT)
#define RING_PAGE_MASK (RING_PAGE_SIZE - 1u)

int lolz_ring_init(lolz_ring *r, uint64_t size, lolz_ctx *c)
{
    uint64_t np;
    r->size = size;
    r->pages = NULL;
    r->npages = 0;
    r->oom = 0;
    if (size == 0u || (size & (uint64_t)RING_PAGE_MASK) != 0u) {
        return lolz_fail(c, LOLY_ERR_FILE, "invalid dictionary size");
    }
    np = size >> RING_PAGE_SHIFT;
    if (np > (uint64_t)(SIZE_MAX / sizeof(uint8_t *))) {
        return lolz_fail(c, LOLY_ERR_FILE, "dictionary too large");
    }
    r->pages = (uint8_t **)calloc((size_t)np, sizeof(uint8_t *));
    if (r->pages == NULL) {
        return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
    }
    r->npages = (size_t)np;
    return 1;
}

void lolz_ring_free(lolz_ring *r)
{
    size_t i;
    if (r->pages != NULL) {
        for (i = 0; i < r->npages; i++) {
            free(r->pages[i]);
        }
        free(r->pages);
    }
    r->pages = NULL;
    r->npages = 0;
    r->size = 0;
}

static inline uint64_t ring_idx_mod(const lolz_ring *r, int64_t idx)
{
    int64_t s = (int64_t)r->size;
    int64_t m = idx % s;
    if (m < 0) {
        m += s;
    }
    return (uint64_t)m;
}

static uint8_t *ring_page_get(lolz_ring *r, uint64_t page, int create)
{
    uint8_t *pg;
    if (page >= (uint64_t)r->npages) {
        return NULL;
    }
    pg = r->pages[page];
    if (pg == NULL && create) {
        pg = (uint8_t *)calloc(1u, RING_PAGE_SIZE);
        if (pg == NULL) {
            r->oom = 1;
            return NULL;
        }
        r->pages[page] = pg;
    }
    return pg;
}

uint8_t *lolz_ring_page_ensure(lolz_ring *r, uint64_t page)
{
    uint8_t *pg;
    if (page >= (uint64_t)r->npages) {
        return NULL;
    }
    pg = r->pages[page];
    if (pg == NULL) {
        pg = (uint8_t *)calloc(1u, RING_PAGE_SIZE);
        if (pg == NULL) {
            r->oom = 1;
            return NULL;
        }
        r->pages[page] = pg;
    }
    return pg;
}

uint8_t lolz_ring_read(lolz_ring *r, int64_t idx)
{
    uint64_t m;
    uint8_t *pg;
    if (idx >= 0) {
        m = (uint64_t)idx;
        if (m >= r->size) {
            m %= r->size;
        }
    } else {
        m = ring_idx_mod(r, idx);
    }
    pg = ring_page_get(r, m >> RING_PAGE_SHIFT, 0);
    if (pg == NULL) {
        return 0;
    }
    return pg[m & RING_PAGE_MASK];
}

void lolz_ring_write(lolz_ring *r, int64_t idx, uint8_t v)
{
    uint64_t m;
    uint8_t *pg;
    if (idx >= 0) {
        m = (uint64_t)idx;
        if (m >= r->size) {
            m %= r->size;
        }
    } else {
        m = ring_idx_mod(r, idx);
    }
    pg = ring_page_get(r, m >> RING_PAGE_SHIFT, 1);
    if (pg != NULL) {
        pg[m & RING_PAGE_MASK] = v;
    }
}

uint8_t lolz_ring_read_u(lolz_ring *r, uint64_t idx)
{
    uint64_t m = (idx < r->size) ? idx : (idx % r->size);
    uint8_t *pg = ring_page_get(r, m >> RING_PAGE_SHIFT, 0);
    if (pg == NULL) {
        return 0;
    }
    return pg[m & RING_PAGE_MASK];
}

void lolz_ring_write_u(lolz_ring *r, uint64_t idx, uint8_t v)
{
    uint64_t m = (idx < r->size) ? idx : (idx % r->size);
    uint8_t *pg = ring_page_get(r, m >> RING_PAGE_SHIFT, 1);
    if (pg != NULL) {
        pg[m & RING_PAGE_MASK] = v;
    }
}

void lolz_ring_write_bytes(lolz_ring *r, uint64_t start, const uint8_t *data,
                           uint64_t len)
{
    uint64_t pos = (start < r->size) ? start : (start % r->size);
    uint64_t done = 0u;
    while (done < len) {
        uint64_t page = pos >> RING_PAGE_SHIFT;
        uint64_t poff = pos & RING_PAGE_MASK;
        uint64_t n = (uint64_t)RING_PAGE_SIZE - poff;
        uint8_t *pg;
        if (n > len - done) {
            n = len - done;
        }
        pg = ring_page_get(r, page, 1);
        if (pg != NULL) {
            memcpy(pg + poff, data + done, (size_t)n);
        }
        done += n;
        pos += n;
        if (pos == r->size) {
            pos = 0u;
        }
    }
}

void lolz_ring_read_range(lolz_ring *r, uint64_t start, uint64_t len,
                          uint8_t *out)
{
    uint64_t pos = start % r->size;
    uint64_t off = 0;
    while (off < len) {
        uint64_t page_idx = pos >> RING_PAGE_SHIFT;
        uint64_t page_off = pos & RING_PAGE_MASK;
        uint64_t avail = (uint64_t)RING_PAGE_SIZE - page_off;
        uint64_t take = len - off;
        uint8_t *pg;
        if (take > avail) {
            take = avail;
        }
        pg = ring_page_get(r, page_idx, 0);
        if (pg != NULL) {
            memcpy(out + off, pg + page_off, (size_t)take);
        } else {
            memset(out + off, 0, (size_t)take);
        }
        off += take;
        pos = (pos + take) % r->size;
    }
}

void lolz_ring_fill(lolz_ring *r, int64_t start, uint64_t len, uint8_t v)
{
    uint64_t pos;
    if (len == 0u) {
        return;
    }
    if (len > r->size) {
        len = r->size;
    }
    pos = ring_idx_mod(r, start);
    while (len > 0u) {
        uint64_t take = len;
        if (take > r->size - pos) {
            take = r->size - pos;
        }
        while (take > 0u) {
            uint64_t page_idx = pos >> RING_PAGE_SHIFT;
            uint64_t page_off = pos & RING_PAGE_MASK;
            uint64_t n = RING_PAGE_SIZE - page_off;
            uint8_t *pg;
            if (n > take) {
                n = take;
            }
            pg = ring_page_get(r, page_idx, 1);
            if (pg == NULL) {
                return;
            }
            memset(pg + page_off, v, (size_t)n);
            pos += n;
            take -= n;
            len -= n;
            if (pos == r->size) {
                pos = 0u;
            }
        }
    }
}

uint64_t lolz_ring_mod_sub(uint64_t size, uint64_t a, uint64_t b)
{
    uint64_t bb = b % size;
    if (a >= bb) {
        return a - bb;
    }
    return a + size - bb;
}

/* ------------------------------------------------------------------------- */
/* Input loading                                                             */
/* ------------------------------------------------------------------------- */

int lolz_input_validate(const loly_input_t *in, char *msg)
{
    if (in == NULL) {
        snprintf(msg, 256, "input is NULL");
        return 0;
    }
    if (in->struct_size != (loly_u32)sizeof(loly_input_t)) {
        snprintf(msg, 256, "input struct_size mismatch");
        return 0;
    }
    switch (in->kind) {
    case LOLY_IN_BUFFER:
        if (in->size < in->offset) {
            snprintf(msg, 256, "input buffer offset exceeds size");
            return 0;
        }
        if (in->size > in->offset && in->data == NULL) {
            snprintf(msg, 256, "input buffer data is NULL");
            return 0;
        }
        return 1;
    case LOLY_IN_FD:
        if (in->fd < 0) {
            snprintf(msg, 256, "input fd is invalid");
            return 0;
        }
        return 1;
    case LOLY_IN_FILE:
        if (in->fp == NULL) {
            snprintf(msg, 256, "input FILE* is NULL");
            return 0;
        }
        return 1;
    case LOLY_IN_PATH:
        if (in->path == NULL) {
            snprintf(msg, 256, "input path is NULL");
            return 0;
        }
        return 1;
    default:
        snprintf(msg, 256, "unknown input kind");
        return 0;
    }
}

static int input_grow(uint8_t **buf, size_t *cap, size_t need)
{
    size_t ncap;
    uint8_t *nb;
    if (need <= *cap) {
        return 1;
    }
    ncap = (*cap == 0u) ? 65536u : *cap;
    while (ncap < need) {
        if (ncap > (SIZE_MAX / 2u)) {
            return 0;
        }
        ncap *= 2u;
    }
    nb = (uint8_t *)realloc(*buf, ncap);
    if (nb == NULL) {
        return 0;
    }
    *buf = nb;
    *cap = ncap;
    return 1;
}

/* Current position and bytes left of a regular file; 0 when unknown. */
static int fd_remaining(int fd, int64_t *pos, size_t *left)
{
#if defined(_WIN32)
    struct _stat64 sb;
    int64_t at;
    if (_fstat64(fd, &sb) != 0 || (sb.st_mode & _S_IFMT) != _S_IFREG) {
        return 0;
    }
    at = (int64_t)_lseeki64(fd, 0, SEEK_CUR);
#else
    struct stat sb;
    int64_t at;
    if (fstat(fd, &sb) != 0 || !S_ISREG(sb.st_mode)) {
        return 0;
    }
    at = (int64_t)lseek(fd, 0, SEEK_CUR);
#endif
    if (at < 0 || (int64_t)sb.st_size <= at ||
        (uint64_t)((int64_t)sb.st_size - at) >= (uint64_t)(SIZE_MAX / 2u)) {
        return 0;
    }
    *pos = at;
    *left = (size_t)((int64_t)sb.st_size - at);
    return 1;
}

/* One read(); -1 on error, 0 at the end. */
static int64_t fd_read(int fd, uint8_t *dst, size_t len)
{
#if defined(_WIN32)
    return _read(fd, dst,
                 (len > 0x7FFFFFFFu) ? 0x7FFFFFFFu : (unsigned int)len);
#else
    ssize_t n;
    do {
        n = read(fd, dst, len);
    } while (n < 0 && errno == EINTR);
    return n;
#endif
}

int lolz_input_file_open(const loly_input_t *in, lolz_input_file *f)
{
    memset(f, 0, sizeof(*f));
    if (in->kind == LOLY_IN_PATH) {
        f->fp = fopen(in->path, "rb");
        if (f->fp == NULL) {
            return 0;
        }
#if defined(_WIN32)
        f->fd = _fileno(f->fp);
#else
        f->fd = fileno(f->fp);
#endif
    } else if (in->kind == LOLY_IN_FD) {
        f->fd = in->fd;
    } else {
        return 0;
    }
    if (!fd_remaining(f->fd, &f->start, &f->len)) {
        (void)lolz_input_file_close(f, 0);
        return 0;
    }
    return 1;
}

int lolz_input_file_read(lolz_input_file *f, uint8_t *dst, size_t len)
{
    while (len > 0u) {
        int64_t n = fd_read(f->fd, dst, len);
        if (n <= 0) {
            return 0;
        }
        dst += n;
        len -= (size_t)n;
    }
    return 1;
}

int lolz_input_file_at_end(lolz_input_file *f)
{
    uint8_t b;
    return fd_read(f->fd, &b, 1u) == 0;
}

int lolz_input_file_close(lolz_input_file *f, int rewind)
{
    if (f->fp != NULL) {
        fclose(f->fp);
        f->fp = NULL;
        return 1;
    }
    if (!rewind) {
        return 1;
    }
#if defined(_WIN32)
    return _lseeki64(f->fd, f->start, SEEK_SET) == f->start;
#else
    return lseek(f->fd, (off_t)f->start, SEEK_SET) == (off_t)f->start;
#endif
}

int lolz_input_load(const loly_input_t *in, uint8_t **buf, size_t *len,
                    int *allocated, loly_status_t *st, char *msg)
{
    *buf = NULL;
    *len = 0;
    *allocated = 0;
    *st = LOLY_OK;
    msg[0] = '\0';
    if (!lolz_input_validate(in, msg)) {
        *st = LOLY_ERR_USAGE;
        return 0;
    }
    if (in->kind == LOLY_IN_BUFFER) {
        size_t n = in->size - in->offset;
        *buf = (uint8_t *)(in->data != NULL ? (in->data + in->offset) : NULL);
        *len = n;
        return 1;
    }
    {
        uint8_t *acc = NULL;
        size_t cap = 0;
        size_t used = 0;
        FILE *fp = NULL;
        int close_fp = 0;
        int fd = -1;
        int is_fd = 0;
        int ok = 1;

        if (in->kind == LOLY_IN_PATH) {
            fp = fopen(in->path, "rb");
            if (fp == NULL) {
                snprintf(msg, 256, "cannot open input file");
                *st = LOLY_ERR_FILE;
                return 0;
            }
            close_fp = 1;
        } else if (in->kind == LOLY_IN_FILE) {
            fp = in->fp;
        } else {
            fd = in->fd;
            is_fd = 1;
        }

        /* A known size is reserved at once: doubling up to it would ask for
         * as much as twice the file. */
        if (in->kind != LOLY_IN_FILE) {
            int64_t at;
            size_t left;
#if defined(_WIN32)
            int sfd = is_fd ? fd : _fileno(fp);
#else
            int sfd = is_fd ? fd : fileno(fp);
#endif
            if (fd_remaining(sfd, &at, &left)) {
                acc = (uint8_t *)malloc(left + 1u);
                cap = (acc != NULL) ? left + 1u : 0u;
            }
        }
        if (!input_grow(&acc, &cap, 65536u)) {
            if (close_fp) {
                fclose(fp);
            }
            snprintf(msg, 256, "out of memory");
            *st = LOLY_ERR_INTERNAL;
            return 0;
        }
        while (1) {
            size_t room;
            if (used == cap) {
                if (!input_grow(&acc, &cap, used + 1u)) {
                    ok = 0;
                    snprintf(msg, 256, "out of memory");
                    *st = LOLY_ERR_INTERNAL;
                    break;
                }
            }
            room = cap - used;
            if (is_fd) {
#if defined(_WIN32)
                int n;
                unsigned int want = (room > 0x7FFFFFFFu) ? 0x7FFFFFFFu
                                                          : (unsigned int)room;
                n = _read(fd, acc + used, want);
#else
                ssize_t n = read(fd, acc + used, room);
#endif
                if (n < 0) {
                    if (errno == EINTR) {
                        continue;
                    }
                    ok = 0;
                    snprintf(msg, 256, "failed to read input");
                    *st = LOLY_ERR_FILE;
                    break;
                }
                if (n == 0) {
                    break;
                }
                used += (size_t)n;
            } else {
                size_t n = fread(acc + used, 1u, room, fp);
                used += n;
                if (n < room) {
                    if (ferror(fp)) {
                        ok = 0;
                        snprintf(msg, 256, "failed to read input");
                        *st = LOLY_ERR_FILE;
                    }
                    break;
                }
            }
        }
        if (close_fp) {
            fclose(fp);
        }
        if (!ok) {
            free(acc);
            return 0;
        }
        *buf = acc;
        *len = used;
        *allocated = 1;
        return 1;
    }
}

void lolz_input_free(uint8_t *buf, int allocated)
{
    if (allocated) {
        free(buf);
    }
}

uint64_t lolz_input_size_hint(const loly_input_t *in)
{
    if (in == NULL) {
        return 0u;
    }
    if (in->kind == LOLY_IN_BUFFER) {
        return (in->size >= in->offset) ? (uint64_t)(in->size - in->offset)
                                        : 0u;
    }
    if (in->kind == LOLY_IN_FD || in->kind == LOLY_IN_FILE ||
        in->kind == LOLY_IN_PATH) {
        return (uint64_t)in->size;
    }
    return 0u;
}

/* ------------------------------------------------------------------------- */
/* Output and progress                                                       */
/* ------------------------------------------------------------------------- */

void lolz_out_init(lolz_ctx *c, loly_write_fn write, void *user,
                   int test_only, uint64_t max_output,
                   loly_progress_fn progress, void *progress_user)
{
    c->write = write;
    c->write_user = user;
    c->test_only = test_only;
    c->max_output = max_output;
    c->out_total = 0u;
    c->obuf_len = 0u;
    c->progress = progress;
    c->progress_user = progress_user;
    c->steps = 0u;
    c->blocks = 0u;
    c->total_input = 0u;
    c->processed_input = 0u;
    c->progress_pass = 1u;
    c->progress_pass_count = 1u;
    c->progress_partial = 0u;
}

int lolz_out_flush(lolz_ctx *c)
{
    loly_status_t st;
    if (c->failed) {
        return 0;
    }
    if (c->test_only || c->obuf_len == 0u) {
        c->obuf_len = 0u;
        return 1;
    }
    if (c->write == NULL) {
        return lolz_fail(c, LOLY_ERR_FILE, "output sink is missing");
    }
    st = c->write(c->write_user, c->obuf, c->obuf_len);
    c->obuf_len = 0u;
    if (st != LOLY_OK) {
        return lolz_fail(c, st, "output sink failed");
    }
    return 1;
}

int lolz_out_bytes(lolz_ctx *c, const uint8_t *data, size_t len)
{
    if (c->failed) {
        return 0;
    }
    if (len == 0u) {
        return 1;
    }
    if (c->max_output != 0u) {
        if (c->out_total > c->max_output ||
            (uint64_t)len > c->max_output - c->out_total) {
            return lolz_fail(c, LOLY_ERR_FILE,
                             "decoded output exceeds max_output limit");
        }
    }
    c->out_total += (uint64_t)len;
    if (c->test_only) {
        return 1;
    }
    if (len >= (size_t)LOLZ_OBUF_SIZE) {
        loly_status_t st;
        if (c->obuf_len != 0u) {
            if (!lolz_out_flush(c)) {
                return 0;
            }
        }
        if (c->write == NULL) {
            return lolz_fail(c, LOLY_ERR_FILE, "output sink is missing");
        }
        st = c->write(c->write_user, data, len);
        if (st != LOLY_OK) {
            return lolz_fail(c, st, "output sink failed");
        }
        return 1;
    }
    while (len > 0u) {
        size_t space = (size_t)LOLZ_OBUF_SIZE - c->obuf_len;
        size_t take = len < space ? len : space;
        memcpy(c->obuf + c->obuf_len, data, take);
        c->obuf_len += take;
        data += take;
        len -= take;
        if (c->obuf_len == (size_t)LOLZ_OBUF_SIZE) {
            if (!lolz_out_flush(c)) {
                return 0;
            }
        }
    }
    return 1;
}

int lolz_out_byte(lolz_ctx *c, uint8_t b)
{
    if (c->failed) {
        return 0;
    }
    if (c->max_output != 0u && c->out_total >= c->max_output) {
        return lolz_fail(c, LOLY_ERR_FILE,
                         "decoded output exceeds max_output limit");
    }
    c->out_total++;
    if (c->test_only) {
        return 1;
    }
    c->obuf[c->obuf_len++] = b;
    if (c->obuf_len == (size_t)LOLZ_OBUF_SIZE) {
        if (!lolz_out_flush(c)) {
            return 0;
        }
    }
    return 1;
}

void lolz_progress_set_total(lolz_ctx *c, uint64_t total)
{
    c->total_input = total;
    if (c->processed_input > total) {
        c->processed_input = total;
    }
}

void lolz_progress_set_processed(lolz_ctx *c, uint64_t processed)
{
    if (processed < c->processed_input) {
        return; /* never move the counter backwards */
    }
    if (c->total_input != 0u && processed > c->total_input) {
        processed = c->total_input;
    }
    c->processed_input = processed;
}

void lolz_progress_advance(lolz_ctx *c, uint64_t delta)
{
    uint64_t limit = ~(uint64_t)0;
    uint64_t p;
    if (c->total_input != 0u) {
        limit = c->total_input;
    }
    c->progress_partial = 0u;
    p = c->processed_input;
    if (delta > limit - (p < limit ? p : limit)) {
        p = limit;
    } else {
        p += delta;
    }
    lolz_progress_set_processed(c, p);
}

void lolz_progress_complete(lolz_ctx *c)
{
    if (c->total_input != 0u) {
        lolz_progress_set_processed(c, c->total_input);
    }
}

int lolz_out_fill(lolz_ctx *c, uint8_t b, uint64_t len)
{
    if (c->failed) {
        return 0;
    }
    if (len == 0u) {
        return 1;
    }
    if (c->max_output != 0u &&
        (c->out_total > c->max_output ||
         len > c->max_output - c->out_total)) {
        uint64_t i;
        for (i = 0; i < len; i++) {
            if (!lolz_out_byte(c, b)) {
                return 0;
            }
        }
        return 1;
    }
    c->out_total += len;
    if (c->test_only) {
        return 1;
    }
    while (len > 0u) {
        size_t space = (size_t)LOLZ_OBUF_SIZE - c->obuf_len;
        size_t take = (len < (uint64_t)space) ? (size_t)len : space;
        memset(c->obuf + c->obuf_len, b, take);
        c->obuf_len += take;
        len -= (uint64_t)take;
        if (c->obuf_len == (size_t)LOLZ_OBUF_SIZE) {
            if (!lolz_out_flush(c)) {
                return 0;
            }
        }
    }
    return 1;
}

int lolz_progress(lolz_ctx *c, uint32_t stage)
{
    loly_codec_progress_t p;
    if (c->failed) {
        return 0;
    }
    if (c->progress == NULL) {
        return 1;
    }
    p.input_bytes = (loly_u64)c->in_len;
    p.output_bytes = (loly_u64)c->out_total;
    p.total_output = 0u;
    p.stage = (loly_u32)stage;
    p.reserved = 0u;
    p.total_input = (loly_u64)(c->total_input != 0u ? c->total_input
                                                    : c->in_len);
    p.processed_input = (loly_u64)c->processed_input;
    /* The chunk being encoded counts too, without advancing the counter. */
    if (c->progress_partial > p.total_input - p.processed_input) {
        p.processed_input = p.total_input;
    } else {
        p.processed_input += (loly_u64)c->progress_partial;
    }
    p.pass = (loly_u32)(c->progress_pass == 0u ? 1u : c->progress_pass);
    p.pass_count = (loly_u32)(c->progress_pass_count == 0u
                                  ? 1u : c->progress_pass_count);
    if (c->progress(c->progress_user, &p) != 0) {
        return lolz_fail(c, LOLY_ERR_CANCELLED,
                         "cancelled by progress callback");
    }
    return 1;
}

int lolz_tick(lolz_ctx *c)
{
    if (c->failed) {
        return 0;
    }
    c->steps++;
    if (c->steps >= 32768u) {
        c->steps = 0u;
        return lolz_progress(c, LOLY_STAGE_DECODE);
    }
    return 1;
}
