/* lolz_port.h -- minimal OS portability helpers for the loly C codec core.
 * Thread/mutex wrappers and a monotonic microsecond clock for POSIX and Win64.
 * Header-only; every helper is static inline so translation units that only
 * need one of them do not trigger unused-function warnings.
 */
#ifndef LOLZ_PORT_H
#define LOLZ_PORT_H

/* Homebrew GCC with -std=c99 hides POSIX extensions on macOS unless the
   Darwin feature level is requested before system headers. */
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE
#endif

#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32)

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <process.h>
#include <stdlib.h>

typedef CRITICAL_SECTION lolz_mutex;
typedef uintptr_t lolz_thread;

static inline int lolz_mutex_init(lolz_mutex *m)
{
    return InitializeCriticalSectionAndSpinCount(m, 0x400u) != 0;
}

static inline void lolz_mutex_destroy(lolz_mutex *m)
{
    DeleteCriticalSection(m);
}

static inline void lolz_mutex_lock(lolz_mutex *m)
{
    EnterCriticalSection(m);
}

static inline void lolz_mutex_unlock(lolz_mutex *m)
{
    LeaveCriticalSection(m);
}

typedef struct lolz_thread_start {
    void *(*fn)(void *);
    void *arg;
} lolz_thread_start;

/* On i386 the host may call us with a 4-byte aligned stack only. */
#if defined(__GNUC__) && defined(__i386__)
__attribute__((force_align_arg_pointer))
#endif
static inline unsigned __stdcall lolz_thread_entry(void *p)
{
    lolz_thread_start *s = (lolz_thread_start *)p;
    void *(*fn)(void *) = s->fn;
    void *arg = s->arg;
    free(s);
    (void)fn(arg);
    return 0u;
}

static inline int lolz_thread_create_sized(lolz_thread *t,
                                           void *(*fn)(void *), void *arg,
                                           unsigned stack)
{
    lolz_thread_start *s;
    uintptr_t h;
    s = (lolz_thread_start *)malloc(sizeof(*s));
    if (s == NULL) {
        return 0;
    }
    s->fn = fn;
    s->arg = arg;
    /* 0x10000: STACK_SIZE_PARAM_IS_A_RESERVATION (XP). */
    h = _beginthreadex(NULL, stack, lolz_thread_entry, s, 0x00010000u, NULL);
    if (h == 0u) {
        free(s);
        return 0;
    }
    *t = (lolz_thread)h;
    return 1;
}

static inline int lolz_thread_join(lolz_thread t)
{
    (void)WaitForSingleObject((HANDLE)t, INFINITE);
    (void)CloseHandle((HANDLE)t);
    return 1;
}

static inline uint64_t lolz_mono_us(void)
{
    LARGE_INTEGER freq;
    LARGE_INTEGER cnt;
    uint64_t f;
    uint64_t c;
    if (!QueryPerformanceFrequency(&freq) || freq.QuadPart <= 0) {
        return 0u;
    }
    if (!QueryPerformanceCounter(&cnt)) {
        return 0u;
    }
    f = (uint64_t)freq.QuadPart;
    c = (uint64_t)cnt.QuadPart;
    return (c / f) * 1000000u + ((c % f) * 1000000u) / f;
}

/* Auto-reset event for a single waiting thread: a set that comes before the
   wait is kept, so no wakeup is lost. */
typedef HANDLE lolz_event;

static inline int lolz_event_init(lolz_event *e)
{
    *e = CreateEventA(NULL, FALSE, FALSE, NULL);
    return *e != NULL;
}

static inline void lolz_event_destroy(lolz_event *e)
{
    (void)CloseHandle(*e);
}

static inline void lolz_event_set(lolz_event *e)
{
    (void)SetEvent(*e);
}

/* Wait for a set, at most ms milliseconds (0: no limit). */
static inline void lolz_event_wait(lolz_event *e, uint32_t ms)
{
    (void)WaitForSingleObject(*e, ms != 0u ? (DWORD)ms : INFINITE);
}

