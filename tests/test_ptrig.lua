local luaunit = require("luaunit")
local ubx = require("ubx")
local utils = require("utils")
local bd = require("blockdiagram")
local time = require("time")
local ffi = require("ffi")

local LOGLEVEL = ffi.C.UBX_LOGLEVEL_INFO

local assert_true = luaunit.assert_true
local assert_equals = luaunit.assert_equals
local assert_not_nil = luaunit.assert_not_nil
local assert_not_equals = luaunit.assert_not_equals

TestPtrig = {}

local count_num_trigs = [[
local ubx=require "ubx"

local p_ramp_cnt, p_test_result

function init(b)
   ubx.inport_add(b, "ramp_cnt", "ramp counter in", 0, "uint64_t", 1)
   ubx.outport_add(b, "test_result", "test results", 0, "int", 1)
   p_ramp_cnt = ubx.port_get(b, "ramp_cnt")
   p_test_result = ubx.port_get(b, "test_result")
   return true
end

local trig_cnt = 0
local test_result = 999

function step(b)
   local _, res = p_ramp_cnt:read()
   if trig_cnt ~= res:tolua() then
      test_result = -1
   end

   ubx.port_write(p_test_result, test_result)

   trig_cnt=trig_cnt+1
end

function cleanup(b)
   ubx.port_rm(b, "ramp_cnt")
   ubx.port_rm(b, "test_result")
end
]]

local sys1 = bd.system {
   imports = { "stdtypes", "ptrig", "ramp", "lfrb", "luablock" },
   blocks = {
      { name="ramp", type="ubx/ramp" },
      { name="tester", type="ubx/luablock" },
      { name="trig", type="ubx/ptrig" },
   },
   connections = {
      { src="ramp.out", tgt="tester.ramp_cnt" },
   },

   configurations = {
      { name="ramp", config = { type_name="uint64_t", start=0, slope=1 } },
      { name="tester", config = { lua_str=count_num_trigs } },
      { name="trig", config = { period = {sec=0, usec=100000 },
				chain0={
				   { b="#ramp" },
				   { b="#tester" } } } },
   },
}

function TestPtrig:TestCountNumTrigs()
   local nd = sys1:launch{ nodename="TestPtrig", nostart=true, loglevel=LOGLEVEL, nodename='sys1' }
   local p_result = ubx.port_clone_conn(nd:b("tester"), "test_result")
   sys1:startup(nd)
   ubx.clock_mono_sleep(1)
   nd:b("trig"):do_stop()
   local _, res = p_result:read()
   assert_equals(res:tolua(), 999)
   ubx.node_rm(nd)
end


---
--- timing statistics test
---

local dur_test_block_tmpl = [[
local ubx=require "ubx"

function step(b)
   ubx.clock_mono_sleep($SEC, $NSEC)
end
]]

local function gen_dur_test_block(sec, nsec)
   return utils.expand(dur_test_block_tmpl, { SEC=sec, NSEC=nsec})
end

local block_dur_us = {
   ['chain0,tb1'] = 10*1000,
   ['chain0,tb2'] = 50*1000,
   ['chain0,tb3'] = 100*1000,
   ['chain0,#total#'] = 160*1000
}


local sys2 = bd.system {
   imports = { "stdtypes", "ptrig", "lfrb", "luablock" },
   blocks = {
      { name="tb1", type="ubx/luablock" },
      { name="tb2", type="ubx/luablock" },
      { name="tb3", type="ubx/luablock" },
      { name="trig", type="ubx/ptrig" },
   },
   configurations = {
      { name="tb1", config = { lua_str=gen_dur_test_block(0, block_dur_us['chain0,tb1']*1000) } },
      { name="tb2", config = { lua_str=gen_dur_test_block(0, block_dur_us['chain0,tb2']*1000) } },
      { name="tb3", config = { lua_str=gen_dur_test_block(0, block_dur_us['chain0,tb3']*1000) } },
      { name="trig", config = { period = {sec=0, usec=20000 },
				tstats_mode=2,
				tstats_profile_path="./",
				chain0={
				   { b="#tb1" },
				   { b="#tb2" },
				   { b="#tb3" } } } },
   },
}


local min_eps = 0.15 -- 15%: the sleep must have actually happened
local max_eps = 0.50 -- 50%: loose upper bound; OS wakeup latency on SCHED_OTHER
                     -- is non-deterministic so this only catches obviously broken tstats

function TestPtrig:TestTstats()

   local function check_tstat(res)
      local min_us = time.ts2us(res.min)
      local max_us = time.ts2us(res.max)

      assert_true(min_us > block_dur_us[res.id],
		  res.id..
		     ": tstat.min ("..min_us.. " lower than allowed minimal dur ("..
		     block_dur_us[res.id]..")")
      assert_true(max_us < block_dur_us[res.id]*(1+max_eps),
		  res.id..
		     ": tstat.max ("..max_us..") larger than allowed max dur ("..
		     block_dur_us[res.id]*(1+max_eps)..")")
   end

   local nd = sys2:launch{ nodename="TestPtrig", nostart=true, loglevel=LOGLEVEL, nodename='sys2' }
   local p_tstats = ubx.port_clone_conn(nd:b("trig"), "tstats", 4)

   sys2:startup(nd)
   ubx.clock_mono_sleep(1)
   nd:b("trig"):do_stop()

   while true do
      local cnt, res = p_tstats:read()
      if cnt <= 0 then break end
      check_tstat(res:tolua())
   end

   ubx.node_rm(nd)
end


--
-- trig multichain
--

local sys3 = bd.system {
   imports = { "stdtypes", "trig", "lfrb", "cconst" },
   blocks = {
      { name="const0", type="ubx/cconst" },
      { name="const1", type="ubx/cconst" },
      { name="const2", type="ubx/cconst" },
      { name="const3", type="ubx/cconst" },
      { name="trig0", type="ubx/trig" },
   },

   configurations = {
      { name="const0", config = { type_name="int", value=1000 } },
      { name="const1", config = { type_name="int", value=1001 } },
      { name="const2", config = { type_name="int", value=1002 } },
      { name="const3", config = { type_name="int", value=1003 } },
      {
	 name="trig0", config = {
	    tstats_mode = 2,
	    tstats_profile_path = "./",
	    num_chains = 5,
	    chain0 = { { b="#const0" } },
	    chain1 = { { b="#const1" } },
	    chain2 = { { b="#const2" } },
	    chain3 = { { b="#const3" } },
	    -- empty: chain4 = { }
	 }
      }
   },
}

