/* SPDX-License-Identifier: MIT */
/*
 * Worker threads that decode blocks ahead of the output. A ring of jobs is
 * filled by the calling thread in file order; the workers keep each job's output
 * in memory; the calling thread writes it out in file order. The read and write
 * callbacks run on the calling thread only, and a job's error is reported when
 * its turn comes, so results do not depend on the number of threads.
 */
#ifndef LZ_POOL_H
#define LZ_POOL_H

#include "state.h"

struct piece;

typedef struct {
    /* Filled by the caller. "heap" belongs to the job and holds "rec" and
       "side"; nothing else touches it while the job is queued or running. */
    lz_heap heap;
    buffer rec, side;
    int stream;                 /* jobs of one stream run in order; -1: none */
    uint64_t in_end;            /* input offset just after the record */

    /* Used by the pool. */
    int state;
    run_ctx rx;
    char msg[200];
    struct piece *first, *last;
} job;

typedef struct pool pool;

/* NULL if no thread could be started. "work" decodes one job; it may leave
   through lz_fail(&j->rx, ...). */
pool *pool_new(run_ctx *rx, void (*work)(void *ctx, job *j), void *ctx,
               unsigned workers, unsigned slots);
job *pool_slot(pool *p);        /* a free job; writes older output to make one */
void pool_submit(pool *p, job *j);
void pool_drain(pool *p);       /* writes everything that was submitted */
void pool_free(pool *p);        /* stops the workers; p may be NULL */

int pool_cancelled(run_ctx *rx);    /* asked by a worker about itself */

/* Keeps one piece of a job's output; see flush() for "check". */
void pool_emit(run_ctx *rx, const uint8_t *buf, size_t len, uint64_t check);

#endif
