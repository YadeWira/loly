/*
 * lolz_tmp.h -- private encoder temporaries: readable by their owner only,
 * and already removed (POSIX) or deleted on close (Windows), so that nothing
 * is left behind however the process ends.
 */
#ifndef LOLZ_TMP_H
#define LOLZ_TMP_H

#include <stddef.h>
#include <stdint.h>

typedef struct lolz_tmp lolz_tmp;

/* UTF-8 directory for the temporaries of this process, "" or NULL for the
 * default (TMPDIR, else /var/tmp; the system one on Windows).  Internal to
 * the loly program, not exported by the libraries.  Set it while no encode
 * is running. */
void lolz_tmp_set_dir(const char *dir);

/* NULL when no temporary can be created. */
lolz_tmp *lolz_tmp_create(void);
void lolz_tmp_free(lolz_tmp *t);
/* Append len bytes and store their offset.  Safe from several threads.
 * 0 on failure (disk full, ...). */
int lolz_tmp_append(lolz_tmp *t, const void *data, size_t len, uint64_t *off);
/* Read back len bytes at off.  0 on failure. */
int lolz_tmp_read(lolz_tmp *t, uint64_t off, void *dst, size_t len);

#endif /* LOLZ_TMP_H */
