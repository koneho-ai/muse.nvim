-- lua/muse/link/framing.lua
-- Noise transport framing (chunking + reassembly), ported byte-for-byte from
-- the Muse gadget SDK (musegadget/noise/framing.py).
--
-- chunk_id is a random signed int64, kept as int64_t cdata (see proto.lua).
-- Chunk ids are generated from /dev/urandom; the crypto module's random()
-- will exist later but this layer does not depend on it.

local ffi = require("ffi")
local proto = require("muse.link.proto")

local M = {}

M.MAX_CHUNK_PAYLOAD = 65489
M.MAX_TOTAL_CHUNKS = 256
M.MAX_ASSEMBLY_BYTES = 16 * 1024 * 1024
M.ASSEMBLY_TTL_SECONDS = 60
M.MAX_PENDING_ASSEMBLIES = 16

local INT64_ZERO = ffi.new("int64_t", 0)

local function err(msg)
  error("framing: " .. msg, 2)
end

local function is_zero_i64(v)
  if type(v) == "cdata" then
    return v == INT64_ZERO
  end
  return v == 0
end

local function to_i64(v)
  if type(v) == "cdata" then
    return ffi.cast("int64_t", v)
  end
  if type(v) == "number" then
    if v < -(2 ^ 63) or v >= 2 ^ 63 or v ~= math.floor(v) then
      err("chunk_id out of int64 range")
    end
    return ffi.cast("int64_t", v)
  end
  err("chunk_id has bad type")
end

-- Uniform random signed int64 from 8 random bytes.
local function random_int64()
  local f = io.open("/dev/urandom", "rb")
  if not f then
    err("cannot open /dev/urandom")
  end
  local bytes = f:read(8)
  f:close()
  if not bytes or #bytes < 8 then
    err("short read from /dev/urandom")
  end
  local u = ffi.cast("uint64_t", 0)
  for i = 8, 1, -1 do
    u = u * 256 + bytes:byte(i)
  end
  return ffi.cast("int64_t", u)
end

-- NoiseTransportFrame{chunk_id, chunk_index, total_chunks, payload}.
-- chunk_id is stored as int64_t cdata; chunk_index/total_chunks are numbers.
function M.NoiseTransportFrame(t)
  t = t or {}
  return {
    chunk_id = t.chunk_id == nil and ffi.new("int64_t", 0) or to_i64(t.chunk_id),
    chunk_index = t.chunk_index or 0,
    total_chunks = t.total_chunks == nil and 1 or t.total_chunks,
    payload = t.payload or "",
  }
end

