local luaunit=require("luaunit")
local bd=require("blockdiagram")
local ubx=require("ubx")
local ffi=require("ffi")

local assert_equals = luaunit.assert_equals

local sys1 = bd.system {
   imports = { "stdtypes",
	       "random",
	       "ramp" },
   blocks = {
      { name="ramp1", type="ubx/ramp" },
      { name="ramp2", type="ubx/ramp" },
      { name="ramp3", type="ubx/ramp" },

      { name="rand1", type="ubx/random" },
      { name="rand2", type="ubx/random" },
      { name="rand3", type="ubx/random" },
   },

   node_configurations={
      ramp_start = { type="uint64_t", config=10 },
      ramp_slope = { type="uint64_t", config=345 },
      rand_conf = { type="struct random_config",
		    config={ min=222, max=333 },
      }
   },

   configurations = {
      { name="ramp1", config = { type_name="uint64_t", start="&ramp_start", slope="&ramp_slope" } },
      { name="ramp2", config = { type_name="uint64_t", start="&ramp_start", slope="&ramp_slope" } },
      { name="ramp3", config = { type_name="uint64_t", start="&ramp_start", slope="&ramp_slope" } },

      { name="rand1", config = { min_max_config="&rand_conf" } },
      { name="rand2", config = { min_max_config="&rand_conf" } },
      { name="rand3", config = { min_max_config="&rand_conf" } },
   },
}

local nd=nil

local function setup()
   nd = sys1:launch{ nodename="TestNodeCfg", nostart=true, loglevel=ffi.C.UBX_LOGLEVEL_WARN }
end

local function teardown()
   if nd then sys1:pulldown(nd) end
   nd=nil
end

TestNodeCfgScalar = {}
TestNodeCfgScalar.setup = setup
TestNodeCfgScalar.teardown = teardown

function TestNodeCfgScalar:test_initial_node_conf_rampstart()
   for i=1,3 do
      local blkcfg = nd:b("ramp"..i):c("start"):tolua()
      local nodecfg = sys1.node_configurations.ramp_start.config
      assert_equals(blkcfg, nodecfg, "ramp_start: nodecfg != blkconfig")
   end
end

function TestNodeCfgScalar:test_initial_node_conf_rampslope()
   for i=1,3 do
      local blkcfg = nd:b("ramp"..i):c("slope"):tolua()
      assert_equals(blkcfg, 345, "ramp_slope: nodecfg != blkconfig")
   end
end

-- a node config value is shared: a set would change it under the
-- other blocks, so it is refused in every state
local function assert_set_refused(bname, cname, val)
   local b = nd:b(bname)
   assert_equals(ubx.block_tostate(b, 'preinit'), 0)
   luaunit.assert_error_msg_contains("shares its value with other configs",
				     ubx.set_config, b, cname, val)
end

function TestNodeCfgScalar:test_node_conf_set_refused()
   assert_set_refused("ramp1", "start", 997755)
   assert_set_refused("ramp3", "slope", 11223344)
   for i=1,3 do
      assert_equals(nd:b("ramp"..i):c("start"):tolua(), 10)
      assert_equals(nd:b("ramp"..i):c("slope"):tolua(), 345)
   end
end

-- assigning a new value is allowed and only changes that block
function TestNodeCfgScalar:test_node_conf_reassign()
   local b = nd:b("ramp2")
   assert_equals(ubx.block_tostate(b, 'preinit'), 0)
   local d = ubx.data_alloc(nd, "uint64_t", 1)
   ubx.data_set(d, 7)
   assert_equals(ubx.config_assign(b:c("start"), d), 0)
   ubx.data_release(d)
   assert_equals(b:c("start"):tolua(), 7)
   assert_equals(nd:b("ramp1"):c("start"):tolua(), 10)
   assert_equals(nd:b("ramp3"):c("start"):tolua(), 10)
end

TestNodeCfgStruct = {}
TestNodeCfgStruct.setup = setup
TestNodeCfgStruct.teardown = teardown

function TestNodeCfgStruct:test_initial_node_conf_struct()
   for i=1,3 do
      local blkcfg = nd:b("rand"..i):c("min_max_config"):tolua()
      local nodecfg = sys1.node_configurations.rand_conf.config
      assert_equals(blkcfg.min, nodecfg.min, "rand cfg: nodecfg != blkconfig")
      assert_equals(blkcfg.max, nodecfg.max, "rand cfg: nodecfg != blkconfig")
   end
end

-- refused also while inactive (random reads it in start), and for
-- an array value that would resize it
function TestNodeCfgStruct:test_node_conf_struct_set_refused()
   local b = nd:b("rand2")
   assert_equals(ubx.block_tostate(b, 'inactive'), 0)
   luaunit.assert_error_msg_contains("shares its value with other configs",
				     ubx.set_config, b, "min_max_config", {min=29999, max=131313})
   luaunit.assert_error_msg_contains("shares its value with other configs",
				     ubx.set_config, b, "min_max_config",
				     { {min=1, max=11}, {min=2, max=22} })
   for i=1,3 do
      local blkcfg = nd:b("rand"..i):c("min_max_config"):tolua()
      assert_equals(blkcfg.min, 222)
      assert_equals(blkcfg.max, 333)
   end
end

-- a node config used by a single block is not shared: settable
TestNodeCfgSingle = {}

function TestNodeCfgSingle:test_single_user_settable()
   local sys = bd.system {
      imports = { "stdtypes", "ramp" },
      blocks = { { name="r", type="ubx/ramp" } },
      node_configurations = { slope = { type="double", config=2 } },
      configurations = {
	 { name="r", config = { type_name="double", slope="&slope" } } },
   }
   local n = sys:launch{ nodename="TestNodeCfgSingle", nostart=true,
			 loglevel=ffi.C.UBX_LOGLEVEL_WARN }
   local b = n:b("r")
   assert_equals(b:c("slope").value.refcnt, 0)
   assert_equals(ubx.block_tostate(b, 'preinit'), 0)
   ubx.set_config(b, "slope", 5)
   assert_equals(b:c("slope"):tolua(), 5)
   sys:pulldown(n)
end

if not _RUNNER then os.exit( luaunit.LuaUnit.run() ) end
