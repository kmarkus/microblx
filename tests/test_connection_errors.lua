local lu = require("luaunit")
local ubx = require("ubx")
local bd = require("blockdiagram")
local ffi = require("ffi")

local LOGLEVEL = ffi.C.UBX_LOGLEVEL_WARN

local ni

TestConnectionErrors = {}

function TestConnectionErrors:setup()
   ubx.reset_block_uid()
end

function TestConnectionErrors:teardown()
   if ni then ubx.node_rm(ni) end
   ni = nil
end

--- Test that connecting ports with mismatched types fails validation
function TestConnectionErrors:TestTypeMismatch()
   local sys = bd.system {
      imports = { "stdtypes", "lfrb", "ramp" },
      blocks = {
	 { name = "r_uint", type = "ubx/ramp" },
	 { name = "r_int", type = "ubx/ramp" },
      },
      configurations = {
	 { name = "r_uint", config = { type_name = "uint32_t", start = 0, slope = 1 } },
	 { name = "r_int", config = { type_name = "int32_t", start = 0, slope = 1 } },
      },
      connections = {
	 { src = "r_uint.out", tgt = "r_int.out" },
      },
   }

   -- connecting two output ports should fail (tgt port is not an input)
   -- This will either fail validation or fail at launch
   -- create node explicitly so teardown can clean it up even if launch errors
   ni = ubx.node_create("TestTypeMismatch", { loglevel = LOGLEVEL })
   local ok, err = pcall(function()
      sys:launch({ nd = ni, nodename = "TestTypeMismatch", nostart = true, loglevel = LOGLEVEL })
   end)
   -- expect failure
   lu.assert_false(ok, "expected connection to fail for type/direction mismatch")
end

--- Test that connecting to a non-existent port fails
function TestConnectionErrors:TestNonExistentPort()
   local sys = bd.system {
      imports = { "stdtypes", "lfrb", "ramp" },
      blocks = {
	 { name = "r1", type = "ubx/ramp" },
	 { name = "r2", type = "ubx/ramp" },
      },
      configurations = {
	 { name = "r1", config = { type_name = "uint32_t", start = 0, slope = 1 } },
	 { name = "r2", config = { type_name = "uint32_t", start = 0, slope = 1 } },
      },
      connections = {
	 { src = "r1.out", tgt = "r2.nonexistent" },
      },
   }

   ni = ubx.node_create("TestNonExistentPort", { loglevel = LOGLEVEL })
   local ok, err = pcall(function()
      sys:launch({ nd = ni, nodename = "TestNonExistentPort", nostart = true, loglevel = LOGLEVEL })
   end)
   lu.assert_false(ok, "expected connection to fail for non-existent port")
end

--- Test that connecting to a non-existent block fails validation
function TestConnectionErrors:TestNonExistentBlock()
   local sys = bd.system {
      imports = { "stdtypes", "lfrb", "ramp" },
      blocks = {
	 { name = "r1", type = "ubx/ramp" },
      },
      configurations = {
	 { name = "r1", config = { type_name = "uint32_t", start = 0, slope = 1 } },
      },
      connections = {
	 { src = "r1.out", tgt = "ghost_block.in" },
      },
   }

   local numerr = sys:validate(false)
   lu.assert_true(numerr > 0, "expected validation errors for unknown block")
end

