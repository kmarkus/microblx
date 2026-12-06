--
-- Test the ubx/simple_fifo example iblock
--

local lu = require("luaunit")
local ubx = require("ubx")
local ffi = require("ffi")

local assert_equals = lu.assert_equals

local nd

TestSimpleFifo = {}

function TestSimpleFifo:setup()
   nd = ubx.node_create("test_simple_fifo", { loglevel = ffi.C.UBX_LOGLEVEL_CRIT })
   ubx.load_module(nd, "stdtypes")
   ubx.load_module(nd, "simple_fifo")
   ubx.ffi_load_types(nd)
end

function TestSimpleFifo:teardown()
   ubx.node_rm(nd)
   nd = nil
end

-- fifo of 4 ints
local function create(policy)
   local ib = ubx.block_create(nd, "ubx/simple_fifo", "f", {
      fifo_size = 16, overrun_policy = policy })
   assert_equals(ubx.block_tostate(ib, 'active'), 0)
   return ib
end

local function put(ib, vals)
   local d = ubx.data_alloc(nd, "int", #vals)
   ubx.data_set(d, vals)
   ubx.interaction_write(ib, d)
end

-- read up to len ints, return them as a table
local function get(ib, len)
   local d = ubx.data_alloc(nd, "int", len or 1)
   local n = tonumber(ubx.interaction_read(ib, d))
   local p, res = ffi.cast("int *", d.data), {}
   for k = 0, n - 1 do res[#res+1] = p[k] end
   return res, n
end

function TestSimpleFifo:test_order()
   local ib = create()
   put(ib, { 1 })
   put(ib, { 2, 3 })
   assert_equals(get(ib), { 1 })
   assert_equals(get(ib), { 2 })
   assert_equals(get(ib), { 3 })
   assert_equals(get(ib), {})
end

-- reads take as many elements as are there and fit
function TestSimpleFifo:test_partial_read()
   local ib = create()
   put(ib, { 1, 2, 3 })
   assert_equals(get(ib, 2), { 1, 2 })
   assert_equals(get(ib, 4), { 3 })
end

-- filling it exactly is full, not empty
function TestSimpleFifo:test_full()
   local ib = create(1)
   put(ib, { 1, 2, 3, 4 })
   put(ib, { 5 })			-- dropped
   assert_equals(get(ib, 8), { 1, 2, 3, 4 })
end

-- data written across the end of the buffer comes back intact
function TestSimpleFifo:test_wrap()
   local ib = create()
   for k = 0, 9 do
      put(ib, { 3*k, 3*k+1, 3*k+2 })
      assert_equals(get(ib, 8), { 3*k, 3*k+1, 3*k+2 })
   end
end

function TestSimpleFifo:test_drop_old()
   local ib = create(2)
   put(ib, { 1, 2, 3 })
   put(ib, { 4, 5 })			-- drops 1
   assert_equals(get(ib, 8), { 2, 3, 4, 5 })
end

function TestSimpleFifo:test_drop_new()
   local ib = create(1)
   put(ib, { 1, 2, 3 })
   put(ib, { 4, 5 })			-- dropped
   put(ib, { 6 })
   assert_equals(get(ib, 8), { 1, 2, 3, 6 })
end

function TestSimpleFifo:test_type_mismatch()
   local ib = create()
   put(ib, { 1 })
   local d = ubx.data_alloc(nd, "double", 1)
   ubx.data_set(d, 2.5)
   ubx.interaction_write(ib, d)		-- rejected
   assert_equals(tonumber(ib.read(ib, d)), ffi.C.ETYPE_MISMATCH)
   assert_equals(get(ib, 4), { 1 })
end

function TestSimpleFifo:test_invalid_policy()
   local ib = ubx.block_create(nd, "ubx/simple_fifo", "f", { overrun_policy = 3 })
   lu.assert_not_equals(ubx.block_tostate(ib, 'inactive'), 0)
end

os.exit(lu.LuaUnit.run())