/* Wait up to ms milliseconds, returning early when the thread ends. */
static inline void lolz_thread_pause(lolz_thread t, uint32_t us)
{
    (void)WaitForSingleObject((HANDLE)t, (DWORD)((us + 999u) / 1000u));
}

/* Physical memory in bytes, 0 if unknown.  (GlobalMemoryStatusEx: XP.) */
static inline uint64_t lolz_phys_mem(void)
{
    MEMORYSTATUSEX ms;
    ms.dwLength = sizeof(ms);
    if (!GlobalMemoryStatusEx(&ms)) {
        return 0u;
    }
    return (uint64_t)ms.ullTotalPhys;
}

static inline int lolz_num_cpus(void)
{
    SYSTEM_INFO si;
    GetSystemInfo(&si);
    if (si.dwNumberOfProcessors < 1u) {
        return 1;
    }
    if (si.dwNumberOfProcessors > 0x7FFFFFFFu) {
        return 0x7FFFFFFF;
    }
    return (int)si.dwNumberOfProcessors;
}

#else /* POSIX */

#include <pthread.h>
#include <signal.h>
#include <time.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <sys/sysctl.h>
#endif

typedef pthread_mutex_t lolz_mutex;
typedef pthread_t lolz_thread;

static inline int lolz_mutex_init(lolz_mutex *m)
{
    return pthread_mutex_init(m, NULL) == 0;
}

static inline void lolz_mutex_destroy(lolz_mutex *m)
{
    (void)pthread_mutex_destroy(m);
}

static inline void lolz_mutex_lock(lolz_mutex *m)
{
    (void)pthread_mutex_lock(m);
}

static inline void lolz_mutex_unlock(lolz_mutex *m)
{
    (void)pthread_mutex_unlock(m);
}

/* Workers start with every signal blocked, so the host program's signal
 * handlers only ever run on its own threads. */
static inline int lolz_thread_create_sized(lolz_thread *t,
                                           void *(*fn)(void *), void *arg,
                                           unsigned stack)
{
    pthread_attr_t attr;
    sigset_t all;
    sigset_t old;
    int have_attr;
    int masked;
    int rc;
    have_attr = pthread_attr_init(&attr) == 0;
    if (have_attr) {
        (void)pthread_attr_setstacksize(&attr, (size_t)stack);
    }
    (void)sigfillset(&all);
    masked = pthread_sigmask(SIG_SETMASK, &all, &old) == 0;
    rc = pthread_create(t, have_attr ? &attr : NULL, fn, arg);
    if (masked) {
        (void)pthread_sigmask(SIG_SETMASK, &old, NULL);
    }
    if (have_attr) {
        (void)pthread_attr_destroy(&attr);
    }
    return rc == 0;
}

static inline int lolz_thread_join(lolz_thread t)
{
    return pthread_join(t, NULL) == 0;
}

/* Auto-reset event for a single waiting thread: a set that comes before the
   wait is kept, so no wakeup is lost. */
typedef struct lolz_event {
    pthread_mutex_t m;
    pthread_cond_t c;
    int set;
} lolz_event;

static inline int lolz_event_init(lolz_event *e)
{
    int rc;
    e->set = 0;
    if (pthread_mutex_init(&e->m, NULL) != 0) {
        return 0;
    }
#if defined(__APPLE__)
    rc = pthread_cond_init(&e->c, NULL);
#else
    {
        /* timed waits must not follow changes of the wall clock */
        pthread_condattr_t a;
        rc = pthread_condattr_init(&a);
        if (rc == 0) {
            rc = pthread_condattr_setclock(&a, CLOCK_MONOTONIC);
            if (rc == 0) {
                rc = pthread_cond_init(&e->c, &a);
            }
            (void)pthread_condattr_destroy(&a);
        }
    }
#endif
    if (rc != 0) {
        (void)pthread_mutex_destroy(&e->m);
        return 0;
    }
    return 1;
}