function TestPtrig:TestMultichainTrig()
   local nd = sys3:launch{ loglevel=LOGLEVEL, nodename='TestTrigMultichain' }

   local p_actchain = ubx.port_clone_conn(nd:b("trig0"), "active_chain")
   local p_const0 = ubx.port_clone_conn(nd:b("const0"), "out")
   local p_const1 = ubx.port_clone_conn(nd:b("const1"), "out")
   local p_const2 = ubx.port_clone_conn(nd:b("const2"), "out")
   local p_const3 = ubx.port_clone_conn(nd:b("const3"), "out")
   local b_trig0 = nd:b("trig0")

   local function rdports()
      local function rd(p)
	 local c, v = p:read()
	 assert_true(c >= 0)
	 if c == 0 then return false end
	 return v:tolua()
      end
      return { rd(p_const0), rd(p_const1), rd(p_const2), rd(p_const3) }
   end

   for _=1,10 do
      b_trig0:do_step();
      assert_equals(rdports(), { 1000, false, false ,false })
   end

   p_actchain:write(1)

   for _=1,10 do
      b_trig0:do_step();
      assert_equals(rdports(), { false, 1001, false ,false })
   end

   p_actchain:write(2)

   for _=1,10 do
      b_trig0:do_step();
      assert_equals(rdports(), { false, false, 1002 ,false })
   end

   -- test the empty chain
   p_actchain:write(4)

   for _=1,10 do
      b_trig0:do_step();
      assert_equals(rdports(), { false, false, false , false })
   end

   p_actchain:write(3)

   for _=1,10 do
      b_trig0:do_step();
      assert_equals(rdports(), { false, false, false , 1003 })
   end

   -- invalid chain
   p_actchain:write(99)

   for _=1,10 do
      b_trig0:do_step();
      assert_equals(rdports(), { false, false, false , 1003 })
   end

   -- invalid chain
   p_actchain:write(-1)

   for _=1,10 do
      b_trig0:do_step();
      assert_equals(rdports(), { false, false, false , 1003 })
   end

   -- back to 0
   p_actchain:write(0)
   for _=1,10 do
      b_trig0:do_step();
      assert_equals(rdports(), { 1000, false, false ,false })
   end

   ubx.node_rm(nd)
end

--
-- ptrig multichain
--
local sys4 = bd.system {
   imports = { "stdtypes", "ptrig", "lfrb", "cconst" },
   blocks = {
      { name="const0", type="ubx/cconst" },
      { name="const1", type="ubx/cconst" },
      { name="const2", type="ubx/cconst" },
      { name="const3", type="ubx/cconst" },
      { name="ptrig0", type="ubx/ptrig" },
   },

   configurations = {
      { name="const0", config = { type_name="int", value=1000 } },
      { name="const1", config = { type_name="int", value=1001 } },
      { name="const2", config = { type_name="int", value=1002 } },
      { name="const3", config = { type_name="int", value=1003 } },
      {
	 name="ptrig0", config = {
	    period = {sec=0, usec=100 },
	    tstats_mode = 2,
	    tstats_profile_path = "./",
	    num_chains = 4,
	    chain0 = { { b="#const0" } },
	    chain1 = { { b="#const1" } },
	    chain2 = { { b="#const2" } },
	    chain3 = { { b="#const3" } }
	 }
      }
   },
}

function TestPtrig:TestMultichainPtrig()
   -- clone before starting: without hot connect it is refused on
   -- running blocks
   local nd = sys4:launch{ nodename="TestPtrig", nostart=true, loglevel=LOGLEVEL, nodename='TestPtrigMultichain' }

   local p_actchain = ubx.port_clone_conn(nd:b("ptrig0"), "active_chain")
   local p_const0 = ubx.port_clone_conn(nd:b("const0"), "out")
   local p_const1 = ubx.port_clone_conn(nd:b("const1"), "out")
   local p_const2 = ubx.port_clone_conn(nd:b("const2"), "out")
   local p_const3 = ubx.port_clone_conn(nd:b("const3"), "out")
   sys4:startup(nd)
   local b_ptrig0 = nd:b("ptrig0")

   local function rdports()
      local function rd(p)
	 local c, v = p:read()
	 assert_true(c >= 0)
	 if c == 0 then return false end
	 return v:tolua()
      end
      while true do
	 local res = { rd(p_const0), rd(p_const1), rd(p_const2), rd(p_const3) }
	 if ( res[1] or res[2] or res[3] or res[4] ) then return res end
      end
   end

   local function switch_chain(id)
      p_actchain:write(id)
      -- clear out old values and ensure that new data is there for
      -- the assert rdports call:
      rdports()
   end

   -- allow ptrig to startup
   assert_equals(rdports(), { 1000, false, false ,false })

   switch_chain(1)
   assert_equals(rdports(), { false, 1001, false ,false })

   switch_chain(2)
   assert_equals(rdports(), { false, false, 1002 ,false })

   switch_chain(3)
   assert_equals(rdports(), { false, false, false , 1003 })

   -- invalid chain
   switch_chain(99)
   assert_equals(rdports(), { false, false, false , 1003 })

   -- invalid chain
   switch_chain(-1)
   assert_equals(rdports(), { false, false, false , 1003 })

   -- back to 0
   switch_chain(0)
   assert_equals(rdports(), { 1000, false, false ,false })

   b_ptrig0:do_stop()

   ubx.node_rm(nd)
end



--
-- period port test
--

