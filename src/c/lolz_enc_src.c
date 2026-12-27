#ifndef _WIN32
#define _XOPEN_SOURCE 700
#define _FILE_OFFSET_BITS 64
#endif
/* lolz_enc_src.c -- positional, checked reads of the encoder's input. */
#include "lolz_enc_src.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#include <io.h>
#else
#include <errno.h>
#include <unistd.h>
#endif

/* Read size while a pipe goes to a temporary. */
#define SRC_SPOOL_IO ((size_t)1u << 20)

/* Up to len bytes of a stream; 0 at its end, -1 on error. */
static int64_t stream_read(FILE *fp, int fd, uint8_t *dst, size_t len)
{
    if (fp != NULL) {
        size_t n = fread(dst, 1u, len, fp);
        return (n == 0u && ferror(fp)) ? -1 : (int64_t)n;
    }
#ifdef _WIN32
    return _read(fd, dst,
                 (len > 0x7FFFFFFFu) ? 0x7FFFFFFFu : (unsigned int)len);
#else
    {
        ssize_t n;
        do {
            n = read(fd, dst, len);
        } while (n < 0 && errno == EINTR);
        return n;
    }
#endif
}

int lolz_enc_src_spool(const loly_input_t *in, uint64_t min, uint8_t **buf,
                       lolz_tmp **spool, size_t *len, loly_status_t *st,
                       char *msg)
{
    FILE *fp = NULL;
    FILE *opened = NULL;
    int fd = -1;
    uint8_t *acc = NULL;
    size_t cap = 0u;
    size_t used = 0u;    /* bytes in acc */
    uint64_t total = 0u; /* bytes taken in */
    lolz_tmp *t = NULL;
    int no_tmp = 0;
    const char *why = NULL;

    *buf = NULL;
    *spool = NULL;
    *len = 0u;
    *st = LOLY_ERR_FILE;
    if (in->kind == LOLY_IN_PATH) {
        opened = fp = fopen(in->path, "rb");
        if (fp == NULL) {
            snprintf(msg, 256, "cannot open input file");
            return 0;
        }
    } else if (in->kind == LOLY_IN_FILE) {
        fp = in->fp;
    } else {
        fd = in->fd;
    }
    for (;;) {
        int64_t n;
        if (t == NULL && !no_tmp && total >= min) {
            /* Large: from here on it goes to disk. */
            t = lolz_tmp_create();
            if (t == NULL) {
                no_tmp = 1;
            } else {
                uint64_t off;
                if (used > 0u && !lolz_tmp_append(t, acc, used, &off)) {
                    why = "cannot write the encoder temporary (disk full?)";
                    break;
                }
                used = 0u;
                free(acc);
                acc = NULL;
                cap = 0u;
            }
        }
        if (used == cap) {
            size_t ncap = (t != NULL) ? SRC_SPOOL_IO
                          : (cap == 0u) ? 65536u
                          : (cap <= (size_t)-1 / 2u) ? cap * 2u : 0u;
            uint8_t *na = (ncap > used) ? (uint8_t *)realloc(acc, ncap) : NULL;
            if (na == NULL) {
                why = "out of memory";
                *st = LOLY_ERR_INTERNAL;
                break;
            }
            acc = na;
            cap = ncap;
        }
        n = stream_read(fp, fd, acc + used, cap - used);
        if (n < 0) {
            why = "failed to read input";
            break;
        }
        if (n == 0) {
            break;
        }
        total += (uint64_t)n;
        if (t != NULL) {
            uint64_t off;
            if (!lolz_tmp_append(t, acc, (size_t)n, &off)) {
                why = "cannot write the encoder temporary (disk full?)";
                break;
            }
        } else {
            used += (size_t)n;
        }
    }
    if (opened != NULL) {
        fclose(opened);
    }
    if (why != NULL) {
        snprintf(msg, 256, "%s", why);
        free(acc);
        lolz_tmp_free(t);
        return 0;
    }
    if (t != NULL) {
        free(acc);
        *spool = t;
    } else {
        *buf = acc;
    }
    *len = (size_t)total;
    *st = LOLY_OK;
    return 1;
}

/* The file is checked in pieces of this size. */
#define SRC_PIECE ((size_t)64u * 1024u)

static int file_pread(const lolz_input_file *f, uint64_t off, uint8_t *dst,
                      size_t len)
{
    off += (uint64_t)f->start;
    while (len > 0u) {
        size_t want = (len < ((size_t)1u << 28)) ? len : ((size_t)1u << 28);
#ifdef _WIN32
        HANDLE h = (HANDLE)_get_osfhandle(f->fd);
        OVERLAPPED ov;
        DWORD got = 0u;
        memset(&ov, 0, sizeof(ov));
        ov.Offset = (DWORD)(off & 0xFFFFFFFFu);
        ov.OffsetHigh = (DWORD)(off >> 32);
        if (!ReadFile(h, dst, (DWORD)want, &got, &ov) || got == 0u) {
            return 0;
        }
#else
        ssize_t got = pread(f->fd, dst, want, (off_t)off);
        if (got < 0 && errno == EINTR) {
            continue;
        }
        if (got <= 0) {
            return 0;
        }
#endif
        dst += got;
        off += (uint64_t)got;
        len -= (size_t)got;
    }
    return 1;
}

#define SUM_MUL1 0x9E3779B185EBCA87ULL
#define SUM_MUL2 0xC2B2AE3D4F4EB4FULL

static inline uint64_t sum_round(uint64_t h, uint64_t w)
{
    h += w * SUM_MUL2;
    h = (h << 31) | (h >> 33);
    return h * SUM_MUL1;
}

