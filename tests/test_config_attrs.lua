-- configs looked up by a block's init hook can only be set in state
-- preinit; all others also while inactive. libubx observes the
-- lookups, blocks declare nothing

local lu = require("luaunit")
local ubx = require("ubx")
local ffi = require("ffi")
local bit = require("bit")

local assert_equals = lu.assert_equals
local assert_not_equals = lu.assert_not_equals
local assert_error_msg_contains = lu.assert_error_msg_contains

local nd

-- reads through the Lua path (ubx_config_get + c.value): init reads
-- "ini", "cond" only if ini == 1, creates and reads "late", creates
-- "late2"; it fails if ini == 99. start reads "sta"
local LB = [[
local ubx = require("ubx")
local ffi = require("ffi")

function preinit(b)
   b = ffi.cast("ubx_block_t*", b)
   ubx.config_add(b, "ini", "read in init", "int")
   ubx.config_add(b, "cond", "read in init if ini == 1", "int")
   ubx.config_add(b, "sta", "read in start", "int")
   return true
end

function init(b)
   b = ffi.cast("ubx_block_t*", b)
   local ini = b:c("ini"):tolua()
   if ini == 1 then local _ = b:c("cond"):tolua() end
   ubx.config_add(b, "late", "created and read by init", "int")
   ubx.config_add(b, "late2", "created by init", "int")
   local _ = b:c("late"):tolua()
   return ini ~= 99
end

function start(b)
   b = ffi.cast("ubx_block_t*", b)
   local _ = b:c("sta"):tolua()
   return true
end

function cleanup(b)
   b = ffi.cast("ubx_block_t*", b)
   ubx.ubx.ubx_config_rm(b, "late")
   ubx.ubx.ubx_config_rm(b, "late2")
end
]]

-- init adds "dyn" on every init and cleanup keeps it (like lsdb-intf);
-- init reads "ext" if someone added it
local LB2 = [[
local ubx = require("ubx")
local ffi = require("ffi")

function init(b)
   b = ffi.cast("ubx_block_t*", b)
   ubx.config_add(b, "dyn", "created by init, read in start", "int")
   local ext = b:c("ext")
   if ext ~= nil then local _ = ext:tolua() end
   return true
end

function start(b)
   b = ffi.cast("ubx_block_t*", b)
   local _ = b:c("dyn"):tolua()
   return true
end
]]

TestConfigAttrs = {}

function TestConfigAttrs:setup()
   nd = ubx.node_create("test_config_attrs", { loglevel = ffi.C.UBX_LOGLEVEL_CRIT })
   ubx.load_module(nd, "stdtypes")
   ubx.load_module(nd, "luablock")
   ubx.load_module(nd, "ramp")
   ubx.load_module(nd, "random")
end

function TestConfigAttrs:teardown()
   ubx.node_rm(nd)
   nd = nil
end

local function create_lb(ini)
   local b = ubx.block_create(nd, "ubx/luablock", "lb", { lua_str = LB })
   assert_equals(ubx.block_tostate(b, 'preinit'), 0)
   ubx.block_preinit(b)
   ubx.set_config(b, "ini", ini or 0)
   return b
end

local function init_read(b, name)
   return bit.band(b:c(name).attrs, ffi.C.CONFIG_ATTR_INIT_READ) ~= 0
end

function TestConfigAttrs:test_settable_unless_read_by_init()
   local b = create_lb(0)
   assert_equals(ubx.block_tostate(b, 'inactive'), 0)
   assert_error_msg_contains("was read by init", ubx.set_config, b, "ini", 2)
   ubx.set_config(b, "sta", 2)
   ubx.set_config(b, "cond", 2)	-- not read with ini == 0
   assert_equals(ubx.block_tostate(b, 'active'), 0)
   assert_error_msg_contains("while the block is active", ubx.set_config, b, "sta", 3)
   assert_equals(b:c("sta"):tolua(), 2)
end

function TestConfigAttrs:test_conditional_read()
   local b = create_lb(1)
   assert_equals(ubx.block_tostate(b, 'inactive'), 0)
   assert_error_msg_contains("was read by init", ubx.set_config, b, "cond", 2)