local sys5 = bd.system {
   imports = { "stdtypes", "ptrig", "ramp", "lfrb" },
   blocks = {
      { name="ramp",  type="ubx/ramp" },
      { name="ptrig", type="ubx/ptrig" },
   },
   configurations = {
      { name="ramp", config = { type_name="uint64_t", start=0, slope=1 } },
      { name="ptrig", config = {
	 period = { sec=0, usec=20000 },  -- 20ms / 50 Hz
	 chain0 = { { b="#ramp" } }
      }},
   },
}

function TestPtrig:TestPeriodPort()
   local nd = sys5:launch{ nodename="TestPtrig", nostart=true, loglevel=LOGLEVEL, nodename='TestPeriodPort' }
   local p_period = ubx.port_clone_conn(nd:b("ptrig"), "period")
   local p_ramp   = ubx.port_clone_conn(nd:b("ramp"), "out", 1)

   sys5:startup(nd)

   -- run at 20ms for 500ms → ~25 steps. With buffer_len 1, lfrb is
   -- transiently empty while a write replaces the only element, so a
   -- plain read coinciding with a step returns no data: retry.
   ubx.clock_mono_sleep(0, 500000000)
   local _, v1 = p_ramp:read_timed(1)
   local steps_fast = v1:tolua()

   -- switch to 500ms period via port
   p_period:write({ sec=0, usec=500000 })

   -- run another 500ms at slow rate → at most 1-2 additional steps
   ubx.clock_mono_sleep(0, 500000000)
   local _, v2 = p_ramp:read_timed(1)
   local steps_slow = v2:tolua() - steps_fast

   nd:b("ptrig"):do_stop()
   ubx.node_rm(nd)

   assert_true(steps_fast > 10,
	       "expected >10 steps at 20ms period, got " .. steps_fast)
   assert_true(steps_slow < 5,
	       "expected <5 steps at 500ms period, got " .. steps_slow)
end

-- Guard the seconds term of the period->ns conversion. All other tests
-- use sec=0, so a dropped/miss-scaled 'sec' field (e.g. period_ns becoming
-- 0 -> busy loop) would otherwise go unnoticed. With a 1s period only the
-- immediate startup trigger fits into the run window.
local sys_sec = bd.system {
   imports = { "stdtypes", "ptrig", "ramp" },
   blocks = {
      { name="ramp",  type="ubx/ramp" },
      { name="ptrig", type="ubx/ptrig" },
   },
   configurations = {
      { name="ramp", config = { type_name="uint64_t", start=0, slope=1 } },
      { name="ptrig", config = {
	 period = { sec=1, usec=0 },  -- 1s
	 chain0 = { { b="#ramp" } }
      }},
   },
}

function TestPtrig:TestPeriodSeconds()
   local nd = sys_sec:launch{ nodename="TestPtrig", nostart=true, loglevel=ffi.C.UBX_LOGLEVEL_WARN,
			      nodename='TestPeriodSeconds' }
   local ramp = nd:b("ramp")

   sys_sec:startup(nd)
   ubx.clock_mono_sleep(0, 700000000)  -- 700ms < 1s period
   nd:b("ptrig"):do_stop()

   local steps = tonumber(ramp.stat_num_steps)
   ubx.node_rm(nd)

   -- exactly the startup trigger is expected; a broken sec conversion
   -- (period_ns ~ 0) would yield thousands of steps in 700ms
   assert_true(steps >= 1, "expected the startup trigger, got " .. steps .. " steps")
   assert_true(steps <= 5, "1s period yielded " .. steps ..
	       " steps in 700ms (sec term of period not honoured?)")
end

--
-- period_ns config: int64_t nanosecond alternative to 'period'
--

local sys_ns = bd.system {
   imports = { "stdtypes", "ptrig", "ramp", "lfrb" },
   blocks = {
      { name="ramp",  type="ubx/ramp" },
      { name="ptrig", type="ubx/ptrig" },
   },
   configurations = {
      { name="ramp", config = { type_name="uint64_t", start=0, slope=1 } },
      { name="ptrig", config = {
	 period_ns = 20000000,  -- 20ms / 50 Hz, via int64 ns config
	 chain0 = { { b="#ramp" } }
      }},
   },
}

function TestPtrig:TestPeriodNsConfig()
   local nd = sys_ns:launch{ nodename="TestPtrig", nostart=true, loglevel=ffi.C.UBX_LOGLEVEL_WARN,
			     nodename='TestPeriodNsConfig' }
   local ramp = nd:b("ramp")

   sys_ns:startup(nd)
   ubx.clock_mono_sleep(0, 500000000)  -- 500ms
   nd:b("ptrig"):do_stop()

   local steps = tonumber(ramp.stat_num_steps)
   ubx.node_rm(nd)

   assert_true(steps > 10,
	       "expected >10 steps at 20ms period_ns, got " .. steps)
end

-- 'period' and 'period_ns' are mutually exclusive: init must fail.
function TestPtrig:TestPeriodConfigConflict()
   local nd = ubx.node_create("period_conflict",
			      { loglevel = ffi.C.UBX_LOGLEVEL_ERR })
   ubx.load_module(nd, "stdtypes")
   ubx.load_module(nd, "ptrig")
   local b = ubx.block_create(nd, "ubx/ptrig", "pt",
      { period = { sec=0, usec=1000 }, period_ns = 1000000 })
   assert_not_nil(b)
   assert_not_equals(ubx.block_tostate(b, 'inactive'), 0,
      "init should fail when both period and period_ns are set")
   assert_equals(b.block_state, ffi.C.BLOCK_STATE_PREINIT)
   ubx.node_rm(nd)
end

