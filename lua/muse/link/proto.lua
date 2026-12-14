-- lua/muse/link/proto.lua
-- Minimal protobuf (varint / fixed64 / delimited / fixed32) encoding and
-- decoding, ported byte-for-byte from the Muse gadget SDK
-- (musegadget/noise/_proto.py).
--
-- Lua numbers are doubles, so every 64-bit value travels as FFI cdata:
-- read_varint returns a uint64_t, decode_int64 returns an int64_t.
-- Encode functions accept a Lua number (exact only below 2^53) or cdata.
-- Offsets are 1-based Lua string positions. Errors are raised with
-- error("proto: ...").

local ffi = require("ffi")

local M = {}

M.WIRE_VARINT = 0
M.WIRE_FIXED64 = 1
M.WIRE_DELIMITED = 2
M.WIRE_FIXED32 = 5

local MAX_FIELD_NUMBER = (2 ^ 29) - 1
local FIRST_RESERVED = 19000
local LAST_RESERVED = 19999
local UINT64_LIMIT = 2 ^ 64 -- exactly representable as a double

-- 128^i as uint64_t, i = 0..9 (varint byte shifts 0, 7, ..., 63).
local POW128 = {}
do
  local p = ffi.cast("uint64_t", 1)
  for _ = 1, 10 do
    POW128[#POW128 + 1] = p
    p = p * 128
  end
end

local function err(msg)
  error("proto: " .. msg, 2)
end

-- Convert a Lua number or cdata to a uint64_t, rejecting negatives the way
-- Python's encode_varint does. A uint64_t input is never negative; an
-- int64_t input is checked as signed.
local function to_u64(v)
  local t = type(v)
  if t == "number" then
    if v < 0 then
      err("varint value must be non-negative")
    end
    if v >= UINT64_LIMIT or v ~= math.floor(v) then
      err("varint value exceeds uint64 range")
    end
    return ffi.cast("uint64_t", v)
  elseif t == "cdata" then
    if v < 0 then
      err("varint value must be non-negative")
    end
    return ffi.cast("uint64_t", v)
  end
  err("varint value has bad type " .. t)
end

-- Convert a Lua number or cdata to an int64_t, range-checked.
local function to_i64(v)
  local t = type(v)
  if t == "number" then
    if v < -(2 ^ 63) or v >= 2 ^ 63 or v ~= math.floor(v) then
      err("int64 value out of range")
    end
    return ffi.cast("int64_t", v)
  elseif t == "cdata" then
    return ffi.cast("int64_t", v)
  end
  err("int64 value has bad type " .. t)
end

function M.encode_varint(v)
  local u = to_u64(v)
  local parts = {}
  while true do
    local byte = tonumber(u % 128)
    u = u / 128
    if u == 0 then
      parts[#parts + 1] = string.char(byte)
      return table.concat(parts)
    end
    parts[#parts + 1] = string.char(byte + 128)
  end
end

-- Two's-complement uint64 of a signed int64 value.
function M.signed_int64_value(v)
  return ffi.cast("uint64_t", to_i64(v))
end

-- Two's-complement uint64 of a signed int32 value (sign-extended to 64 bits,
-- so a negative int32 encodes as a 10-byte varint).
function M.signed_int32_value(v)
  local i = to_i64(v)
  if i < -2147483648 or i > 2147483647 then
    err("int32 value out of range")
  end
  return ffi.cast("uint64_t", i)
end

-- Interpret a wire uint64 as a signed int64; returns int64_t cdata.
function M.decode_int64(v)
  return ffi.cast("int64_t", to_u64(v))
end

-- Interpret a wire uint64 as a signed int32; returns a Lua number.
function M.decode_int32(v)
  local i = M.decode_int64(v)
  if i < -2147483648 or i > 2147483647 then
    err("int32 value out of range")
  end
  return tonumber(i)
end

-- Range-checked wire uint64 as a uint32; returns a Lua number.
function M.decode_uint32(v)
  local u = to_u64(v)
  if u > 4294967295 then
    err("uint32 value out of range")
  end
  return tonumber(u)
end

local function valid_field_number(n)
  return n ~= 0
    and n <= MAX_FIELD_NUMBER
    and not (n >= FIRST_RESERVED and n <= LAST_RESERVED)
end

function M.encode_key(field_number, wire_type)
  if type(field_number) ~= "number"
    or field_number ~= math.floor(field_number)
    or not valid_field_number(field_number)
  then
    err("invalid field number")
  end
  if wire_type ~= 0 and wire_type ~= 1 and wire_type ~= 2 and wire_type ~= 5 then
    err("invalid wire type")
  end
  return M.encode_varint(field_number * 8 + wire_type)
end

function M.varint_field(field_number, value)
  return M.encode_key(field_number, M.WIRE_VARINT) .. M.encode_varint(value)
end

function M.int64_field(field_number, value)
  return M.varint_field(field_number, M.signed_int64_value(value))
end

function M.int32_field(field_number, value)
  return M.varint_field(field_number, M.signed_int32_value(value))
end

function M.uint32_field(field_number, value)
  if type(value) == "number" then
    if value < 0 or value > 4294967295 or value ~= math.floor(value) then
      err("uint32 value out of range")
    end
  elseif type(value) == "cdata" then
    if value < 0 or value > 4294967295 then
      err("uint32 value out of range")
    end
  else
    err("uint32 value has bad type")
  end
  return M.varint_field(field_number, value)
end

function M.bool_field(field_number, value)
  return M.varint_field(field_number, value and 1 or 0)
end

function M.delimited_field(field_number, payload)
  payload = payload or ""
  return M.encode_key(field_number, M.WIRE_DELIMITED)
    .. M.encode_varint(#payload)
    .. payload
end

function M.string_field(field_number, value)
  return M.delimited_field(field_number, value or "")
end

function M.bytes_field(field_number, value)
  return M.delimited_field(field_number, value or "")
end

-- Returns value (uint64_t cdata), new_offset.
function M.read_varint(data, offset)
  local value = ffi.cast("uint64_t", 0)
  for i = 0, 9 do
    if offset > #data then
      err("truncated varint")
    end
    local byte = data:byte(offset)
    offset = offset + 1
    -- 10th byte must have only the low bit set.
    if i == 9 and byte > 1 then
      err("malformed varint")
    end
    value = value + ffi.cast("uint64_t", byte % 128) * POW128[i + 1]
    if byte < 128 then
      return value, offset
    end
  end
  err("malformed varint")
end

-- Returns field_number, wire_type, new_offset.
function M.read_key(data, offset)
  local key, new_offset = M.read_varint(data, offset)
  local field_number = tonumber(key / 8)
  local wire_type = tonumber(key % 8)
  if not valid_field_number(field_number) then
    err("invalid field number")
  end
  if wire_type ~= 0 and wire_type ~= 1 and wire_type ~= 2 and wire_type ~= 5 then
    err("invalid wire type")
  end
  return field_number, wire_type, new_offset
end

-- Returns bytes, new_offset.
function M.read_delimited(data, offset)
  local length, off = M.read_varint(data, offset)
  local n = tonumber(length)
  local finish = off + n
  if finish - 1 > #data then
    err("truncated delimited field")
  end
  return data:sub(off, finish - 1), finish
end

-- Returns new_offset past the field.
function M.skip_field(data, offset, wire_type)
  if wire_type == M.WIRE_VARINT then
    local _, off = M.read_varint(data, offset)
    return off
  elseif wire_type == M.WIRE_FIXED64 then
    local finish = offset + 8
    if finish - 1 > #data then
      err("truncated fixed64 field")
    end
    return finish
  elseif wire_type == M.WIRE_DELIMITED then
    local _, off = M.read_delimited(data, offset)
    return off
  elseif wire_type == M.WIRE_FIXED32 then
    local finish = offset + 4
    if finish - 1 > #data then
      err("truncated fixed32 field")
    end
    return finish
  end
  err("invalid wire type")
end

return M
