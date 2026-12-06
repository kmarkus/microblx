--
-- blockdiagram: DSL for specifying and launching microblx system
-- compositions
--
-- Copyright (C) 2013 Markus Klotzbuecher <markus.klotzbuecher@mech.kuleuven.be>
-- Copyright (C) 2014-2020 Markus Klotzbuecher <mk@mkio.de>
--
-- SPDX-License-Identifier: BSD-3-Clause
--

local ubx = require "ubx"
local umf = require "umf"
local utils = require "utils"
local has_json, json = pcall(require, "cjson")
if not has_json then
   has_json, json = pcall(require, "json")
end
local has_lbutil, lbutil = pcall(require, "ubx/luablock-util")

local M={}

-- module config
M.LOG_STDERR = false
M.VERBOSE = false

-- shortcuts
local foreach = utils.foreach
local tab2str = utils.tab2str
local ts = tostring
local fmt = string.format
local insert = table.insert
local safets = ubx.safe_tostr

-- node configuration


local function undef_log()
   error("logger undefined, call def_loggers before using")
end

local crit, err, warn, notice, info =
   undef_log, undef_log, undef_log, undef_log, undef_log

-- log function verbose messages
local function log(format, ...)
   if M.VERBOSE then utils.stderr(fmt(format, ...)) end
end

--- Create logging helper functions
-- These log to ubx-log and depending on LOG_STDERR to stderr
local function def_loggers(nd, src)
   local function stderr(msg)
      if M.LOG_STDERR then utils.stderr(msg) end
   end

   err = function(format, ...)
      local msg = fmt(format, ...); stderr(msg); ubx.err(nd, src, "%s", msg)
   end
   warn = function(format, ...)
      local msg = fmt(format, ...); stderr(msg); ubx.warn(nd, src, "%s", msg)
   end
   notice = function(format, ...)
      local msg = fmt(format, ...); stderr(msg); ubx.notice(nd, src, "%s", msg)
   end
   info = function(format, ...)
      local msg = fmt(format, ...); stderr(msg); ubx.info(nd, src, "%s", msg)
   end
end

local function errorf(format, ...)
   error(fmt(format, ...), 2)
end