-- the period_ns input port adopts a new period on the fly, like 'period'
function TestPtrig:TestPeriodNsPort()
   local nd = sys_ns:launch{ nodename="TestPtrig", nostart=true, loglevel=ffi.C.UBX_LOGLEVEL_WARN,
			     nodename='TestPeriodNsPort' }
   local p_period_ns = ubx.port_clone_conn(nd:b("ptrig"), "period_ns")
   local ramp = nd:b("ramp")

   sys_ns:startup(nd)

   -- run at 20ms for 500ms
   ubx.clock_mono_sleep(0, 500000000)
   local steps_fast = tonumber(ramp.stat_num_steps)

   -- switch to 500ms period via the period_ns port
   p_period_ns:write(500000000)

   -- run another 500ms at slow rate
   ubx.clock_mono_sleep(0, 500000000)
   local steps_slow = tonumber(ramp.stat_num_steps) - steps_fast

   nd:b("ptrig"):do_stop()
   ubx.node_rm(nd)

   assert_true(steps_fast > 10,
	       "expected >10 steps at 20ms period_ns, got " .. steps_fast)
   assert_true(steps_slow < 5,
	       "expected <5 steps at 500ms period_ns, got " .. steps_slow)
end

-- node_rm must stop active (thread-owning) blocks like ptrig before
-- the passive blocks they trigger. Otherwise the trigger thread keeps
-- stepping already stopped blocks ("cblock_step: block not active").
-- The probe block is created before the ptrig (i.e. earlier in hash
-- order) and its stop hook records whether the trigger was already
-- stopped at that point.
local probe_lua_str = [[
local ubx = require("ubx")
local ffi = require("ffi")

function stop(b)
   b = ffi.cast("ubx_block_t*", b)
   local trig = ubx.block_get(b.nd, "trigger")
   local f = assert(io.open("%s", "w"))
   if trig.block_state == ffi.C.BLOCK_STATE_ACTIVE then
      f:write("trigger-still-active")
   else
      f:write("ok")
   end
   f:close()
end
]]

function TestPtrig:TestNodeRmStopsTriggersFirst()
   local resfile = os.tmpname()

   local sys6 = bd.system {
      imports = { "stdtypes", "ptrig", "luablock" },
      blocks = {
	 -- probe first: under hash-order stopping it would be
	 -- stopped before the trigger
	 { name="probe",   type="ubx/luablock" },
	 { name="trigger", type="ubx/ptrig" },
      },
      configurations = {
	 { name="probe", config = { lua_str = string.format(probe_lua_str, resfile) } },
	 { name="trigger", config = {
	      period = { sec=0, usec=1000 },
	      chain0 = { { b="#probe" } }
	 }},
      },
   }

   local nd = sys6:launch{ loglevel=LOGLEVEL, nodename='TestNodeRmStopsTriggersFirst' }
   ubx.clock_mono_sleep(0, 50000000) -- 50ms
   ubx.node_rm(nd)

   local f = assert(io.open(resfile, "r"))
   local res = f:read("*a")
   f:close()
   os.remove(resfile)

   assert_equals(res, "ok")
end


--
-- SCHED_DEADLINE tests
--

local DEADLINE_ND_OPTS = { loglevel = ffi.C.UBX_LOGLEVEL_WARN }

local function make_deadline_node(name)
   local nd = ubx.node_create(name, DEADLINE_ND_OPTS)
   ubx.load_module(nd, "stdtypes")
   ubx.load_module(nd, "ptrig")
   return nd
end

-- Config-validation tests: ptrig_handle_config fails before pthread_create,
-- so no thread is created and no root privilege is needed.

function TestPtrig:TestDeadlineConfigMissingParam()
   local nd = make_deadline_node("dl_cfg_missing")
   local b = ubx.block_create(nd, "ubx/ptrig", "pt",
      { period = {sec=0, usec=1000}, sched_policy = "SCHED_DEADLINE" })
   assert_not_nil(b)
   assert_not_equals(ubx.block_tostate(b, 'inactive'), 0,
      "init should fail without sched_deadline config")
   assert_equals(b.block_state, ffi.C.BLOCK_STATE_PREINIT)
   ubx.node_rm(nd)
end

function TestPtrig:TestDeadlineConfigZeroRuntime()
   local nd = make_deadline_node("dl_cfg_zero_rt")
   local b = ubx.block_create(nd, "ubx/ptrig", "pt", {
      period         = { sec=0, usec=1000 },
      sched_policy   = "SCHED_DEADLINE",
      sched_deadline = { runtime_ns=0, deadline_ns=0, period_ns=0 },
   })
   assert_not_nil(b)
   assert_not_equals(ubx.block_tostate(b, 'inactive'), 0,
      "init should fail with runtime_ns=0")
   assert_equals(b.block_state, ffi.C.BLOCK_STATE_PREINIT)
   ubx.node_rm(nd)
end

function TestPtrig:TestDeadlineConfigConstraintViolation()
   local nd = make_deadline_node("dl_cfg_constraint")
   local b = ubx.block_create(nd, "ubx/ptrig", "pt", {
      period         = { sec=0, usec=1000 },
      sched_policy   = "SCHED_DEADLINE",
      sched_deadline = { runtime_ns=900000, deadline_ns=500000, period_ns=1000000 },
   })
   assert_not_nil(b)
   assert_not_equals(ubx.block_tostate(b, 'inactive'), 0,
      "init should fail when runtime_ns > deadline_ns")
   assert_equals(b.block_state, ffi.C.BLOCK_STATE_PREINIT)
   ubx.node_rm(nd)
end

-- SCHED_DEADLINE is rejected in non-initial user namespaces regardless of
-- CAP_SYS_NICE, so rootless containers (podman/docker) can't run this test.
-- The init userns has uid_map "0 0 4294967295"; anything else is a child ns.
local function in_root_userns()
   local f = io.open("/proc/self/uid_map", "r")
   if not f then return true end
   local line = f:read("*l"); f:close()
   local inner, outer, len = (line or ""):match("^%s*(%d+)%s+(%d+)%s+(%d+)")
   return inner == "0" and outer == "0"
          and tonumber(len) and tonumber(len) > 1000000
end

-- probe whether SCHED_DEADLINE is actually permitted (also needs
-- CAP_SYS_NICE, e.g. when run outside the run_tests.sh capsh wrapper).
-- chrt(1) is used to avoid altering this process' scheduling policy.
local function deadline_permitted()
   if not in_root_userns() then return false end
   local r = os.execute("chrt -d --sched-runtime 1000000 --sched-deadline 10000000 " ..
			"--sched-period 10000000 0 true >/dev/null 2>&1")
   return r == 0 or r == true
