/* lolz_dec_mt.c -- threaded decode of multi-stream (mtt0) files.
 *
 * The streams of a mtt0 file share nothing while they decode: each one has its
 * own dictionary, models, header stream and ldmf state, and data record i
 * belongs to stream i % S.  So every stream gets a worker thread.  The calling
 * thread reads the input, hands each worker its next record and passes the
 * workers' output on in record order:
 *
 *   caller --(one-record mailbox)--> worker --(byte ring)--> caller --> sink
 *
 * After each record the worker posts an end mark with its status, so errors
 * are reported exactly where the serial decoder would report them.  A count of
 * run slots limits how many workers decode at a time; a worker that has to
 * wait gives its slot back, and a free slot goes to the earliest record.
 *
 * A failed allocation in a worker ends the decode, too late to start over on
 * the calling thread.  So under ulimit -v or -d the workers are only used when
 * their worst case fits (limits_allow).
 */
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE /* MAP_ANONYMOUS, MAP_NORESERVE */
#endif
#include "lolz_port.h" /* first: it sets the macOS feature macro */
#include "lolz_dec_mt.h"

#ifdef LOLY_NO_THREADS

int lolz_mt0_decode(lolz_ctx *c, lolz_dec_state *states, const uint32_t *A16,
                    int S, uint64_t block_size, decode_reader *rd,
                    uint32_t threads)
{
    (void)c;
    (void)states;
    (void)A16;
    (void)S;
    (void)block_size;
    (void)rd;
    (void)threads;
    return -1;
}

#else

#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <sys/mman.h>
#include <sys/resource.h>
#ifndef MAP_ANONYMOUS
#define MAP_ANONYMOUS MAP_ANON
#endif
#ifndef MAP_NORESERVE
#define MAP_NORESERVE 0
#endif
#endif

#define MT_MAX_STREAMS 16
/* End marks a worker can post before it has to wait for the caller. */
#define MT_DONE_CAP 4u
#define MT_STACK (1024u * 1024u)
/* How often the caller runs the progress callback, so that a cancel request
   is seen while it waits. */
#define MT_TICK_MS 50u
/* Smallest output ring that is still worth running with. */
#define MT_RING_MIN ((size_t)64u * 1024u)
/* Address space allowed per stream on top of its dictionary under a memory
   limit: glibc reserves up to 128 MiB for a thread's first allocation. */
#define MT_STREAM_ROOM ((uint64_t)192u << 20)

typedef struct mt_done {
    uint64_t end;       /* ring bytes produced when the record ended */
    uint64_t count;     /* decoded bytes of the record */
    uint64_t pos_after; /* input position after the record */
    int ok;
} mt_done;

struct mt_run;

typedef struct mt_worker {
    struct mt_run *run;
    lolz_dec_state *st;
    lolz_event ev;
    lolz_thread th;
    int have_ev;
    int started;

    /* mailbox: the next record */
    int has_rec;
    const uint8_t *rec;
    uint8_t *owned;
    size_t len;
    uint64_t index;
    uint64_t pos_after;
    int busy;         /* holds a record it has not finished */

    /* run slot */
    uint64_t cur_index; /* record being decoded */
    int has_slot;
    int wants_slot;

    /* output ring: the worker writes, the caller reads */
    uint8_t *ring;
    size_t cap;
    uint64_t produced;
    uint64_t consumed;
    size_t wants_space; /* free bytes a blocked worker waits for */

    mt_done done[MT_DONE_CAP];
    unsigned head;
    unsigned count;

    lolz_ctx c;
} mt_worker;

typedef struct mt_run {
    lolz_mutex lock; /* guards everything shared with the workers */
    lolz_event ev;   /* the caller waits here */
    mt_worker *w;
    lolz_ctx *frame; /* holds a framing error until its turn (64 KiB) */
    int n;
    uint64_t block_size;
    int slots_free;
    int cancel;
    int eof;         /* no more records will come */
    uint64_t queued; /* bytes of record copies not yet decoded */
} mt_run;

/* ---- workers ------------------------------------------------------------ */

