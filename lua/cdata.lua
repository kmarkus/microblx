-- cdata to lua conversion
--
-- Copyright (C) 2013,2014 Markus Klotzbuecher <markus.klotzbuecher@mech.kuleuven.be>
-- Copyright (C) 2014-2020 Markus Klotzbuecher <mk@mkio.de>
--
-- SPDX-License-Identifier: BSD-3-Clause
--

local ffi = require("ffi")
local have_reflect, reflect = pcall(require, "reflect")
local utils = require("utils")
local string = string

if not have_reflect then
   error("failed to load 'reflect' module, see manual.")
end

local M={}

--- Convert a char buffer to a Lua string, up to the first NUL or
-- `len` chars: the buffer need not be NUL terminated.
-- @param p char pointer or array
-- @param len buffer length in chars
-- @return Lua string
function M.strn(p, len)
   local n = 0
   while n < len and p[n] ~= 0 do n = n + 1 end
   return ffi.string(p, n)
end

--- Custom cdata-to-Lua converter table.
--
-- Maps C type names to converter functions for use by tolua().
-- When tolua() encounters a named struct or union, it looks up the
-- type name in this table *before* falling back to the generic
-- member-by-member conversion.  If a match is found the registered
-- function is called instead.
--
-- Keys must include the type keyword, e.g.:
--   'struct foo'  for  struct foo { ... };
--   'union bar'   for  union bar  { ... };
--
-- The registered function receives the cdata value and must return
-- a plain Lua value (table, string, number, ...).
--
-- Example – register a converter for 'union my_variant':
--   cdata.struct2tab['union my_variant'] = function(cd)
--      return { active = tonumber(cd.i) }   -- only expose one member
--   end
--
-- Example – override the default struct conversion:
--   cdata.struct2tab['struct my_struct'] = function(cd)
--      return ffi.string(cd.name)
--   end
--
-- Anonymous structs/unions (name == nil) always use the generic
-- member-by-member path and cannot be hooked.
M.struct2tab={}

M.struct2tab['struct ubx_block']=function(b) return ffi.string(b.name) end

local num_format_spec="%.3f"

--- Convert a FFI cdata to a Lua value.
-- @param cd FFI cdata to convert to Lua
-- @param refct internal recursive parameter, don't use
-- @return Lua value (number, string, or table)
function M.tolua(cd, refct)
   local res

   if rawequal(cd, nil) then error("cdata is nil") end

   if type(cd)~='cdata' then return cd end
   refct = refct or reflect.typeof(cd)

   -- print("tolua:", tostring(cd), utils.tab2str(refct))

   local function  is_prim_num(refct)
      if refct.what=='int' or refct.what=='float' or refct.what=='void' then return true end
      return false
   end

   local function is_string(refct)
      if refct.element_type.what=='int' and refct.element_type.size==1 then return true end
      return false
   end

   local function do_struct(cd, refct)
      res = {}
      for field_refct in refct:members() do
	 if field_refct.name == nil then
	    -- anonymous aggregate: promote sub-members to parent
	    for sub_refct in field_refct:members() do
	       res[sub_refct.name] = M.tolua(cd[sub_refct.name])
	    end
	 else
	    res[field_refct.name] = M.tolua(cd[field_refct.name])
	 end
      end
      return res
   end

   local function do_array(cd, refct)
      if is_string(refct) then
	 if type(refct.size) ~= 'number' then return ffi.string(cd) end
	 return M.strn(cd, refct.size)
      end
      local res={}
      local num_elem=refct.size/refct.element_type.size
      for i=0,num_elem-1 do res[i+1]=M.tolua(cd[i]) end
      return res
   end

   local function do_number(cd, refct) return tonumber(cd) end

   if refct.what=='int' or refct.what=='float' then res=do_number(cd)
   elseif refct.what=='enum' then res=do_number(cd)
   elseif refct.what=='struct' then
      local fun = refct.name and M.struct2tab['struct '..refct.name]
      if fun then res=fun(cd)
      else res=do_struct(cd, refct) end
   elseif refct.what=='union' then
      local fun = refct.name and M.struct2tab['union '..refct.name]
      if fun then res=fun(cd)
      else res=do_struct(cd, refct) end
   elseif refct.what=='array' then res=do_array(cd, refct)
   elseif refct.what=='ref' then res=M.tolua(cd, refct.element_type)
   elseif  refct.what=='ptr' then
      -- Don't touch any char*, because we don't know if they are zero
      -- terminated or not
      if rawequal(cd, nil) then res='NULL'
      elseif refct.element_type.what=='void' then res=tonumber(ffi.cast('uintptr_t', ffi.cast('void *', cd))) --cf. http://wiki.luajit.org/ffi-knowledge       	
      elseif is_prim_num(refct.element_type) then res=tonumber(cd[0])
      else res=M.tolua(cd, refct.element_type) end
   else print("can't handle "..refct.what..", ignoring.") end
   return res
