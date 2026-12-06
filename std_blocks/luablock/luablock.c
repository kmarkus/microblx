/*
 * A generic luajit based block.
 */

#undef UBX_DEBUG

/* CONFIG_PTHREAD_SETNAME and _GNU_SOURCE are defined by the build system
 * when pthread_setname_np() is available (see CMakeLists.txt). */

#include <lauxlib.h>
#include <lualib.h>
#include <lua.h>

#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>
#include <unistd.h>
#include <sys/eventfd.h>

#include "ubx.h"

#define EXEC_STR_BUFF_SIZE	(16 * 1024 * 1024)

ubx_proto_port_t lua_ports[] = {
	{ .name = "exec_str", .in_type_name = "char", .out_type_name = "int", .in_data_len = 16777216 },
	{ 0 }
};

ubx_proto_config_t lua_conf[] = {
	/* all read by preinit */
	{ .name = "lua_file", .type_name = "char", .attrs = CONFIG_ATTR_PREINIT },
	{ .name = "lua_str", .type_name = "char", .attrs = CONFIG_ATTR_PREINIT },
	{ .name = "thread", .type_name = "int", .max = 1, .attrs = CONFIG_ATTR_PREINIT, .doc = "if 1, spawn a self-triggering thread" },
	{ .name = "period", .type_name = "int", .max = 1, .attrs = CONFIG_ATTR_PREINIT, .doc = "thread period in msec (required if thread=1)" },
	{ .name = "loglevel", .type_name = "int" },
	{ 0 }
};

char luablock_meta[] =
	"{ doc='A generic luajit based block',"
	"  realtime=false,"
	"}";

/* wait up to 1s for thread to stop */
#define THREAD_STOP_TIMEOUT_US	50000
#define THREAD_STOP_RETRIES	20

struct luablock_info {
	struct ubx_node *ni;
	struct lua_State *L;
	ubx_data_t *exec_str_buff;

	/* optional self-triggering thread */
	int use_thread;
	int period_ms;
	pthread_t tid;
	pthread_mutex_t mutex;
	volatile int thread_running;
	int stop_fd;	/* eventfd, Lua global stop_fd, written on stop */
};

const char *predef_hooks =
	"function preinit(b) return true end\n"
	"function init(b) return true end\n"
	"function start(b) return true end\n"
	"function step(b) end\n"
	"function stop(b) end\n"
	"function cleanup(b) end\n"
	"function preexit(b) end\n";

/**
 * @brief: call a hook with fname.
 *
 * @param block (is passed on a first arg)
 * @param fname name of function to call
 * @param require_fun raise an error if function fname does not exist.
 * @param require_res if 1, require a boolean valued result.
 * @return -1 in case of error, 0 otherwise.
 */
int __call_hook(ubx_block_t *b, const char *fname, int require_fun, int require_res)
{
	int ret = 0;
	struct luablock_info *inf = (struct luablock_info *)b->private_data;
	int num_res = (require_res != 0) ? 1 : 0;
	int top = lua_gettop(inf->L);

	lua_getglobal(inf->L, fname);

	if (lua_isnil(inf->L, -1)) {
		lua_pop(inf->L, 1);
		if (require_fun)
			ubx_err(b, "%s: no (required) Lua function %s", b->name, fname);
		else
			goto out;
	}

	lua_pushlightuserdata(inf->L, (void *)b);

	if (lua_pcall(inf->L, 1, num_res, 0) != 0) {
		ubx_err(b, "calling fun %s: %s", fname, lua_tostring(inf->L, -1));
		ret = -1;
		goto out;
	}

	if (require_res) {
		if (!lua_isboolean(inf->L, -1)) {
			ubx_err(b, "%s: %s must return a bool but returned a %s",
				b->name, fname, lua_typename(inf->L, lua_type(inf->L, -1)));
			ret = -1;
			goto out;
		}
		ret = !(lua_toboolean(inf->L, -1)); /* back in C! */
	}
 out:
	/* drop error messages and results, they would fill the stack */
	lua_settop(inf->L, top);
	return ret;
}

/**
 * call_hook - call a Lua hook, mutex-protected if thread is active
 */
int call_hook(ubx_block_t *b, const char *fname, int require_fun, int require_res)
{
	int ret;
	struct luablock_info *inf = (struct luablock_info *)b->private_data;

	if (inf->use_thread) {
		pthread_mutex_lock(&inf->mutex);
		ret = __call_hook(b, fname, require_fun, require_res);
		pthread_mutex_unlock(&inf->mutex);
	} else {
		ret = __call_hook(b, fname, require_fun, require_res);
	}
	return ret;
}

/**
 * luablock_thread - self-triggering thread entry
 */
