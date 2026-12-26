#ifndef _WIN32
#define _XOPEN_SOURCE 700
#define _FILE_OFFSET_BITS 64
#endif
/* lolz_enc_src.c -- positional, checked reads of the encoder's input. */
#include "lolz_enc_src.h"
#include "lolz_sha256.h"

#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#include <io.h>
#else
#include <errno.h>
#include <unistd.h>
#endif

/* The file is checked in pieces of this size. */
#define SRC_PIECE ((size_t)64u * 1024u)
#define SRC_SUM 32u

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

/* Digest of one piece.  Its length follows from its place in the file, so
 * zero padding is unambiguous. */
static void piece_sum(const uint8_t *p, size_t len, uint8_t sum[SRC_SUM])
{
    uint32_t state[8] = {
        0x6a09e667u, 0xbb67ae85u, 0x3c6ef372u, 0xa54ff53au,
        0x510e527fu, 0x9b05688cu, 0x1f83d9abu, 0x5be0cd19u
    };
    size_t whole = len / 64u;
    lolz_sha256_blocks(state, p, (uint64_t)whole);
    if (len % 64u != 0u) {
        uint8_t last[64];
        memset(last, 0, sizeof(last));
        memcpy(last, p + whole * 64u, len % 64u);
        lolz_sha256_blocks(state, last, 1u);
    }
    memcpy(sum, state, SRC_SUM);
}

int lolz_enc_src_page(lolz_enc_src *src, const lolz_input_file *file,
                      lolz_ctx *c)
{
    lolz_input_file f = *file;
    size_t npieces = file->len / SRC_PIECE + 1u;
    uint8_t *buf = (uint8_t *)malloc(SRC_PIECE);
    uint8_t *sums = (uint8_t *)malloc(npieces * SRC_SUM);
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
        piece_sum(buf, n, sums + i * SRC_SUM);
        left -= n;
        i++;
    }
    free(buf);
    src->file = *file;
    src->sums = sums;
    src->paged = 1;
    return 1;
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
    uint8_t sum[SRC_SUM];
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
        piece_sum(p, plen, sum);
        if (memcmp(sum, src->sums + (size_t)idx * SRC_SUM, SRC_SUM) != 0) {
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
