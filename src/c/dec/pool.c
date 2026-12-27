/* SPDX-License-Identifier: MIT */
/* Worker threads and in-order output (see pool.h). */
#include "thread.h"
#include <stdlib.h>
#include "pool.h"

#ifdef LZDEC_NO_THREADS

pool *pool_new(run_ctx *rx, void (*work)(void *ctx, job *j), void *ctx,
               unsigned workers, unsigned slots)
{
    (void)rx, (void)work, (void)ctx, (void)workers, (void)slots;
    return NULL;                /* so nothing below is ever reached */
}

job *pool_slot(pool *p) { (void)p; return NULL; }
void pool_submit(pool *p, job *j) { (void)p, (void)j; }
void pool_drain(pool *p) { (void)p; }
void pool_free(pool *p) { (void)p; }
int pool_cancelled(run_ctx *rx) { (void)rx; return 0; }
void pool_emit(run_ctx *rx, const uint8_t *buf, size_t len, uint64_t check)
{
    (void)rx, (void)buf, (void)len, (void)check;
}

#else

#ifdef __GNUC__
#define FLAG_SET(f) __atomic_store_n(&(f), 1, __ATOMIC_RELAXED)
#define FLAG_GET(f) __atomic_load_n(&(f), __ATOMIC_RELAXED)
#else
#define FLAG_SET(f) (*(volatile int *)&(f) = 1)
#define FLAG_GET(f) (*(volatile int *)&(f))
#endif

enum { J_FREE, J_WAITING, J_READY, J_RUNNING, J_DONE };

#define MAX_STREAMS 16

struct piece {
    struct piece *next;
    uint64_t check;             /* size of the flush it starts, else 0 */
    size_t len;
    uint8_t data[];
};

struct pool {
    run_ctx *rx;                /* the calling thread's context */
    void (*work)(void *ctx, job *j);
    void *ctx;

    struct lz_mutex lock;       /* everything below, job states and pieces */
    lz_sem ready_sem, progress_sem;
    int quit;
    int dead[MAX_STREAMS];      /* a job of this stream failed */
    job *jobs;
    unsigned slots, head, count;    /* jobs head .. head+count-1 are in use */
    unsigned *ready, ready_at, ready_n;

    lz_thread *threads;
    unsigned started;
};

/* Caller holds the lock. */
static void make_ready(pool *p, unsigned slot)
{
    p->jobs[slot].state = J_READY;
    p->ready[(p->ready_at + p->ready_n++) % p->slots] = slot;
    lz_sem_post(&p->ready_sem);
}

static void run(pool *p, job *j)
{
    if (!setjmp(j->rx.fail)) {
        p->work(p->ctx, j);
        j->rx.status = LZDEC_OK;
    }
}

static void worker(void *arg)
{
    pool *p = arg;

    for (;;) {
        job *j;
        unsigned i;
        int skip;

        lz_sem_wait(&p->ready_sem);
        lz_lock(&p->lock);
        if (p->quit) {
            lz_unlock(&p->lock);
            return;
        }
        j = &p->jobs[p->ready[p->ready_at]];
        p->ready_at = (p->ready_at + 1) % p->slots;
        p->ready_n--;
        j->state = J_RUNNING;
        /* A stream that failed is not decoded further; the earlier job's
           error is reported before this one is looked at. */
        skip = j->stream >= 0 && p->dead[j->stream];
        lz_unlock(&p->lock);

        if (!skip)
            run(p, j);

        lz_lock(&p->lock);
        j->state = J_DONE;
        if (j->stream >= 0) {
            if (j->rx.status != LZDEC_OK)
                p->dead[j->stream] = 1;
            for (i = 0; i < p->count; i++) {
                unsigned slot = (p->head + i) % p->slots;

                if (p->jobs[slot].state == J_WAITING &&
                    p->jobs[slot].stream == j->stream) {
                    make_ready(p, slot);
                    break;
                }
            }
        }
        lz_unlock(&p->lock);
        lz_sem_post(&p->progress_sem);
    }
}

int pool_cancelled(run_ctx *rx)
{
    return FLAG_GET(rx->pool->quit);
}

void pool_emit(run_ctx *rx, const uint8_t *buf, size_t len, uint64_t check)
{
    pool *p = rx->pool;
    job *j = rx->job;
    struct piece *pc = malloc(sizeof(*pc) + len);
    int quit;

    if (!pc)
        lz_fail(rx, LZDEC_E_MEMORY, "out of memory");
    pc->next = NULL;
    pc->check = check;
    pc->len = len;
    memcpy(pc->data, buf, len);
    lz_lock(&p->lock);
    if (j->last)
        j->last->next = pc;
    else
        j->first = pc;
    j->last = pc;
    quit = p->quit;
    lz_unlock(&p->lock);
    lz_sem_post(&p->progress_sem);
    if (quit)                   /* the result is no longer wanted */
        lz_fail(rx, LZDEC_E_CORRUPT, "stopped");
}

