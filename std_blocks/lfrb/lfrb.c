/*
 * lfq: a lock-free ring buffer iblock
 */

#undef UBX_DEBUG

#include <stdio.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <errno.h>
#include <limits.h>
#include "ubx.h"
#include "lfq.h"

/*
 * bound for spinning on transiently empty/full queues. The window in
 * which a concurrent read/write holds an element is a few
 * instructions, so this is generous.
 */
#ifndef LFRB_SPIN_RETRIES
# define LFRB_SPIN_RETRIES	1000
#endif

char lfrb_meta[] =
	"{ doc='lock-free ring buffer, buffered in-process communication',"
	"  description=[[ This version is strongly typed and should be preferred."
	"                 This microblx iblock is based on the minimal liblfq library. ]],"
	"  version=0.1,"
	"  hard_real_time=true,"
	"}";

ubx_proto_config_t lfrb_config[] = {
	{ .name="type_name",         .type_name="char",     .min=1,         .doc="name of registered microblx type to transport" },
	{ .name="data_len",          .type_name="uint32_t",         .max=1, .doc="array length (multiplier) of data (default: 1)" },
	{ .name="buffer_len",        .type_name="uint32_t", .min=0, .max=1, .doc="max number of data elements the buffer shall hold" },
	{ .name="allow_partial",     .type_name="int",      .min=0, .max=1, .doc="allow msgs with len<data_len. def: 0 (no)" },
	{ .name="loglevel_overruns", .type_name="int",      .min=0, .max=1, .doc="loglevel for reporting overflows (default: NOTICE, -1 to disable)" },
	{ 0 },
};

ubx_proto_port_t lfrb_ports[] = {
	{ .name = "overruns", .out_type_name = "unsigned long", .doc = "Number of buffer overruns. Value is output only upon change." },
	{ 0 },
};

struct lfrb_block_info {
	const ubx_type_t *type;		/* type of contained elements */
	long data_len;			/* buffer size of each element */
	long buffer_len;		/* number of elements */

	int allow_partial;
	int loglevel_overruns;
	unsigned long overruns;		/* stats */
	ubx_port_t *p_overruns;

	/* elements whose enqueue failed, see orphan_push. Fills the
	 * former padding: on 64 bit the queues keep their offsets, a
	 * changed layout cost up to 19% spsc throughput */
	_Atomic(struct lfrb_elem *) orphans;

	lfq_t freeq;
	lfq_t usedq;
};

struct lfrb_elem {
	/* an orphan carries no data: share the header, a larger one
	 * shifts data and slowed memcpy on arm by up to 29% */
	union {
		long data_len;
		struct lfrb_elem *next;		/* orphan list link */
	};
	uint8_t data[0];
};

/*
 * An enqueue fails for good while a dequeuer of that queue is stalled
 * between its tail CAS and the slot release (lfq.c), e.g. a preempted
 * reader. Instead of leaking the element, push it to this list, which
 * cannot fail. The writer takes orphans before it steals from usedq,
 * so the pool keeps buffer_len elements.
 */
static void orphan_push(struct lfrb_block_info *inf, struct lfrb_elem *first,
			struct lfrb_elem *last)
{
	struct lfrb_elem *head = atomic_load_explicit(&inf->orphans, memory_order_relaxed);

	do {
		last->next = head;
	} while (!atomic_compare_exchange_weak_explicit(&inf->orphans, &head, first,
							memory_order_release,
							memory_order_relaxed));
}

/* take the whole list: a single-element pop would be prone to ABA.
 * A 2nd writer that looks before the rest is pushed back finds none
 * and overwrites the oldest sample instead (an overrun, no loss) */
static __attribute__((noinline, cold)) struct lfrb_elem *__orphan_pop(struct lfrb_block_info *inf)
{
	struct lfrb_elem *e, *last;

	e = atomic_exchange_explicit(&inf->orphans, NULL, memory_order_acquire);

	if (e != NULL && e->next != NULL) {
		for (last = e->next; last->next != NULL; last = last->next)
			;
		orphan_push(inf, e->next, last);
	}

	return e;
}

/* the writer polls this when freeq is empty, keep it cheap */
static inline struct lfrb_elem *orphan_pop(struct lfrb_block_info *inf)
{
	if (__builtin_expect(atomic_load_explicit(&inf->orphans, memory_order_relaxed) == NULL, 1))
		return NULL;

	return __orphan_pop(inf);
}