end

function TestConfigAttrs:test_created_and_read_by_init()
   local b = create_lb(0)
   assert_equals(ubx.block_tostate(b, 'inactive'), 0)
   assert_error_msg_contains("created and read by init", ubx.set_config, b, "late", 1)
   ubx.set_config(b, "late2", 1)
end

function TestConfigAttrs:test_cleanup_clears()
   local b = create_lb(1)
   assert_equals(ubx.block_tostate(b, 'inactive'), 0)
   assert_equals(ubx.block_tostate(b, 'preinit'), 0)
   lu.assert_false(init_read(b, "ini"))
   lu.assert_false(init_read(b, "cond"))
   ubx.set_config(b, "ini", 0)
   assert_equals(ubx.block_tostate(b, 'inactive'), 0)
   ubx.set_config(b, "cond", 3)
end

function TestConfigAttrs:test_failed_init_clears()
   local b = create_lb(99)
   assert_not_equals(ubx.ubx.ubx_block_init(b), 0)
   lu.assert_false(init_read(b, "ini"))
   lu.assert_true(b.loglevel == nil)
end

-- a config_add of an existing config is not a read
function TestConfigAttrs:test_readd_in_init_not_a_read()
   local b = ubx.block_create(nd, "ubx/luablock", "lb2", { lua_str = LB2 })
   assert_equals(ubx.block_tostate(b, 'inactive'), 0)
   assert_equals(ubx.block_tostate(b, 'preinit'), 0)
   assert_equals(ubx.block_tostate(b, 'inactive'), 0)
   ubx.set_config(b, "dyn", 1)
end

-- a config added from outside and read by init is not "created and read by init"
function TestConfigAttrs:test_outside_added_read_by_init()
   local b = ubx.block_create(nd, "ubx/luablock", "lb2", { lua_str = LB2 })
   ubx.block_preinit(b)
   assert_equals(b:config_add("ext", "", "int"), 0)
   assert_equals(ubx.block_tostate(b, 'inactive'), 0)
   local ok, err = pcall(ubx.set_config, b, "ext", 1)
   lu.assert_false(ok)
   lu.assert_str_contains(err, "was read by init")
   lu.assert_not_str_contains(err, "created and read by init")
end

-- the block method takes attrs too
function TestConfigAttrs:test_method_config_add_attrs()
   local b = create_lb(0)
   assert_equals(b:config_add("y", "", "int", ffi.C.CONFIG_ATTR_CHECKLATE), 0)
   assert_not_equals(bit.band(b:c("y").attrs, ffi.C.CONFIG_ATTR_CHECKLATE), 0)
end

-- internal bits can not be passed to config_add
function TestConfigAttrs:test_internal_bits_masked()
   local b = create_lb(0)
   assert_equals(ubx.config_add(b, "x", "", "int", ffi.C.CONFIG_ATTR_INIT_READ), 0)
   lu.assert_false(init_read(b, "x"))
end

-- libubx reads loglevel for the block in init, also when unset
function TestConfigAttrs:test_loglevel_read_by_init()
   local b = ubx.block_create(nd, "ubx/ramp", "r", { type_name = "double", slope = 1 })
   assert_equals(ubx.block_tostate(b, 'inactive'), 0)
   assert_error_msg_contains("was read by init", ubx.set_config, b, "loglevel", 7)
end

-- a config settable while inactive has its min/max checked before start
function TestConfigAttrs:test_minmax_before_start()
   local b = ubx.block_create(nd, "ubx/random", "rnd", { min_max_config = { min = 1, max = 2 } })
   assert_equals(ubx.block_tostate(b, 'inactive'), 0)
   ubx.set_config(b, "min_max_config", { { min = 1, max = 2 }, { min = 3, max = 4 } })
   assert_not_equals(ubx.ubx.ubx_block_start(b), 0)
end

-- a resize to the same length keeps the data in place
function TestConfigAttrs:test_resize_same_len_in_place()
   local d = ubx.data_alloc(nd, "double", 2)
   local p = d.data
   assert_equals(ubx.data_resize(d, 2), true)
   assert_equals(d.data, p)