--- Return the block table identified by bfqn at the level of sys
-- @param sys system
-- @param bfqn block fqn string
local function blocktab_get(sys, bfqn)
   local s = sys

   -- first index to the right subsystem
   local elem = utils.split(bfqn, "%/")
   local bname = elem[#elem]

   for i=1,#elem-1 do
      s = s.subsystems[elem[i]]
      if not M.is_system(s) then return false end
   end

   -- then locate the right block
   for _,v in pairs(s.blocks) do
      if v.name==bname then return v end
   end
   return false
end

--- Check whether val is a nodeconfig reference
-- @param val value to check
-- @return nil or nodeconfig string name
local function check_noderef(val)
   if type(val) ~= 'string' then return end
   return string.match(val, "^%s*&([%w_-]+)")
end

--- apply func to systems including all subsystems
-- @param func function(system, name, parent-system)
-- @param root root system
-- @return list of return values of func
local function mapsys(func, root)
   local res = {}

   local function __mapsys(sys,name,psys)
      res[#res+1] = func(sys, name, psys)
      if not sys.subsystems then return end
      for k,s in pairs(sys.subsystems) do __mapsys(s, k, sys) end
   end
   __mapsys(root)
   return res
end

--- Apply func to all objs of system[systab] in breadth first
-- @param func function(obj, index/key, parent_system)
-- @param root_sys root system
-- @param systab which system table to map (blocks, configurations, ...)
-- @return list of return values of func
local function mapobj_bf(func, root_sys, systab)
   local res = {}
   local queue = { root_sys }

   -- breadth first
   while #queue > 0 do
      local next_sys = table.remove(queue, 1) -- pop

      -- process all nc's of s
      foreach(
	 function (o, k)
	    res[#res+1] = func(o, k, next_sys)
	 end, next_sys[systab])

      -- add s's subsystems to queue
      foreach(function (subsys) queue[#queue+1] = subsys end, next_sys.subsystems)
   end

   return res
end

local function mapblocks(func, root_sys) return mapobj_bf(func, root_sys, 'blocks') end
local function mapconns(func, root_sys) return mapobj_bf(func, root_sys, 'connections') end
local function mapconfigs(func, root_sys) return mapobj_bf(func, root_sys, 'configurations') end
local function mapndconfigs(func, root_sys) return mapobj_bf(func, root_sys, 'node_configurations') end
local function mapimports(func, root_sys) return mapobj_bf(func, root_sys, 'imports') end

--
--- Model
--
local AnySpec=umf.AnySpec
local NumberSpec=umf.NumberSpec
local StringSpec=umf.StringSpec
local TableSpec=umf.TableSpec
local ObjectSpec=umf.ObjectSpec

local system = umf.class("system")

--- imports spec
local imports_spec = TableSpec
{
   name='imports',
   sealed='both',
   array = { StringSpec{} },
}

-- extern_blocks: blocks expected to already exist in the node
local extern_blocks_spec = TableSpec
{
   name='extern_blocks',
   sealed='both',
   array = { StringSpec{} },
}

-- blocks
local blocks_spec = TableSpec
{
   name='blocks',
   array = {
      TableSpec
      {
	 name='block',
	 dict = { name=StringSpec{}, type=StringSpec{} },
	 sealed='both',
      }
   },
   sealed='both',
}

-- connections
local function conn_check_srctgt(class, conn, vres)
   local res = true
   if not conn._src then
      if conn.src ~= nil then
	 umf.add_msg(vres, "err", "unknown src block ".. conn.src)
	 res = false
      end
      if not conn.type then
	 umf.add_msg(vres, "err", "non-existing src is missing type: "..ts(conn.src).." -> "..ts(conn.tgt))
	 res = false
      end
   end
   if not conn._tgt then
      if conn.tgt ~= nil then
	 umf.add_msg(vres, "err", "unknown tgt block ".. conn.tgt)
	 res = false
      end

      if not conn.type then
	 umf.add_msg(vres, "err", "non-existing tgt is missing type: "..ts(conn.src).." -> "..ts(conn.tgt))
	 res = false
      end
   end
   return res
end

local connections_spec = TableSpec
{
   name='connections',
   array = {
      TableSpec
      {
	 name='connection',
	 postcheck = conn_check_srctgt,
	 dict = {
	    src=StringSpec{},
	    tgt=StringSpec{},
	    type=StringSpec{},
	    config=TableSpec{},
	 },
	 sealed='both',
	 optional={'src', 'tgt', 'type', 'config'},
      }
   },
   sealed='both',
}


-- node_config
local node_config_spec = TableSpec {
   name='node configs',
   sealed='both',
   dict = {
      __other = {
	 TableSpec {
	    name = 'node config',
	    sealed='both',
	    dict = {
	       type = StringSpec{},
	       config = AnySpec{},
	    }
	 }
      }
   }
}

-- configuration
local function config_check_tgt(class, cfg, vres)
   if cfg._tgt then return true end
   umf.add_msg(vres, "err", "invalid target block "..ts(cfg.name))
   return false
end

local configs_spec = TableSpec
{
   name='configurations',
   -- regular block configs
   array = {
      TableSpec
      {
	 name='configuration',
	 postcheck = config_check_tgt,
	 dict = {
	    name=StringSpec{},
	    config=TableSpec{ name="config" },
	 },
	 sealed='both',
      },
   },
   sealed='both'
}

local subsystems_spec = TableSpec {
   name='subsystems',
   dict={}, -- self reference added below
   sealed='both',
}

-- Check that hash references are valid
local function sys_check_block_ref(class, sys, vres)
   local res = true

   local function check_config(c,_,s)
      local function check_hash(val, tab, key)
	 local name = string.match(val, "^#([%w_%-%/]+)$")
	 if not name then return end
	 local bt = blocktab_get(s, name)
	 if not bt then
	    umf.add_msg(vres, "err", "unable to resolve block ref "..val)
	    res = false
	 end
      end

      utils.maptree(check_hash,
		    c.config,
		    function(v,_) return type(v)=='string' end)
   end

   mapconfigs(check_config, sys)
   return res
end

--- Check all nodecfg references
local function sys_check_nodecfg_refs(class, sys, vres)
   local res = true

   -- first build a nodecfg table
   local nc_list = {}
   mapndconfigs(
      function (o,k) nc_list[k] = o end, sys)

   mapconfigs(
      function (c,k,p)
	 for name,val in pairs(c.config) do
	    local nodecfg = check_noderef(val)
	    if nodecfg and not nc_list[nodecfg] then
	       res = false
	       umf.add_msg(vres, "err",	"unable to resolve node config &"..nodecfg)
	    end
	 end
      end, sys)
   return res
end

local function sys_check_refs(class, sys, vres)
   local res1 = sys_check_nodecfg_refs(class, sys, vres)
   local res2 =	sys_check_block_ref(class, sys, vres)
   return res1 and res2
end

--- system spec
local system_spec = ObjectSpec
{
   name='system',
   type=system,
   sealed='both',
   postcheck = sys_check_refs,
   dict={
      subsystems = subsystems_spec,
      imports=imports_spec,
      extern_blocks=extern_blocks_spec,
      blocks=blocks_spec,
      connections=connections_spec,
      node_configurations=node_config_spec,
      configurations=configs_spec,
      _parent=AnySpec{},
      _name=AnySpec{},
      _fqn=AnySpec{},
      _srcfile=StringSpec{},
   },
   optional={ 'subsystems', 'imports', 'extern_blocks', 'blocks', 'connections',
	      'node_configurations', 'configurations',
	      '_name', '_parent', '_fqn', '_srcfile' },
}

-- add self references to subsystems dictionary
system_spec.dict.subsystems.dict.__other = { system_spec }

--- return the fqn of system s
-- @param sys system whos fqn to determine
-- @return fqn string
local function sys_fqn_get(sys)
   local fqn = {}
   local function __fqn_get(s)
      if s._parent == nil then return
      else __fqn_get(s._parent) end
      fqn[#fqn+1] = s._name
      fqn[#fqn+1] = '/'
   end

   assert(M.is_system(sys), "fqn_get: argument not a system")
   __fqn_get(sys)
   return table.concat(fqn)
end


--- Resolve config and connection references to blocks
-- checking will be done in the check function
-- @param root_sys
-- @return btab
-- @return block name
-- @return port name
local function resolve_refs(root_sys)
   local function connref_resolve(sys, connref)
      if not connref then return false end
      local bref, portname = unpack(utils.split(connref, "%."))
      local btab = blocktab_get(sys, bref)
      if not btab and sys.extern_blocks then
	 for _, ename in ipairs(sys.extern_blocks) do
	    if ename == bref then
	       return { name = bref, _fqn = bref, _extern = true }, portname
	    end
	 end
      end
      return btab, portname
   end

   mapconfigs(
      function(c,_,p)
	 c._tgt = blocktab_get(p, c.name)
      end, root_sys)

   mapconns(
      function(c,_,p)
	 c._src, c._srcpn = connref_resolve(p, c.src)
	 c._tgt, c._tgtpn = connref_resolve(p, c.tgt)
      end, root_sys)
end

-- system_populate_meta: populate the meta data of a system
local function system_populate_meta(self)
   mapsys(
      function(s,n,p)
	 if p == nil then s._name='root' else s._name = n end
	 if p ~= nil then s._parent = p end
	 s._fqn = sys_fqn_get(s)
      end, self)


   mapblocks(
      function(b,i,p)
	 local mt = {
	    _parent = p,
	    _index = i,
	    _fqn = p._fqn .. b.name
	 }
	 mt.__index = mt
	 mt.__newindex = mt
	 setmetatable(b, mt)
      end, self)

   mapconfigs(
      function(c,i,p)
	 local mt = {
	    _parent = p,
	    _index = i,
	    _fqn = p._fqn..'configurations['..ts(i)..']'
	 }
	 mt.__index = mt
	 mt.__newindex = mt
	 setmetatable(c, mt)
      end, self)

   mapconns(
      function(c,i,p)
	 local mt = {
	    _parent = p,
	    _index = i,
	    _fqn = p._fqn..'connections['..ts(i)..']'
	 }
	 mt.__index = mt
	 mt.__newindex = mt
	 setmetatable(c, mt)
      end, self)

   -- just try to resolv, checking will complain if unresolved
   -- references remain
   resolve_refs(self)
end

--- System constructor
function system:init()
   self.imports = self.imports or {}
   self.extern_blocks = self.extern_blocks or {}
   self.blocks = self.blocks or {}
   self.node_configurations = self.node_configurations or {}
   self.configurations = self.configurations or {}
   self.connections = self.connections or {}

   -- merge the subsystems without a namespace, i.e. those that are
   -- in the array part of the table. weak merge, override = false.
   for i,s in ipairs(self.subsystems or {}) do
      system.merge(self, s, false)
      self.subsystems[i] = nil
   end
   system_populate_meta(self)
end

local function is_system(s)
   return umf.uoo_type(s) == 'instance' and umf.instance_of(system, s)
end

--- Validate a blockdiagram model.
function system:validate(verbose)
   return umf.check(self, system_spec, verbose)
end

--
--- model parameters
--

-- open parameter context, nil outside params_begin/params_end
local _params = nil

-- file currently being loaded, recorded as the declaring file
local _curfile = "<string>"

local PARAM_NAME_PAT = "^[A-Za-z_][A-Za-z0-9_]*$"

local function param_valstr(v)
   if type(v) == 'string' then return fmt("%q", v) end
   if type(v) == 'function' then return "<required>" end
   return ts(v)
end

local function is_callable(f)
   if type(f) == 'function' then return true end
   local mt = type(f) == 'table' and getmetatable(f)
   return type(mt) == 'table' and mt.__call ~= nil
end

-- run the check of parameter name on v, what is "value" or "default"
local function param_check(name, check, v, what)
   local ok, res, msg = pcall(check, v)
   if not ok then
      error(fmt("parameter %s: check failed: %s", name, ts(res)), 0)
   end
   if not res then
      error(fmt("parameter %s: invalid %s %s: %s", name, what,
		param_valstr(v), msg ~= nil and ts(msg) or "check failed"), 0)
   end
end

--- Declare a model parameter and return its value.
-- Inside a parameter context (see params_begin) the declaration is
-- recorded and a value given for name is returned, converted to the
-- type of default. Outside a context default is returned.
-- A function as default (e.g. tonumber or tostring) makes the
-- parameter required: the value is converted with it and a missing
-- value is an error, except in list mode (see params_begin), where
-- nil is returned.
-- @param name parameter name
-- @param default default value (number or string) or conversion function
-- @param help optional description
-- @param check optional validation function or callable (e.g. a
--   tableshape type): check(value) returns true or false/nil and an
--   error message. Applied to the default and to the converted value.
-- @return value
local function param(name, default, help, check)
   if type(name) ~= 'string' or not name:match(PARAM_NAME_PAT) then
      error(fmt("bd.param: invalid parameter name %s", param_valstr(name)), 0)
   end

   local dtype = type(default)
   if dtype ~= 'number' and dtype ~= 'string' and dtype ~= 'function' then
      error(fmt("parameter %s: default must be a number, string or function, got %s", name, dtype), 0)
   end

   if help ~= nil and type(help) ~= 'string' then
      error(fmt("parameter %s: help must be a string, got %s", name, type(help)), 0)
   end

   if check ~= nil then
      if not is_callable(check) then
	 error(fmt("parameter %s: check must be callable, got %s", name, type(check)), 0)
      end
      if dtype ~= 'function' then param_check(name, check, default, "default") end
   end

   local P = _params
   if not P then
      if dtype == 'function' then
	 error(fmt("parameter %s: required, but no parameter context open", name), 0)
      end
      return default
   end

   local d = P.decls[name]
   if not d then
      d = { name=name, default=default, help=help, file=_curfile }
      P.decls[name] = d
      P.decls[#P.decls+1] = d
   elseif not (d.default == default or (d.default ~= d.default and default ~= default)) then
      -- (the second clause treats two nan defaults as equal)
      -- each file has already used its own default, so without a
      -- value for all of them the merged system would be inconsistent
      local msg = fmt("parameter %s: default %s in %s conflicts with %s in %s",
		      name, param_valstr(default), _curfile,
		      param_valstr(d.default), d.file)
      if P.values[name] == nil then error(msg, 0) end
      P.warnings[#P.warnings+1] = msg
   end

   local v = P.values[name]
   if v == nil then
      if dtype ~= 'function' then return default end
      if P.list then P.missing = true; return nil end
      error(fmt("parameter %s: required, set with -D %s=VALUE", name, name), 0)
   end

   if dtype == 'function' then
      local raw = v
      v = default(v)
      if v == nil then
	 error(fmt("parameter %s: invalid value %s", name, param_valstr(raw)), 0)
      end
   elseif dtype == 'number' then
      local n = tonumber(v)
      if n == nil then
	 error(fmt("parameter %s: invalid number %s", name, param_valstr(v)), 0)
      end
      v = n
   else
      v = ts(v)
   end

   if check ~= nil then param_check(name, check, v, "value") end
   return v
end

--- Open a parameter context.
-- All models loaded until params_end, including nested bd.load
-- calls, read their parameters from values and record their
-- declarations.
-- @param values optional table of name=value, values are strings or
--   numbers
-- @param list optional, true for list mode: a required parameter
--   without value returns nil instead of failing
local function params_begin(values, list)
   if _params then error("params_begin: a parameter context is already open", 2) end
   values = values or {}
   for k,v in pairs(values) do
      if type(k) ~= 'string' or not k:match(PARAM_NAME_PAT) then
	 error(fmt("invalid parameter name %s", param_valstr(k)), 0)
      end
      if type(v) ~= 'string' and type(v) ~= 'number' then
	 error(fmt("parameter %s: value must be a string or number, got %s", k, type(v)), 0)
      end
   end
   _params = { values=values, list=list, decls={}, warnings={} }
end

--- Close the parameter context.
-- Fails if a value was given for a parameter that no model declared.
-- @return array of declarations {name, default, help, file} in declaration order
-- @return array of warning messages
local function params_end()
   local P = _params
   if not P then error("params_end: no parameter context open", 2) end
   _params = nil

   local unknown = {}
   for k in pairs(P.values) do
      if not P.decls[k] then unknown[#unknown+1] = k end
   end

   local decls = {}
   for i,d in ipairs(P.decls) do decls[i] = d end

   if #unknown > 0 then
      table.sort(unknown)
      local declared = {}
      for i,d in ipairs(decls) do declared[i] = d.name end
      error(fmt("unknown parameter%s %s; declared: %s",
		#unknown > 1 and "s" or "", table.concat(unknown, " "),
		#declared > 0 and table.concat(declared, " ") or "none"), 0)
   end

   return decls, P.warnings
end

--- Parse NAME=VALUE strings (e.g. from -D options) into a table.
-- Splits on the first '='. If a name is given more than once the
-- last value is used.
-- @param defs string or array of strings
-- @return table name=value
local function parse_defines(defs)
   local res = {}
   if defs == nil then return res end
   if type(defs) ~= 'table' then defs = { defs } end
   for _,d in ipairs(defs) do
      local name, val = string.match(d, "^([^=]*)=(.*)$")
      if not name then
	 error(fmt("invalid define '%s', expected NAME=VALUE", d), 0)
      end
      if not name:match(PARAM_NAME_PAT) then
	 error(fmt("invalid define '%s': invalid parameter name '%s'", d, name), 0)
      end
      res[name] = val
   end
   return res
end

--- Write declarations returned by params_end as a table with the
-- columns name, default and help.
-- @param fd file to write to, e.g. io.stdout
-- @param decls array of declarations
local function params_write(fd, decls)
   if #decls == 0 then
      fd:write("no parameters declared\n")
      return
   end
   local rows = {}
   for i,d in ipairs(decls) do
      rows[i] = { d.name, param_valstr(d.default), d.help or "" }
   end
   utils.write_table(fd, { "name", "default", "help" }, rows, { count=false })
end

--- Run func inside a parameter context.
-- The context is closed also if func fails.
-- @param values table of name=value, see params_begin
-- @param func function to run, e.g. one loading models
-- @param list optional, true for list mode (see params_begin). If
--   func fails after a required parameter returned nil, the
--   declarations collected so far are returned instead of raising
--   the error.
-- @return result of func, declarations and warnings (see params_end)
--   and, in list mode, the error of func or nil
local function with_params(values, func, list)
   params_begin(values, list)
   local ok, res = pcall(func)
   if not ok then
      local P = _params
      _params = nil
      if not P.missing then error(res, 0) end
      local decls = {}
      for i,d in ipairs(P.decls) do decls[i] = d end
      return nil, decls, P.warnings, res
   end
   local decls, warnings = params_end()
   return res, decls, warnings
end

--- load blockdiagram system from a string
-- @param str string containing usc (JSON or Lua)
-- @param file_type type of the string content ('json' or 'usc'/'lua')
local function load_str(str, file_type)

   local suc, mod
   if file_type == 'json' then
      if not has_json then
	 error("no json library found, unable to load json")
      end
      suc, mod = pcall(function() return system(json.decode(str)) end)
   elseif file_type == 'usc' or file_type == 'lua' then
      local fn, errmsg = loadstring(str, "load_str")
      if not fn then error("failed to parse lua usc: "..errmsg) end
      setfenv(fn, setmetatable({bd = M}, {__index = _G}))
      suc, mod = pcall(fn)
   else
      error("unknown file type "..ts(file_type))
   end

   if not is_system(mod) then
      error(fmt("failed to load %s\n%s", _curfile, ts(mod)), 0)
   end

   return mod
end

--- read blockdiagram system file from usc or json file
-- @param fn file name of file (usc or json)
-- @param file_type optional file type (usc|json). Auto-detected from extension if not provided
local function load(fn, file_type)
   if file_type == nil then
      file_type = string.match(fn, "^.+%.(.+)$")
   end
   local f = assert(io.open(fn, "r"))
   local str = f:read("*all")
   f:close()
   local prevfile = _curfile
   _curfile = fn
   local ok, mod = pcall(load_str, str, file_type)
   _curfile = prevfile
   if not ok then error(mod, 0) end
   mod._srcfile = fn
   return mod
end

--
--- late checking
--

-- check for unconnected input ports
local function lc_unconn_inports(nd, res)
   local function blk_chk_unconn_inports(b)
      ubx.ports_foreach(b,
			function(p)
			   if p.in_interaction == nil then
			      res[#res+1] = "unconnected input port " ..
				 safets(b.name) .. "." ..
				 safets(p.name)
			   end
			end, ubx.is_inport)
   end
   ubx.blocks_map(nd, blk_chk_unconn_inports, ubx.is_cblock_instance)
end

--- check for unconnected output ports
local function lc_unconn_outports(nd, res)
   local function blk_chk_unconn_outports(b)
      ubx.ports_foreach(b,
			function(p)
			   if p.out_interaction == nil then
			      res[#res+1] = "unconnected output port " ..
				 safets(b.name) .. "." ..
				 safets(p.name)
			   end
			end, ubx.is_outport)
   end
   ubx.blocks_map(nd, blk_chk_unconn_outports, ubx.is_cblock_instance)
end

-- table of late checks
-- this is used by by ubx-launch for help and cmdline handling
M._checks = {
   unconn_inports = {
      fun=lc_unconn_inports, desc="warn about unconnected input ports"
   },
   unconn_outports = {
      fun=lc_unconn_outports, desc="warn about unconnected output ports"
   }
}

--- Run a late validation
-- @param conf launch configuration
-- @param nd ubx_node
local function late_checks(conf, nd)
   if not conf.checks then return end
   local res = {}
   info("running late validation (%s)", table.concat(conf.checks, ", "))
   foreach(
      function (chk)
	 if not M._checks[chk] then
	    errorf("unknown check %s", chk)
	 end
	 M._checks[chk].fun(nd,res)
      end,
      conf.checks or {})

   foreach(function(v) warn(v) end, res)

   if #res > 0 and conf.werror then
      errorf("warnings raised and treating warnings as errors")
   end
end

--- is active block instance predicate
local function is_active_inst(b)
   return ubx.is_instance(b) and ubx.block_isactive(b)
end

--- is inactive block instance predicate
local function is_inactive_inst(b)
   return ubx.is_instance(b) and not ubx.block_isactive(b)
end

--- Start up a system
-- @param self system specification to load
-- @param nd node info
function system.startup(self, nd)

   local function block_start(b)
      local bname = safets(b.name)
      info("starting block %s", bname)
      local ret = ubx.block_tostate(b, 'active')
      if ret ~= 0 then
	 errorf("failed to start block %s: %s", bname, (ubx.retval_tostr[ret] or ts(ret)))
      end
   end

   -- start all non-active blocks
   ubx.blocks_map(nd, block_start, is_inactive_inst)

   -- start the active blocks
   ubx.blocks_map(nd, block_start, is_active_inst)
end

-- Pulldown a blockdiagram system
-- @param self system specification to load
-- @param nd configuration table
function system.pulldown(self, nd) ubx.node_rm(nd) end

--- Find and return ubx_block ptr
-- @param nd node_info
-- @param btab block table
-- @return bptr
local function get_ubx_block(nd, btab)
   assert(btab._fqn, "missing fqn entry of " .. ts(btab))
   return ubx.block_get(nd, btab._fqn)
end

--- load the systems modules
-- ensure modules are only loaded once
-- @param nd ubx_node into which to import
-- @param s system
local function import_modules(nd, s)
   local loaded = {}

   mapimports(
      function(m)
	 if loaded[m] then return
	 else
	    ubx.load_module(nd, m)
	    loaded[m]=true
	 end
      end, s)
end

--- Instantiate blocks
-- @param nd ubx_node into which to instantiate the blocks
-- @param root_sys system
local function create_blocks(nd, root_sys)
   mapblocks(
      function(b,i,p)
	 info("creating block %s [%s]", b._fqn, b.type)
	 local lbn = string.match(b.type, "^luablock:(.+)")
	 if lbn then
	    if not has_lbutil then
	       errorf("luablock-util not available, can't create lua block %s", b._fqn)
	    end
	    lbutil.create(nd, lbn, b._fqn)
	 else
	    ubx.block_create(nd, b.type, b._fqn)
	 end
      end, root_sys)
end


--
--- configuration handling
--

-- Instantiate ubx_data for all node configurations incl. subsystems
-- NCs defined higher in the composition tree override lower ones.
local function build_nodecfg_tab(nd, root_sys)
   local NC = {}

   -- instantiate a node config and add it to global table. skip it if
   -- a config of the same name exists
   local function create_nc(cfg, name, s)
      if NC[name] then
	 notice("node config %s in %s shadowed by a higher one", name, s._fqn)
	 return
      end

      local d = ubx.data_alloc(nd, cfg.type, 1)
      ubx.data_set(d, cfg.config, true)
      NC[name] = d
      info("creating node config %s [%s] %s",
	   name, cfg.type,
	   utils.tab2str(cfg.config))
   end

   mapndconfigs(create_nc, root_sys)
   return NC
end

--- Substitute #blockname with corresponding ubx_block_t ptrs
-- @param nd node_info
-- @param c configuration
-- @param s parent system
local function preproc_configs(nd, c, s)

   local function replace_hash(val, tab, key)
      local name = string.match(val, "^#([%w_%-%/]+)$")
      if not name then return end
      local bfqn = s._fqn..name
      local ptr = ubx.block_get(nd, bfqn)
      if ptr==nil then
	 errorf("error: failed to resolve # blockref to block %s", bfqn)
      elseif ubx.is_proto(ptr) then
	 errorf("error: block #%s is a proto block", bfqn)
      end
      info("resolved # blockref to %s", bfqn)
      tab[key]=ptr
   end

   utils.maptree(replace_hash, c.config, function(v,_) return type(v)=='string' end)
end

--- apply a single configuration to a block
--
-- This can be a regular or a node config value. In the latter case,
-- it will be looked up in NC. This function assumes that the config
-- exists.
--
-- @param b ubx_block_t*
-- @param name configuration name
-- @param val configuration value
-- @param NC node configuration table
local function apply_cfg_val(b, name, val, NC)
   local blkcfg = ubx.block_config_get(b, name)
   local blkfqn = safets(b.name)

   -- check for references to node configs
   local nodecfg = check_noderef(val)

   if nodecfg then
      if not NC[nodecfg] then
	 errorf("invalid node config reference '%s'", val)
      end
      info("nodecfg %s.%s with %s %s",
	   blkfqn, name, nodecfg,
	   utils.tab2str(NC[nodecfg]))

      local ret = ubx.config_assign(blkcfg, NC[nodecfg])
      if ret < 0 then
	 errorf("failed to assign nodecfg %s to %s: %s",
		utils.tab2str(NC[nodecfg]),
		blkfqn.."."..name,
		ubx.retval_tostr[ret])
      end
   else -- regular config
      info("cfg %s.%s: %s", blkfqn, name, utils.tab2str(val))
      ubx.set_config(b, name, val)
   end
end

--- Configure a the given block with a config
-- (scalar, table or node cfg reference '&ndcfg'
-- @param cfg config table
-- @param b ubx_block_t
-- @param NC global config table
-- @param configured table to remember already configured block-configs
-- @param nonexist table to remember nonexisting configurations
local function apply_config(cfg, b, NC, configured, nonexist)

   -- deprecated: the 'type' config of the blocks with a configurable
   -- data type (ramp, rand, ewma, ...) is now 'type_name'. Shortcut:
   -- only models are fixed up, not block_create etc. Remove after 1.0.
   if cfg.config.type ~= nil and ubx.block_config_get(b, "type") == nil and
      ubx.block_config_get(b, "type_name") ~= nil then
      if cfg.config.type_name ~= nil then
	 errorf("block %s [%s]: both 'type' and 'type_name' configured",
		cfg._tgt._fqn, cfg._tgt.type)
      end
      warn("block %s [%s]: config 'type' is deprecated, use 'type_name'",
	   cfg._tgt._fqn, cfg._tgt.type)
      cfg.config.type_name, cfg.config.type = cfg.config.type, nil
   end

   for name,val in pairs(cfg.config) do
      local cfgfqn = cfg._tgt._fqn..'.'..name

      if ubx.block_config_get(b, name) == nil then
	 nonexist[cfgfqn] = true
	 goto continue
      end

      if configured[cfgfqn] then
	 notice("skipping config %s with %s, already configured", cfgfqn, utils.tab2str(val))
	 goto continue
      end

      apply_cfg_val(b, name, val, NC)
      configured[cfgfqn] = true

      ::continue::
   end
end

--- Configure the previously unconfigured configs
--
-- This function is to be called after preinit/init and is intended to
-- configure dynamically added configs. Thus, it will ignore all
-- configurations that are not in the nonexist table.
--
-- It is run twice: once after `preinit` (tolerant=true, for configs
-- created by preinit hooks; configs created later by init are left
-- untouched) and once after `init` (tolerant=false, where every
-- remaining nonexist config must now exist).
--
-- @param cfg config table
-- @param b ubx_block_t
-- @param NC global config table
-- @param configured table to remember already configured block-configs
-- @param nonexist table to remember nonexisting configurations
-- @param tolerant if true, silently skip configs that still don't exist
local function reapply_config(cfg, b, NC, configured, nonexist, tolerant)
   for name,val in pairs(cfg.config) do
      local cfgfqn = cfg._tgt._fqn..'.'..name

      -- skip all but the previously non-existing. Don't exit for the
      -- previously configured ( nonexist[] = false ) so that we get
      -- the "skipping already configured" message
      if nonexist[cfgfqn] == nil then goto continue end

      if ubx.block_config_get(b, name) == nil then
	 -- not created yet; in the tolerant pass it may still be
	 -- created by the init hook, so leave it for the final pass
	 if tolerant then goto continue end
	 errorf("block %s [%s] has no config '%s'", cfg._tgt._fqn, cfg._tgt.type, name)
	 nonexist[cfgfqn] = false
	 goto continue
      end

      notice("late config of %s with %s", cfgfqn, utils.tab2str(val))

      if configured[cfgfqn] then
	 notice("skipping config %s: already configured with %s", cfgfqn, utils.tab2str(val))
	 goto continue
      end

      apply_cfg_val(b, name, val, NC)
      configured[cfgfqn] = true
      ::continue::
   end

end

--- configure all blocks
-- @param nd node_info
-- @param root_sys root system
-- @param NC
local function configure_blocks(nd, root_sys, NC)

   -- table of already configured configs
   -- { [<blkfqn.config>] = true }
   -- to avoid double configuration
   local configured = {}

   -- table of configurations that were skipped because
   -- non-existant. These will be retried in reapply_config to handle
   -- dynamically created configurations that will be interpreted in
   -- the start hook.
   local nonexist = {}

   -- substitue #blockname syntax
   mapconfigs(function(c, i, s) preproc_configs(nd, c, s, i) end, root_sys)

   -- apply configurations to blocks
   mapconfigs(
      function(cfg, i)
	 local b = get_ubx_block(nd, cfg._tgt)
	 if b == nil then
	    errorf("error: config %s for block %s: no such block found", cfg._fqn, cfg.name)
	 end

	 local bstate = b:get_block_state()
	 if bstate ~= 'preinit' then
	    warn("applying configs: block %s not in state preinit but %s", cfg._tgt._fqn, bstate)
	    return
	 end

	 apply_config(cfg, b, NC, configured, nonexist)
      end, root_sys)

   -- run the preinit hooks (extend the interface based on static
   -- config); blocks stay in state 'preinit'
   mapblocks(
      function(btab,i,p)
	 local b = get_ubx_block(nd, btab)
	 info("preinit block %s", safets(b.name))
	 local ret = ubx.block_preinit(b)
	 if ret ~= 0 then
	    errorf("failed to preinit block %s: %d", btab.name, tonumber(ret))
	 end
      end, root_sys)

   -- apply configs created by the preinit hooks (tolerant: configs
   -- only created later by init are left for the final pass)
   mapconfigs(
      function(cfg, i)
	 local b = get_ubx_block(nd, cfg._tgt)
	 if b == nil then
	    errorf("error: config %s for block %s: no such block found", cfg._fqn, cfg.name)
	 end

	 local bstate = b:get_block_state()
	 if bstate ~= 'preinit' then
	    warn("reapplying preinit configs: block %s not in state preinit but %s",
		 cfg._tgt._fqn, bstate)
	    return
	 end

	 reapply_config(cfg, b, NC, configured, nonexist, true)
      end, root_sys)

   -- initialize all blocks (brings them to state 'inactive')
   mapblocks(
      function(btab,i,p)
	 local b = get_ubx_block(nd, btab)
	 info("initializing block %s", safets(b.name))
	 local ret = ubx.block_init(b)
	 if ret ~= 0 then
	    errorf("failed to initialize block %s: %d", btab.name, tonumber(ret))
	 end
      end, root_sys)

   -- reapply configurations to blocks (configs created by init)
   mapconfigs(
      function(cfg, i)
	 local b = get_ubx_block(nd, cfg._tgt)
	 if b == nil then
	    errorf("error: config %s for block %s: no such block found", cfg._fqn, cfg.name)
	 end

	 local bstate = b:get_block_state()

	 if bstate ~= 'inactive' then
	    warn("reapplying configs: block %s not in state preinit but %s",
		 cfg._tgt._fqn, bstate)
	    return
	 end

	 reapply_config(cfg, b, NC, configured, nonexist, false)
      end, root_sys)

   -- check that all initially non-existing configs were configured
   for cfgfqn, val in pairs(nonexist) do
      assert(val==true, fmt("unconfigured nonexist config %s reapply", cfgfqn))
   end

end

--- Connect blocks
-- @param nd node_info
-- @param root_sys root system
local function connect_blocks(nd, root_sys)
   local function do_connect(c, i, p)

      local srcbn, srcpn, tgtbn, tgtpn

      if c._src then
	 srcbn = c._src._fqn
	 srcpn = c._srcpn
      end

      if c._tgt then
	 tgtbn = c._tgt._fqn
	 tgtpn = c._tgtpn
      end

      local ret, msg = ubx.connect(nd, srcbn, srcpn, tgtbn, tgtpn, c.type, c.config)

      if not ret then
	 errorf("error: %s", msg)
      end
   end
   mapconns(do_connect, root_sys)
end

--- Merge one system into another
--
-- The override flag allows to control how result will behave in case
-- of conflicts of blocks configurations. If true, then the merged content
-- will take precedence, if false not.
--
-- @param self targed of the merge
-- @param sys system which to merge into self
-- @param override if true (default) then merge by overriding existing values
function system.merge(self, sys, override)
   if override == nil then override = true end

   log("merging %s into parent (override: %s)", sys._srcfile, override)

   local function merge_block(x)
      for i,b in ipairs(self.blocks) do
	 if b.name == x.name then
	    if override then
	       log("  block: replacing %s with %s", tab2str(b), tab2str(x))
	       self.blocks[i] = x
	    else
	       log("  block: skipping %s with %s", tab2str(b), tab2str(x))
	    end
	    return
	 end
      end
      -- not match found, append it
      log("  block: appending %s", tab2str(x))
      insert(self.blocks, x)
   end

   local function merge_config(x)
      for _,c in ipairs(self.configurations) do

	 -- if it exists, merge it config by config
	 if c.name == x.name then
	    local dest = c.config
	    local src = x.config

	    for k,v in pairs(src) do
	       if dest[k] then
		  if override then
		     log("  config: replacing %s.%s with %s", c.name, k, tab2str(src[k]))
		     dest[k] = src[k]
		  else
		     log("  config: skipping %s.%s with %s", c.name, k, tab2str(src[k]))
		  end
	       else
		  log("  config: adding %s.%s with %s", c.name, k, tab2str(src[k]))
		  dest[k] = src[k]
	       end
	    end
	    return
	 end
      end
      log("  config: appending %s", tab2str(x))
      insert(self.configurations, x)
   end

   local function merge_conn(x)
      for i,c in ipairs(self.connections) do
	 if c.src == x.src and c.tgt == x.tgt then
	    if override then
	       log("  conn: replacing %s with %s", tab2str(c), tab2str(x))
	       self.connections[i] = x
	    else
	       log("  conn: skipping %s with %s", tab2str(c), tab2str(x))
	    end
	    return
	 end
      end
      log("  conn: appending %s", tab2str(x))
      insert(self.connections, x)
   end

   local function merge_ndcfg(x, name)
      if self.node_configurations[name] then
	 if override then
	    log("  ndcfg: replacing nodecfg %s (%s) with %s",
		name, tab2str(self.node_configurations[name]), tab2str(x))
	    self.node_configurations[name] = x
	 else
	    log("  ndcfg: skipping override of nodecfg %s (%s) with %s",
		name, tab2str(self.node_configurations[name]), tab2str(x))
	 end
	 return
      end
      self.node_configurations[name] = x
   end

   local function merge_subsys(x, name)
      if self.subsystems[name] then
	 if override then
	    log("  subsys: replacing subsys %s", name)
	    self.subsystems[name] = x
	 else
	    log("  subsys: skipping override of subsys %s", name)
	 end
	 return
      end
      self.subsystems[name] = x
   end

   foreach(function (imp) insert(self.imports, imp) end, sys.imports)
   foreach(function (e)
	 for _, x in ipairs(self.extern_blocks) do if x == e then return end end
	 insert(self.extern_blocks, e)
	   end, sys.extern_blocks)
   foreach(merge_block, sys.blocks)
   foreach(merge_config, sys.configurations)
   foreach(merge_conn, sys.connections)
   foreach(merge_ndcfg, sys.node_configurations)
   foreach(merge_subsys, sys.subsystems)

   -- The merged-in blocks, configs and connections still carry the
   -- metadata resolved against *their* system: _src/_tgt point into
   -- sys' block list (or are false, since a reference into self could
   -- not resolve there), and _parent/_index/_fqn name the wrong
   -- system. Re-resolve everything against the merged result.
   --
   -- Without this an overlay could only override configs of blocks the
   -- base model already declared: any connection it added was reported
   -- as "unknown src/tgt block" even when both endpoints existed after
   -- the merge.
   system_populate_meta(self)
end

--- Launch a blockdiagram system
-- @param self system specification to load
-- @param t configuration table
-- @return nd node handle
function system.launch(self, t)

   if self:validate(false) > 0 then
      self:validate(true)
      error("system validation failed")
   end

   -- work on a deep copy to avoid mutating the original system spec
   -- (e.g. preproc_configs replaces #blockrefs with C pointers)
   local s = utils.deepcopy(self)
   system_populate_meta(s)

   -- fire it up
   t = t or {}
   t.nodename = t.nodename or "n"
   M.LOG_STDERR = t.use_stderr or false

   local nd = t.nd or ubx.node_create(t.nodename,
					{ loglevel=t.loglevel,
					  mlockall=t.mlockall,
					  dumpable=t.dumpable })

   def_loggers(nd, "launch")

   local ok, err = pcall(function()
      import_modules(nd, s)
      create_blocks(nd, s)
      local NC = build_nodecfg_tab(nd, s)
      configure_blocks(nd, s, NC)
      -- drop our refs: a value's refcnt > 0 now means configs share it
      for _,d in pairs(NC) do ubx.data_release(d) end
      connect_blocks(nd, s)
      late_checks(t, nd)
      if not t.nostart then system.startup(s, nd) end
   end)

   if not ok then
      if not t.nd then ubx.node_rm(nd) end
      error(err, 0)
   end

   return nd
end

-- exports
M.is_system = is_system
M.system = system
M.system_spec = system_spec
M.load = load
M.load_str = load_str
M.param = param
M.params_begin = params_begin
M.params_end = params_end
M.with_params = with_params
M.parse_defines = parse_defines
M.params_write = params_write

return M