end

-- Functional test: ptrig with SCHED_DEADLINE config runs and steps correctly.
-- Requires CAP_SYS_NICE (run via run_tests.sh which grants it through capsh).
local sys_dl = bd.system {
   imports = { "stdtypes", "ptrig", "ramp", "lfrb" },
   blocks = {
      { name="ramp",  type="ubx/ramp" },
      { name="ptrig", type="ubx/ptrig" },
   },
   configurations = {
      { name="ramp", config = { type_name="uint64_t", start=0, slope=1 } },
      { name="ptrig", config = {
         period         = { sec=0, usec=10000 },  -- 10ms / 100Hz
         sched_policy   = "SCHED_DEADLINE",
         sched_deadline = { runtime_ns=5000000 },  -- 5ms WCET; deadline/period from 'period'
         chain0         = { { b="#ramp" } },
      }},
   },
}

function TestPtrig:TestDeadlineRuns()
   luaunit.skipIf(not deadline_permitted(),
      "SCHED_DEADLINE not permitted (needs CAP_SYS_NICE in root userns)")
   local nd = sys_dl:launch{ nodename="TestPtrig", nostart=true, loglevel=LOGLEVEL, nodename='TestDeadlineRuns' }
   local p_ramp = ubx.port_clone_conn(nd:b("ramp"), "out", 1)

   sys_dl:startup(nd)
   ubx.clock_mono_sleep(0, 500000000)  -- 500ms
   nd:b("ptrig"):do_stop()

   local cnt, val = p_ramp:read()
   local v = cnt > 0 and val:tolua() or nil
   ubx.node_rm(nd)

   assert_true(cnt > 0, "no ramp value received")
   assert_true(v > 10,
      "expected >10 steps in 500ms at 10ms period, got " .. tostring(v))
end

--
-- start/stop cycles: chain resources are released on stop and
-- reallocated on start; cleanup shuts the thread down cleanly
--
local sys_cycle = bd.system {
   imports = { "stdtypes", "ptrig", "ramp" },
   blocks = {
      { name="ramp",  type="ubx/ramp" },
      { name="ptrig", type="ubx/ptrig" },
   },
   configurations = {
      { name="ramp", config = { type_name="uint64_t", start=0, slope=1 } },
      { name="ptrig", config = {
	   period      = { sec=0, usec=1000 },  -- 1ms
	   tstats_mode = 2,                     -- per-block: blk_tstats alloc'd
	   chain0      = { { b="#ramp" } },
      }},
   },
}

function TestPtrig:TestStartStopCycles()
   local nd = sys_cycle:launch{ nodename="TestPtrig", nostart=true, loglevel=ffi.C.UBX_LOGLEVEL_WARN,
				nodename='TestStartStopCycles' }
   local ptrig = nd:b("ptrig")
   local ramp = nd:b("ramp")

   sys_cycle:startup(nd)

   local prev = 0
   for cycle = 1, 3 do
      ubx.clock_mono_sleep(0, 50000000)  -- 50ms
      assert_equals(ptrig:do_stop(), 0)

      local steps = tonumber(ramp.stat_num_steps)
      assert_true(steps > prev, "ramp did not step in cycle " .. cycle)
      prev = steps

      assert_equals(ptrig:do_start(), 0)
   end

   assert_equals(ptrig:do_stop(), 0)
   ubx.node_rm(nd)
end

local sys_hybrid = bd.system {
   imports = { "stdtypes", "ptrig", "ramp" },
   blocks = {
      { name="ramp",  type="ubx/ramp" },
      { name="ptrig", type="ubx/ptrig" },
   },
   configurations = {
      { name="ramp", config = { type_name="uint64_t", start=0, slope=1 } },
      { name="ptrig", config = {
	   period_ns     = 1000000,   -- 1ms
	   sleep_mode    = 2,         -- hybrid
	   busy_slack_ns = 50000,     -- 50us
	   timerslack_ns = 1,
	   chain0        = { { b="#ramp" } },
      }},
   },
}

-- hybrid sleep_mode: the block must init, run and produce steps
function TestPtrig:TestSleepModeHybrid()
   local nd = sys_hybrid:launch{ nodename="TestPtrig", nostart=true, loglevel=ffi.C.UBX_LOGLEVEL_WARN,
				 nodename='TestSleepModeHybrid' }
   local ramp = nd:b("ramp")

   sys_hybrid:startup(nd)
   ubx.clock_mono_sleep(0, 200000000)  -- 200ms
   nd:b("ptrig"):do_stop()

   local steps = tonumber(ramp.stat_num_steps)
   ubx.node_rm(nd)

   assert_true(steps > 10,
	       "expected >10 steps in hybrid sleep_mode, got " .. steps)
end

-- busy_slack_ns >= period is rejected: it would busy-wait the whole period
function TestPtrig:TestBusySlackExceedsPeriod()
   local nd = ubx.node_create("busy_slack_too_big",
			      { loglevel = ffi.C.UBX_LOGLEVEL_ERR })
   ubx.load_module(nd, "stdtypes")
   ubx.load_module(nd, "ptrig")
   local b = ubx.block_create(nd, "ubx/ptrig", "pt",
      { period_ns = 50000, sleep_mode = 2, busy_slack_ns = 50000 })
   assert_not_nil(b)
   assert_not_equals(ubx.block_tostate(b, 'inactive'), 0,
      "init should fail when busy_slack_ns >= period")
   assert_equals(b.block_state, ffi.C.BLOCK_STATE_PREINIT)
   ubx.node_rm(nd)
end

-- an out of range sleep_mode must be rejected
function TestPtrig:TestSleepModeInvalid()
   local nd = ubx.node_create("sleep_mode_invalid",
			      { loglevel = ffi.C.UBX_LOGLEVEL_ERR })
   ubx.load_module(nd, "stdtypes")
   ubx.load_module(nd, "ptrig")
   local b = ubx.block_create(nd, "ubx/ptrig", "pt",
      { period_ns = 1000000, sleep_mode = 3 })
   assert_not_nil(b)
   assert_not_equals(ubx.block_tostate(b, 'inactive'), 0,
      "init should fail for sleep_mode 3")
   assert_equals(b.block_state, ffi.C.BLOCK_STATE_PREINIT)
   ubx.node_rm(nd)