static void free_pieces(struct piece *pc)
{
    while (pc) {
        struct piece *next = pc->next;

        free(pc);
        pc = next;
    }
}

/* Writes the oldest job's output as it appears and retires the job. */
static void commit_head(pool *p)
{
    run_ctx *rx = p->rx;
    const lzdec_params *par = rx->par;
    job *j = &p->jobs[p->head];

    for (;;) {
        struct piece *pc;
        int done;

        lz_lock(&p->lock);
        pc = j->first;
        if (pc) {
            j->first = pc->next;
            if (!j->first)
                j->last = NULL;
        }
        done = j->state == J_DONE;
        lz_unlock(&p->lock);

        if (pc) {
            lzdec_status st = LZDEC_OK;

            if (pc->check && par->max_output &&
                (rx->written > par->max_output ||
                 pc->check > par->max_output - rx->written))
                st = LZDEC_E_LIMIT;
            else if (par->write(par->write_ctx, pc->data, pc->len))
                st = LZDEC_E_WRITE;
            else
                rx->written += pc->len;
            free(pc);
            if (st != LZDEC_OK)
                lz_fail(rx, st, st == LZDEC_E_LIMIT ? "output limit exceeded"
                                                    : "write error");
        } else if (done) {
            break;
        } else {
            if (par->progress)
                lz_sem_wait_ms(&p->progress_sem, 100);
            else
                lz_sem_wait(&p->progress_sem);
        }
        lz_tick(rx);
    }
    if (j->rx.status != LZDEC_OK)
        lz_fail(rx, j->rx.status, j->msg);
    lz_lock(&p->lock);
    j->state = J_FREE;
    p->head = (p->head + 1) % p->slots;
    p->count--;
    lz_unlock(&p->lock);
    lz_report(rx, j->in_end);
}

job *pool_slot(pool *p)
{
    if (p->count == p->slots)
        commit_head(p);
    return &p->jobs[(p->head + p->count) % p->slots];
}

void pool_submit(pool *p, job *j)
{
    unsigned i, slot = (unsigned)(j - p->jobs);
    int busy = 0;

    j->rx.par = p->rx->par;
    j->rx.heap = p->rx->heap;
    j->rx.msg = j->msg;
    j->rx.msg_cap = sizeof(j->msg);
    j->rx.qtab = p->rx->qtab;
    j->rx.written = 0;
    j->rx.pool = p;
    j->rx.job = j;
    j->rx.status = LZDEC_OK;
    j->msg[0] = '\0';

    lz_lock(&p->lock);
    for (i = 0; j->stream >= 0 && i < p->count; i++) {
        const job *o = &p->jobs[(p->head + i) % p->slots];

        if (o->stream == j->stream && o->state != J_DONE)
            busy = 1;
    }
    p->count++;
    if (busy)
        j->state = J_WAITING;
    else
        make_ready(p, slot);
    lz_unlock(&p->lock);
}

void pool_drain(pool *p)
{
    while (p->count)
        commit_head(p);
}

void pool_free(pool *p)
{
    unsigned i;

    if (!p)
        return;
    lz_lock(&p->lock);
    FLAG_SET(p->quit);
    lz_unlock(&p->lock);
    for (i = 0; i < p->started; i++)
        lz_sem_post(&p->ready_sem);
    for (i = 0; i < p->started; i++)
        lz_thread_join(&p->threads[i]);
    for (i = 0; i < p->slots; i++) {
        free_pieces(p->jobs[i].first);
        lz_heap_release(&p->jobs[i].heap);
    }
    lz_sem_destroy(&p->ready_sem);
    lz_sem_destroy(&p->progress_sem);
    lz_mutex_destroy(&p->lock);
    free(p->jobs);
    free(p->ready);
    free(p->threads);
    free(p);
}

pool *pool_new(run_ctx *rx, void (*work)(void *ctx, job *j), void *ctx,
               unsigned workers, unsigned slots)
{
    pool *p = calloc(1, sizeof(*p));

    if (!p)
        return NULL;
    p->rx = rx;
    p->work = work;
    p->ctx = ctx;
    p->slots = slots;
    p->jobs = calloc(slots, sizeof(*p->jobs));
    p->ready = calloc(slots, sizeof(*p->ready));
    p->threads = calloc(workers, sizeof(*p->threads));
    if (!p->jobs || !p->ready || !p->threads || lz_mutex_init(&p->lock))
        goto no_lock;
    if (lz_sem_init(&p->ready_sem))
        goto no_ready;
    if (lz_sem_init(&p->progress_sem))
        goto no_progress;
    while (p->started < workers &&
           !lz_thread_start(&p->threads[p->started], worker, p))
        p->started++;
    if (p->started)
        return p;
    pool_free(p);
    return NULL;
no_progress:
    lz_sem_destroy(&p->ready_sem);
no_ready:
    lz_mutex_destroy(&p->lock);
no_lock:
    free(p->jobs);
    free(p->ready);
    free(p->threads);
    free(p);
    return NULL;
}

#endif /* LZDEC_NO_THREADS */
