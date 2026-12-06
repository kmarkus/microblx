/*
 * lfrb pool conservation test: stalls threads inside the lfq critical
 * window (after a successful CAS, before the slot is released) and
 * checks that no element is lost or shared.
 *
 *  test-lfrb			deterministic stall cases + stress runs
 *  test-lfrb -d <sec>		duration of each stress run (default 1)
 *
 * SPDX-License-Identifier: BSD-3-Clause
 */

#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdbool.h>
#include <inttypes.h>
#include <stdatomic.h>
#include <pthread.h>
#include <unistd.h>
#include <time.h>

/* stall after every successful CAS in lfq.c and lfrb.c */
static _Thread_local long stall_ns;		/* one shot */
static _Thread_local unsigned int stall_rnd;	/* random stalls if != 0 */
static void stall_hook(void);

#ifdef __clang__
# define cas_weak(obj, exp, des, succ, fail) \
	__c11_atomic_compare_exchange_weak(obj, exp, des, succ, fail)
#else
# define cas_weak(obj, exp, des, succ, fail) \
	__atomic_compare_exchange_n(obj, exp, des, 1, succ, fail)
#endif

#undef atomic_compare_exchange_weak_explicit
#define atomic_compare_exchange_weak_explicit(obj, exp, des, succ, fail)	\
	({									\
		bool __r = cas_weak((obj), (exp), (des), (succ), (fail));	\
		if (__r)							\
			stall_hook();						\
		__r;								\
	})

/* few retries make the stalls hit the failure paths */
#define LFRB_SPIN_RETRIES 8

#include "lfq.c"
#include "lfrb.c"

#define DATA_LEN	8

static void sleep_ns(long ns)
{
	struct timespec ts = { ns / NSEC_PER_SEC, ns % NSEC_PER_SEC };

	nanosleep(&ts, NULL);
}

static atomic_bool stalled;	/* the one shot stall has begun */

static void stall_hook(void)
{
	if (stall_ns) {
		long ns = stall_ns;

		stall_ns = 0;
		atomic_store(&stalled, true);
		sleep_ns(ns);
	} else if (stall_rnd) {
		unsigned int r = rand_r(&stall_rnd);

		if (r % 64 == 0)
			sleep_ns(r % 50000);
		else if (r % 8 == 0)
			sched_yield();
	}
}

static int fails;

#define CHECK(cond, ...)						\
	do {								\
		if (!(cond)) {						\
			printf("FAIL %s:%d: ", __func__, __LINE__);	\
			printf(__VA_ARGS__);				\
			printf("\n");					\
			fails++;					\
		}							\
	} while (0)

static ubx_node_t nd;

static void cfg_set(ubx_block_t *b, const char *name, const void *val, long len)
{
	ubx_data_t *d = ubx_config_get_data(b, name);

	ubx_data_resize(d, len);
	memcpy(d->data, val, len * d->type->size);
}

static ubx_block_t *lfrb_new(const char *name, uint32_t buffer_len)
{
	uint32_t dlen = DATA_LEN;
	int ll = -1;
	ubx_block_t *b = ubx_block_create(&nd, "ubx/lfrb", name);

	if (b == NULL)
		return NULL;

	cfg_set(b, "type_name", "uint64_t", strlen("uint64_t") + 1);
	cfg_set(b, "buffer_len", &buffer_len, 1);
	cfg_set(b, "data_len", &dlen, 1);
	cfg_set(b, "loglevel_overruns", &ll, 1);

	if (ubx_block_init(b) != 0 || ubx_block_start(b) != 0)
		return NULL;

	return b;
}

static void lfrb_del(ubx_block_t *b)
{
	ubx_block_stop(b);
	ubx_block_cleanup(b);
	ubx_block_rm(&nd, b->name);
}

/* all elements must be in exactly one place: freeq, usedq or orphans.
 * Moves them all back to freeq, so call it only when quiescent */
