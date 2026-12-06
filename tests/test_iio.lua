local luaunit = require("luaunit")
local ubx = require("ubx")
local ffi = require("ffi")

local assert_equals = luaunit.assert_equals
local assert_not_nil = luaunit.assert_not_nil

local TYPE = "struct ubx_iio_channel_config"

TestIIO = {}

-- one module provides both blocks and their shared type, and removes
-- all of it on unload
function TestIIO:TestModule()
   local nd = ubx.node_create("TestIIO", { loglevel=ffi.C.UBX_LOGLEVEL_ERR })
   ubx.load_module(nd, "stdtypes")
   local base = ubx.num_types(nd)
   local ok, m = pcall(ubx.load_module, nd, "iio")
   luaunit.skipIf(not ok and tostring(m):match("no module"), "iio not built")
   assert_equals(ok, true, m)
   assert_equals(ubx.num_types(nd), base + 1)
   assert_not_nil(ubx.type_get(nd, TYPE))
   local iio = ubx.ubx.ubx_block_get(nd, "ubx/iio") ~= nil
   local iio_buf = ubx.ubx.ubx_block_get(nd, "ubx/iio_buf") ~= nil

   ubx.module_unload(nd, m)
   local ntypes = ubx.num_types(nd)
   local left = ubx.ubx.ubx_block_get(nd, "ubx/iio_buf") ~= nil
   ubx.node_rm(nd)
   assert_equals(iio, true)
   assert_equals(iio_buf, true)
   assert_equals(ntypes, base)
   assert_equals(left, false)
end

if not _RUNNER then os.exit( luaunit.LuaUnit.run() ) end