/* Checksum of one piece, to notice that the file changed between two reads.
 * Not cryptographic: it runs on every read of every pass, and whoever can
 * rewrite the input can as well have given other bytes to begin with.  The
 * length of a piece follows from its place, so zero padding is unambiguous. */
static uint64_t piece_sum(const uint8_t *p, size_t len)
{
    uint64_t h[4] = { SUM_MUL1, SUM_MUL2, 0u, ~SUM_MUL1 };
    uint64_t w[4];
    uint64_t sum = 0u;
    int i;
    while (len > 0u) {
        size_t n = (len < sizeof(w)) ? len : sizeof(w);
        if (n == sizeof(w)) {
            memcpy(w, p, sizeof(w));
        } else {
            memset(w, 0, sizeof(w));
            memcpy(w, p, n);
        }
        for (i = 0; i < 4; i++) {
            h[i] = sum_round(h[i], w[i]);
        }
        p += n;
        len -= n;
    }
    for (i = 0; i < 4; i++) {
        sum = sum_round(sum, h[i]);
    }
    return sum;
}

int lolz_enc_src_page(lolz_enc_src *src, const lolz_input_file *file,
                      lolz_ctx *c)
{
    lolz_input_file f = *file;
    size_t npieces = file->len / SRC_PIECE + 1u;
    uint8_t *buf = (uint8_t *)malloc(SRC_PIECE);
    uint64_t *sums = (uint64_t *)malloc(npieces * sizeof(*sums));
    size_t left = file->len;
    size_t i = 0u;

    if (buf == NULL || sums == NULL) {
        free(buf);
        free(sums);
        (void)lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
        return -1;
    }
    /* In order, so that a descriptor of the caller is left at the end. */
    while (left > 0u) {
        size_t n = (left < SRC_PIECE) ? left : SRC_PIECE;
        if (!lolz_input_file_read(&f, buf, n)) {
            free(buf);
            free(sums);
            return 0;
        }
        sums[i] = piece_sum(buf, n);
        left -= n;
        i++;
    }
    free(buf);
    src->file = *file;
    src->sums = sums;
    src->paged = 1;
    return 1;
}

void lolz_enc_src_close_file(lolz_enc_src *src)
{
#ifdef _WIN32
    /* A positional read moves the file pointer there; leave a caller's
     * descriptor after the input, as reading it whole does. */
    if (src->file.fp == NULL) {
        (void)_lseeki64(src->file.fd, src->file.start + (int64_t)src->len,
                        SEEK_SET);
    }
#endif
    (void)lolz_input_file_close(&src->file, 0);
}

static int changed(lolz_ctx *c)
{
    return lolz_fail(c, LOLY_ERR_FILE,
                     "cannot read the input again: it changed while it was "
                     "being compressed, or the read failed");
}

/* Read [off, off+len) of the file and check every piece it touches. */
static int paged_read(const lolz_enc_src *src, uint64_t off, uint8_t *dst,
                      size_t len, lolz_ctx *c)
{
    uint8_t *tmp = NULL;
    if (src->spool != NULL) { /* our own private copy: nothing to check */
        return lolz_tmp_read(src->spool, off, dst, len) ? 1 : changed(c);
    }
    while (len > 0u) {
        uint64_t idx = off / SRC_PIECE;
        uint64_t first = idx * SRC_PIECE;
        size_t plen = ((uint64_t)src->len - first < SRC_PIECE)
                          ? (size_t)((uint64_t)src->len - first) : SRC_PIECE;
        size_t skip = (size_t)(off - first);
        size_t n = (plen - skip < len) ? plen - skip : len;
        uint8_t *p = dst;
        if (n != plen) { /* the piece is only partly wanted */
            if (tmp == NULL) {
                tmp = (uint8_t *)malloc(SRC_PIECE);
                if (tmp == NULL) {
                    return lolz_fail(c, LOLY_ERR_INTERNAL, "out of memory");
                }
            }
            p = tmp;
        }
        if (!file_pread(&src->file, first, p, plen)) {
            free(tmp);
            return changed(c);
        }
        if (piece_sum(p, plen) != src->sums[(size_t)idx]) {
            free(tmp);
            return changed(c);
        }
        if (p != dst) {
            memcpy(dst, p + skip, n);
        }
        dst += n;
        off += n;
        len -= n;
    }
    free(tmp);
    return 1;
}

int lolz_enc_view_read(const lolz_enc_view *v, uint64_t off, uint8_t *dst,
                       size_t len, lolz_ctx *c)
{
    const lolz_enc_src *src = v->src;
    if (v->mem != NULL) {
        memcpy(dst, v->mem + (size_t)off, len);
        return 1;
    }
    while (len > 0u) {
        uint64_t at = off;
        size_t n = len;
        if (src->streams > 1) {
            /* Full rounds of one block per stream, then the shares. */
            uint64_t bt = src->block_target;
            uint64_t r = off / bt;
            if (r < src->full_rounds) {
                uint64_t in = off - r * bt;
                at = (r * (uint64_t)src->streams + (uint64_t)v->stream) * bt +
                     in;
                if ((uint64_t)n > bt - in) {
                    n = (size_t)(bt - in);
                }
            } else {
                at = src->tail_off[v->stream] + (off - src->full_rounds * bt);
            }
        }
        if (src->paged) {
            if (!paged_read(src, at, dst, n, c)) {
                return 0;
            }
        } else {
            memcpy(dst, src->data + (size_t)at, n);
        }
        dst += n;
        off += n;
        len -= n;
    }
    return 1;
}
