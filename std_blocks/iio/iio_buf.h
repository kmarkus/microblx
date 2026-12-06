/*
 * ubx/iio_buf, built into the iio module with ubx/iio
 * SPDX-License-Identifier: BSD-3-Clause
 */

#ifndef UBX_IIO_BUF_H
#define UBX_IIO_BUF_H

#include "ubx.h"
#include "types/iio_config.h"

int iio_buf_register(ubx_node_t *nd);
void iio_buf_unregister(ubx_node_t *nd);

/* defined in iio.c */
def_type_accessors_proto(iio_channel_config, struct ubx_iio_channel_config)

#endif /* UBX_IIO_BUF_H */
