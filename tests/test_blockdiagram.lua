local luaunit=require("luaunit")
local utils=require("utils")
local ubx=require("ubx")
local bd = require("blockdiagram")


local assert_not_nil = luaunit.assert_not_nil
local assert_equals = luaunit.assert_equals
local assert_error_msg_equals = luaunit.assert_error_msg_equals
local assert_str_contains = luaunit.assert_str_contains

local NUM_BLOCKS = 10

local luablock = [[
local ubx=require "ubx"
local ffi=require("ffi")

function init(block)
   assert(ubx.port_add(block, "in", "test in-port", 0, "uint32_t", 1, nil, 0))
   return true
end

function cleanup(block)
   local b=ffi.cast("ubx_block_t*", block)
   assert(ubx.port_rm(block, "in"))
   ubx.info(b.nd, b.name, "cleanup, removed port 'in'")
end
]]

local function sys1_gen_blocks()
   local res = {}
   for i=1,NUM_BLOCKS do
      res[#res+1] = { name="uint32_ramp"..tostring(i),
		      type="ubx/ramp" }
   end

   for i=1,NUM_BLOCKS do
      res[#res+1] = { name="sink"..tostring(i),
		      type = "ubx/luablock" }
   end
   return res
end

local function sys1_gen_connections()
   local res = {}
   for i=1,NUM_BLOCKS do
      res[#res+1] = { src="uint32_ramp"..tostring(i)..".out",
		      tgt="sink"..tostring(i)..".in" }
   end
   return res
end