/* Called and returns with the lock held. */
static void worker_wait(mt_worker *w)
{
    lolz_mutex_unlock(&w->run->lock);
    lolz_event_wait(&w->ev, 0u);
    lolz_mutex_lock(&w->run->lock);
}

static void slot_release(mt_worker *w)
{
    mt_run *m = w->run;
    mt_worker *next = NULL;
    int i;
    if (!w->has_slot) {
        return;
    }
    w->has_slot = 0;
    for (i = 0; i < m->n; i++) {
        mt_worker *x = &m->w[i];
        if (x->wants_slot &&
            (next == NULL || x->cur_index < next->cur_index)) {
            next = x;
        }
    }
    if (next != NULL) {
        next->wants_slot = 0;
        next->has_slot = 1;
        lolz_event_set(&next->ev);
    } else {
        m->slots_free++;
    }
}

static void slot_acquire(mt_worker *w)
{
    mt_run *m = w->run;
    if (m->slots_free > 0) {
        m->slots_free--;
        w->has_slot = 1;
        return;
    }
    w->wants_slot = 1;
    while (!w->has_slot && !m->cancel) {
        worker_wait(w);
    }
    w->wants_slot = 0;
}

/* The worker context's sink: copy into the ring, waiting for room. */
static loly_status_t worker_write(void *user, const loly_u8 *data, size_t len)
{
    mt_worker *w = (mt_worker *)user;
    mt_run *m = w->run;
    loly_status_t st;
    lolz_mutex_lock(&m->lock);
    while (len > 0u && !m->cancel) {
        size_t room = w->cap - (size_t)(w->produced - w->consumed);
        size_t off;
        size_t n;
        if (room == 0u) {
            /* wait for a fair piece of room, not for every byte */
            w->wants_space = (len < w->cap / 4u) ? len : w->cap / 4u;
            slot_release(w);
            while (!m->cancel &&
                   w->cap - (size_t)(w->produced - w->consumed) <
                       w->wants_space) {
                worker_wait(w);
            }
            w->wants_space = 0u;
            if (!m->cancel) {
                slot_acquire(w);
            }
            continue;
        }
        off = (size_t)(w->produced % (uint64_t)w->cap);
        n = (len < room) ? len : room;
        if (n > w->cap - off) {
            n = w->cap - off;
        }
        /* the caller does not read past `produced` */
        lolz_mutex_unlock(&m->lock);
        memcpy(w->ring + off, data, n);
        lolz_mutex_lock(&m->lock);
        w->produced += (uint64_t)n;
        data += n;
        len -= n;
        lolz_event_set(&m->ev);
    }
    st = m->cancel ? LOLY_ERR_CANCELLED : LOLY_OK;
    lolz_mutex_unlock(&m->lock);
    return st;
}

static int worker_progress(void *user, const loly_codec_progress_t *p)
{
    mt_worker *w = (mt_worker *)user;
    int stop;
    (void)p;
    lolz_mutex_lock(&w->run->lock);
    stop = w->run->cancel;
    lolz_mutex_unlock(&w->run->lock);
    return stop;
}

static void *worker_main(void *arg)
{
    mt_worker *w = (mt_worker *)arg;
    mt_run *m = w->run;
    lolz_mutex_lock(&m->lock);
    for (;;) {
        const uint8_t *rec;
        uint8_t *owned;
        size_t len;
        uint64_t pos_after;
        uint64_t before;
        mt_done *d;
        int ok;
        while (!w->has_rec && !m->eof && !m->cancel) {
            worker_wait(w);
        }
        if (m->cancel || !w->has_rec) {
            break;
        }
        rec = w->rec;
        owned = w->owned;
        len = w->len;
        pos_after = w->pos_after;
        w->cur_index = w->index;
        w->owned = NULL;
        w->has_rec = 0;
        w->busy = 1;
        lolz_event_set(&m->ev);
        slot_acquire(w);
        if (m->cancel) {
            free(owned);
            break;
        }
        lolz_mutex_unlock(&m->lock);

        before = w->c.out_total;
        ok = lolz_decode_block(w->st, rec, len, m->block_size, &w->c) &&
             lolz_out_flush(&w->c);
        /* After an error, hand over what is still buffered too: the caller's
           max_output check must see everything decoded before it. */
        if (!ok && !w->c.test_only && w->c.obuf_len != 0u) {
            (void)worker_write(w, w->c.obuf, w->c.obuf_len);
            w->c.obuf_len = 0u;
        }

        lolz_mutex_lock(&m->lock);
        slot_release(w);
        w->busy = 0;
        if (owned != NULL) {
            free(owned);
            m->queued -= (uint64_t)len;
        }
        while (w->count == MT_DONE_CAP && !m->cancel) {
            worker_wait(w);
        }
        if (m->cancel) {
            break;
        }
        d = &w->done[(w->head + w->count) % MT_DONE_CAP];
        d->end = w->produced;
        d->count = w->c.out_total - before;
        d->pos_after = pos_after;
        d->ok = ok;
        w->count++;
        lolz_event_set(&m->ev);
        if (!ok) {
            break;
        }
    }
    slot_release(w);
    lolz_mutex_unlock(&m->lock);
    return NULL;
}