/* init */
int lfrb_init(ubx_block_t *i)
{
	int ret = -1;
	long len;
	unsigned long qcap;
	const int *ival;
	const uint32_t *val;
	const char *type_name;
	struct lfrb_block_info *inf;
	struct lfrb_elem *elem;

	i->private_data = calloc(1, sizeof(struct lfrb_block_info));

	if (i->private_data == NULL) {
		ubx_err(i, "failed to alloc lfrb_block_info");
		ret = EOUTOFMEM;
		goto out;
	}

	inf = (struct lfrb_block_info *)i->private_data;

	/* read loglevel_overruns */
	len = cfg_getptr_int(i, "loglevel_overruns", &ival);
	assert(len>=0);

	inf->loglevel_overruns = (len==0) ? UBX_LOGLEVEL_NOTICE : *ival;

	if (inf->loglevel_overruns < -1 || inf->loglevel_overruns > UBX_LOGLEVEL_DEBUG) {
		ubx_err(i, "EINVALID_CONFIG: loglevel_overruns:	%i",
			inf->loglevel_overruns);
		ret = EINVALID_CONFIG;
		goto out_free_priv_data;
	}

	/* read and check buffer_len config */
	len = cfg_getptr_uint32(i, "buffer_len", &val);
	assert(len>=0);

	inf->buffer_len = (len > 0) ? *val : 1;

	if (inf->buffer_len == 0) {
		ubx_err(i, "EINVALID_CONFIG: buffer_len=0");
		ret = EINVALID_CONFIG;
		goto out_free_priv_data;
	}

	/* read and check data_len config */
	len = cfg_getptr_uint32(i, "data_len", &val);
	if (len < 0)
		goto out_free_priv_data;

	inf->data_len = (len > 0) ? *val : 1;

	len = cfg_getptr_char(i, "type_name", &type_name);
	assert(len > 0);

	inf->type = ubx_type_get(i->nd, type_name);

	if (inf->type == NULL) {
		ubx_err(i, "EINVALID_CONFIG: unknown type %s", type_name);
		ret = EINVALID_CONFIG;
		goto out_free_priv_data;
	}

	/* initialize queues */
	ubx_debug(i, "%s: alloc ringbuf of %lu x %s [%lu]",
		  __func__, inf->buffer_len, type_name, inf->data_len);

	/* queues hold at most buffer_len elements, so a power of 2
	 * capacity (faster indexing) does not change the semantics.
	 * Beyond the largest one keep buffer_len (lfq_init fails) */
	qcap = 1;
	while (qcap < (unsigned long)inf->buffer_len && qcap <= ULONG_MAX / 2)
		qcap <<= 1;
	if (qcap < (unsigned long)inf->buffer_len)
		qcap = inf->buffer_len;

	/* free_queue */
	ret = lfq_init(&inf->freeq, qcap);

	if (ret != 0) {
		ubx_debug(i, "%s: lfq_init failed for freeq: %s",
			  __func__, strerror(-ret));
		ret = EOUTOFMEM;
		goto out_free_priv_data;
	}

	/* used_queue */
	ret = lfq_init(&inf->usedq, qcap);

	if (ret != 0) {
		ubx_debug(i, "%s: lfq_init failed for usedq: %s",
			  __func__, strerror(-ret));
		ret = EOUTOFMEM;
		goto out_free_freeq;
	}

	/* alloc elements and add them to freeq */
	for (int n=0; n<inf->buffer_len; n++) {
		elem = calloc(1, inf->data_len * inf->type->size + sizeof(struct lfrb_elem));

		if (elem==NULL) {
			ubx_debug(i, "%s: failed to alloc elem: %s",
				  __func__, strerror(-ret));
			ret = EOUTOFMEM;
			goto out_free_elem;
		}

		ret = lfq_enqueue(&inf->freeq, elem);

		if (ret != 0) {
			ubx_debug(i, "%s: failed to enqueue elem #%d in freeq: %s", __func__, n, strerror(-ret));
			free(elem);
			goto out_free_elem;
		}
	}

	/* read allow_partial */
	len = cfg_getptr_int(i, "allow_partial", &ival);
	assert(len>=0);
	inf->allow_partial = (len>0) ? *ival : 0;

	/* cache port ptrs */
	inf->p_overruns = ubx_port_get(i, "overruns");
	assert(inf->p_overruns);

	ret = 0;
	goto out;

out_free_elem:
	while(lfq_dequeue(&inf->freeq, (void**) &elem) != -ENODATA)
		free(elem);

	lfq_free(&inf->usedq);
out_free_freeq:
	lfq_free(&inf->freeq);

out_free_priv_data:
	free(i->private_data);
out:
	return ret;
}

/* cleanup */
void lfrb_cleanup(ubx_block_t *i)
{
	struct lfrb_block_info *inf;
	struct lfrb_elem *elem;

	inf = (struct lfrb_block_info *)i->private_data;

	while ((elem = orphan_pop(inf)) != NULL)
		free(elem);

	while(lfq_dequeue(&inf->usedq, (void**) &elem) != -ENODATA)
		free(elem);

	while(lfq_dequeue(&inf->freeq, (void**) &elem) != -ENODATA)
		free(elem);

	lfq_free(&inf->usedq);
	lfq_free(&inf->freeq);

	free(inf);
}

