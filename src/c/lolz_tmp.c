#ifndef _WIN32
#define _XOPEN_SOURCE 700
#define _FILE_OFFSET_BITS 64
#endif
/* lolz_tmp.c -- private encoder temporaries. */
#include "lolz_tmp.h"
#include "lolz_port.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef _WIN32
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

#define TMP_IO_MAX ((size_t)1u << 28)

struct lolz_tmp {
    lolz_mutex lock;
    uint64_t end;
#ifdef _WIN32
    HANDLE h;
#else
    int fd;
#endif
};

static char tmp_dir[4096];

void lolz_tmp_set_dir(const char *dir)
{
    size_t n = (dir != NULL) ? strlen(dir) : 0u;
    if (n >= sizeof(tmp_dir)) {
        n = 0u; /* too long: the default */
    }
    if (n > 0u) {
        memcpy(tmp_dir, dir, n);
    }
    tmp_dir[n] = '\0';
}

#ifdef _WIN32

static HANDLE tmp_open(void)
{
    static LONG counter = 0;
    wchar_t dir[2048];
    wchar_t path[2112];
    DWORD dn;
    int tries;

    if (tmp_dir[0] != '\0') {
        int w = MultiByteToWideChar(CP_UTF8, 0, tmp_dir, -1, dir, 2046);
        if (w <= 1) {
            return INVALID_HANDLE_VALUE;
        }
        dn = (DWORD)(w - 1);
    } else {
        dn = GetTempPathW(2046, dir);
        if (dn == 0u || dn >= 2046u) {
            return INVALID_HANDLE_VALUE;
        }
    }
    if (dir[dn - 1u] != L'\\' && dir[dn - 1u] != L'/') {
        dir[dn++] = L'\\';
    }
    dir[dn] = 0;
    for (tries = 0; tries < 64; tries++) {
        unsigned long pid = (unsigned long)GetCurrentProcessId();
        unsigned long seq = (unsigned long)InterlockedIncrement(&counter);
        unsigned long tick = (unsigned long)GetTickCount();
        char name[64];
        DWORD i = 0u;
        HANDLE h;
        (void)snprintf(name, sizeof(name), "loly-enc-%lu-%lu-%lu.tmp", pid,
                       seq, tick);
        memcpy(path, dir, (size_t)dn * sizeof(wchar_t));
        do {
            path[dn + i] = (wchar_t)(unsigned char)name[i];
        } while (name[i++] != '\0');
        h = CreateFileW(path, GENERIC_READ | GENERIC_WRITE, 0, NULL,
                        CREATE_NEW,
                        FILE_ATTRIBUTE_TEMPORARY | FILE_FLAG_DELETE_ON_CLOSE,
                        NULL);
        if (h != INVALID_HANDLE_VALUE) {
            return h;
        }
        if (GetLastError() != ERROR_FILE_EXISTS) {
            break;
        }
    }
    return INVALID_HANDLE_VALUE;
}

static int tmp_io(lolz_tmp *t, uint64_t off, uint8_t *p, size_t len,
                  int writing)
{
    while (len > 0u) {
        DWORD want = (DWORD)((len < TMP_IO_MAX) ? len : TMP_IO_MAX);
        DWORD got = 0u;
        OVERLAPPED ov;
        BOOL ok;
        memset(&ov, 0, sizeof(ov));
        ov.Offset = (DWORD)(off & 0xFFFFFFFFu);
        ov.OffsetHigh = (DWORD)(off >> 32);
        ok = writing ? WriteFile(t->h, p, want, &got, &ov)
                     : ReadFile(t->h, p, want, &got, &ov);
        if (!ok || got == 0u) {
            return 0;
        }
        p += got;
        off += got;
        len -= got;
    }
    return 1;
}

#else

static int tmp_open(void)
{
    static const char leaf[] = "/loly-enc-XXXXXX";
    char path[sizeof(tmp_dir) + sizeof(leaf)];
    const char *dir = tmp_dir;
    struct stat sb;
    int fd;

    if (dir[0] == '\0') {
        dir = getenv("TMPDIR");
    }
    if (dir == NULL || dir[0] == '\0') {
        /* on disk, unlike a /tmp that is often held in RAM */
        dir = (stat("/var/tmp", &sb) == 0 && S_ISDIR(sb.st_mode))
                  ? "/var/tmp" : "/tmp";
    }
    if (strlen(dir) >= sizeof(tmp_dir)) {
        return -1;
    }
    (void)snprintf(path, sizeof(path), "%s%s", dir, leaf);
    fd = mkstemp(path); /* O_CREAT | O_EXCL, mode 0600 */
    if (fd < 0) {
        return -1;
    }
    if (unlink(path) != 0) {
        (void)close(fd);
        return -1;
    }
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
    return fd;
}

static int tmp_io(lolz_tmp *t, uint64_t off, uint8_t *p, size_t len,
                  int writing)
{
    while (len > 0u) {
        size_t want = (len < TMP_IO_MAX) ? len : TMP_IO_MAX;
        ssize_t got = writing ? pwrite(t->fd, p, want, (off_t)off)
                              : pread(t->fd, p, want, (off_t)off);
        if (got < 0 && errno == EINTR) {
            continue;
        }
        if (got <= 0) {
            return 0;
        }
        p += got;
        off += (uint64_t)got;
        len -= (size_t)got;
    }
    return 1;
}

#endif

lolz_tmp *lolz_tmp_create(void)
{
    lolz_tmp *t = (lolz_tmp *)calloc(1u, sizeof(*t));
    if (t == NULL) {
        return NULL;
    }
    if (!lolz_mutex_init(&t->lock)) {
        free(t);
        return NULL;
    }
#ifdef _WIN32
    t->h = tmp_open();
    if (t->h == INVALID_HANDLE_VALUE) {
#else
    t->fd = tmp_open();
    if (t->fd < 0) {
#endif
        lolz_mutex_destroy(&t->lock);
        free(t);
        return NULL;
    }
    return t;
}

void lolz_tmp_free(lolz_tmp *t)
{
    if (t == NULL) {
        return;
    }
#ifdef _WIN32
    (void)CloseHandle(t->h);
#else
    (void)close(t->fd);
#endif
    lolz_mutex_destroy(&t->lock);
    free(t);
}

int lolz_tmp_append(lolz_tmp *t, const void *data, size_t len, uint64_t *off)
{
    uint64_t at;
    /* The place is claimed under the lock, the writing needs none.  The
     * cast only drops const: a write does not change the data. */
    lolz_mutex_lock(&t->lock);
    at = t->end;
    t->end = at + (uint64_t)len;
    lolz_mutex_unlock(&t->lock);
    *off = at;
    return tmp_io(t, at, (uint8_t *)(uintptr_t)data, len, 1);
}

int lolz_tmp_read(lolz_tmp *t, uint64_t off, void *dst, size_t len)
{
    return tmp_io(t, off, (uint8_t *)dst, len, 0);
}