--- Test fan-out: one output connected to two inputs launches and connects
function TestConnectionErrors:TestFanOut()
   local sys = bd.system {
      imports = { "stdtypes", "lfrb", "saturation" },
      blocks = {
	 { name = "sat1", type = "ubx/saturation" },
	 { name = "sat2", type = "ubx/saturation" },
	 { name = "sat3", type = "ubx/saturation" },
      },
      configurations = {
	 { name = "sat1", config = { type_name="double", lower_limits = -10, upper_limits = 10 } },
	 { name = "sat2", config = { type_name="double", lower_limits = -10, upper_limits = 10 } },
	 { name = "sat3", config = { type_name="double", lower_limits = -10, upper_limits = 10 } },
      },
      connections = {
	 { src = "sat1.out", tgt = "sat2.in" },
	 { src = "sat1.out", tgt = "sat3.in" },
      },
   }

   local numerr = sys:validate(false)
   lu.assert_equals(numerr, 0)
   ni = sys:launch({ nodename = "TestFanOut", nostart = true, loglevel = LOGLEVEL })
   lu.assert_not_nil(ni)

   -- verify connection table: sat1.out should have two outgoing connections
   local conntab = ubx.build_conntab(ni)
   lu.assert_equals(#conntab.sat1[2].out.outgoing, 2)
   lu.assert_equals(#conntab.sat2[1]['in'].incoming, 1)
   lu.assert_equals(#conntab.sat3[1]['in'].incoming, 1)
end

--- Test fan-in: two outputs connected to same input
function TestConnectionErrors:TestFanIn()
   local sys = bd.system {
      imports = { "stdtypes", "lfrb", "saturation" },
      blocks = {
	 { name = "sat1", type = "ubx/saturation" },
	 { name = "sat2", type = "ubx/saturation" },
	 { name = "sat3", type = "ubx/saturation" },
      },
      configurations = {
	 { name = "sat1", config = { type_name="double", lower_limits = -10, upper_limits = 10 } },
	 { name = "sat2", config = { type_name="double", lower_limits = -10, upper_limits = 10 } },
	 { name = "sat3", config = { type_name="double", lower_limits = -10, upper_limits = 10 } },
      },
      connections = {
	 { src = "sat1.out", tgt = "sat3.in" },
	 { src = "sat2.out", tgt = "sat3.in" },
      },
   }

   local numerr = sys:validate(false)
   lu.assert_equals(numerr, 0)
   ni = sys:launch({ nodename = "TestFanIn", nostart = true, loglevel = LOGLEVEL })
   lu.assert_not_nil(ni)
end

--- Test that buffer_len config is applied to auto-created iblock
function TestConnectionErrors:TestBufferLenConfig()
   local sys = bd.system {
      imports = { "stdtypes", "lfrb", "saturation" },
      blocks = {
	 { name = "sat1", type = "ubx/saturation" },
	 { name = "sat2", type = "ubx/saturation" },
      },
      configurations = {
	 { name = "sat1", config = { type_name="double", lower_limits = -10, upper_limits = 10 } },
	 { name = "sat2", config = { type_name="double", lower_limits = -10, upper_limits = 10 } },
      },
      connections = {
	 { src = "sat1.out", tgt = "sat2.in", config = { buffer_len = 42 } },
      },
   }

   ni = sys:launch({ nodename = "TestBufferLen", loglevel = LOGLEVEL })
   lu.assert_not_nil(ni)
   lu.assert_equals(ni:b("i_00000001"):c("buffer_len"):tolua(), 42)
end

--- iblocks without a read (hexdump) or write (iconst) operation must
--- not be connected in that direction: port access would call NULL
function TestConnectionErrors:TestIblockMissingOp()
   ni = ubx.node_create("TestIblockMissingOp", { loglevel = ffi.C.UBX_LOGLEVEL_CRIT })
   for _, m in ipairs{ "stdtypes", "hexdump", "iconst", "saturation" } do
      ubx.load_module(ni, m)
   end
   ubx.block_create(ni, "ubx/saturation", "sat", {
		       type_name = "double", lower_limits = -1, upper_limits = 1 })
   ubx.block_create(ni, "ubx/hexdump", "hd")
   local ic = ubx.block_create(ni, "ubx/iconst", "ic", { type_name = "double" })
   -- value is created by init and needed by start
   ubx.block_init(ic)
   ubx.set_config(ic, "value", 0)
   ubx.block_tostate(ni:b("sat"), 'inactive')

   lu.assert_false(ubx.connect(ni, "hd", nil, "sat", "in"))
   lu.assert_false(ubx.connect(ni, "sat", "out", "ic", nil))
   lu.assert_true(ubx.connect(ni, "sat", "out", "hd", nil))
   lu.assert_true(ubx.connect(ni, "ic", nil, "sat", "in"))

   -- nothing NULL was connected: reading and writing is safe
   local d = ubx.data_alloc(ni, "double")
   local n = ubx.port_read(ni:b("sat"):p("in"), d)
   lu.assert_true(n >= 0)
end

-- ports in the wrong direction are refused, also when the types
-- differ (the mismatch log dereferenced the missing type)
function TestConnectionErrors:TestPortsConnectWrongDir()
   ni = ubx.node_create("TestPortsConnectWrongDir", { loglevel = ffi.C.UBX_LOGLEVEL_CRIT })
   for _, m in ipairs{ "stdtypes", "lfrb", "saturation" } do
      ubx.load_module(ni, m)
   end
   local s1 = ubx.block_create(ni, "ubx/saturation", "s1", {
		       type_name = "double", lower_limits = -1, upper_limits = 1 })
   local s2 = ubx.block_create(ni, "ubx/saturation", "s2", {
		       type_name = "double", lower_limits = -1, upper_limits = 1 })
   ubx.block_tostate(s1, 'inactive')
   ubx.block_tostate(s2, 'inactive')
   local ib = ubx.block_create(ni, "ubx/lfrb", "ib", { type_name = "double" })
   ubx.block_tostate(ib, 'active')

   lu.assert_equals(ubx.ubx.ubx_ports_connect(s1:p("in"), s2:p("in"), ib),
		 ffi.C.EINVALID_PORT_DIR)
end

if not _RUNNER then os.exit(lu.LuaUnit.run()) end