/* write */
void lfrb_write(ubx_block_t *i, const ubx_data_t *msg)
{
	int ret;
	long len;
	struct lfrb_block_info *inf;
	struct lfrb_elem *elem;

	inf = (struct lfrb_block_info *)i->private_data;

	if (inf->type != msg->type) {
		ubx_err(i, "invalid message type %s", msg->type->name);
		goto out;
	}

	if (inf->allow_partial) {
		if (msg->len > inf->data_len) {
			ubx_err(i, "msg array len too large: is: %lu, capacity: %lu",
				msg->len, inf->data_len);
			goto out;
		}
	} else {
		if (msg->len != inf->data_len) {
			ubx_err(i, "EINVALID_DATA_LEN: msg len %lu != data_len %lu",
				msg->len, inf->data_len);
			goto out;
		}
	}

	for (int retries = LFRB_SPIN_RETRIES; ; retries--) {
		ret = lfq_dequeue(&inf->freeq, (void**) &elem);

		if (ret == 0)
			break;

		elem = orphan_pop(inf);

		if (elem != NULL)
			break;

		/* freeq empty: steal the oldest used element */
		ret = lfq_dequeue(&inf->usedq, (void**) &elem);

		if (ret == 0) {
			inf->overruns++;

			write_ulong(inf->p_overruns, &inf->overruns);

			if (inf->loglevel_overruns >= 0)
				ubx_block_log(inf->loglevel_overruns, i, "buffer overrun: #%ld", inf->overruns);

			break;
		}

		if (retries <= 0) {
			/* both queues transiently empty: concurrent
			 * reads/writes hold all elements. Drop the
			 * sample rather than spinning forever. */
			inf->overruns++;

			write_ulong(inf->p_overruns, &inf->overruns);

			if (inf->loglevel_overruns >= 0)
				ubx_block_log(inf->loglevel_overruns, i,
					      "buffer overrun (sample dropped): #%ld",
					      inf->overruns);
			goto out;
		}
	}

	len = msg->len * inf->type->size;
	memcpy(elem->data, msg->data, len);
	elem->data_len = msg->len;

	ubx_debug(i, "%s: %s: copied %ld bytes into elem %p", __func__, i->name, len, elem);

	/* -ENOSPC can only be transient (usedq can hold all elements).
	 * It persists while a reader stalls in usedq */
	for (int retries = LFRB_SPIN_RETRIES; ; retries--) {
		ret = lfq_enqueue(&inf->usedq, elem);

		if (ret == 0)
			break;

		if (retries <= 0) {
			/* a dequeuer stalls in usedq: drop the sample */
			orphan_push(inf, elem, elem);
			inf->overruns++;

			write_ulong(inf->p_overruns, &inf->overruns);

			if (inf->loglevel_overruns >= 0)
				ubx_block_log(inf->loglevel_overruns, i,
					      "buffer overrun (sample dropped, usedq stalled): #%ld",
					      inf->overruns);
			break;
		}
	}

 out:
	return;
}

/* where to check whether the msg->data len is long enough? */
long lfrb_read(ubx_block_t *i, ubx_data_t *msg)
{
	int ret;
	unsigned long readlen, readsz;
	struct lfrb_block_info *inf;
	struct lfrb_elem *elem;

	inf = (struct lfrb_block_info *)i->private_data;

	if (inf->type != msg->type) {
		ubx_err(i, "%s: invalid message type %s", __func__, msg->type->name);
		return EINVALID_TYPE;
	}

	ret = lfq_dequeue(&inf->usedq, (void**) &elem);

	if (ret == -ENODATA) {
		return 0;
	} else if (ret != 0) {
		ubx_err(i, "%s: failed: %s", __func__, strerror(-ret));
		return ret;
	}
	
	if (msg->len < elem->data_len) {
		ubx_err(i, "%s: only copying %lu array elements of %lu",
			__func__, msg->len, elem->data_len);
	}

	readlen = MIN(msg->len, elem->data_len);
	readsz = inf->type->size * readlen;

	ubx_debug(i, "%s: %s: copying %ld bytes from elem %p", __func__, i->name, readsz, elem);

	memcpy(msg->data, elem->data, readsz);

	/* -ENOSPC can only be transient (freeq can hold all elements).
	 * It persists while a writer stalls in freeq (fan-in only) */
	for (int retries = LFRB_SPIN_RETRIES; ; retries--) {
		ret = lfq_enqueue(&inf->freeq, elem);

		if (ret == 0)
			break;

		if (retries <= 0) {
			orphan_push(inf, elem, elem);
			break;
		}
	}

	return readlen;
}

/* put everything together */
ubx_proto_block_t lfrb_comp = {
	.name = "ubx/lfrb",
	.type = BLOCK_TYPE_INTERACTION,
	.meta_data = lfrb_meta,
	.configs = lfrb_config,
	.ports = lfrb_ports,

	.init = lfrb_init,
	.cleanup = lfrb_cleanup,

	/* iops */
	.write = lfrb_write,
	.read = lfrb_read,
};

int lfrb_mod_init(ubx_node_t *nd)
{
	return ubx_block_register(nd, &lfrb_comp);
}

void lfrb_mod_cleanup(ubx_node_t *nd)
{
	ubx_block_unregister(nd, "ubx/lfrb");
}

UBX_MODULE_INIT(lfrb_mod_init)
UBX_MODULE_CLEANUP(lfrb_mod_cleanup)
UBX_MODULE_LICENSE_SPDX(BSD-3-Clause)