static void check_pool(ubx_block_t *b, const char *ctx)
{
	struct lfrb_block_info *inf = b->private_data;
	struct lfrb_elem *e, *all[inf->buffer_len + 1];
	long n = 0;

	while (n <= inf->buffer_len && lfq_dequeue(&inf->freeq, (void **)&e) == 0)
		all[n++] = e;
	while (n <= inf->buffer_len && lfq_dequeue(&inf->usedq, (void **)&e) == 0)
		all[n++] = e;
	while (n <= inf->buffer_len && (e = orphan_pop(inf)) != NULL)
		all[n++] = e;

	CHECK(n == inf->buffer_len, "%s: pool holds %ld of %ld elements",
	      ctx, n, inf->buffer_len);

	for (long i = 0; i < n; i++)
		for (long j = i + 1; j < n; j++)
			CHECK(all[i] != all[j], "%s: element %p twice", ctx, (void *)all[i]);

	for (long i = 0; i < n; i++)
		lfq_enqueue(&inf->freeq, all[i]);
}

static void put(ubx_block_t *b, uint64_t v)
{
	uint64_t buf[DATA_LEN];
	ubx_data_t d = { .type = ubx_type_get(&nd, "uint64_t"), .len = DATA_LEN, .data = buf };

	for (int i = 0; i < DATA_LEN; i++)
		buf[i] = v;

	lfrb_write(b, &d);
}

/* returns 0 if empty, -1 if torn, else 1 and *v */
static int get(ubx_block_t *b, uint64_t *v)
{
	uint64_t buf[DATA_LEN];
	ubx_data_t d = { .type = ubx_type_get(&nd, "uint64_t"), .len = DATA_LEN, .data = buf };

	if (lfrb_read(b, &d) <= 0)
		return 0;

	for (int i = 1; i < DATA_LEN; i++)
		if (buf[i] != buf[0])
			return -1;
	*v = buf[0];
	return 1;
}

/*
 * deterministic cases. buffer_len 2: the reader (or a 2nd writer)
 * stalls holding queue slot 0, the main thread then needs that slot.
 */
static ubx_block_t *cur;

static void *stalled_read(void *arg)
{
	uint64_t v;

	(void)arg;
	stall_ns = 200000000L;
	get(cur, &v);
	return NULL;
}

static void *stalled_write(void *arg)
{
	(void)arg;
	stall_ns = 200000000L;
	put(cur, 99);
	return NULL;
}

/* write enqueue fails: a reader stalls in its usedq dequeue */
static void test_stalled_reader(void)
{
	pthread_t t;
	uint64_t v;
	struct lfrb_block_info *inf;

	cur = lfrb_new("stalled_reader", 2);
	inf = cur->private_data;

	put(cur, 1);
	put(cur, 2);
	atomic_store(&stalled, false);
	pthread_create(&t, NULL, stalled_read, NULL);
	while (!atomic_load(&stalled))
		sched_yield();
	put(cur, 3);	/* steals 2, can not enqueue it: orphan */
	CHECK(atomic_load(&inf->orphans) != NULL, "write did not hit the stall");
	pthread_join(t, NULL);

	/* full capacity again: 2 writes, 2 reads in order */
	put(cur, 4);
	put(cur, 5);
	CHECK(get(cur, &v) == 1 && v == 4, "read %" PRIu64 ", expected 4", v);
	CHECK(get(cur, &v) == 1 && v == 5, "read %" PRIu64 ", expected 5", v);
	CHECK(get(cur, &v) == 0, "buffer not empty");
	check_pool(cur, __func__);
	lfrb_del(cur);
}

/* read enqueue fails: a 2nd writer stalls in its freeq dequeue */
static void test_stalled_writer(void)
{
	pthread_t t;
	uint64_t v = 0;
	struct lfrb_block_info *inf;

	cur = lfrb_new("stalled_writer", 2);
	inf = cur->private_data;

	atomic_store(&stalled, false);
	pthread_create(&t, NULL, stalled_write, NULL);
	while (!atomic_load(&stalled))
		sched_yield();
	put(cur, 1);
	CHECK(get(cur, &v) == 1 && v == 1, "read %" PRIu64 ", expected 1", v);
	CHECK(atomic_load(&inf->orphans) != NULL, "read did not hit the stall");
	pthread_join(t, NULL);

	CHECK(get(cur, &v) == 1 && v == 99, "read %" PRIu64 ", expected 99", v);
	put(cur, 2);
	put(cur, 3);
	CHECK(get(cur, &v) == 1 && v == 2, "read %" PRIu64 ", expected 2", v);
	CHECK(get(cur, &v) == 1 && v == 3, "read %" PRIu64 ", expected 3", v);
	check_pool(cur, __func__);
	lfrb_del(cur);
}

