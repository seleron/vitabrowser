/* memcap -- a heap that ends, for the simulator.
 *
 * LD_PRELOAD it (glibc) with VITA_SIM_HEAP_MB=N: malloc, calloc, realloc and
 * memalign give NULL once N MiB are in use, as newlib's do on the Vita, where
 * the heap has a fixed size (VITA_HEAP_MB: 192, or 288 in the extended
 * build). Pointers are 8 bytes here and 4 there: twice the console's number
 * is about the same page. The first refusals are said on stderr, and at the
 * end how many there were and the most that was in use.
 *
 *   gcc -shared -fPIC -O2 -o memcap.so memcap.c -ldl
 */
#define _GNU_SOURCE
#include <errno.h>
#include <execinfo.h>
#include <malloc.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern void *__libc_malloc(size_t);
extern void *__libc_calloc(size_t, size_t);
extern void *__libc_realloc(void *, size_t);
extern void *__libc_memalign(size_t, size_t);
extern void __libc_free(void *);

static atomic_long in_use, most, refused;
static long cap;	/* 0: not read yet, -1: none */
static __thread int inside;

__attribute__((constructor)) static void start(void)
{
	const char *s = getenv("VITA_SIM_HEAP_MB");
	void *b[1];

	backtrace(b, 1);	/* it allocates the first time */
	cap = s != NULL && atol(s) > 0 ? atol(s) << 20 : -1;
}

__attribute__((destructor)) static void end(void)
{
	char t[160];
	int n = snprintf(t, sizeof(t), "memcap: %ld refused, at most %ld KiB "
			"in use\n", atomic_load(&refused),
			atomic_load(&most) / 1024);

	if (write(2, t, n) < 0)
		return;
}

static int full(size_t n)
{
	long r;

	if (cap <= 0 || (long) n >= 0 && atomic_load(&in_use) + (long) n <= cap)
		return 0;
	r = atomic_fetch_add(&refused, 1);
	if (r < 12 && !inside) {
		void *b[14];
		char t[80];
		int k, m;

		inside = 1;
		m = snprintf(t, sizeof(t), "memcap: refused %zu bytes\n", n);
		k = write(2, t, m);
		k = backtrace(b, 14);
		backtrace_symbols_fd(b + 2, k - 2, 2);
		inside = 0;
	}
	errno = ENOMEM;
	return 1;
}

static void *took(void *p)
{
	if (p != NULL) {
		long u = atomic_fetch_add(&in_use, (long) malloc_usable_size(p))
				+ (long) malloc_usable_size(p);
		if (u > atomic_load(&most))
			atomic_store(&most, u);
	}
	return p;
}

void *malloc(size_t n) { return full(n) ? NULL : took(__libc_malloc(n)); }

void *calloc(size_t a, size_t n)
{
	size_t all;

	if (__builtin_mul_overflow(a, n, &all)) {
		errno = ENOMEM;
		return NULL;
	}
	return full(all) ? NULL : took(__libc_calloc(a, n));
}

void free(void *p)
{
	if (p != NULL)
		atomic_fetch_sub(&in_use, (long) malloc_usable_size(p));
	__libc_free(p);
}

void *realloc(void *p, size_t n)
{
	long had = p != NULL ? (long) malloc_usable_size(p) : 0;
	void *q;

	if ((long) n > had && full(n - had))
		return NULL;
	q = __libc_realloc(p, n);
	if (q != NULL || n == 0) {
		atomic_fetch_sub(&in_use, had);
		took(q);
	}
	return q;
}

void *memalign(size_t a, size_t n) { return full(n) ? NULL : took(__libc_memalign(a, n)); }
void *aligned_alloc(size_t a, size_t n) { return memalign(a, n); }
int posix_memalign(void **p, size_t a, size_t n)
{
	void *q = memalign(a, n);

	if (q == NULL)
		return ENOMEM;
	*p = q;
	return 0;
}
