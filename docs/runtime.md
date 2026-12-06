<div align="center">

**[microblx](../README.md) · [Install](../README.md#installing) · [Quickstart](../README.md#quickstart) · [Developing blocks](../README.md#developing-blocks) · [Composing systems](../README.md#composing-systems) · Runtime reconfiguration · [Standard blocks](../README.md#standard-blocks) · [Block reference](blocks.md) · [usc reference](usc.md)**

</div>

# Runtime reconfiguration

What can be changed while triggers are running, what can't, and the
constraints that must hold.

## What can change while running

| change                                   | how                                                           | requires      |
|------------------------------------------|---------------------------------------------------------------|---------------|
| connect/disconnect ports                 | `ubx.connect`, `ubx.disconnect`, D-Bus `Connect`/`Disconnect` | `ENABLE_URCU` (default) |
| trigger period                           | ptrig `period`, `period_ns`, `sched_deadline` ports           | -             |
| active trigger chain                     | `active_chain` port of `ubx/ptrig` and `ubx/trig`             | -             |
| start/stop a trigger                     | block state of the trigger (stops its whole chain)            | -             |
| start/stop blocks not in a running chain | block state                                                   | -             |

## What can't

- **configs**: blocks read them in `init`/`start` and cache pointers
  to the data, so setting a config of an active block would race
  with its `step`, and a growing set would move the buffer the block
  still uses. `ubx.set_config`/`ubx.config_set` raise an error and
  `ubx_config_assign` returns `EWRONG_STATE` for active blocks, and
  for configs read in `init` once the block is initialized. Stop the
  block (or its trigger), cleanup if the config is read in `init`,
  set it, init and start again (see [Blocks](blocks.md)). Values that
  must change at run time belong on an input port, like the ptrig
  `period`. Configs sharing a node config value can not be set at all.
  C code writing to config data directly is not checked.
  The exception is `loglevel`: lsdb-intf `SetConfig` (`ubx-dbus -c
  BLOCK:loglevel:N`) writes it in place, if it was set before init.
- **trigger chain contents**: stop the trigger first. To switch
  between known configurations, configure several chains and switch
  with the `active_chain` port.
- **stopping a block used by running blocks**: its `stop`/`cleanup`
  hooks would run concurrently with a `step` or port access.
  `ubx.block_tostate` returns `EWRONG_STATE` for
  - a block in the chain of a running trigger: stop the trigger first.
  - an iblock connected to a running block: disconnect it first.

  A block is *running* if it is active and owns a thread
  (`BLOCK_ATTR_ACTIVE`, e.g. ptrig or a luablock with `thread=1`), or
  is in the chain of a running trigger, also via nested chains. A
  passive trigger stepped only by the caller (e.g. `ubx-dbus -t`) is
  not running. `ubx.block_unload` refuses a block in the chain of any
  active trigger, as triggers cache their chains in `start`. Not
  detected: blocks stepped from another thread without a trigger chain
  (e.g. `ubx.block_step` in a threaded luablock), and the C API
  (`ubx_block_stop`).
- **adding, removing or resizing ports and configs**: resizing ports
  only in state `preinit` (enforced). Adding and removing ports and
  configs only in the life-cycle hooks, which the control thread
  runs: `preinit`, `init`, `start` and their counterparts `stop`,
  `cleanup`, `preexit`. Never in `step` (also not via luablock
  `exec_str`): `ubx.connect`, `ubx.disconnect` and
  `ubx.block_unload` walk the port lists of all blocks and could
  read a port while it is freed. Not checked.
- **connections without `ENABLE_URCU`**: only while the blocks
  involved are not running (see above). `ubx.connect`,
  `ubx.disconnect`, `ubx.port_clone_conn` and `ubx.block_unload` of
  an iblock refuse with "stop it first"; the C API is not checked.
  lsdb-intf `Read`/`Write` (`ubx-dbus -r/-w`) clone the port on first
  use, so they refuse a running block unless the port was used
  before it was started.

## Hot connect/disconnect

`ENABLE_URCU` is on by default and requires liburcu-bp >= 0.11
(`apt install liburcu-dev`; in Yocto `liburcu` from oe-core).
`-DENABLE_URCU=OFF` builds without it. libubx inlines LGPL-2.1 code
from liburcu (`_LGPL_SOURCE`) and must be rebuilt when liburcu is
updated. Blocks only call `ubx_*` functions and are not affected.
Check the build:

```sh
$ ubx-launch --version | grep urcu
  urcu:                yes
```

Port read/write then run in RCU read-side sections. A connect or
disconnect publishes a changed copy of the port's connection array
and frees the old one after a *grace period*, i.e. once no thread
can still be in a port access that saw the old one.

### Using ubx.lua: safe

`ubx.connect`, `ubx.disconnect` and everything built on them
(e.g. the D-Bus interface of `lsdb-intf`) handle the details:
the iblock of a new connection is started before it is connected,
and an iblock is disconnected before it is stopped and removed.
Connection introspection (`ubx.port_conns_totab`,
`ubx.build_conntab`) is safe against concurrent changes.

```sh
$ ubx-ilaunch -c /usr/local/share/ubx/examples/usc/threshold.usc
> ubx.disconnect(nd, "sin", "y", "thres", "in")   -- thres gets no more data
> ubx.connect(nd, "sin", "y", "thres", "in")      -- reconnect via a new ubx/lfrb
```

The same via D-Bus: `ubx-dbus -d sin:y:thres:in` and `ubx-dbus -x
sin:y:thres:in` (see [lsdb-intf](../std_blocks/lsdb-intf/README.md)).

### Using the C API: up to the author

`ubx_ports_connect`, `ubx_port_connect_in/out` and the
`*_disconnect*` counterparts only update the connection. The order
around them is up to the caller:

1. connect: create, init and **start** the iblock, then connect it.
2. disconnect: disconnect (returns after the grace period), then
   stop, clean up and remove the iblock.

Code that walks `port->in_interaction` or `port->out_interaction`
directly must do so between `ubx_rcu_read_lock()` and
`ubx_rcu_read_unlock()`, must not keep any pointer from the array
after the unlock, and must always reach the unlock: a section left
open blocks every later grace period, so all connects and
disconnects hang.

### Constraints

- **Non-RT threads only.** Connect and disconnect take a global
  mutex, allocate memory, and wait for a grace period (up to the
  longest port read/write in progress plus ~10 ms). Called from an
  RT block's `step` that is how long the step blocks.
- **iblock `read`/`write` must not block.** They run inside the read
  section, so a blocking one stalls every connect and disconnect of
  the process until it returns. `ubx/mqueue` with `blocking=1` fails
  to init with `ENABLE_URCU`.
- **Ports may change between steps.** Blocks must handle a port
  that becomes unconnected (`read_*` returns 0) or connected.
- **One control thread for creating and removing blocks.** The global
  mutex serializes connection changes from several threads, but
  block creation and removal (`ubx.block_create`, `ubx.block_rm`,
  ...) are not thread safe.
- **Threads should call `ubx_rcu_thread_init()`** at start, before
  the RT loop. Otherwise liburcu-bp registers the thread on its first
  port access, which allocates and can wait up to a grace period
  behind a non-RT writer (priority inversion). `ubx/ptrig` and
  `ubx/luablock` do this. No-op without `ENABLE_URCU`.
- Connecting from inside a read section, i.e. from an iblock's
  `read`/`write` hook or between `ubx_rcu_read_lock/unlock`, would
  deadlock on the grace period. The call fails with `EWRONG_STATE`
  instead.

## Cost

- **Per port read/write**: the inlined liburcu-bp read lock and
  unlock, i.e. a few loads and stores, no calls, no barriers, no
  locks, no syscalls. This requires `membarrier(2)`
  (`MEMBARRIER_CMD_PRIVATE_EXPEDITED`, Linux >= 4.14, not blocked by
  seccomp): without it liburcu-bp falls back to a full memory
  barrier in every read lock and unlock. Measured with an lfrb,
  write+read pair:

  | board                 | without urcu | with urcu | delta  |
  |-----------------------|--------------|-----------|--------|
  | BeagleBone (AM335x)   | 1431 ns      | ~1560 ns  | ~+8%   |
  | BeaglePlay (AM625)    | 464 ns       | 516 ns    | +11%   |
- **Per connect/disconnect**: liburcu-bp uses `membarrier(2)`, which
  interrupts (IPI) the CPUs that are running a thread of the process
  at that moment, i.e. an RT thread only while it is in a step.
  Measured on a BeaglePlay (AM625, PREEMPT_RT): at 10
  connects/disconnects per second, ~16 IPIs/s on the RT core with no
  measurable effect on step time or wakeup latency. At ~700 ops/s
  the average step time grew by ~6 us. Details:
  [design note](dev/008-urcu-runtime-reconfig.md).