static inline void lolz_event_destroy(lolz_event *e)
{
    (void)pthread_cond_destroy(&e->c);
    (void)pthread_mutex_destroy(&e->m);
}

static inline void lolz_event_set(lolz_event *e)
{
    (void)pthread_mutex_lock(&e->m);
    e->set = 1;
    (void)pthread_cond_signal(&e->c);
    (void)pthread_mutex_unlock(&e->m);
}

/* Wait for a set, at most ms milliseconds (0: no limit). */
static inline void lolz_event_wait(lolz_event *e, uint32_t ms)
{
    struct timespec ts;
    int rc = 0;
    ts.tv_sec = 0;
    ts.tv_nsec = 0;
    if (ms != 0u) {
#if defined(__APPLE__)
        ts.tv_sec = (time_t)(ms / 1000u);
        ts.tv_nsec = (long)(ms % 1000u) * 1000000L;
#else
        (void)clock_gettime(CLOCK_MONOTONIC, &ts);
        ts.tv_sec += (time_t)(ms / 1000u);
        ts.tv_nsec += (long)(ms % 1000u) * 1000000L;
        if (ts.tv_nsec >= 1000000000L) {
            ts.tv_sec++;
            ts.tv_nsec -= 1000000000L;
        }
#endif
    }
    (void)pthread_mutex_lock(&e->m);
    while (!e->set && rc == 0) {
        if (ms == 0u) {
            rc = pthread_cond_wait(&e->c, &e->m);
        } else {
#if defined(__APPLE__)
            rc = pthread_cond_timedwait_relative_np(&e->c, &e->m, &ts);
#else
            rc = pthread_cond_timedwait(&e->c, &e->m, &ts);
#endif
        }
    }
    e->set = 0;
    (void)pthread_mutex_unlock(&e->m);
}

static inline void lolz_thread_pause(lolz_thread t, uint32_t us)
{
    struct timespec ts;
    (void)t;
    ts.tv_sec = (time_t)(us / 1000000u);
    ts.tv_nsec = (long)(us % 1000000u) * 1000L;
    (void)nanosleep(&ts, NULL);
}

/* Physical memory in bytes, 0 if unknown. */
static inline uint64_t lolz_phys_mem(void)
{
#if defined(__APPLE__)
    uint64_t mem = 0u;
    size_t len = sizeof(mem);
    if (sysctlbyname("hw.memsize", &mem, &len, NULL, 0) != 0) {
        return 0u;
    }
    return mem;
#else
    long pages = sysconf(_SC_PHYS_PAGES);
    long size = sysconf(_SC_PAGESIZE);
    if (pages <= 0 || size <= 0) {
        return 0u;
    }
    return (uint64_t)pages * (uint64_t)size;
#endif
}

static inline uint64_t lolz_mono_us(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0u;
    }
    return (uint64_t)ts.tv_sec * 1000000u + (uint64_t)ts.tv_nsec / 1000u;
}

static inline int lolz_num_cpus(void)
{
#if defined(__APPLE__)
    int ncpu = 1;
    size_t len = sizeof(ncpu);
    if (sysctlbyname("hw.ncpu", &ncpu, &len, NULL, 0) != 0 || ncpu < 1) {
        return 1;
    }
    return ncpu;
#else
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    if (n < 1) {
        return 1;
    }
    if (n > 0x7FFFFFFF) {
        return 0x7FFFFFFF;
    }
    return (int)n;
#endif
}

#endif /* _WIN32 */

/* 8 MiB reserved whatever the host's default is (the macOS default for
 * secondary threads is 512 KiB): the encoder has frames above 1 MiB. */
static inline int lolz_thread_create(lolz_thread *t, void *(*fn)(void *),
                                     void *arg)
{
    return lolz_thread_create_sized(t, fn, arg, 8u * 1024u * 1024u);
}

#endif /* LOLZ_PORT_H */