function M.encode_noise_frame(frame)
  local out = {}
  local chunk_id = frame.chunk_id or 0
  if not is_zero_i64(chunk_id) then
    out[#out + 1] = proto.int64_field(1, chunk_id)
  end
  if (frame.chunk_index or 0) ~= 0 then
    out[#out + 1] = proto.uint32_field(2, frame.chunk_index)
  end
  -- Port framing.py exactly: total_chunks is written whenever nonzero
  -- (note decode defaults it to 1 when absent).
  if (frame.total_chunks or 0) ~= 0 then
    out[#out + 1] = proto.uint32_field(3, frame.total_chunks)
  end
  local payload = frame.payload or ""
  if payload ~= "" then
    out[#out + 1] = proto.bytes_field(4, payload)
  end
  return table.concat(out)
end

function M.decode_noise_frame(data)
  local chunk_id = ffi.new("int64_t", 0)
  local chunk_index = 0
  local total_chunks = 1
  local payload = ""
  local offset = 1
  while offset <= #data do
    local field_number, wire_type
    field_number, wire_type, offset = proto.read_key(data, offset)
    if field_number == 1 then
      if wire_type ~= proto.WIRE_VARINT then
        err("NoiseTransportFrame.chunk_id wrong wire type")
      end
      local raw
      raw, offset = proto.read_varint(data, offset)
      chunk_id = proto.decode_int64(raw)
    elseif field_number == 2 then
      if wire_type ~= proto.WIRE_VARINT then
        err("NoiseTransportFrame.chunk_index wrong wire type")
      end
      local raw
      raw, offset = proto.read_varint(data, offset)
      chunk_index = proto.decode_uint32(raw)
    elseif field_number == 3 then
      if wire_type ~= proto.WIRE_VARINT then
        err("NoiseTransportFrame.total_chunks wrong wire type")
      end
      local raw
      raw, offset = proto.read_varint(data, offset)
      total_chunks = proto.decode_uint32(raw)
    elseif field_number == 4 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("NoiseTransportFrame.payload wrong wire type")
      end
      payload, offset = proto.read_delimited(data, offset)
    else
      offset = proto.skip_field(data, offset, wire_type)
    end
  end
  return M.NoiseTransportFrame({
    chunk_id = chunk_id,
    chunk_index = chunk_index,
    total_chunks = total_chunks,
    payload = payload,
  })
end

-- Split data into frames. chunk_id may be a number or int64_t cdata; when
-- nil a random int64 is generated. An empty payload yields exactly one frame
-- with an empty payload. Errors when more than 256 chunks would be needed.
function M.encode_noise_frames(data, chunk_id)
  data = data or ""
  local selected = chunk_id
  if selected == nil then
    selected = random_int64()
  end
  local total_chunks = math.max(1, math.ceil(#data / M.MAX_CHUNK_PAYLOAD))
  if total_chunks > M.MAX_TOTAL_CHUNKS then
    err(
      "payload too large for noise framing ("
        .. #data
        .. " bytes, "
        .. total_chunks
        .. " chunks > "
        .. M.MAX_TOTAL_CHUNKS
        .. ")"
    )
  end
  if #data == 0 then
    return {
      M.encode_noise_frame({
        chunk_id = selected,
        chunk_index = 0,
        total_chunks = 1,
        payload = "",
      }),
    }
  end
  local frames = {}
  for index = 0, total_chunks - 1 do
    local start = index * M.MAX_CHUNK_PAYLOAD
    frames[#frames + 1] = M.encode_noise_frame({
      chunk_id = selected,
      chunk_index = index,
      total_chunks = total_chunks,
      payload = data:sub(start + 1, start + M.MAX_CHUNK_PAYLOAD),
    })
  end
  return frames
end

local Decoder = {}
Decoder.__index = Decoder

-- A callable table (plain functions cannot hold fields in Lua), so both
-- NoiseFrameDecoder() and NoiseFrameDecoder.new() construct a decoder.
M.NoiseFrameDecoder = setmetatable({}, {
  __call = function(_, ...)
    return M.NoiseFrameDecoder.new(...)
  end,
})

function M.NoiseFrameDecoder.new()
  return setmetatable({ _pending = {}, _pending_count = 0, _poisoned = false }, Decoder)
end

function Decoder:_drop(key)
  if self._pending[key] ~= nil then
    self._pending[key] = nil
    self._pending_count = self._pending_count - 1
  end
end

function Decoder:_evict_expired()
  local now = os.time()
  for key, assembly in pairs(self._pending) do
    if now - assembly.created_at > M.ASSEMBLY_TTL_SECONDS then
      self:_drop(key)
    end
  end
end

function Decoder:_decode_inner(frame_bytes)
  local frame = M.decode_noise_frame(frame_bytes)
  if frame.total_chunks < 1 or frame.total_chunks > M.MAX_TOTAL_CHUNKS then
    err("invalid totalChunks: " .. frame.total_chunks)
  end
  if frame.chunk_index < 0 or frame.chunk_index >= frame.total_chunks then
    err(
      "chunkIndex "
        .. frame.chunk_index
        .. " out of range [0, "
        .. frame.total_chunks
        .. ")"
    )
  end
  if #frame.payload > M.MAX_CHUNK_PAYLOAD then
    err("payload too large for noise frame (" .. #frame.payload .. " bytes)")
  end

  self:_evict_expired()

  -- cdata is not a stable table key, so key assemblies by the decimal
  -- string of the chunk_id.
  local key = tostring(frame.chunk_id)
  local assembly = self._pending[key]
  if assembly == nil then
    if self._pending_count >= M.MAX_PENDING_ASSEMBLIES then
      err("too many pending noise frame assemblies")
    end
    local now = os.time()
    assembly = {
      chunks = {},
      count = 0,
      total = frame.total_chunks,
      total_bytes = 0,
      created_at = now,
      last_updated = now,
    }
    self._pending[key] = assembly
    self._pending_count = self._pending_count + 1
  end

  if assembly.total ~= frame.total_chunks then
    self:_drop(key)
    err(
      "inconsistent totalChunks for chunkId: expected "
        .. assembly.total
        .. ", got "
        .. frame.total_chunks
    )
  end

  if assembly.chunks[frame.chunk_index] ~= nil then
    self:_drop(key)
    err("duplicate chunkIndex " .. frame.chunk_index)
  end

  assembly.last_updated = os.time()
  assembly.total_bytes = assembly.total_bytes + #frame.payload
  if assembly.total_bytes > M.MAX_ASSEMBLY_BYTES then
    self:_drop(key)
    err("assembly exceeded byte budget")
  end

  assembly.chunks[frame.chunk_index] = frame.payload
  assembly.count = assembly.count + 1
  if assembly.count < assembly.total then
    return nil
  end

  self:_drop(key)
  if assembly.total == 1 then
    return assembly.chunks[0]
  end
  local parts = {}
  for i = 0, assembly.total - 1 do
    parts[#parts + 1] = assembly.chunks[i]
  end
  return table.concat(parts)
end

-- Returns the reassembled bytes once all chunks arrived, or nil while more
-- chunks are pending. Raises (and poisons the decoder: later calls raise)
-- on any invalid input.
function Decoder:decode(frame_bytes)
  if self._poisoned then
    err("NoiseFrameDecoder poisoned after prior failure")
  end
  local ok, result = pcall(function()
    return self:_decode_inner(frame_bytes)
  end)
  if not ok then
    self._poisoned = true
    error(result, 0)
  end
  return result
end

return M
