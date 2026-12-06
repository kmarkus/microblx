/*
 * A locked, fifo interaction block
 * purpose is as a minimal iblock.
 *
 * Update 2020-06: this raw, typeless interface is not the recommended
 * approach to develop an iblock. The preferred way is to define the
 * configs 'type_name', 'data_len' and optionally 'buffer_len' and
 * carry out type checking in the iblock. Please refer to the
 * ubx/lfrb as a good example.
 */

#undef UBX_DEBUG

#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>
#include <string.h>

#include "ubx.h"

/* meta-data */
char fifometa[] =
	"{ doc='a FIFO buffered, in-process interaction.',"
	"  description=[[This FIFO interaction serves as an example interaction."
	"               It is simple and protected by a mutex, but does not"
	"               scale well to multiple reader/writers. For that"
	"               case, ubx/lfrb should be preferred.]],"
	"  realtime=false,"
	"}";

/* configuration */
ubx_proto_config_t fifo_config[] = {
	{ .name = "fifo_size", .type_name = "uint32_t", .max = 1, .doc = "size in bytes (default: 16)" },
	{ .name = "overrun_policy", .type_name = "uint32_t", .max = 1,
	  .doc = "on overrun: 1 drop the new data, 2 drop the oldest (default)" },
	{ 0 },
};

enum {
	DROP_NEW = 1,
	DROP_OLD = 2,
};

/* interaction private data */
struct fifo_block_info {
	uint8_t *buff;
	long size;		/* size in bytes */
	long rd;		/* read offset */
	long used;		/* bytes in the fifo */
	const ubx_type_t *type;	/* the type handled, set on first write */
	uint32_t overrun_policy;
	pthread_mutex_t mutex;
	unsigned long overruns;	/* stats */
};

/* init */
static int fifo_init(ubx_block_t *i)
{
	long len;
	const uint32_t *val;
	struct fifo_block_info *bbi;

	bbi = calloc(1, sizeof(struct fifo_block_info));
	if (bbi == NULL) {
		ubx_err(i, "failed to alloc fifo_block_info");
		return EOUTOFMEM;
	}

	len = cfg_getptr_uint32(i, "fifo_size", &val);
	bbi->size = (len > 0) ? *val : 16;

	len = cfg_getptr_uint32(i, "overrun_policy", &val);
	bbi->overrun_policy = (len > 0) ? *val : DROP_OLD;

	if (bbi->size == 0) {
		ubx_err(i, "invalid config fifo_size 0");
		goto out_free;
	}

	if (bbi->overrun_policy != DROP_NEW && bbi->overrun_policy != DROP_OLD) {
		ubx_err(i, "invalid overrun_policy %u", bbi->overrun_policy);
		goto out_free;
	}

	bbi->buff = malloc(bbi->size);
	if (bbi->buff == NULL) {
		ubx_err(i, "failed to allocate fifo");
		goto out_free;
	}

	pthread_mutex_init(&bbi->mutex, NULL);
	i->private_data = bbi;
	ubx_debug(i, "allocated fifo of size %ld", bbi->size);
	return 0;

 out_free:
	free(bbi);
	return EINVALID_CONFIG;
}

/* cleanup */
static void fifo_cleanup(ubx_block_t *i)
{
	struct fifo_block_info *bbi = i->private_data;

	pthread_mutex_destroy(&bbi->mutex);
	free(bbi->buff);
	free(bbi);
	i->private_data = NULL;
}

/* copy len bytes into the fifo at offset off, wrapping around */
static void ring_put(struct fifo_block_info *bbi, long off, const uint8_t *src, long len)
{
	long n = MIN(len, bbi->size - off);

	memcpy(&bbi->buff[off], src, n);
	memcpy(bbi->buff, &src[n], len - n);
}

/* copy len bytes out of the fifo from offset off, wrapping around */
static void ring_get(struct fifo_block_info *bbi, long off, uint8_t *dst, long len)
{
	long n = MIN(len, bbi->size - off);

	memcpy(dst, &bbi->buff[off], n);
	memcpy(&dst[n], bbi->buff, len - n);
}

/* write: store the whole msg or nothing */
static void fifo_write(ubx_block_t *i, const ubx_data_t *msg)
{
	long len, drop;
	struct fifo_block_info *bbi = i->private_data;

	len = data_size(msg);

	if (len <= 0)
		return;

	pthread_mutex_lock(&bbi->mutex);

	if (len > bbi->size) {
		ubx_err(i, "can't store %ld bytes of data in a %ld size buffer", len, bbi->size);
		goto out_unlock;
	}

	/* the type is fixed by the first write */
	if (bbi->type == NULL) {
		bbi->type = msg->type;
	} else if (msg->type != bbi->type) {
		ubx_err(i, "invalid write type '%s' (expected '%s')",
			get_typename(msg), bbi->type->name);
		goto out_unlock;
	}

	if (bbi->size - bbi->used < len) {
		bbi->overruns++;

		if (bbi->overrun_policy == DROP_NEW) {
			ubx_debug(i, "fifo overrun (#%lu), dropping new data", bbi->overruns);
			goto out_unlock;
		}

		/* drop the oldest whole elements to make room */
		drop = len - (bbi->size - bbi->used);
		drop = (drop + bbi->type->size - 1) / bbi->type->size * bbi->type->size;
		drop = MIN(drop, bbi->used);
		bbi->rd = (bbi->rd + drop) % bbi->size;
		bbi->used -= drop;
		ubx_debug(i, "fifo overrun (#%lu), dropped %ld old bytes", bbi->overruns, drop);
	}

	ring_put(bbi, (bbi->rd + bbi->used) % bbi->size, msg->data, len);
	bbi->used += len;

 out_unlock:
	pthread_mutex_unlock(&bbi->mutex);
}

/* read: as many whole elements as are available and fit into msg */
static long fifo_read(ubx_block_t *i, ubx_data_t *msg)
{
	long ret = 0, n, readsz;
	struct fifo_block_info *bbi = i->private_data;

	pthread_mutex_lock(&bbi->mutex);

	if (bbi->used == 0)
		goto out_unlock;

	if (msg->type != bbi->type) {
		ubx_err(i, "invalid read type '%s' (expected '%s')",
			get_typename(msg), bbi->type->name);
		ret = ETYPE_MISMATCH;
		goto out_unlock;
	}

	n = MIN(msg->len, bbi->used / (long)bbi->type->size);
	readsz = n * bbi->type->size;

	ring_get(bbi, bbi->rd, msg->data, readsz);
	bbi->rd = (bbi->rd + readsz) % bbi->size;
	bbi->used -= readsz;
	ret = n;

 out_unlock:
	pthread_mutex_unlock(&bbi->mutex);
	return ret;
}

/* put everything together */
ubx_proto_block_t fifo_comp = {
	.name = "ubx/simple_fifo",
	.type = BLOCK_TYPE_INTERACTION,
	.meta_data = fifometa,
	.configs = fifo_config,

	.init = fifo_init,
	.cleanup = fifo_cleanup,

	/* iops */
	.write = fifo_write,
	.read = fifo_read,
};

static int fifo_mod_init(ubx_node_t *nd)
{
	return ubx_block_register(nd, &fifo_comp);
}

static void fifo_mod_cleanup(ubx_node_t *nd)
{
	ubx_block_unregister(nd, "ubx/simple_fifo");
}

UBX_MODULE_INIT(fifo_mod_init)
UBX_MODULE_CLEANUP(fifo_mod_cleanup)
UBX_MODULE_LICENSE_SPDX(BSD-3-Clause)
