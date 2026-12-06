local luaunit = require("luaunit")
local ubx = require("ubx")
local ffi = require("ffi")

local assert_equals = luaunit.assert_equals

TestDemoBlocks = {}

-- module cleanup must remove what module init registered
local function load_unload(mod, proto)
   local nd = ubx.node_create("TestDemo_" .. mod, { loglevel=ffi.C.UBX_LOGLEVEL_ERR })
   ubx.load_module(nd, "stdtypes")
   local base = ubx.num_types(nd)
   local ok, m = pcall(ubx.load_module, nd, mod)
   luaunit.skipIf(not ok and tostring(m):match("no module"), mod .. " not built")
   assert_equals(ok, true, m)
   ubx.module_unload(nd, m)
   local left = ubx.ubx.ubx_block_get(nd, proto) ~= nil
   local ntypes = ubx.num_types(nd)
   ubx.node_rm(nd)
   assert_equals(left, false)
   assert_equals(ntypes, base)
end

function TestDemoBlocks:TestSkelletonCleanup() load_unload("skelleton", "ubx/skelleton") end
function TestDemoBlocks:TestCppdemoCleanup() load_unload("cppdemo", "ubx/cppdemo") end

-- skelleton passes in to out and outputs foo while in is empty
function TestDemoBlocks:TestSkelletonStep()
   local nd = ubx.node_create("TestSkelStep", { loglevel=ffi.C.UBX_LOGLEVEL_ERR })
   ubx.load_module(nd, "stdtypes")
   ubx.load_module(nd, "lfrb")
   local ok, m = pcall(ubx.load_module, nd, "skelleton")
   luaunit.skipIf(not ok and tostring(m):match("no module"), "skelleton not built")
   assert_equals(ok, true, m)
   local b = ubx.block_create(nd, "ubx/skelleton", "skel",
			      { foo = { foo=7, bar=1.5 } })
   local pout = ubx.port_clone_conn(b, "out", nil, 4)
   local pin = ubx.port_clone_conn(b, "in", 4)
   assert_equals(ubx.block_tostate(b, 'active'), 0)

   b:do_step()
   local len, val = pout:read()
   assert_equals(tonumber(len), 1)
   assert_equals(val:tolua().foo, 7)

   pin:write({ foo=9, bar=0 })
   b:do_step()
   len, val = pout:read()
   assert_equals(tonumber(len), 1)
   assert_equals(val:tolua().foo, 9)
   ubx.node_rm(nd)
end

-- cppdemo has an in-port foo and an out-port bar
function TestDemoBlocks:TestCppdemoPorts()
   local nd = ubx.node_create("TestCppdemoPorts", { loglevel=ffi.C.UBX_LOGLEVEL_ERR })
   ubx.load_module(nd, "stdtypes")
   local ok, m = pcall(ubx.load_module, nd, "cppdemo")
   luaunit.skipIf(not ok and tostring(m):match("no module"), "cppdemo not built")
   assert_equals(ok, true, m)
   local b = ubx.block_create(nd, "ubx/cppdemo", "cpp1")
   local foo = ubx.ubx.ubx_port_get(b, "foo")
   local bar = ubx.ubx.ubx_port_get(b, "bar")
   local foo_in = foo ~= nil and foo.in_type ~= nil
   local bar_out = bar ~= nil and bar.out_type ~= nil
   ubx.node_rm(nd)
   assert_equals(foo_in, true)
   assert_equals(bar_out, true)
end

if not _RUNNER then os.exit( luaunit.LuaUnit.run() ) end
