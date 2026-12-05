/* mprof -- live heap by allocation site, for the simulator (RAM census).
 *
 * LD_PRELOAD it (glibc): every malloc / calloc / realloc / memalign /
 * posix_memalign / aligned_alloc / free is recorded -- the block's size
 * and its site (the call stack's first MPROF_DEPTH return addresses past
 * the allocator). It keeps each site's live bytes, and two snapshots of
 * them: at the process's peak (taken each time the live total passes the
 * last peak by 512 KiB) and "settled" (taken once a second, so at exit it
 * is the state just before teardown -- after a profile's settle and text
 * probe). At exit it writes MPROF_OUT.<pid>, one line per site,
 *
 *     <bytes at peak> <bytes settled> <frames...>
 *
 * (sprof's line shape: tools/vita-sim/sprof-sym.py symbolises it as is,
 * the two numbers in its stamp / tid fields), .maps, and .summary (peak,
 * settled, totals, blocks not recorded). Per pid, as sprof.
 *
 *   gcc -O2 -shared -fPIC -o mprof.so tools/vita-sim/mprof.c
 *   MPROF_OUT=/tmp/m LD_PRELOAD=./mprof.so nsvita-sim URL
 *   tools/vita-sim/sprof-sym.py /tmp/m.<pid> <path>/nsvita-sim
 *
 * Counts the host's glibc blocks, not the Vita's newlib heap: sizes are
 * the requested ones (no allocator overhead). backtrace() on every
 * allocation makes the run several times slower -- a census tool, not a
 * timer. Blocks allocated while the table is over 3/4 full, or inside
 * backtrace() itself, are not recorded (counted in .summary).
 */
#define _GNU_SOURCE
#include <execinfo.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <errno.h>

extern void *__libc_malloc(size_t);
extern void *__libc_calloc(size_t, size_t);
extern void *__libc_realloc(void *, size_t);
extern void *__libc_memalign(size_t, size_t);
extern void __libc_free(void *);

#define DEPTH 8
#define SKIP 2			/* record() and the hooked function */
#define TBITS 23		/* 8M live blocks */
#define SBITS 17		/* 128K sites */
#define TSIZE (1UL << TBITS)
#define SSIZE (1UL << SBITS)
#define STEP (512L * 1024)

struct ent { uintptr_t p; uint32_t sz; uint32_t site; };
struct site {
	uint64_t key;
	void *fr[DEPTH];
	uint8_t n, used;
	int64_t live, peak, settled;
};

static struct ent *tab;
static struct site *sites;
static unsigned long nent, nsites;
static int64_t live, peak, last_snap, settled_total, peak_at_snap;
static long long unrecorded, recorded, tab_full, sites_full;
static long long last_settle_ns;
static volatile int lock;
static __thread int busy;
static int ready;

static void lk(void) { while (__sync_lock_test_and_set(&lock, 1)) ; }
static void ulk(void) { __sync_lock_release(&lock); }
static long long now_ns(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1000000000LL + t.tv_nsec;
}
static unsigned long hp(uintptr_t p) { return (unsigned long)(((uint64_t)(p >> 4) * 0x9E3779B97F4A7C15ULL) >> (64 - TBITS)); }

static uint32_t site_of(void **fr, int n)
{
	uint64_t k = 1469598103934665603ULL;
	unsigned long i;
	int j;
	for (j = 0; j < n; j++) k = (k ^ (uint64_t)(uintptr_t)fr[j]) * 1099511628211ULL;
	if (k == 0) k = 1;
	for (i = (unsigned long)(k >> (64 - SBITS)); ; i = (i + 1) & (SSIZE - 1)) {
		struct site *s = &sites[i];
		if (!s->used) {
			if (nsites >= SSIZE * 3 / 4) { sites_full++; return 0; }	/* site 0: the overflow bucket */
			s->used = 1; s->key = k; s->n = (uint8_t)n;
			memcpy(s->fr, fr, sizeof(void *) * n);
			nsites++;
			return (uint32_t)i;
		}
		if (s->key == k && s->n == n && !memcmp(s->fr, fr, sizeof(void *) * n)) return (uint32_t)i;
	}
}

static void snapshot_peak(void)
{
	unsigned long i;
	for (i = 0; i < SSIZE; i++) if (sites[i].used || sites[i].live) sites[i].peak = sites[i].live;
	peak_at_snap = live;
}

static void add(void *p, size_t sz, uint32_t site)
{
	unsigned long i;
	if (nent >= TSIZE * 3 / 4) { tab_full++; return; }
	for (i = hp((uintptr_t)p); tab[i].p; i = (i + 1) & (TSIZE - 1)) ;
	tab[i].p = (uintptr_t)p; tab[i].sz = (uint32_t)sz; tab[i].site = site;
	nent++;
	sites[site].live += (int64_t)sz;
	live += (int64_t)sz;
	recorded++;
	if (live > peak) {
		peak = live;
		if (peak >= last_snap + STEP) { snapshot_peak(); last_snap = peak; }
	}
}