end

--- Destructure a refct into a Lua table.
-- @param refct reflect ctype
-- @return lua table
function M.refct_destruct(refct)
   local res

   local function  is_prim_num(refct)
      if refct.what=='int' or refct.what=='float' or refct.what=='void' then return true end
      return false
   end

   local function is_string(refct)
      if refct.element_type.what=='int' and refct.element_type.size==1 then return true end
      return false
   end

   local function do_struct(refct)
      res = {}
      for field_refct in refct:members() do
	 if field_refct.name == nil then
	    -- anonymous aggregate: promote sub-members to parent
	    for sub_refct in field_refct:members() do
	       res[sub_refct.name] = M.refct_destruct(sub_refct.type)
	    end
	 else
	    res[field_refct.name] = M.refct_destruct(field_refct.type)
	 end
      end
      return res
   end

   local function do_array(refct)
      if is_string(refct) then return 'string' end
      local res={}
      local num_elem=refct.size/refct.element_type.size
      for i=0,num_elem-1 do res[i]=M.refct_destruct(refct.element_type) end
      return res
   end

   if refct.what=='int' or refct.what=='float' then res='number'
   elseif refct.what=='enum' then res='number'
   elseif refct.what=='struct' then res=do_struct(refct)
   elseif refct.what=='union' then res=do_struct(refct)
   elseif refct.what=='array' then res=do_array(refct)
   elseif refct.what=='ref' then res=M.refct_destruct(refct.element_type)
   elseif  refct.what=='ptr' then
      if is_prim_num(refct.element_type) then res='number'
      else res=M.refct_destruct(refct.element_type) end
   else print("can't handle "..refct.what..", ignoring.") end

   return res
end

function M.ctype_destruct(ctype)
   return M.refct_destruct(reflect.typeof(ctype))
end