/*
 * stress: writers and readers with random stalls. Values are
 * (writer << 48 | seq), every element holds DATA_LEN copies, so an
 * element owned by two threads at once shows as a torn read.
 */
static atomic_bool stop;
static atomic_long torn, reads, writes, orphan_seen;
static int n_writers, n_readers;

static void *stress_writer(void *arg)
{
	uint64_t id = (uintptr_t)arg, seq = 0;

	stall_rnd = id + 1;
	while (!atomic_load(&stop)) {
		put(cur, id << 48 | ++seq);
		atomic_fetch_add(&writes, 1);
	}
	return NULL;
}

static void *stress_reader(void *arg)
{
	uint64_t v, last[16] = { 0 };
	int r;

	stall_rnd = (uintptr_t)arg + 1000;
	while (!atomic_load(&stop)) {
		r = get(cur, &v);
		if (r < 0) {
			atomic_fetch_add(&torn, 1);
		} else if (r > 0) {
			atomic_fetch_add(&reads, 1);
			/* one reader sees each writer's values in order */
			if (n_readers == 1 && (v >> 48) < 16) {
				if ((v & 0xffffffffffff) <= last[v >> 48])
					atomic_fetch_add(&torn, 1);
				last[v >> 48] = v & 0xffffffffffff;
			}
		}
	}
	return NULL;
}

static void stress(int writers, int readers, uint32_t buffer_len, double secs)
{
	pthread_t t[32];
	int n = 0;
	char name[64];
	struct lfrb_block_info *inf;
	double end;
	struct timespec ts;

	snprintf(name, sizeof(name), "stress_%dw%dr_b%u", writers, readers, buffer_len);
	cur = lfrb_new(name, buffer_len);
	inf = cur->private_data;
	n_writers = writers;
	n_readers = readers;
	atomic_store(&stop, false);
	atomic_store(&torn, 0);
	atomic_store(&reads, 0);
	atomic_store(&writes, 0);
	atomic_store(&orphan_seen, 0);

	for (int i = 0; i < readers; i++)
		pthread_create(&t[n++], NULL, stress_reader, (void *)(uintptr_t)i);
	for (int i = 0; i < writers; i++)
		pthread_create(&t[n++], NULL, stress_writer, (void *)(uintptr_t)i);

	clock_gettime(CLOCK_MONOTONIC, &ts);
	end = ts.tv_sec + ts.tv_nsec / 1e9 + secs;
	do {
		sleep_ns(100000L);
		if (atomic_load(&inf->orphans) != NULL)
			atomic_fetch_add(&orphan_seen, 1);
		clock_gettime(CLOCK_MONOTONIC, &ts);
	} while (ts.tv_sec + ts.tv_nsec / 1e9 < end);

	atomic_store(&stop, true);
	for (int i = 0; i < n; i++)
		pthread_join(t[i], NULL);

	CHECK(atomic_load(&torn) == 0, "%s: %ld torn or reordered reads", name, atomic_load(&torn));
	CHECK(atomic_load(&reads) > 0, "%s: no reads", name);
	check_pool(cur, name);
	printf("%s: %ld writes, %ld reads, %lu overruns, orphans seen %ld\n",
	       name, atomic_load(&writes), atomic_load(&reads),
	       inf->overruns, atomic_load(&orphan_seen));
	lfrb_del(cur);
}

int main(int argc, char **argv)
{
	double secs = 1;
	int opt;

	while ((opt = getopt(argc, argv, "d:")) != -1) {
		if (opt == 'd') {
			secs = atof(optarg);
		} else {
			fprintf(stderr, "usage: %s [-d seconds]\n", argv[0]);
			return 1;
		}
	}

	ubx_node_init(&nd, "test-lfrb", 0);
	nd.loglevel = UBX_LOGLEVEL_ERR;

	if (ubx_module_load(&nd, UBX_MOD_DIR "/stdtypes.so") != 0 ||
	    lfrb_mod_init(&nd) != 0) {
		printf("FAIL: node setup\n");
		return 1;
	}

	test_stalled_reader();
	test_stalled_writer();

	stress(1, 1, 2, secs);
	stress(1, 1, 8, secs);
	stress(2, 1, 4, secs);
	stress(4, 2, 4, secs);
	stress(1, 3, 4, secs);

	lfrb_mod_cleanup(&nd);
	ubx_node_rm(&nd);

	printf("%s\n", fails ? "FAIL" : "PASS");
	return fails ? 1 : 0;
}