/* linear probing, backward-shift delete */
static void del(void *p)
{
	unsigned long i, j, k;
	if (!p) return;
	for (i = hp((uintptr_t)p); tab[i].p; i = (i + 1) & (TSIZE - 1))
		if (tab[i].p == (uintptr_t)p) break;
	if (!tab[i].p) return;	/* not recorded */
	sites[tab[i].site].live -= tab[i].sz;
	live -= tab[i].sz;
	nent--;
	for (j = i; ; ) {
		tab[i].p = 0;
		for (;;) {
			j = (j + 1) & (TSIZE - 1);
			if (!tab[j].p) return;
			k = hp(tab[j].p);
			/* k cyclically in (i, j]: the entry stays */
			if (i <= j ? (i < k && k <= j) : (i < k || k <= j)) continue;
			break;
		}
		tab[i] = tab[j];
		i = j;
	}
}

static void settle_maybe(void)
{
	long long t = now_ns();
	unsigned long i;
	if (t - last_settle_ns < 1000000000LL) return;
	last_settle_ns = t;
	for (i = 0; i < SSIZE; i++) if (sites[i].used || sites[i].live) sites[i].settled = sites[i].live;
	settled_total = live;
}

__attribute__((noinline)) static void record(void *p, size_t sz)
{
	void *fr[DEPTH + SKIP];
	int n;
	uint32_t s;
	if (!p || !ready) return;
	if (busy) { unrecorded++; return; }
	busy = 1;
	n = backtrace(fr, DEPTH + SKIP);
	n = n > SKIP ? n - SKIP : 0;
	lk();
	s = site_of(fr + SKIP, n);
	add(p, sz, s);
	if ((recorded & 4095) == 0) settle_maybe();
	ulk();
	busy = 0;
}

static void forget(void *p)
{
	if (!p || !ready) return;
	lk();
	del(p);
	ulk();
}

void *malloc(size_t n) { void *p = __libc_malloc(n); record(p, n); return p; }
void *calloc(size_t a, size_t b) { void *p = __libc_calloc(a, b); record(p, a * b); return p; }
void free(void *p) { forget(p); __libc_free(p); }
void *realloc(void *o, size_t n)
{
	void *p;
	if (!o) { p = __libc_malloc(n); record(p, n); return p; }
	if (n == 0) { forget(o); __libc_free(o); return NULL; }
	p = __libc_realloc(o, n);
	if (p) { forget(o); record(p, n); }
	return p;
}
void *memalign(size_t a, size_t n) { void *p = __libc_memalign(a, n); record(p, n); return p; }
void *aligned_alloc(size_t a, size_t n) { void *p = __libc_memalign(a, n); record(p, n); return p; }
int posix_memalign(void **out, size_t a, size_t n)
{
	void *p = __libc_memalign(a, n);
	if (!p) return ENOMEM;
	record(p, n);
	*out = p;
	return 0;
}

__attribute__((constructor)) static void init(void)
{
	void *warm[4];
	tab = mmap(NULL, TSIZE * sizeof(struct ent), PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
	sites = mmap(NULL, SSIZE * sizeof(struct site), PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
	if (tab == MAP_FAILED || sites == MAP_FAILED) return;
	busy = 1;
	backtrace(warm, 4);	/* loads the unwinder (it allocates) before recording */
	busy = 0;
	sites[0].used = 1;	/* the overflow site */
	last_settle_ns = now_ns();
	ready = 1;
}

__attribute__((destructor)) static void fini(void)
{
	const char *out = getenv("MPROF_OUT");
	char path[600], buf[4096];
	FILE *f, *m;
	unsigned long i;
	int j;
	size_t k;
	if (!ready) return;
	busy = 1;
	ready = 0;
	if (!out) out = "mprof.out";
	snprintf(path, sizeof(path), "%s.%d", out, (int)getpid());
	f = fopen(path, "w");
	if (!f) return;
	for (i = 0; i < SSIZE; i++) {
		struct site *s = &sites[i];
		if (!s->used || (s->peak <= 0 && s->settled <= 0)) continue;
		fprintf(f, "%lld %lld", (long long)s->peak, (long long)s->settled);
		for (j = 0; j < s->n; j++) fprintf(f, " %p", s->fr[j]);
		if (s->n == 0) fprintf(f, " 0x1");
		fputc('\n', f);
	}
	fclose(f);
	snprintf(path, sizeof(path), "%s.%d.summary", out, (int)getpid());
	f = fopen(path, "w");
	if (f) {
		fprintf(f, "peak %lld\npeak_at_snapshot %lld\nsettled %lld\nlive_at_exit %lld\nrecorded %lld\nunrecorded %lld\ntable_full %lld\nsites %lu\nsites_full %lld\n",
			(long long)peak, (long long)peak_at_snap, (long long)settled_total, (long long)live,
			recorded, unrecorded, tab_full, nsites, sites_full);
		fclose(f);
	}
	snprintf(path, sizeof(path), "%s.%d.maps", out, (int)getpid());
	m = fopen("/proc/self/maps", "r");
	f = fopen(path, "w");
	while (m && f && (k = fread(buf, 1, sizeof(buf), m)) > 0) fwrite(buf, 1, k, f);
	if (m) fclose(m);
	if (f) fclose(f);
}
