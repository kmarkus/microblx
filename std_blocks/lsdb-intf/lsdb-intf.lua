local ubx   = require("ubx")
local ffi   = require("ffi")
local utils = require("utils")
local bd    = require("blockdiagram")
local fmt   = string.format

local _lsdb_ok, lsdb = pcall(require, "lsdbus")
local _err_ok,  err  = pcall(require, "lsdbus.error")

local _missing_deps = {}
if not _lsdb_ok then _missing_deps[#_missing_deps+1] = "lsdbus" end
if not _err_ok  then _missing_deps[#_missing_deps+1] = "lsdbus.error" end

local EPOLLIN = 1
local USEC_INFINITY = 0xffffffffffffffffULL	-- sd-event: no timeout

local SERVICE =	"org.ubx.%s"
local RECONNECT_MS = 5000	-- default retry interval after a lost connection
local POLLIN = 1

ffi.cdef [[
struct lsdb_intf_pollfd { int fd; short events; short revents; };
int poll(struct lsdb_intf_pollfd *fds, unsigned long nfds, int timeout);
]]

local _prefix = ubx.get_prefix()
local PLUGIN_DIR = _prefix .. "/share/ubx/lsdb-intf.d"

-- helpers

-- declare types of modules loaded since start (e.g. by a USC or by
-- another Lua state) in this Lua state's ffi
local function load_types(vt) ubx.ffi_load_types(vt.nd) end

local function check_block(vt, name)
   load_types(vt)
   local b = ubx.block_get(vt.nd, name)
   if b == nil then
      lsdb.throw(err.INVALID_ARGS, "invalid block '%s'", name)
   end
   return b
end

local function check_config(vt, bname, cname)
   local b = check_block(vt, bname)
   local c = ubx.block_config_get(b, cname)
   if c == nil then
      lsdb.throw(err.INVALID_ARGS, "invalid config '%s' for block '%s'", cname, bname)
   end
   return c, b
end

-- the handlers run in the lsdb-intf block's own thread with its
-- luablock mutex held: stepping, stopping or removing that block from
-- here deadlocks
local function check_not_self(vt, name)
   if name == vt.blkname then
      lsdb.throw(err.INVALID_ARGS, "operation not allowed on the lsdb-intf block '%s'", name)
   end
end

--- Methods
local function load_module(vt, module)
   vt.nd:load_module(module)
   vt:emitPropertiesChanged("CBlockTypes", "IBlockTypes", "Modules")
end

-- a list of port_clone_conn ports
-- these are cleared in remove_block when blocks are removed
local wpccs = {}
local rppcs = {}

-- plugin registry: module_name → { vt=vtable, mod=module_table }
local plugins_reg = {}

-- context passed to plugin setup(); populated in start() once vt exists
local ctx

-- bus connection and org.ubx.node vtable; set in start(), used by step/stop and plugins
local bus, vt, ndname, stop_src, stopping
-- the D-Bus connection is gone, step reconnects every reconnect_ms
local bus_lost
local reconnect_ms = RECONNECT_MS
local reconnect_warned
-- non-builtin plugins in load order, reloaded after a reconnect
local plugin_order = {}

local function vt_errhdl(e, bt, ctx)
   local estr = tostring(e)
   if lsdb.parse_err(estr) then error(estr) end
   ubx.err(vt.nd, "lsdb-intf", "%s '%s': %s\n%s", ctx.type, ctx.name, estr, bt)
   error(err.FAILED .. "|" .. estr)
end

-- notify subscribers of changed block instances or connections
local function emit_blocks_changed(vt)
   vt:emitPropertiesChanged("CBlocks", "Connections")
end

local function create_block(vt,	type, name, conf)
   ubx.block_create(vt.nd, type, name, conf)
   emit_blocks_changed(vt)
end

-- drop cached port clones that are connected to iblock ibname
local function drop_pccs_of(ibname)
   for _, cache in ipairs{ wpccs, rppcs } do
      for _, ports in pairs(cache) do
	 for pn, pcc in pairs(ports) do
	    local c = ubx.port_conns_totab(pcc)
	    for _, n in ipairs(c.incoming) do if n == ibname then ports[pn] = nil end end
	    for _, n in ipairs(c.outgoing) do if n == ibname then ports[pn] = nil end end
	 end
      end
   end
end

-- names of the iblocks connecting the cached port clones of block name
local function pcc_iblocks_of(name)
   local res = {}
   for _, cache in ipairs{ wpccs, rppcs } do
      for _, pcc in pairs(cache[name] or {}) do
	 local c = ubx.port_conns_totab(pcc)
	 for _, n in ipairs(c.incoming) do res[#res+1] = n end
	 for _, n in ipairs(c.outgoing) do res[#res+1] = n end
      end
   end
   return res
end

-- remove a block along with the iblocks of its cached port clones
local function unload_block(vt, name)
   local b = ubx.block_get(vt.nd, name)
   local pcc_ibs = pcc_iblocks_of(name)
   wpccs[name] = nil
   rppcs[name] = nil
   if ubx.is_iblock(b) then drop_pccs_of(name) end
   ubx.block_unload(vt.nd, name)

   for _, ib in ipairs(pcc_ibs) do
      if ubx.ubx.ubx_block_get(vt.nd, ib) ~= nil then ubx.block_unload(vt.nd, ib) end
   end
end

local function remove_block(vt, name)
   check_not_self(vt, name)
   unload_block(vt, name)
   emit_blocks_changed(vt)
end

local VALID_STATES = { preinit=true, inactive=true, active=true }

local function switch_state(vt, name, state)
   check_not_self(vt, name)
   if not VALID_STATES[state] then
      lsdb.throw(err.INVALID_ARGS, "invalid state '%s'", state)
   end
   local b = check_block(vt, name)
   if ubx.block_tostate(b, state) ~= 0 then
      lsdb.throw(err.FAILED, "failed to switch block '%s' to state '%s' (now '%s')",
		 name, state, b:get_block_state())
   end
   emit_blocks_changed(vt)
end

local function trigger_blocks(vt, blocks)
   for _,name in ipairs(blocks) do
      check_not_self(vt, name)
      local b = check_block(vt, name)
      -- a second, concurrent step would race the thread stepping it
      if ubx.block_istrigger(b) and ubx.block_isactive(b) then
	 lsdb.throw(err.INVALID_ARGS, "trigger '%s' runs its own thread, can not trigger it", name)
      end
      local tb = ubx.block_triggered_by(vt.nd, b)
      if tb then
	 lsdb.throw(err.INVALID_ARGS, "block '%s' is triggered by active block '%s'", name, tb)
      end
      if b:do_step() ~= 0 then
	 lsdb.throw(err.FAILED, "failed to trigger block '%s'", name)
      end
   end
end

local function connect(vt, srcbn, srcpn, tgtbn, tgtpn, ibtype, ibconfig)
   srcbn = srcbn ~= "" and srcbn or nil
   srcpn = srcpn ~= "" and srcpn or nil
   tgtbn = tgtbn ~= "" and tgtbn or nil
   tgtpn = tgtpn ~= "" and tgtpn or nil
   ibtype = ibtype ~= "" and ibtype or nil
   if ibconfig == "" or ibconfig == false then ibconfig = nil end
   if ibconfig ~= nil and type(ibconfig) ~= 'table' then
      lsdb.throw(err.INVALID_ARGS, "ibconfig must be a table, got %s", type(ibconfig))
   end

   local ok, e = ubx.connect(vt.nd, srcbn, srcpn, tgtbn, tgtpn, ibtype, ibconfig)
   if not ok then lsdb.throw(err.FAILED, "%s", e) end
   vt:emitPropertiesChanged("Connections")
end

local function disconnect(vt, srcbn, srcpn, tgtbn, tgtpn)
   srcpn = srcpn ~= "" and srcpn or nil
   tgtpn = tgtpn ~= "" and tgtpn or nil
   local ok, e = ubx.disconnect(vt.nd, srcbn, srcpn, tgtbn, tgtpn)
   if not ok then lsdb.throw(err.FAILED, "%s", e) end
   emit_blocks_changed(vt)
end

local function set_config(vt, block, config, value)
   local function resolve_blkref(v, t, k)
      if type(v) ~= 'string' then return end
      local bn = string.match(v, ".*#([%w_%-%/]+)")
      if bn then
	 local ptr = ubx.block_get(vt.nd, bn)
	 if ptr then
	    t[k] = ptr
	 else
	    error("invalid block reference: "..v)
	 end
      end
   end

   if type(value) == 'table' then
      utils.maptree(resolve_blkref, value)
   end

   local c, b = check_config(vt, block, config)

   local state = b:get_block_state()

   -- init points b->loglevel at the config data and blocks read it on
   -- every log call, so it may change while active. write in place
   -- after init: a resize could move the data under that pointer
   if config == 'loglevel' and state ~= 'preinit' then
      if b.loglevel == nil then
	 lsdb.throw(err.FAILED, "loglevel of '%s' was not set before init", block)
      end
      -- the state checks are skipped on purpose, the shared one is not
      if c.value.refcnt > 0 then
	 lsdb.throw(err.FAILED, "%s.%s %s", block, config, ffi.string(ubx.ubx.cfg_settable_why(c)))
      end
      ubx.data_set(c.value, value, false)
      return
   end

   local why = ubx.ubx.cfg_settable_why(c)
   if why ~= nil then
      lsdb.throw(err.FAILED, "%s.%s %s", block, config, ffi.string(why))
   end

   ubx.config_set(c, value)
end

local function get_config(vt, block, config)
   local c = check_config(vt, block, config)
   return lsdb.tovariant(c:tolua())
end

local function load_usc_json(vt, str)
   local sys = bd.load_str(str, 'json')
   sys:launch({ nd = vt.nd })
   vt:emitAllPropertiesChanged()
end

-- params: optional table of model parameters name=value (see bd.param)
local function load_usc_lua(vt, str, params)
   local sys, _, warnings = bd.with_params(params or {}, function()
      return bd.load_str(str, 'lua')
   end)
   for _,w in ipairs(warnings) do ubx.warn(vt.nd, "lsdb-intf", "%s", w) end
   sys:launch({ nd = vt.nd })
   vt:emitAllPropertiesChanged()
   return warnings
end

-- Return true if name matches any entry in the keeplist.
-- Entries anchored with ^ or $ are treated as Lua match patterns,
-- plain entries are compared as exact block instance names.
local function keeplist_match(name, keeplist)
   for _, entry in ipairs(keeplist) do
      if string.sub(entry, 1, 1) == '^' or string.sub(entry, -1) == '$' then
	 if string.match(name, entry) then return true end
      else
	 if name == entry then return true end
      end
   end
   return false
end

-- webgraph block as created by ubx-launch/ubx-dbus --webgraph
local WEBGRAPH_BLK = "webgraph0"

-- like ubx_node_clear, but with filters. Always keeps the lsdb-intf
-- block itself and webgraph0
local function clear_node(vt, keeplist)
   keeplist = keeplist or {}

   local function filter(b)
      if not ubx.is_instance(b) then return false end
      local name = b:get_name()
      if name == vt.blkname or name == WEBGRAPH_BLK then return false end
      if keeplist_match(name, keeplist) then return false end
      return true
   end

   -- stop all triggers first, including kept ones: their chains
   -- reference the blocks removed below. Likewise the thread owners
   -- to be removed. Top down, since block_tostate refuses to stop a
   -- block stepped by an active trigger.
   local function stop_first(b)
      if not ubx.is_instance(b) or b:get_name() == vt.blkname then return false end
      return ubx.block_istrigger(b) or (ubx.block_isactive(b) and filter(b))
   end
   repeat
      local stopped = 0
      ubx.blocks_map(vt.nd, function(b)
	 if b:get_block_state() == 'active' and not ubx.block_triggered_by(vt.nd, b) and
	    ubx.block_tostate(b, 'inactive') == 0 then
	    stopped = stopped + 1
	 end
      end, stop_first)
   until stopped == 0

   -- with hot connect leave iblocks to block_unload, which disconnects
   -- them first: block_tostate refuses those used by kept running blocks
   local function stop_filter(b)
      return filter(b) and not (ubx.hot_connect() and ubx.is_iblock(b))
   end

   ubx.blocks_map(vt.nd, function(b) ubx.block_tostate(b, 'inactive') end, stop_filter)

   -- without hot connect an iblock used by a kept running block
   -- stays active (block_tostate refuses): fail before removing any
   if not ubx.hot_connect() then
      local busy = ubx.blocks_map(vt.nd, function(b) return b:get_name() end, function(b)
	 return filter(b) and ubx.is_iblock(b) and b:get_block_state() == 'active'
      end)
      if #busy > 0 then
	 lsdb.throw(err.FAILED, "clear_node: %s connected to running blocks, stop them first",
		    table.concat(busy, ", "))
      end
   end
   ubx.blocks_map(vt.nd, function(b) ubx.block_tostate(b, 'preinit') end, stop_filter)
   -- collect the names first: removing frees the block that
   -- blocks_map would read the next pointer from
   local names = ubx.blocks_map(vt.nd, function(b) return b:get_name() end, filter)
   -- skip names already removed along with their port clone owner
   for _, name in ipairs(names) do
      if ubx.ubx.ubx_block_get(vt.nd, name) ~= nil then unload_block(vt, name) end
   end
   emit_blocks_changed(vt)
end

local function write(vt, bn, pn, val)
   local pcc

   load_types(vt)

   -- ensure the blocks (still) exists
   local b = ubx.block_get(vt.nd, bn)

   if not b then
      if wpccs[bn] then wpccs[bn][pn] = nil end
      lsdb.throw(err.INVALID_ARGS, "write: invalid block '%s'", bn)
   end

   if wpccs[bn] and wpccs[bn][pn] then
      pcc = wpccs[bn][pn]
   else
      if not ubx.is_inport(ubx.port_get(b, pn)) then
	 lsdb.throw(err.INVALID_ARGS, "write: %s.%s is not an in-port", bn, pn)
      end
      pcc = ubx.port_clone_conn(b, pn, nil, nil, -1)
      wpccs[bn] = wpccs[bn] or {}
      wpccs[bn][pn] = pcc
      vt:emitPropertiesChanged("Connections")
   end

   ubx.port_write(pcc, val)
end

local function read(vt, bn, pn)
   local pcc

   load_types(vt)
   local b = ubx.block_get(vt.nd, bn)

   if not b then
      if rppcs[bn] then rppcs[bn][pn] = nil end
      lsdb.throw(err.INVALID_ARGS, "read: invalid block '%s'", bn)
   end

   if rppcs[bn] and rppcs[bn][pn] then
      pcc = rppcs[bn][pn]
   else
      if not ubx.is_outport(ubx.port_get(b, pn)) then
	 lsdb.throw(err.INVALID_ARGS, "read: %s.%s is not an out-port", bn, pn)
      end
      pcc = ubx.port_clone_conn(b, pn, nil, nil, -1)
      rppcs[bn] = rppcs[bn] or {}
      rppcs[bn][pn] = pcc
      vt:emitPropertiesChanged("Connections")
   end

   local ret, res = ubx.port_read(pcc)
   if ret < 0 then
      ubx.err(vt.nd, "lsdb-intf", "read failed: %d", ret)
      lsdb.throw(err.FAILED, "read from %s.%s failed: '%s'", bn, pn, ret)
   elseif ret == 0 then
      return lsdb.tovariant(false)
   end
   return lsdb.tovariant(res:tolua())
end

-- Property getters/setters

local function get_node_name(vt)
   return vt.nd:get_name()
end

local function get_cblock_types (vt)
   return ubx.blocks_map(
      vt.nd,
      function (b) return ubx.safe_tostr(b.name) end,
      ubx.is_cblock_proto)
end

local function get_iblock_types (vt)
   return ubx.blocks_map(
      vt.nd,
      function (b) return ubx.safe_tostr(b.name) end,
      ubx.is_iblock_proto)
end

-- get all cblocks including prototype and state
local function get_cblocks (vt)
   local function get_cblock_info(b)
      return {
	 b:get_name(),
	 b:get_prototype(),
	 b:get_block_state(),
      }
   end
   return ubx.blocks_map(vt.nd, get_cblock_info, ubx.is_cblock_instance)
end

-- get_block_info - get detailed information on a block
local function get_block_info(vt, name)
   local b = check_block(vt, name)
   return lsdb.tovariant2(ubx.block_totab(b))
end

-- get_modules
local function get_modules(vt)
   local function get_mod_info(m)
      return {
	 ubx.safe_tostr(m.id),
	 ubx.safe_tostr(m.spdx_license_id),
      }
   end
   return ubx.modules_map(vt.nd, get_mod_info)
end

-- get_connections
-- only ports are needed: block_totab would also convert all configs
local function get_connections(vt)
   local blocks = ubx.blocks_map(vt.nd, function(b)
      return { name=b:get_name(), ports=ubx.ports_map(b, ubx.port_totab) }
   end, ubx.is_instance)

   local r = {}
   for _,b in ipairs(blocks) do
      for _,p in ipairs(b.ports) do
	 for _,ib_out in ipairs(p.connections.outgoing) do
	    r[#r+1] = { from={ b.name, p.name }, to=ib_out }
	 end
	 for _,ib_in in ipairs(p.connections.incoming) do
	    r[#r+1] = { from=ib_in, to={ b.name, p.name } }
	 end
      end
   end
   return lsdb.tovariant2(r)
end

-- build the context table passed to plugin setup(); must be called after vt is set
local function make_ctx()
   ctx = {
      nd  = vt.nd,
      bus = bus,
      emerg  = function(src, ...) ubx.emerg(vt.nd,  src, ...) end,
      alert  = function(src, ...) ubx.alert(vt.nd,  src, ...) end,
      crit   = function(src, ...) ubx.crit(vt.nd,   src, ...) end,
      err    = function(src, ...) ubx.err(vt.nd,    src, ...) end,
      warn   = function(src, ...) ubx.warn(vt.nd,   src, ...) end,
      notice = function(src, ...) ubx.notice(vt.nd, src, ...) end,
      info   = function(src, ...) ubx.info(vt.nd,   src, ...) end,
      debug  = function(src, ...) ubx.debug(vt.nd,  src, ...) end,
      api = {
	 load_module  = function(...) return load_module(vt, ...) end,
	 create_block = function(...) return create_block(vt, ...) end,
	 remove_block = function(...) return remove_block(vt, ...) end,
	 switch_state = function(...) return switch_state(vt, ...) end,
	 trigger      = function(...) return trigger_blocks(vt, ...) end,
	 connect      = function(...) return connect(vt, ...) end,
	 disconnect   = function(...) return disconnect(vt, ...) end,
	 set_config   = function(...) return set_config(vt, ...) end,
	 get_config   = function(...) return get_config(vt, ...) end,
	 write        = function(...) return write(vt, ...) end,
	 read         = function(...) return read(vt, ...) end,
	 load_usc_lua = function(...) return load_usc_lua(vt, ...) end,
	 load_usc_json= function(...) return load_usc_json(vt, ...) end,
	 clear_node   = function(...) return clear_node(vt, ...) end,
      }
   }
end

local function resolve_plugin_path(name)
   if name:sub(1,1) == '/' then return name end
   return PLUGIN_DIR .. "/" .. name
end

-- call a plugin's cleanup hook; errors are logged, not raised, so
-- that a broken cleanup can't prevent unloading
local function plugin_cleanup(name, mod)
   if type(mod) ~= 'table' or type(mod.cleanup) ~= 'function' then return end
   local ok, e = pcall(mod.cleanup)
   if not ok then
      ubx.err(vt.nd, "lsdb-intf", "plugin '%s' cleanup failed: %s", name, tostring(e))
   end
end

local function do_load_plugin(name)
   if plugins_reg[name] then
      lsdb.throw(err.INVALID_ARGS, "plugin '%s' already loaded", name)
   end
   local path = resolve_plugin_path(name)
   local chunk, loaderr = loadfile(path)
   if not chunk then
      ubx.err(vt.nd, "lsdb-intf", "failed to load plugin '%s': %s", path, loaderr)
      lsdb.throw(err.FAILED, "failed to load plugin '%s': %s", path, loaderr)
   end
   local mod = chunk()
   if type(mod) ~= 'table' or type(mod.init) ~= 'function' then
      lsdb.throw(err.FAILED, "plugin '%s' must return a table with an init() function", path)
   end
   local spec = mod.init(ctx)
   if type(spec) ~= 'table' or type(spec.path) ~= 'string' or type(spec.intf) ~= 'table' then
      plugin_cleanup(name, mod)
      lsdb.throw(err.FAILED, "plugin '%s' init() must return { path=string, intf=table }", path)
   end
   local ok, pvt = pcall(lsdb.server.new, bus, spec.path, spec.intf, vt_errhdl)
   if not ok then
      plugin_cleanup(name, mod)
      error(pvt, 0)
   end
   plugins_reg[name] = { vt=pvt, mod=mod }
   plugin_order[#plugin_order+1] = name
   ubx.info(vt.nd, "lsdb-intf", "loaded plugin '%s'", name)
end

local function do_unload_plugin(name)
   local p = plugins_reg[name]
   if not p then
      lsdb.throw(err.INVALID_ARGS, "plugin '%s' not loaded", name)
   end
   plugin_cleanup(name, p.mod)
   ubx.info(vt.nd, "lsdb-intf", "unloaded plugin '%s'", name)
   p.vt:unref()
   plugins_reg[name] = nil
   for i, n in ipairs(plugin_order) do
      if n == name then table.remove(plugin_order, i) break end
   end
end

local function load_plugin(vt, name) do_load_plugin(name) end

local function unload_plugin(vt, name)
   if plugins_reg[name] and plugins_reg[name].builtin then
      lsdb.throw(err.INVALID_ARGS, "cannot unload built-in plugin '%s'", name)
   end
   do_unload_plugin(name)
end

local function list_plugins(vt)
   local names = {}
   for name in pairs(plugins_reg) do names[#names+1] = name end
   table.sort(names)
   return names
end

local intf = {
   name = "org.ubx.node",
   methods = {
      LoadModule = {
	 { direction='in', name='name', type='s' },
	 handler = load_module
      },

      CreateBlock = {
	 { direction='in', name='type', type='s' },
	 { direction='in', name='name', type='s' },
	 { direction='in', name='config', type='a{sv}' },
	 handler = create_block,
      },

      RemoveBlock = {
	 { direction='in', name='name', type='s' },
	 handler = remove_block,
      },

      SwitchState = {
	 { direction='in', name='name', type='s' },
	 { direction='in', name='state', type='s' },
	 handler = switch_state,
      },

      Trigger = {
	 { direction='in', name='blocks', type='as' },
	 handler = trigger_blocks,
      },

      GetBlockInfo = {
	 { direction='in', name='name', type='s' },
	 { direction='out', name='info', type='a{sv}' },
	 handler = get_block_info
      },

      Connect = {
	 { direction='in', name='srcbn', type='s' },
	 { direction='in', name='srcpn', type='s' },
	 { direction='in', name='tgtbn', type='s' },
	 { direction='in', name='tgtpn', type='s' },
	 { direction='in', name='ibtype', type='s' },
	 { direction='in', name='ibconfig', type='v' },
	 handler = connect,
      },

      Disconnect = {
	 { direction='in', name='srcbn', type='s' },
	 { direction='in', name='srcpn', type='s' },
	 { direction='in', name='tgtbn', type='s' },
	 { direction='in', name='tgtpn', type='s' },
	 handler = disconnect,
      },

      SetConfig = {
	 { direction='in', name='block', type='s' },
	 { direction='in', name='config', type='s' },
	 { direction='in', name='value', type='v' },
	 handler = set_config,
      },

      GetConfig = {
	 { direction='in', name='block', type='s' },
	 { direction='in', name='config', type='s' },
	 { direction='out', name='value', type='v' },
	 handler = get_config,
      },

      Write = {
	 { direction='in', name='tgtbn', type='s' },
	 { direction='in', name='tgtpn', type='s' },
	 { direction='in', name='value', type='v' },
	 handler = write,
      },

      Read = {
	 { direction='in', name='tgtbn', type='s' },
	 { direction='in', name='tgtpn', type='s' },
	 { direction='out', name='value', type='v' },
	 handler = read,
      },

      LoadUSCJSON = {
	 { direction='in', name='usc', type='s' },
	 handler = load_usc_json,
      },

      LoadUSCLua = {
	 { direction='in', name='usc', type='s' },
	 { direction='in', name='params', type='a{ss}' },
	 { direction='out', name='warnings', type='as' },
	 handler = load_usc_lua,
      },

      ClearNode = {
	 { direction='in', name='keeplist', type='as' },
	 handler = clear_node,
      },
   },

   properties = {
      Node =        { access='read', type='s',      get=get_node_name },
      CBlockTypes = { access='read', type='as',     get=get_cblock_types },
      IBlockTypes = { access='read', type='as',     get=get_iblock_types },
      CBlocks =     { access='read', type='a(sss)', get=get_cblocks },
      Modules =     { access='read', type='a(ss)',  get=get_modules },
      Connections = { access='read', type='av',     get=get_connections },
   }
}

local pluginmgr_intf = {
   name = "org.ubx.pluginmanager",
   methods = {
      LoadPlugin = {
	 { direction='in', name='name', type='s' },
	 handler = load_plugin,
      },
      UnloadPlugin = {
	 { direction='in', name='name', type='s' },
	 handler = unload_plugin,
      },
      ListPlugins = {
	 { direction='out', name='plugins', type='as' },
	 handler = list_plugins,
      },
   },
}

function init(block)
   block = ffi.cast("ubx_block_t*", block)
   if #_missing_deps > 0 then
      ubx.err(block.nd, "lsdb-intf", "missing dependencies: %s", table.concat(_missing_deps, ", "))
      return false
   end
   block:config_add("plugins", "semicolon-separated list of plugin module names to load at startup", "char")
   block:config_add("reconnect_ms", "retry interval after a lost D-Bus connection [ms] (default: 5000)", "uint32_t")
   return true
end

-- open the bus and serve the node and plugin manager on it
local function bus_up(nd, blkname)
   bus = lsdb.open()
   bus_lost = false
   -- luablock writes stop_fd on stop: leave step. not exit_loop:
   -- sd-event exit closes the bus, which stop still needs
   stop_src = bus:add_io(stop_fd, EPOLLIN, function() stopping = true end)
   bus:request_name(fmt(SERVICE, ndname))

   vt = lsdb.server.new(bus, "/", intf, vt_errhdl)
   vt.nd = nd
   vt.blkname = blkname
   vt:emitAllPropertiesChanged()
   plugins_reg["org.ubx.node"] = { vt=vt, builtin=true }

   local vt_pm = lsdb.server.new(bus, "/", pluginmgr_intf, vt_errhdl)
   plugins_reg["org.ubx.pluginmanager"] = { vt=vt_pm, builtin=true }

   make_ctx()
end

-- drop everything that belongs to a lost connection. Plugins get
-- their cleanup, their objects lived on the old bus
local function bus_drop()
   for _, name in ipairs(plugin_order) do
      local p = plugins_reg[name]
      if p then plugin_cleanup(name, p.mod) end
   end
   plugins_reg = {}
   vt, stop_src, bus, ctx = nil, nil, nil, nil
   -- event sources hold the bus until their finalizers ran
   collectgarbage()
   collectgarbage()
end

-- wait up to ms for stop_fd, true if the block is being stopped
local function wait_stop(ms)
   local pfd = ffi.new("struct lsdb_intf_pollfd[1]", {{ fd=stop_fd, events=POLLIN }})
   return ffi.C.poll(pfd, 1, ms) > 0
end

-- reopen the bus and reload the plugins, false if the bus is not back
local function reconnect(nd, blkname)
   local names = plugin_order
   plugin_order = {}
   local ok, e = pcall(bus_up, nd, blkname)
   if not ok then
      plugin_order = names
      bus_drop()
      bus_lost = true
      -- a failure that persists (name owned, policy) must show once
      local log = reconnect_warned and ubx.debug or ubx.warn
      log(nd, "lsdb-intf", "reconnect failed: %s", tostring(e))
      reconnect_warned = true
      return false
   end
   for _, name in ipairs(names) do
      local pok, perr = pcall(do_load_plugin, name)
      if not pok then
	 ubx.err(nd, "lsdb-intf", "failed to reload plugin '%s': %s", name, tostring(perr))
      end
   end
   reconnect_warned = false
   ubx.notice(nd, "lsdb-intf", "D-Bus connection restored")
   return true
end

function start(block)
   block = ffi.cast("ubx_block_t*", block)
   local nd = block.nd
   ndname = ubx.safe_tostr(nd.name)
   ubx.ffi_load_types(nd)

   if not stop_fd then
      ubx.err(nd, "lsdb-intf", "must run as a threaded luablock (thread=1)")
      return false
   end

   if bus then
      pcall(bus.release_name, bus, fmt(SERVICE, ndname))
      bus = nil
   end

   local rc = ubx.block_config_get(block, "reconnect_ms")
   local v = rc and ubx.data_tolua(rc.value)
   reconnect_ms = (type(v) == 'number' and v > 0) and v or RECONNECT_MS
   reconnect_warned = false

   bus_up(nd, ubx.safe_tostr(block.name))

   local c = ubx.block_config_get(block, "plugins")
   if c then
      local plugin_str = c:tolua()
      if type(plugin_str) == 'string' and plugin_str ~= "" then
	 for name in string.gmatch(plugin_str, "[^;]+") do
	    local ok, e = pcall(do_load_plugin, name)
	    if not ok then
	       ubx.err(nd, "lsdb-intf", "failed to load startup plugin '%s': %s", name, tostring(e))
	       return false
	    end
	 end
      end
   end

   return true
end

-- runs the bus until the block is stopped or the connection is lost.
-- After a loss, try to reconnect every reconnect_ms
function step(block)
   block = ffi.cast("ubx_block_t*", block)
   if bus_lost then
      if wait_stop(reconnect_ms) then return end
      if not reconnect(block.nd, ubx.safe_tostr(block.name)) then return end
   end
   stopping = false
   local ok, e = pcall(function()
	 repeat bus:run(USEC_INFINITY) until stopping
   end)
   if ok then return end
   if lsdb.parse_err(tostring(e)) ~= err.DISCONNECTED then error(e, 0) end
   bus_lost = true
   bus_drop()
   ubx.err(block.nd, "lsdb-intf",
	   "D-Bus connection lost, reconnecting every %d ms", reconnect_ms)
end

function stop(block)
   wpccs = {}
   rppcs = {}
   local names = {}
   for name in pairs(plugins_reg) do names[#names+1] = name end
   for _, name in ipairs(names) do do_unload_plugin(name) end
   plugin_order = {}
   if not bus_lost then bus:release_name(fmt(SERVICE, ndname)) end
   bus_lost = false
   bus = nil
   stop_src = nil
end

function cleanup(block)
   if bus then
      pcall(bus.release_name, bus, fmt(SERVICE, ndname))
      bus = nil
   end
   plugins_reg = {}
   plugin_order = {}
   wpccs = {}
   rppcs = {}
   vt = nil
   ctx = nil
   ndname = nil
end