/* ---- setup -------------------------------------------------------------- */

/* Total size of the output rings: RAM/8, at most 512 MiB.  A 32-bit process
   gets at most 256 MiB, and only 32 MiB when the streams alone may already
   take a large part of its address space. */
static uint64_t ring_budget(int S, uint64_t dict_bytes)
{
    uint64_t mem = lolz_phys_mem();
    uint64_t cap = (uint64_t)512u << 20;
    uint64_t total;
    if (sizeof(void *) < 8u) {
        /* about 10 MiB of models and buffers per stream plus its dictionary */
        cap = ((uint64_t)S * (dict_bytes + ((uint64_t)10u << 20)) >
               ((uint64_t)768u << 20))
                  ? (uint64_t)32u << 20
                  : (uint64_t)256u << 20;
    }
    total = (mem != 0u) ? mem / 8u : (uint64_t)256u << 20;
    return (total < cap) ? total : cap;
}

/* 0 when the process runs under a memory limit and `need` more bytes do not
   fit in it.  Mapping them is the portable way to ask. */
static int limits_allow(uint64_t need)
{
#ifndef _WIN32
    struct rlimit as;
    struct rlimit data;
    void *p;
    if (getrlimit(RLIMIT_AS, &as) != 0 ||
        getrlimit(RLIMIT_DATA, &data) != 0 ||
        (as.rlim_cur == RLIM_INFINITY && data.rlim_cur == RLIM_INFINITY)) {
        return 1;
    }
    if (need > (uint64_t)SIZE_MAX) {
        return 0;
    }
    p = mmap(NULL, (size_t)need, PROT_READ | PROT_WRITE,
             MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (p == MAP_FAILED) {
        return 0;
    }
    (void)munmap(p, (size_t)need);
#else
    (void)need;
#endif
    return 1;
}

/* Largest record copies of streamed input: one per stream. */
static uint64_t record_room(const uint32_t *A16, int S)
{
    uint64_t sum = 0u;
    int i;
    for (i = 0; i < S; i++) {
        sum += (uint64_t)A16[i] << 16;
    }
    return sum;
}

/* Stop the workers and free everything.  Safe after a partial setup. */
static void run_close(mt_run *m, int have_lock, int have_ev)
{
    int i;
    if (have_lock) {
        lolz_mutex_lock(&m->lock);
        m->cancel = 1;
        for (i = 0; i < m->n; i++) {
            if (m->w[i].have_ev) {
                lolz_event_set(&m->w[i].ev);
            }
        }
        lolz_mutex_unlock(&m->lock);
    }
    for (i = 0; i < m->n; i++) {
        mt_worker *w = &m->w[i];
        if (w->started) {
            (void)lolz_thread_join(w->th);
        }
        if (w->have_ev) {
            lolz_event_destroy(&w->ev);
        }
        free(w->owned);
        free(w->ring);
    }
    if (have_ev) {
        lolz_event_destroy(&m->ev);
    }
    if (have_lock) {
        lolz_mutex_destroy(&m->lock);
    }
    free(m->frame);
    free(m->w);
}

static int run_open(mt_run *m, const lolz_ctx *c, lolz_dec_state *states,
                    int S, int slots, uint64_t budget)
{
    uint64_t per;
    size_t cap;
    int i;
    int have_ev;
    m->w = (mt_worker *)calloc((size_t)S, sizeof(mt_worker));
    if (m->w == NULL) {
        return 0;
    }
    m->frame = (lolz_ctx *)malloc(sizeof(*m->frame));
    if (m->frame == NULL || !lolz_mutex_init(&m->lock)) {
        free(m->frame);
        free(m->w);
        return 0;
    }
    lolz_err_init(m->frame);
    have_ev = lolz_event_init(&m->ev);
    if (!have_ev) {
        run_close(m, 1, 0);
        return 0;
    }
    m->n = S;
    m->slots_free = slots;

    /* one record of output per stream is all a ring can use */
    per = budget / (uint64_t)S;
    if (per > m->block_size + LOLZ_OBUF_SIZE) {
        per = m->block_size + LOLZ_OBUF_SIZE;
    }
    cap = (per > MT_RING_MIN) ? (size_t)per : MT_RING_MIN;

    for (i = 0; i < S; i++) {
        mt_worker *w = &m->w[i];
        w->run = m;
        w->st = &states[i];
        lolz_err_init(&w->c);
        lolz_out_init(&w->c, worker_write, w, c->test_only, c->max_output,
                      worker_progress, w);
        w->have_ev = lolz_event_init(&w->ev);
        if (!w->have_ev) {
            goto fail;
        }
        if (!c->test_only) {
            size_t want = cap;
            w->ring = (uint8_t *)malloc(want);
            while (w->ring == NULL && want / 2u >= MT_RING_MIN) {
                want /= 2u;
                w->ring = (uint8_t *)malloc(want);
            }
            if (w->ring == NULL) {
                goto fail;
            }
            w->cap = want;
        }
    }
    for (i = 0; i < S; i++) {
        mt_worker *w = &m->w[i];
        w->started =
            lolz_thread_create_sized(&w->th, worker_main, w, MT_STACK);
        if (!w->started) {
            goto fail;
        }
    }
    return 1;
fail:
    run_close(m, 1, 1);
    return 0;
}

/* ---- the calling thread ------------------------------------------------- */

int lolz_mt0_decode(lolz_ctx *c, lolz_dec_state *states, const uint32_t *A16,
                    int S, uint64_t block_size, decode_reader *rd,
                    uint32_t threads)
{
    mt_run m;
    uint64_t next = 0u; /* records read */
    uint64_t emit = 0u; /* records passed on */
    uint64_t budget;
    uint64_t queue_max;
    uint64_t last_tick;
    int slots;
    int cpus;
    int eof = 0;
    int ret = 0;
    int i;

    if (S < 2 || S > MT_MAX_STREAMS || threads == 1u) {
        return -1;
    }
    cpus = lolz_num_cpus();
    slots = (threads == 0u || threads > (uint32_t)cpus) ? cpus : (int)threads;
    if (slots > S) {
        slots = S;
    }
    if (slots < 2) {
        return -1;
    }
    memset(&m, 0, sizeof(m));
    m.block_size = block_size;
    budget = ring_budget(S, states[0].dict_bytes);
    /* read ahead of streamed input: record copies beyond the next one */
    queue_max = budget / 8u;
    if (!limits_allow((uint64_t)S * (states[0].dict_bytes + MT_STREAM_ROOM) +
                      budget + queue_max + record_room(A16, S)) ||
        !run_open(&m, c, states, S, slots, budget)) {
        return -1;
    }
    /* From here on a stream's errors belong to its worker.  No worker touches
       its state before it gets a record, under the lock. */
    for (i = 0; i < S; i++) {
        states[i].ctx = &m.w[i].c;
        if (states[i].ldmf != NULL) {
            states[i].ldmf->dec.ctx = &m.w[i].c;
        }
    }
    last_tick = lolz_mono_us();

    for (;;) {
        int moved = 0;

        /* hand out one record */
        if (!eof) {
            mt_worker *w = &m.w[next % (uint64_t)S];
            int want;
            lolz_mutex_lock(&m.lock);
            /* an idle stream always gets its record: read-ahead limits
               must not serialise large blocks */
            want = !w->has_rec &&
                   (!w->busy || m.queued < queue_max || next == emit);
            lolz_mutex_unlock(&m.lock);
            if (want) {
                const uint8_t *rec = NULL;
                uint8_t *owned = NULL;
                size_t len = 0u;
                int r = lolz_mt0_record(rd, next, A16[next % (uint64_t)S],
                                        &rec, &owned, &len, m.frame);
                lolz_mutex_lock(&m.lock);
                if (r == 1) {
                    w->rec = rec;
                    w->owned = owned;
                    w->len = len;
                    w->index = next;
                    w->pos_after = lolz_reader_pos(rd);
                    w->has_rec = 1;
                    if (owned != NULL) {
                        m.queued += (uint64_t)len;
                    }
                    lolz_event_set(&w->ev);
                    next++;
                } else {
                    eof = 1;
                    m.eof = 1;
                    for (i = 0; i < S; i++) {
                        lolz_event_set(&m.w[i].ev);
                    }
                }
                lolz_mutex_unlock(&m.lock);
                moved = 1;
            }
        }
        if (eof && emit == next) {
            break;
        }

        /* pass on the output of the earliest record */
        if (emit < next) {
            mt_worker *w = &m.w[emit % (uint64_t)S];
            uint64_t limit;
            uint64_t avail;
            lolz_mutex_lock(&m.lock);
            limit = (w->count != 0u) ? w->done[w->head].end : w->produced;
            avail = limit - w->consumed;
            if (avail != 0u) {
                size_t off = (size_t)(w->consumed % (uint64_t)w->cap);
                size_t n = w->cap - off;
                if ((uint64_t)n > avail) {
                    n = (size_t)avail;
                }
                if (n > LOLZ_OBUF_SIZE) {
                    n = LOLZ_OBUF_SIZE;
                }
                lolz_mutex_unlock(&m.lock);
                if (!lolz_out_bytes(c, w->ring + off, n)) {
                    goto done;
                }
                lolz_mutex_lock(&m.lock);
                w->consumed += (uint64_t)n;
                if (w->wants_space != 0u &&
                    w->cap - (size_t)(w->produced - w->consumed) >=
                        w->wants_space) {
                    lolz_event_set(&w->ev);
                }
                lolz_mutex_unlock(&m.lock);
                moved = 1;
            } else if (w->count != 0u) {
                mt_done d = w->done[w->head];
                w->head = (w->head + 1u) % MT_DONE_CAP;
                w->count--;
                lolz_event_set(&w->ev);
                lolz_mutex_unlock(&m.lock);
                if (c->test_only) {
                    if (c->max_output != 0u &&
                        d.count > c->max_output - c->out_total) {
                        lolz_fail(c, LOLY_ERR_FILE,
                                  "decoded output exceeds max_output limit");
                        goto done;
                    }
                    c->out_total += d.count;
                }
                if (!d.ok) {
                    if (w->c.failed) {
                        lolz_fail(c, w->c.status, "%s", w->c.err);
                    } else {
                        lolz_fail(c, LOLY_ERR_INTERNAL, "decode failed");
                    }
                    goto done;
                }
                c->blocks++;
                emit++;
                lolz_progress_set_processed(c, d.pos_after);
                if (!lolz_progress(c, LOLY_STAGE_DECODE)) {
                    goto done;
                }
                moved = 1;
            } else {
                lolz_mutex_unlock(&m.lock);
            }
        }

        if (!moved) {
            lolz_event_wait(&m.ev, MT_TICK_MS);
        }
        if (lolz_mono_us() - last_tick >= (uint64_t)MT_TICK_MS * 1000u) {
            last_tick = lolz_mono_us();
            if (!lolz_progress(c, LOLY_STAGE_DECODE)) {
                goto done;
            }
        }
    }
    if (m.frame->failed) {
        lolz_fail(c, m.frame->status, "%s", m.frame->err);
        goto done;
    }
    ret = 1;
done:
    run_close(&m, 1, 1);
    for (i = 0; i < S; i++) {
        states[i].ctx = c;
        if (states[i].ldmf != NULL) {
            states[i].ldmf->dec.ctx = c;
        }
    }
    return ret;
}

#endif /* LOLY_NO_THREADS */