end

-- a shrink only reduces the length: the data stays in place
function TestConfigAttrs:test_shrink_in_place()
   local d = ubx.data_alloc(nd, "int", 4)
   ubx.data_set(d, { 1, 2, 3, 4 })
   local p = d.data
   assert_equals(ubx.data_resize(d, 1), true)
   assert_equals(d.data, p)
   assert_equals(ubx.data_resize(d, 0), true)
   assert_equals(d.data, p)
   lu.assert_true(d:isnull())
   -- regrowing zeroes the new elements
   assert_equals(ubx.data_resize(d, 3), true)
   assert_equals(ubx.data_tolua(d), { 0, 0, 0 })
end

-- set_config sets the exact length of the new value (F58)
function TestConfigAttrs:test_set_config_shrinks()
   local b = ubx.block_create(nd, "ubx/ramp", "r")
   ubx.set_config(b, "type_name", "a longer string")
   ubx.set_config(b, "type_name", "double")
   assert_equals(b:c("type_name"):tolua(), "double")
   assert_equals(tonumber(b:c("type_name").value.len), 7)
   assert_equals(ubx.block_tostate(b, 'preinit'), 0)
   ubx.block_preinit(b)

   ubx.set_config(b, "slope", { 1, 2, 3 })
   assert_equals(b:c("slope"):tolua(), { 1, 2, 3 })
   ubx.set_config(b, "slope", { 5 })
   assert_equals(tonumber(b:c("slope").value.len), 1)
   assert_equals(b:c("slope"):tolua(), 5)
   ubx.set_config(b, "slope", {})
   lu.assert_true(b:c("slope"):isnull())

end

-- a table set replaces the whole value, a failed set changes nothing
function TestConfigAttrs:test_set_replaces_value()
   local d = ubx.data_alloc(nd, "struct random_config", 1)
   ubx.data_set(d, { min = 1, max = 2 }, true)
   ubx.data_set(d, { max = 7 }, true)
   assert_equals(ubx.data_tolua(d), { min = 0, max = 7 })

   local a = ubx.data_alloc(nd, "int", 1)
   ubx.data_set(a, { 1, 2, 3, 4 }, true)
   ubx.data_set(a, { [1] = 9, [3] = 8 }, true)
   assert_equals(ubx.data_tolua(a), { 9, 0, 8 })

   lu.assert_error(ubx.data_set, a, { 5, 6, "x" }, true)
   assert_equals(ubx.data_tolua(a), { 9, 0, 8 })

   -- beyond long/size_t on every target. not 2^40: with memory
   -- overcommit that allocation succeeds and the copy gets OOM killed
   for _,i in ipairs{ 2^62, 2^63 } do
      lu.assert_error(ubx.data_set, a, { [i] = 3 }, true)
      assert_equals(ubx.data_tolua(a), { 9, 0, 8 })
   end

   ubx.data_set(a, {}, true)
   lu.assert_true(a:isnull())
end

-- an empty string reads back as a string
function TestConfigAttrs:test_empty_string()
   local d = ubx.data_alloc(nd, "char", 1)
   ubx.data_set(d, "abc", true)
   ubx.data_set(d, "", true)
   assert_equals(ubx.data_tolua(d), "")
end

-- b->loglevel points into the config data, cleanup drops it: the
-- config may change until the next init
function TestConfigAttrs:test_loglevel_dropped_at_cleanup()
   local b = ubx.block_create(nd, "ubx/ramp", "r", { type_name = "double", slope = 1, loglevel = 6 })
   assert_equals(ubx.block_tostate(b, 'inactive'), 0)
   assert_not_equals(b.loglevel, nil)
   assert_equals(ubx.block_tostate(b, 'preinit'), 0)
   lu.assert_true(b.loglevel == nil)
   ubx.set_config(b, "loglevel", { 7, 7 })
   assert_equals(ubx.block_tostate(b, 'inactive'), 0)
   assert_equals(b.loglevel[0], 7)
end

if not _RUNNER then os.exit(lu.LuaUnit.run()) end