static void *luablock_thread(void *arg)
{
	ubx_block_t *b = (ubx_block_t *)arg;
	struct luablock_info *inf = (struct luablock_info *)b->private_data;
	struct ubx_timespec period;
	int ret;

	period.sec = inf->period_ms / 1000;
	period.nsec = (inf->period_ms % 1000) * NSEC_PER_USEC * 1000;

	ubx_rcu_thread_init();

	while (inf->thread_running) {
		ret = ubx_nanosleep(&period);
		if (ret) {
			ubx_err(b, "ubx_nanosleep failed: %s", strerror(ret));
			goto out;
		}

		if (!inf->thread_running)
			break;

		pthread_mutex_lock(&inf->mutex);
		__call_hook(b, "step", 0, 0);
		b->stat_num_steps++;
		pthread_mutex_unlock(&inf->mutex);
	}

out:
	pthread_exit(NULL);
}


/**
 * init_lua_state - initalize lua_State and execute lua_file.
 *
 * @param inf
 * @param lua_file
 *
 * @return 0 if Ok, -1 otherwise.
 */
int init_lua_state(struct ubx_block *b,
			  const char *lua_file,
			  const char *lua_str)
{
	int ret = -1;
	struct luablock_info *inf = (struct luablock_info *)b->private_data;

	inf->L = luaL_newstate();
	if (inf->L == NULL) {
		ubx_err(b, "failed to alloc lua_State");
		goto out;
	}

	luaL_openlibs(inf->L);

	ret = luaL_dostring(inf->L, predef_hooks);
	if (ret != 0) {
		ubx_err(b, "failed to predefine hooks");
		goto out;
	}

	if (lua_file) {
		ret = luaL_dofile(inf->L, lua_file);
		if (ret != 0) {
			ubx_err(b, "Failed to load lua_file '%s': %s\n", lua_file, lua_tostring(inf->L, -1));
			goto out;
		}
	}

	if (lua_str) {
		ret = luaL_dostring(inf->L, lua_str);
		if (ret != 0) {
			ubx_err(b, "Failed to load lua_str '%s': %s\n", lua_str, lua_tostring(inf->L, -1));
			goto out;
		}
	}

	ret = 0;
 out:
	if (ret != 0 && inf->L) {
		lua_close(inf->L);
		inf->L = NULL;
	}
	return ret;
}


/*
 * preinit: set up the lua_State, load lua_file/lua_str and run the
 * `preinit` hook. Done here (and not in init) so a Lua `preinit` hook
 * can extend the block interface (add ports/configs) based on the
 * static config, before the regular config is applied and `init` runs.
 */
int luablock_preinit(ubx_block_t *b)
{
	const char *lua_file = NULL;
	const char *lua_str = NULL;
	long len;

	int ret = -EOUTOFMEM;
	struct luablock_info *inf;

	inf = calloc(1, sizeof(struct luablock_info));
	if (inf == NULL)
		goto out;

	b->private_data = inf;
	inf->stop_fd = -1;

	len = cfg_getptr_char(b, "lua_file", &lua_file);
	if (len < 0)
		goto out_free1;

	lua_file = (len > 0) ? lua_file : NULL;

	len = cfg_getptr_char(b, "lua_str", &lua_str);
	if (len < 0)
		goto out_free1;

	lua_str = (len > 0) ? lua_str : NULL;

	/* thread config */
	const int *thread_cfg;
	len = cfg_getptr_int(b, "thread", &thread_cfg);
	if (len < 0)
		goto out_free1;

	inf->use_thread = (len > 0 && *thread_cfg == 1) ? 1 : 0;

	/* owns a thread: stopped first by ubx_node_clear, ubx.lua
	 * treats it as running while active */
	if (inf->use_thread)
		b->attrs |= BLOCK_ATTR_ACTIVE;
	else
		b->attrs &= ~BLOCK_ATTR_ACTIVE;

	if (inf->use_thread) {
		const int *period_cfg;
		len = cfg_getptr_int(b, "period", &period_cfg);
		if (len <= 0 || *period_cfg <= 0) {
			ubx_err(b, "thread=1 requires a positive period (msec)");
			ret = -EINVALID_CONFIG;
			goto out_free1;
		}
		inf->period_ms = *period_cfg;

		inf->stop_fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
		if (inf->stop_fd < 0) {
			ubx_err(b, "eventfd failed: %s", strerror(errno));
			goto out_free1;
		}
		pthread_mutex_init(&inf->mutex, NULL);
	}

	inf->exec_str_buff = ubx_data_alloc(b->nd, "char", EXEC_STR_BUFF_SIZE);
	if (inf->exec_str_buff == NULL) {
		ubx_err(b, "failed to allocate exec_str buffer");
		goto out_free1;
	}

	if (init_lua_state(b, lua_file, lua_str) != 0)
		goto out_free2;

	/* a step that blocks (e.g. in an event loop) must wake on it */
	if (inf->use_thread) {
		lua_pushinteger(inf->L, inf->stop_fd);
		lua_setglobal(inf->L, "stop_fd");
	}

	ret = call_hook(b, "preinit", 0, 1);
	if (ret != 0)
		goto out_free2;

	/* Ok! */
	ret = 0;
	goto out;

 out_free2:
	if (inf->L) {
		lua_close(inf->L);
		inf->L = NULL;
	}
	ubx_data_free(inf->exec_str_buff);
 out_free1:
	if (inf->use_thread && inf->stop_fd >= 0) {
		pthread_mutex_destroy(&inf->mutex);
		close(inf->stop_fd);
	}
	free(inf);
	b->private_data = NULL;
 out:
	return ret;
}