end

--
-- Overrun handling: a triggee that overruns must not shift the trigger
-- grid. ptrig drops the missed tick(s) and resumes on the original grid,
-- so every trigger stays at the same phase; the regression this guards
-- against fired one trigger immediately at an arbitrary phase instead.
--
local overrun_test_block_tmpl = [[
local ubx = require "ubx"

local PERIOD  = $PERIOD    -- ns
local BURN_AT = $BURN_AT   -- step index at which to overrun
local BURN_NS = $BURN_NS   -- how long to overrun for
local SKIP    = 2          -- startup steps to ignore

local p_postdev, p_offgrid
local cnt, t0s, t0ns, offgrid = 0, nil, nil, 0

function init(b)
   ubx.outport_add(b, "postdev", "phase deviation after the overrun [ns]",
		   0, "int64_t", 1)
   ubx.outport_add(b, "offgrid", "triggers off by more than PERIOD/4",
		   0, "int64_t", 1)
   p_postdev = ubx.port_get(b, "postdev")
   p_offgrid = ubx.port_get(b, "offgrid")
   return true
end

function step(b)
   local ts = ubx.gettime()
   cnt = cnt + 1

   if cnt == SKIP then
      t0s, t0ns = tonumber(ts.sec), tonumber(ts.nsec)
   elseif cnt > SKIP then
      -- relative to the first sample, so the values stay small
      local rel = (tonumber(ts.sec) - t0s) * 1000000000 +
	 (tonumber(ts.nsec) - t0ns)
      local ph = rel % PERIOD

      if ph > PERIOD/2 then ph = ph - PERIOD end
      ph = math.abs(ph)

      if cnt == BURN_AT + 1 then ubx.port_write(p_postdev, ph) end
      if ph > PERIOD/4 then
	 offgrid = offgrid + 1
	 ubx.port_write(p_offgrid, offgrid)
      end
   end

   if cnt == BURN_AT then ubx.nanowait(0, BURN_NS) end
end

function cleanup(b)
   ubx.port_rm(b, "postdev")
   ubx.port_rm(b, "offgrid")
end
]]

local OVR_PERIOD_NS = 20000000   -- 20ms
local OVR_BURN_NS   = 30000000   -- 30ms: overruns by 1.5 periods

local sys_overrun = bd.system {
   imports = { "stdtypes", "ptrig", "lfrb", "luablock" },
   blocks = {
      { name="ovr",   type="ubx/luablock" },
      { name="ptrig", type="ubx/ptrig" },
   },
   configurations = {
      { name="ovr", config = { lua_str = utils.expand(overrun_test_block_tmpl,
	 { PERIOD=OVR_PERIOD_NS, BURN_AT=8, BURN_NS=OVR_BURN_NS }) } },
      { name="ptrig", config = {
	   period_ns = OVR_PERIOD_NS,
	   chain0    = { { b="#ovr" } },
      }},
   },
}

function TestPtrig:TestOverrunKeepsGrid()
   local nd = sys_overrun:launch{ nodename="TestPtrig", nostart=true, loglevel=ffi.C.UBX_LOGLEVEL_WARN,
				  nodename='TestOverrunKeepsGrid' }
   local ptrig = nd:b("ptrig")
   local p_postdev = ubx.port_clone_conn(nd:b("ovr"), "postdev")
   local p_offgrid = ubx.port_clone_conn(nd:b("ovr"), "offgrid")
   local p_overrun = ubx.port_clone_conn(ptrig, "overrun_cnt")

   sys_overrun:startup(nd)
   ubx.clock_mono_sleep(0, 600000000)  -- 600ms: ~30 periods
   ptrig:do_stop()

   local pcnt, postdev = p_postdev:read()
   local cnt, offgrid = p_offgrid:read()
   local _, overruns = p_overrun:read()

   postdev = pcnt > 0 and tonumber(postdev:tolua()) or nil
   offgrid = cnt > 0 and tonumber(offgrid:tolua()) or 0
   overruns = tonumber(overruns:tolua())

   ubx.node_rm(nd)

   assert_true(overruns > 0,
	       "the injected overrun was not detected (overrun_cnt=0)")

   assert_not_nil(postdev, "no trigger after the overrun")

   -- the regression fired the first trigger after the overrun at ~half
   -- a period off the grid
   assert_true(postdev < OVR_PERIOD_NS / 4,
	       "first trigger after the overrun off the grid by "
		  .. postdev .. "ns (period " .. OVR_PERIOD_NS .. "ns)")

   -- a shifted grid moves all later triggers; tolerate single late
   -- wakeups (5-9ms seen on a single cpu bbb)
   assert_true(offgrid <= 2,
	       "trigger grid shifted after the overrun: " .. offgrid
		  .. " triggers off by more than a quarter period")
end

