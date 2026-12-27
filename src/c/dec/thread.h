/* SPDX-License-Identifier: MIT */
/* Threads, a mutex and a counting semaphore on POSIX and on Windows (XP on),
   and the few other things that differ between them: a millisecond clock,
   probing the address space. With LZDEC_NO_THREADS there are no threads.
   Include before any system header. */
#ifndef LZ_THREAD_H
#define LZ_THREAD_H

#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE         /* MAP_ANONYMOUS */
#endif
#include "entropy.h"

/* Enough for a worker, which keeps everything large on the heap. */
#define LZ_STACK ((size_t)512 << 10)

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
/* leftovers of 16-bit Windows that clash with ordinary names */
#undef far
#undef near
#ifndef STACK_SIZE_PARAM_IS_A_RESERVATION
#define STACK_SIZE_PARAM_IS_A_RESERVATION 0x00010000
#endif

static inline uint32_t lz_millis(void) { return GetTickCount(); }
/* address space only: nothing is committed */
static inline void *lz_reserve(size_t n) { return VirtualAlloc(NULL, n, MEM_RESERVE, PAGE_NOACCESS); }
static inline void lz_unreserve(void *p, size_t n)
{
    (void)n;
    VirtualFree(p, 0, MEM_RELEASE);
}
static inline int lz_limited_process(void) { return sizeof(void *) < 8; }

#ifndef LZDEC_NO_THREADS

struct lz_mutex { CRITICAL_SECTION cs; };
typedef struct { HANDLE h; } lz_sem;
typedef struct {
    HANDLE h;
    void (*fn)(void *);
    void *arg;
} lz_thread;

static inline int lz_mutex_init(struct lz_mutex *m)
{
    InitializeCriticalSection(&m->cs);
    return 0;
}
static inline void lz_mutex_destroy(struct lz_mutex *m) { DeleteCriticalSection(&m->cs); }
static inline void lz_lock(struct lz_mutex *m) { EnterCriticalSection(&m->cs); }
static inline void lz_unlock(struct lz_mutex *m) { LeaveCriticalSection(&m->cs); }

static inline int lz_sem_init(lz_sem *s)
{
    s->h = CreateSemaphoreA(NULL, 0, 0x7fffffff, NULL);
    return s->h ? 0 : -1;
}
static inline void lz_sem_destroy(lz_sem *s) { CloseHandle(s->h); }
static inline void lz_sem_post(lz_sem *s) { ReleaseSemaphore(s->h, 1, NULL); }
static inline void lz_sem_wait_ms(lz_sem *s, unsigned ms) { WaitForSingleObject(s->h, ms); }
static inline void lz_sem_wait(lz_sem *s) { WaitForSingleObject(s->h, INFINITE); }

static LZ_ENTRY DWORD WINAPI lz_thread_entry(LPVOID p)
{
    lz_thread *t = p;

    t->fn(t->arg);
    return 0;
}
static inline int lz_thread_start(lz_thread *t, void (*fn)(void *), void *arg)
{
    DWORD id;

    t->fn = fn;
    t->arg = arg;
    t->h = CreateThread(NULL, LZ_STACK, lz_thread_entry, t,
                        STACK_SIZE_PARAM_IS_A_RESERVATION, &id);
    return t->h ? 0 : -1;
}
static inline void lz_thread_join(lz_thread *t)
{
    WaitForSingleObject(t->h, INFINITE);
    CloseHandle(t->h);
}
#endif /* LZDEC_NO_THREADS */

#else

#include <sys/mman.h>
#include <sys/resource.h>
#include <time.h>

static inline uint32_t lz_millis(void)
{
    struct timespec t;

    if (clock_gettime(CLOCK_MONOTONIC, &t))
        return 0;
    return (uint32_t)t.tv_sec * 1000u + (uint32_t)(t.tv_nsec / 1000000);
}
/* Never touched, so it takes address space and no memory. Not malloc: glibc
   answers a failed one by setting up another arena, which it then keeps. */
static inline void *lz_reserve(size_t n)
{
    void *p = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS,
                   -1, 0);

    return p == MAP_FAILED ? NULL : p;
}
static inline void lz_unreserve(void *p, size_t n) { munmap(p, n); }
/* whether running out of address space is a practical possibility */
static inline int lz_limited_process(void)
{
    struct rlimit r;

    if (sizeof(void *) < 8)
        return 1;
    if (!getrlimit(RLIMIT_AS, &r) && r.rlim_cur != RLIM_INFINITY)
        return 1;
    return !getrlimit(RLIMIT_DATA, &r) && r.rlim_cur != RLIM_INFINITY;
}