--- Flatten table and subtable keys.
-- @param t table to flatten
-- @param prefix optional key prefix string
-- @return table of {key="x.y.z", value="number|string"}
function M.flatten_keys(t, prefix)
   --- Add key to prefix.
   -- depending whether key is a number use array or string syntax.
   -- if prefix is the empty string, no dot is prepended
   local function extend_prefix_with_key(k, prefix)
      local sep
      if type(k)=='number' then return ("%s[%d]"):format(prefix, k) end
      if prefix=="" then sep="" else sep="." end
      return ("%s%s%s"):format(prefix, sep, tostring(k))
   end

   local function __flatten_keys(t, res, prefix)
      for k,v in pairs(t) do
	 if type(v)=='table' then
	    __flatten_keys(v, res, extend_prefix_with_key(k, prefix))
	 else
	    res[#res+1] = { key=extend_prefix_with_key(k, prefix), value=v }
	 end
      end
      return res
   end
   return __flatten_keys(t, {}, prefix or "")
end

-- helpers
function is_prim_num(ctype)
   local refct = reflect.typeof(ctype)
   if refct.what=='int' or refct.what=='float' then return true end
   return false
end

function is_prim_num_ptr(ctype)
   local refct = reflect.typeof(ctype)
   if refct.what=='ptr' and (refct.element_type.what=='int' or refct.element_type.what=='float')  then return true end
   return false
end

-- TODO: how to detect a single string cdata properly?
function is_string(ctype)
   local refct = reflect.typeof(ctype)
   if refct.what=='array'  then
      if refct.element_type.what=='int' and refct.element_type.size==1 then return true end
   end
   return false
end

function is_composite(ctype)
   local refct = reflect.typeof(ctype)
   return refct.what=='struct' or refct.what=='union' or refct.what=='array'
end

function is_composite_ptr(ctype)
   local refct = reflect.typeof(ctype)
   return refct.what=='ptr' and (refct.element_type.what=='struct' or refct.element_type.what=='union' or refct.element_type.what=='array')
end

--- Generate a fast logging function for the given ctype
-- @param ctype ffi ctype (ffi.typeof) for which the function shall be generated.
-- @param prefix prefix to prepend to each field of the header (optional)
-- @return function(x, fd), x is cdata and fd is filedescriptor to write to
function M.gen_logfun(ctype, prefix)
   prefix = prefix or tostring(ctype)
   -- print("ctype: ", ctype)
   -- print("refct: ", utils.tab2str(reflect.typeof(ctype)))

   local function format_num(x) return string.format(num_format_spec, tonumber(x)) end

   if is_string(ctype) then
      return
      function (x, fd)
	 if x=='header' then fd:write(prefix); return end
	 fd:write(ffi.string(x))
      end
   elseif is_prim_num(ctype) then
      return
      function (x, fd)
	 if x=='header' then fd:write(prefix); return end
	 fd:write(format_num(x))
      end
   elseif is_prim_num_ptr(ctype) then
      return
      function (x, fd)
	 if x=='header' then fd:write(prefix); return end
	 fd:write(format_num(x[0]))
      end
   elseif not (is_composite(ctype) or is_composite_ptr(ctype)) then
      error("unknown ctype "..tostring(ctype))
   end

   -- if we get here, it is either a struct or an array:
   local flattab = M.flatten_keys(M.ctype_destruct(ctype))
   table.sort(flattab, function(t1,t2) return t1.key < t2.key end)

   -- add 'serfun' field holding serialization function
   utils.foreach(function(e)
		    if e.value == 'number' then e.serfun = "format_num"
		    elseif e.value == 'string' then e.serfun = "ffi.string"
		    else
		       error("unknown value "..e.value.." for key "..e.key)
		    end
		 end, flattab)

   -- add a pre-separator 'presep' field: empty string if key starts
   -- with array, else a "."
   utils.foreach(function(e)
		    if string.char(string.byte(e.key, 1))~='[' then e.presep="." else e.presep="[0]" end
		 end, flattab)

   -- generate a fast serialization function:
   local ok, res = utils.preproc(
[[
function format_num(x) return string.format("$(num_format_spec)", tonumber(x)) end

return function(x, fd)
    if x=='header' then
    @ for i=1,#flattab do
        fd:write("$(prefix..flattab[i].presep..flattab[i].key)")
    @   if i<#flattab then
        fd:write("$(separator)")
    @   end
    @ end
      return
    end

    assert(tostring(ffi.typeof(x))=='$(tostring(ctype))',
           "serializer: argument not a $(tostring(ctype)) but a "..tostring(ffi.typeof(x)))
    @ for i=1,#flattab do
	fd:write($(flattab[i].serfun)(x$(flattab[i].presep..flattab[i].key)))
    @   if i<#flattab then
	  fd:write("$(separator)")
    @   end
    @ end
end
]], { io=io, table=table, ipairs=ipairs, flattab=flattab, num_format_spec=num_format_spec,
      tostring=tostring, ctype=ctype, separator=', ', prefix=prefix })

   assert(ok, res)
   ok, res = utils.eval_sandbox(res, { string=string, print=print, ffi=ffi, io=io, 
				       assert=assert, tostring=tostring, tonumber=tonumber })
   assert(ok, res)
   return res
end

return M