-- read all samples from a port_clone_conn port
local function drain(p)
   local res = {}
   while true do
      local cnt, v = p:read()
      if cnt <= 0 then return res end
      res[#res+1] = tonumber(v:tolua())
   end
end

-- the rtlog buffer outlives the process: tag block names per run
local RUN_ID = string.format("%x", os.time())

local function have_ubx_log()
   local r = os.execute("command -v ubx-log >/dev/null 2>&1")
   return r == 0 or r == true
end

-- messages logged by block 'bname', from a dump of the rtlog buffer
local function log_msgs(bname)
   local res = {}
   local f = assert(io.popen("ubx-log -N -F 2>/dev/null"))
   for l in f:lines() do
      local msg = l:match("^%[[%d%.]+%] " .. bname .. " %u+: (.*)$")
      if msg then res[#res+1] = msg end
   end
   f:close()
   return res
end

local function make_ptrig(nd, name, conf)
   ubx.load_module(nd, "stdtypes")
   ubx.load_module(nd, "lfrb")
   ubx.load_module(nd, "ptrig")
   return ubx.block_create(nd, "ubx/ptrig", name, conf)
end

-- Leaving free-run via the period_ns port must start a fresh grid.
-- The regression kept the grid anchored at start, so every period
-- spent free-running was reported as an overrun.
function TestPtrig:TestFreerunToPeriod()
   local PERIOD_NS = 10000000 -- 10ms
   local nd = ubx.node_create("TestFreerunToPeriod",
			      { loglevel=ffi.C.UBX_LOGLEVEL_ERR })
   local ptrig = make_ptrig(nd, "ptrig", { period_ns=0, latency_stats=1 })
   assert_equals(ubx.block_tostate(ptrig, 'inactive'), 0)
   local p_period_ns = ubx.port_clone_conn(ptrig, "period_ns")
   local p_overrun = ubx.port_clone_conn(ptrig, "overrun_cnt")
   local p_lat = ubx.port_clone_conn(ptrig, "latency_ns", 1024)

   assert_equals(ptrig:do_start(), 0)
   ubx.clock_mono_sleep(0, 200000000)  -- 200ms free-run: 20 periods
   p_period_ns:write(PERIOD_NS)
   ubx.clock_mono_sleep(0, 100000000)
   ptrig:do_stop()

   local overruns = drain(p_overrun)
   overruns = overruns[#overruns] or 0
   local maxlat = math.max(0, unpack(drain(p_lat)))
   ubx.node_rm(nd)

   -- allow one genuine overrun on a loaded machine
   assert_true(overruns <= 1, "leaving free-run reported " .. overruns .. " overruns")
   assert_true(maxlat < PERIOD_NS, "leaving free-run reported a latency of " .. maxlat .. "ns")
end

-- The first trigger after a start has no grid point it slept to, so it
-- must not emit a latency sample. The regression emitted the time since
-- anchoring the grid (a few us), which then became the logged min.
function TestPtrig:TestLatencyFirstCycle()
   local STEPS = 20
   local nd = ubx.node_create("TestLatencyFirstCycle",
			      { loglevel=ffi.C.UBX_LOGLEVEL_ERR })
   local ptrig = make_ptrig(nd, "ptrig", { period_ns=1000000, latency_stats=1,
					   autostop_steps=STEPS })
   assert_equals(ubx.block_tostate(ptrig, 'inactive'), 0)
   local p_lat = ubx.port_clone_conn(ptrig, "latency_ns", 1024)

   assert_equals(ptrig:do_start(), 0)
   ubx.clock_mono_sleep(0, 200000000)  -- autostop after ~20ms
   local nlat = #drain(p_lat)
   ubx.node_rm(nd)

   assert_equals(nlat, STEPS - 1)
end

-- The LATENCY summary covers one run, like the tstats, and skips the
-- first tstats_skip_first samples after every start. The regression
-- accumulated over all runs and skipped only after the first start.
function TestPtrig:TestLatencySummaryPerRun()
   luaunit.skipIf(not have_ubx_log(), "ubx-log not found")
   local SKIP = 5
   local bname = "latrun" .. RUN_ID
   local nd = ubx.node_create("TestLatencySummaryPerRun",
			      { loglevel=ffi.C.UBX_LOGLEVEL_INFO })
   local ptrig = make_ptrig(nd, bname, { period_ns=2000000, latency_stats=1,
					 tstats_skip_first=SKIP })
   assert_equals(ubx.block_tostate(ptrig, 'inactive'), 0)
   local p_lat = ubx.port_clone_conn(ptrig, "latency_ns", 1024)

   local nlat = {}
   for run = 1, 2 do
      assert_equals(ptrig:do_start(), 0)
      ubx.clock_mono_sleep(0, 100000000)  -- 100ms: ~50 samples
      assert_equals(ptrig:do_stop(), 0)
      nlat[run] = #drain(p_lat)
   end
   ubx.node_rm(nd)

   local cnt = {}
   for _, msg in ipairs(log_msgs(bname)) do
      cnt[#cnt+1] = tonumber(msg:match("^LATENCY: cnt (%d+),"))
   end
   assert_equals(cnt, { nlat[1] - SKIP, nlat[2] - SKIP })
end

local function tracing_build()
   for _, kv in ipairs(ubx.build_config()) do
      if kv[1] == "tracing" then return kv[2] ~= "OFF" end
   end
end

-- latency_break_ns never fires without a latency sample, so reject
-- the configs that cannot produce one rather than silently not tracing.
function TestPtrig:TestLatencyBreakInvalidConfig()
   luaunit.skipIf(not tracing_build(), "needs a TRACING build")
   local nd = ubx.node_create("TestLatencyBreakInvalidConfig",
			      { loglevel=ffi.C.UBX_LOGLEVEL_EMERG })
   local confs = {
      { period_ns=1000000, latency_stats=1, latency_break_ns=-1 },
      { period_ns=1000000, latency_break_ns=1000 },
      { period_ns=1000000, latency_stats=1, latency_break_ns=1000,
	sched_policy="SCHED_DEADLINE",
	sched_deadline={ runtime_ns=100000 } },
   }
   for i, conf in ipairs(confs) do
      local ptrig = make_ptrig(nd, "ptrig"..i, conf)
      assert_not_equals(ubx.block_tostate(ptrig, 'inactive'), 0)
   end
   ubx.node_rm(nd)
end

-- latency_stats is not measured under SCHED_DEADLINE, so init must warn.
-- The regression checked the policy before parsing it and never did.
function TestPtrig:TestLatencyDeadlineWarns()
   luaunit.skipIf(not have_ubx_log(), "ubx-log not found")
   local bname = "latdl" .. RUN_ID
   local nd = ubx.node_create("TestLatencyDeadlineWarns",
			      { loglevel=ffi.C.UBX_LOGLEVEL_WARN })
   local ptrig = make_ptrig(nd, bname, { period_ns=1000000, latency_stats=1,
					 sched_policy="SCHED_DEADLINE",
					 sched_deadline={ runtime_ns=100000 } })
   local ret = ubx.block_tostate(ptrig, 'inactive')
   ubx.node_rm(nd)

   local warned = false
   for _, msg in ipairs(log_msgs(bname)) do
      if msg:match("^latency_stats has no effect") then warned = true end
   end
   assert_equals(ret, 0)
   assert_true(warned, "no latency_stats warning with SCHED_DEADLINE")
end

-- A negative period_ns is rejected in the config and ignored on the
-- port. The regression took it as ~584 years: one bogus overrun, then
-- the thread slept forever and cleanup hung in pthread_join.
function TestPtrig:TestPeriodNsNegativeConfig()
   local nd = ubx.node_create("period_ns_negative",
			      { loglevel = ffi.C.UBX_LOGLEVEL_ERR })
   local b = make_ptrig(nd, "pt", { period_ns = -1 })
   assert_not_equals(ubx.block_tostate(b, 'inactive'), 0,
		     "init should fail for period_ns -1")
   assert_equals(b.block_state, ffi.C.BLOCK_STATE_PREINIT)
   ubx.node_rm(nd)
end

function TestPtrig:TestPeriodNsNegativePort()
   local nd = sys_ns:launch{ nodename="TestPtrig", nostart=true, loglevel=ffi.C.UBX_LOGLEVEL_CRIT,
			     nodename='TestPeriodNsNegativePort' }
   local p_period_ns = ubx.port_clone_conn(nd:b("ptrig"), "period_ns")
   local ramp = nd:b("ramp")

   sys_ns:startup(nd)
   p_period_ns:write(-1)
   ubx.clock_mono_sleep(0, 300000000)  -- 300ms at 20ms
   local steps = tonumber(ramp.stat_num_steps)

   -- check before stopping, which hangs on regression
   assert_true(steps > 5, "trigger stalled after period_ns -1: " .. steps .. " steps")

   nd:b("ptrig"):do_stop()
   ubx.node_rm(nd)
end

-- Stats are flushed when a run ends, not at thread start. The regression
-- also flushed during init, racing with start() configuring the chains,
-- and logged a stray "OVERRUNS: 0".
function TestPtrig:TestNoFlushBeforeStart()
   luaunit.skipIf(not have_ubx_log(), "ubx-log not found")
   local bname = "noflush" .. RUN_ID
   local nd = ubx.node_create("TestNoFlushBeforeStart",
			      { loglevel=ffi.C.UBX_LOGLEVEL_INFO })
   local ptrig = make_ptrig(nd, bname, { period_ns=1000000 })
   assert_equals(ubx.block_tostate(ptrig, 'inactive'), 0)
   ubx.clock_mono_sleep(0, 50000000)  -- let the thread park
   assert_equals(ptrig:do_start(), 0)
   ubx.clock_mono_sleep(0, 20000000)
   assert_equals(ptrig:do_stop(), 0)
   ubx.node_rm(nd)

   local n = 0
   for _, msg in ipairs(log_msgs(bname)) do
      if msg:match("^OVERRUNS:") then n = n + 1 end
   end
   assert_equals(n, 1)
end

-- cpuset: the thread writes its own tid to <cpuset>/tasks before
-- ptrig_init returns. A plain file stands in for the cgroup, so this
-- runs unprivileged and without cgroup v1.
local function cpuset_block(nd, cpuset)
   return ubx.block_create(nd, "ubx/ptrig", "ptrig_cpuset",
			   { period = { sec=0, usec=1000 }, cpuset=cpuset })
end

function TestPtrig:TestCpusetJoin()
   local dir = os.tmpname()
   os.remove(dir)
   os.execute("mkdir " .. dir)
   local f = io.open(dir .. "/tasks", "w"); f:close()

   local nd = ubx.node_create("TestCpusetJoin", { loglevel=ffi.C.UBX_LOGLEVEL_WARN })
   ubx.load_module(nd, "stdtypes")
   ubx.load_module(nd, "ptrig")
   local b = cpuset_block(nd, dir)
   local ret = ubx.block_init(b)

   f = io.open(dir .. "/tasks")
   local tid = tonumber(f:read("*l"))
   f:close()

   local st = tid and io.open("/proc/self/task/" .. tid .. "/stat")
   local own = st ~= nil
   if st then st:close() end
   ubx.node_rm(nd)
   os.remove(dir .. "/tasks")
   os.remove(dir)

   assert_equals(ret, 0)
   assert_not_nil(tid, "no tid written to tasks")
   assert_true(own, "tid " .. tostring(tid) .. " is not a thread of this process")
end

function TestPtrig:TestCpusetMissing()
   local nd = ubx.node_create("TestCpusetMissing", { loglevel=ffi.C.UBX_LOGLEVEL_CRIT })
   ubx.load_module(nd, "stdtypes")
   ubx.load_module(nd, "ptrig")
   local b = cpuset_block(nd, "/nonexistent/cpuset")
   local ret = ubx.block_init(b)
   local state = b.block_state
   ubx.node_rm(nd)

   assert_not_equals(ret, 0, "init must fail if the cpuset can't be joined")
   assert_equals(state, ffi.C.BLOCK_STATE_PREINIT)
end

-- names over the 15 char kernel limit are truncated, not dropped
function TestPtrig:TestLongThreadName()
   pcall(ffi.cdef, "int getpid(void);")
   local nd = ubx.node_create("TestLongThreadName", { loglevel=ffi.C.UBX_LOGLEVEL_CRIT })
   ubx.load_module(nd, "stdtypes")
   ubx.load_module(nd, "ptrig")
   local b = ubx.block_create(nd, "ubx/ptrig", "trig",
			      { period = { sec=0, usec=1000 },
				thread_name="ptrig_long_thread_name" })
   local ret = ubx.block_init(b)
   local p = io.popen(("cat /proc/%d/task/*/comm"):format(ffi.C.getpid()))
   local comms = p:read("*a")
   p:close()
   ubx.node_rm(nd)

   assert_equals(ret, 0)
   assert_not_nil(comms:find("ptrig_long_thre\n", 1, true), comms)
end

if not _RUNNER then os.exit( luaunit.LuaUnit.run() ) end
