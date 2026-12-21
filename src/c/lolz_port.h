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

static inline unsigned __stdcall lolz_thread_entry(void *p)
{
    lolz_thread_start *s = (lolz_thread_start *)p;
    void *(*fn)(void *) = s->fn;
    void *arg = s->arg;
    free(s);
    (void)fn(arg);
    return 0u;
}

static inline int lolz_thread_create(lolz_thread *t, void *(*fn)(void *),
                                     void *arg)
{
    lolz_thread_start *s;
    uintptr_t h;
    s = (lolz_thread_start *)malloc(sizeof(*s));
    if (s == NULL) {
        return 0;
    }
    s->fn = fn;
    s->arg = arg;
    h = _beginthreadex(NULL, 0u, lolz_thread_entry, s, 0u, NULL);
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

static inline int lolz_thread_create(lolz_thread *t, void *(*fn)(void *),
                                     void *arg)
{
    return pthread_create(t, NULL, fn, arg) == 0;
}

static inline int lolz_thread_join(lolz_thread t)
{
    return pthread_join(t, NULL) == 0;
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

#endif /* LOLZ_PORT_H */