local function sys1_gen_configurations()
   local res = {}
   for i=1,NUM_BLOCKS do
      res[#res+1] = { name="uint32_ramp"..tostring(i), config = { type_name="uint32_t", slope=1 } }
   end

   for i=1,NUM_BLOCKS do
      res[#res+1] = { name="sink"..tostring(i), config = { lua_str=luablock}}
   end
   return res
end

TestBlockdiagram = {}

local _nd

function TestBlockdiagram:teardown()
   if _nd then ubx.node_rm(_nd) end
   _nd = nil
end

--- Test launching a simple composition
local sys1 = bd.system {
   imports = { "stdtypes", "ramp", "lfrb", "luablock" },
   blocks = sys1_gen_blocks(),
   connections = sys1_gen_connections(),
   configurations = sys1_gen_configurations(),
}

function TestBlockdiagram:test_launch()
   _nd=sys1:launch{nodename="sys1", nostart=true }
   assert_not_nil(_nd)
end


--- Test resolving a node config
local sys_ndcfg_res = bd.system {
   imports = { "stdtypes", "ramp" },
   blocks = { { name = "r1", type = "ubx/ramp" } },
   node_configurations = { foo = { type="int32_t", config = 33 } },
   configurations = { { name = "r1", config = { type_name="int32_t", start = 0, slope="&foo" } } }
}

function TestBlockdiagram:test_resolve_ndcfg()
   _nd = sys_ndcfg_res:launch{ nodename="test_resolve_ndcfg", nostart=true }
   assert_not_nil(_nd)
end

--- Test that an invalid node config is caught
local sys_invalid_ndcfg = bd.system {
   imports = { "stdtypes", "ramp" },
   blocks = { { name = "r1", type = "ubx/ramp" } },
   node_configurations = { foo = { type="int32_t", config = 33 } },
   configurations = { { name = "r1", config = { type_name="int32_t", start = 0, slope="&fooX" } } }
}

function TestBlockdiagram:test_resolve_ndcfg_invalid()
   local numerr, res = bd.system.validate(sys_invalid_ndcfg, false)
   assert_equals(numerr, 1)
   assert_equals(utils.strip_ansi(res.msgs[1]),
		 "err @ : unable to resolve node config &fooX")
end

--- Test resolving of #block
function TestBlockdiagram:test_resolve_block_hash()

   local sys = bd.system {
      imports = { "stdtypes", "ramp", "trig" },
      blocks = {
	 { name = "r1", type = "ubx/ramp" },
	 { name = "t1", type = "ubx/trig" }
      },

      configurations = {
	 { name = "r1", config = { type_name="int32_t", start=0, slope=1 } },
	 { name="t1",
	    config = {
	       chain0 = {
		  { b="#r1", num_steps=1, measure=0 } } } } } }

   _nd = sys:launch{ nodename="test_resolve_block_hash", nostart=true }
   assert_not_nil(_nd)
end

--- Test resolving of #block
function TestBlockdiagram:test_resolve_block_hash_invalid()

   local sys = bd.system {
      imports = { "stdtypes", "ramp", "trig" },
      blocks = {
	 { name = "r1", type = "ubx/ramp" },
	 { name = "t1", type = "ubx/trig" }
      },

      configurations = {
	 { name = "r1", config = { type_name="int32_t", start=0, slope=1 } },
	 { name="t1",
	    config = {
	       chain0 = {
		  { b="#g1", num_steps=1, measure=0 } } } } } }

   local numerr, res = bd.system.validate(sys, false)
   assert_equals(numerr, 1)
   assert_equals(utils.strip_ansi(res.msgs[1]),
		 "err @ : unable to resolve block ref #g1")
end

--- only a whole "#name" string is a block ref
function TestBlockdiagram:test_block_hash_anchored()
   local sys = bd.system {
      imports = { "stdtypes", "ramp" },
      blocks = { { name = "r1", type = "ubx/ramp" } },
      configurations = {
	 { name = "r1", config = { type_name="no#such", start=0, slope=1 } } } }

   assert_equals(bd.system.validate(sys, false), 0)
end

--- a connection without src and type is a validation error
function TestBlockdiagram:test_conn_missing_src_and_type()
   local sys = bd.system {
      imports = { "stdtypes", "ramp" },
      blocks = { { name = "r1", type = "ubx/ramp" } },
      connections = { { tgt = "r1.in" } } }

   local numerr, res = bd.system.validate(sys, false)
   assert_equals(numerr, 2)
   assert_str_contains(utils.strip_ansi(res.msgs[2]),
		       "non-existing src is missing type: nil -> r1.in")
end

--- Test that extern_blocks allows connections to external blocks
function TestBlockdiagram:test_extern_blocks_valid()

   local sys = bd.system {
      imports = { "stdtypes", "ramp", "lfrb" },
      extern_blocks = { "ext_blk" },
      blocks = {
	 { name = "r1", type = "ubx/ramp" },
      },
      connections = {
	 { src = "r1.out", tgt = "ext_blk.in" },
      },
      configurations = {
	 { name = "r1", config = { type_name="int32_t", start=0, slope=1 } },
      },
   }

   local numerr = bd.system.validate(sys, false)
   assert_equals(numerr, 0)
end

--- Test that a connection to an unknown block (not in blocks or extern_blocks) still fails
function TestBlockdiagram:test_extern_blocks_invalid()

   local sys = bd.system {
      imports = { "stdtypes", "ramp", "lfrb" },
      extern_blocks = { "ext_blk" },
      blocks = {
	 { name = "r1", type = "ubx/ramp" },
      },
      connections = {
	 { src = "r1.out", tgt = "typo_blk.in" },
      },
      configurations = {
	 { name = "r1", config = { type_name="int32_t", start=0, slope=1 } },
      },
   }

   local numerr, res = bd.system.validate(sys, false)
   assert(numerr > 0, "expected validation errors for unknown block ref")
end

--- Test launching extern_blocks into an existing node
function TestBlockdiagram:test_extern_blocks_launch()

   -- first create a node with a "core" block
   local core = bd.system {
      imports = { "stdtypes", "random", "lfrb" },
      blocks = {
	 { name = "core_rnd", type = "ubx/random" },
      },
      configurations = {
	 { name = "core_rnd", config = { min_max_config={min=1, max=100} } },
      },
   }

   _nd = core:launch{ nodename="test_extern", nostart=true }
   assert_not_nil(_nd)

   -- now load an auxiliary system that connects to the core block
   local aux = bd.system {
      imports = { "stdtypes", "random", "lfrb" },
      extern_blocks = { "core_rnd" },
      blocks = {
	 { name = "aux_rnd", type = "ubx/random" },
      },
      connections = {
	 { src = "core_rnd.rnd", tgt = "aux_rnd.seed" },
      },
      configurations = {
	 { name = "aux_rnd", config = { min_max_config={min=1, max=100} } },
      },
   }

   aux:launch{ nd = _nd, nostart=true }

   -- verify aux_rnd exists in the node
   local b = ubx.block_get(_nd, "aux_rnd")
   assert_not_nil(b)
end

--- Test load_str with Lua format (as used by lsdb-intf LoadUSCLua)
function TestBlockdiagram:test_load_str_lua()
   _nd = ubx.node_create("test_load_str_lua",
			   { loglevel=7 })
   ubx.load_module(_nd, "stdtypes")
   ubx.load_module(_nd, "ramp")

   local usc_lua = [[
return bd.system {
   imports = { "stdtypes", "ramp" },
   blocks = {
      { name = "r1", type = "ubx/ramp" },
   },
   configurations = {
      { name = "r1", config = { type_name="int32_t", start=0, slope=1 } },
   },
}
]]
   local sys = bd.load_str(usc_lua, 'lua')
   sys:launch{ nd=_nd, nostart=true }

   local b = ubx.block_get(_nd, "r1")
   assert_not_nil(b)
   assert_equals(b:get_block_state(), "inactive")
end

--- Test load_str with JSON format (as used by lsdb-intf LoadUSCJSON)
function TestBlockdiagram:test_load_str_json()
   local has_json = pcall(require, "cjson") or pcall(require, "json")
   if not has_json then
      print("skipping test_load_str_json: no json library")
      return
   end

   _nd = ubx.node_create("test_load_str_json",
			  { loglevel=7 })
   ubx.load_module(_nd, "stdtypes")
   ubx.load_module(_nd, "ramp")

   local usc_json = [[
{
   "imports": [ "stdtypes", "ramp" ],
   "blocks": [
      { "name": "jr1", "type": "ubx/ramp" }
   ],
   "configurations": [
      { "name": "jr1", "config": { "type_name": "int32_t", "start": 0, "slope": 1 } }
   ]
}
]]
   local sys = bd.load_str(usc_json, 'json')
   sys:launch{ nd=_nd, nostart=true }

   local b = ubx.block_get(_nd, "jr1")
   assert_not_nil(b)
   assert_equals(b:get_block_state(), "inactive")
end

--- the deprecated 'type' config is applied as 'type_name'
function TestBlockdiagram:test_deprecated_type()
   local sys = bd.system {
      imports = { "stdtypes", "ramp" },
      blocks = { { name = "r1", type = "ubx/ramp" } },
      configurations = { { name = "r1", config = { type="int32_t", slope=1 } } },
   }
   _nd = sys:launch{ nodename="test_deprecated_type", nostart=true }
   local b = ubx.block_get(_nd, "r1")
   assert_equals(b:c("type_name"):tolua(), "int32_t")
   assert_equals(b:get_block_state(), "inactive")
end

--- setting both 'type' and 'type_name' is an error
function TestBlockdiagram:test_deprecated_type_both()
   local sys = bd.system {
      imports = { "stdtypes", "ramp" },
      blocks = { { name = "r1", type = "ubx/ramp" } },
      configurations = {
	 { name = "r1", config = { type="int32_t", type_name="double", slope=1 } } },
   }
   luaunit.assert_error_msg_contains("both 'type' and 'type_name'", function()
      sys:launch{ nodename="test_deprecated_type_both", nostart=true }
   end)
end

--- a launch error message containing '%' must not be used as format
--- string when logged, which would hide the error
function TestBlockdiagram:test_launch_error_with_percent()
   local sys = bd.system {
      imports = { "stdtypes", "lfrb", "threshold" },
      blocks = { { name="t%d1", type="ubx/threshold" } },
      configurations = { { name="t%d1", config = { threshold=1, nonexistent=1 } } },
   }
   luaunit.assert_error_msg_contains("nonexistent", function()
      sys:launch{ nodename="test_launch_pct", nostart=true }
   end)
end

--- connecting blocks with '%' in their names logs these names at the
--- default loglevel: port-port, port-iblock and iblock-port, the
--- latter two with an ignored config and type
function TestBlockdiagram:test_launch_connect_with_percent()
   local sys = bd.system {
      imports = { "stdtypes", "lfrb", "ramp", "threshold" },
      blocks = {
	 { name="r%d1", type="ubx/ramp" },
	 { name="t%d1", type="ubx/threshold" },
	 { name="t%d2", type="ubx/threshold" },
	 { name="q%d1", type="ubx/lfrb" },
      },
      configurations = {
	 { name="r%d1", config = { type_name="double", slope=1 } },
	 { name="t%d1", config = { threshold=1 } },
	 { name="t%d2", config = { threshold=1 } },
	 { name="q%d1", config = { type_name="double", buffer_len=4 } },
      },
      connections = {
	 { src="r%d1.out", tgt="t%d1.in" },
	 { src="r%d1.out", tgt="q%d1", config = { buffer_len=8 } },
	 { src="q%d1", tgt="t%d2.in", type="ubx/lfrb" },
      },
   }
   local nd = sys:launch{ nodename="test_connect_pct", nostart=true }
   assert_not_nil(ubx.block_get(nd, "t%d2"))
   ubx.node_rm(nd)
end

--- verbose merge logs the source file name, which may contain '%'
function TestBlockdiagram:test_merge_verbose_with_percent()
   local sys = bd.system { blocks = { { name="a", type="ubx/threshold" } } }
   local other = bd.system { blocks = { { name="b", type="ubx/threshold" } } }
   other._srcfile = "dir%d/b.usc"
   -- capture the verbose output instead of printing it
   local out = {}
   local verbose, stderr = bd.VERBOSE, utils.stderr
   bd.VERBOSE = true
   utils.stderr = function(...) out[#out+1] = table.concat({...}) end
   local ok, e = pcall(sys.merge, sys, other)
   bd.VERBOSE, utils.stderr = verbose, stderr
   luaunit.assert_true(ok, e)
   assert_equals(#sys.blocks, 2)
   luaunit.assert_str_contains(table.concat(out, "\n"), "merging dir%d/b.usc into parent")
end

if not _RUNNER then os.exit( luaunit.LuaUnit.run() ) end