int luablock_init(ubx_block_t *b)
{
	return call_hook(b, "init", 0, 1);
}

int luablock_start(ubx_block_t *b)
{
	int ret;
	struct luablock_info *inf = (struct luablock_info *)b->private_data;

	ret = call_hook(b, "start", 0, 1);
	if (ret != 0)
		return ret;

	if (inf->use_thread) {
		inf->thread_running = 1;
		ret = pthread_create(&inf->tid, NULL, luablock_thread, b);
		if (ret != 0) {
			ubx_err(b, "pthread_create failed: %s", strerror(ret));
			inf->thread_running = 0;
			return -1;
		}
#ifdef CONFIG_PTHREAD_SETNAME
		/* the kernel limits names to 15 chars, setname fails on longer */
		char tname[16];
		snprintf(tname, sizeof(tname), "%.15s", b->name);
		if (pthread_setname_np(inf->tid, tname))
			ubx_err(b, "failed to set thread name to %s", tname);
#endif
		ubx_info(b, "started self-trigger thread, period %d ms", inf->period_ms);
	}

	return 0;
}

/**
 * luablock_step - execute lua string and call step hook
 *
 * @param b
 */
void luablock_step(ubx_block_t *b)
{
	int len = 0, ret;
	struct luablock_info *inf = (struct luablock_info *)b->private_data;

	if (inf->use_thread)
		pthread_mutex_lock(&inf->mutex);

	/* any lua code to execute */
	ubx_port_t *p_exec_str = ubx_port_get(b, "exec_str");

	len = __port_read(p_exec_str, inf->exec_str_buff);
	if (len > 0) {
		int top = lua_gettop(inf->L);

		ret = luaL_dostring(inf->L, inf->exec_str_buff->data);
		if (ret != 0)
			ubx_err(b, "Failed to exec_str: %s", lua_tostring(inf->L, -1));
		lua_settop(inf->L, top);
		if (ret != 0)
			goto out;
	}
	__call_hook(b, "step", 0, 0);
 out:
	/* re-fetch: exec_str could have triggered a port add/rm, invalidating p_exec_str */
	if (len > 0) {
		p_exec_str = ubx_port_get(b, "exec_str");
		write_int(p_exec_str, &ret);
	}

	if (inf->use_thread)
		pthread_mutex_unlock(&inf->mutex);
}

void luablock_stop(ubx_block_t *b)
{
	struct luablock_info *inf = (struct luablock_info *)b->private_data;

	if (inf->use_thread && inf->thread_running) {
		eventfd_t cnt;

		inf->thread_running = 0;
		eventfd_write(inf->stop_fd, 1);
		pthread_join(inf->tid, NULL);
		eventfd_read(inf->stop_fd, &cnt);
		ubx_info(b, "self-trigger thread stopped");
	}

	call_hook(b, "stop", 0, 0);
}

void luablock_cleanup(ubx_block_t *b)
{
	call_hook(b, "cleanup", 0, 0);
}

/*
 * preexit: run the `preexit` hook and tear down the lua_State and
 * everything allocated in preinit (counterpart of luablock_preinit).
 */
void luablock_preexit(ubx_block_t *b)
{
	struct luablock_info *inf = (struct luablock_info *)b->private_data;

	call_hook(b, "preexit", 0, 0);
	lua_close(inf->L);

	if (inf->use_thread) {
		pthread_mutex_destroy(&inf->mutex);
		close(inf->stop_fd);
	}

	ubx_data_free(inf->exec_str_buff);
	free(b->private_data);
}


/* put everything together */
ubx_proto_block_t lua_comp = {
	.name = "ubx/luablock",
	.type = BLOCK_TYPE_COMPUTATION,
	.meta_data = luablock_meta,
	.configs = lua_conf,
	.ports = lua_ports,

	/* ops */
	.preinit = luablock_preinit,
	.init = luablock_init,
	.start = luablock_start,
	.step = luablock_step,
	.stop = luablock_stop,
	.cleanup = luablock_cleanup,
	.preexit = luablock_preexit,
};

int lua_init(ubx_node_t *nd)
{
	return ubx_block_register(nd, &lua_comp);
}

void lua_cleanup(ubx_node_t *nd)
{
	ubx_block_unregister(nd, "ubx/luablock");
}

UBX_MODULE_INIT(lua_init)
UBX_MODULE_CLEANUP(lua_cleanup)
UBX_MODULE_LICENSE_SPDX(BSD-3-Clause)