#ifndef LZDEC_NO_THREADS
#include <pthread.h>
#include <signal.h>

struct lz_mutex { pthread_mutex_t m; };
typedef struct {
    pthread_mutex_t m;
    pthread_cond_t c;
    unsigned n;
} lz_sem;
typedef struct {
    pthread_t h;
    void (*fn)(void *);
    void *arg;
} lz_thread;

static inline int lz_mutex_init(struct lz_mutex *m)
{
    return pthread_mutex_init(&m->m, NULL) ? -1 : 0;
}
static inline void lz_mutex_destroy(struct lz_mutex *m) { pthread_mutex_destroy(&m->m); }
static inline void lz_lock(struct lz_mutex *m) { pthread_mutex_lock(&m->m); }
static inline void lz_unlock(struct lz_mutex *m) { pthread_mutex_unlock(&m->m); }

static inline int lz_sem_init(lz_sem *s)
{
    s->n = 0;
    if (pthread_mutex_init(&s->m, NULL))
        return -1;
    pthread_condattr_t a;
    int bad = pthread_condattr_init(&a);

    if (!bad) {
        bad = pthread_condattr_setclock(&a, CLOCK_MONOTONIC) ||
              pthread_cond_init(&s->c, &a);
        pthread_condattr_destroy(&a);
    }
    if (bad) {
        pthread_mutex_destroy(&s->m);
        return -1;
    }
    return 0;
}
static inline void lz_sem_destroy(lz_sem *s)
{
    pthread_cond_destroy(&s->c);
    pthread_mutex_destroy(&s->m);
}
static inline void lz_sem_post(lz_sem *s)
{
    pthread_mutex_lock(&s->m);
    s->n++;
    pthread_cond_signal(&s->c);
    pthread_mutex_unlock(&s->m);
}
/* returns after at most about "ms" milliseconds */
static inline void lz_sem_wait_ms(lz_sem *s, unsigned ms)
{
    struct timespec end;

    clock_gettime(CLOCK_MONOTONIC, &end);
    end.tv_nsec += (long)(ms % 1000) * 1000000;
    end.tv_sec += ms / 1000 + end.tv_nsec / 1000000000;
    end.tv_nsec %= 1000000000;
    pthread_mutex_lock(&s->m);
    while (!s->n)
        if (pthread_cond_timedwait(&s->c, &s->m, &end))
            break;
    if (s->n)
        s->n--;
    pthread_mutex_unlock(&s->m);
}
static inline void lz_sem_wait(lz_sem *s)
{
    pthread_mutex_lock(&s->m);
    while (!s->n)
        pthread_cond_wait(&s->c, &s->m);
    s->n--;
    pthread_mutex_unlock(&s->m);
}

static LZ_ENTRY void *lz_thread_entry(void *p)
{
    lz_thread *t = p;

    t->fn(t->arg);
    return NULL;
}
/*
 * The new thread inherits a mask with every asynchronous signal blocked, so that
 * signals sent to the process reach the host's own threads only. The signals a
 * fault raises stay as they are.
 */
static inline int lz_thread_start(lz_thread *t, void (*fn)(void *), void *arg)
{
    pthread_attr_t a;
    sigset_t block, old;
    int bad;

    t->fn = fn;
    t->arg = arg;
    if (pthread_attr_init(&a))
        return -1;
    sigfillset(&block);
    sigdelset(&block, SIGSEGV);
    sigdelset(&block, SIGBUS);
    sigdelset(&block, SIGFPE);
    sigdelset(&block, SIGILL);
#ifdef SIGTRAP
    sigdelset(&block, SIGTRAP);
#endif
#ifdef SIGSYS
    sigdelset(&block, SIGSYS);
#endif
    bad = pthread_attr_setstacksize(&a, LZ_STACK) ||
          pthread_sigmask(SIG_SETMASK, &block, &old);
    if (!bad) {
        bad = pthread_create(&t->h, &a, lz_thread_entry, t);
        pthread_sigmask(SIG_SETMASK, &old, NULL);
    }
    pthread_attr_destroy(&a);
    return bad ? -1 : 0;
}
static inline void lz_thread_join(lz_thread *t) { pthread_join(t->h, NULL); }
#endif /* LZDEC_NO_THREADS */

#endif

#ifdef LZDEC_NO_THREADS
struct lz_mutex { char unused; };
static inline int lz_mutex_init(struct lz_mutex *m) { (void)m; return -1; }
static inline void lz_mutex_destroy(struct lz_mutex *m) { (void)m; }
static inline void lz_lock(struct lz_mutex *m) { (void)m; }
static inline void lz_unlock(struct lz_mutex *m) { (void)m; }
#endif

#endif
