-- tests/link/test_proto.lua
-- Byte-exact tests for lua/muse/link/{proto,envelope,framing}.lua against the
-- Python reference vectors in tests/link/proto_vectors.json.
--
-- Run from the repo root:
--   nvim --headless -u NONE -c "luafile tests/link/test_proto.lua" -c "qa"
-- Exits 0 when every assertion passes, 1 otherwise.

local src = debug.getinfo(1, "S").source:sub(2)
if src:sub(1, 1) ~= "/" then
  src = vim.fn.getcwd() .. "/" .. src
end
local repo = src:match("^(.*)/tests/link/test_proto%.lua$")
assert(repo, "cannot locate repo root from " .. src)
package.path = package.path .. ";" .. repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua"

local ffi = require("ffi")
local proto = require("muse.link.proto")
local envelope = require("muse.link.envelope")
local framing = require("muse.link.framing")

local passed, failed = 0, 0
local function check(cond, msg)
  if cond then
    passed = passed + 1
  else
    failed = failed + 1
    print("FAIL: " .. msg)
  end
end
local function eq(actual, expected, msg)
  if actual ~= expected then
    failed = failed + 1
    print(string.format("FAIL: %s (expected %s, got %s)", msg, tostring(expected), tostring(actual)))
  else
    passed = passed + 1
  end
end
local function expect_error(fn, msg)
  local ok, err = pcall(fn)
  check(not ok, msg .. (ok and " (no error raised)" or ""))
end

local function hex2bin(h)
  return (h:gsub("..", function(cc)
    return string.char(tonumber(cc, 16))
  end))
end
local function bin2hex(s)
  return (s:gsub(".", function(c)
    return string.format("%02x", c:byte())
  end))
end

-- Parse a decimal string (possibly negative, possibly past 2^53) into cdata:
-- uint64_t for non-negative values, int64_t for negative ones.
local function num_from_dec(s)
  local neg = false
  if s:sub(1, 1) == "-" then
    neg = true
    s = s:sub(2)
  end
  local u = ffi.cast("uint64_t", 0)
  for i = 1, #s do
    u = u * 10 + (s:byte(i) - 48)
  end
  if neg then
    return ffi.cast("int64_t", 0) - ffi.cast("int64_t", u)
  end
  return u
end

-- tostring() on int64/uint64 cdata yields e.g. "7LL" / "0ULL"; strip that.
local function cstr(v)
  if type(v) == "cdata" then
    return tostring(v):gsub("ULL$", ""):gsub("LL$", "")
  end
  return tostring(v)
end

local function load_vectors()
  local f = assert(io.open(repo .. "/tests/link/proto_vectors.json", "rb"))
  local text = f:read("*a")
  f:close()
  return vim.json.decode(text)
end

local v = load_vectors()

-- ---- proto constants ----
eq(proto.WIRE_VARINT, 0, "WIRE_VARINT")
eq(proto.WIRE_FIXED64, 1, "WIRE_FIXED64")
eq(proto.WIRE_DELIMITED, 2, "WIRE_DELIMITED")
eq(proto.WIRE_FIXED32, 5, "WIRE_FIXED32")

-- ---- varint vectors: decode + re-encode byte-identically ----
for _, vec in ipairs(v.varints) do
  local raw = hex2bin(vec.hex)
  local val, off = proto.read_varint(raw, 1)
  eq(cstr(val), vec.value, "read_varint " .. vec.value)
  eq(off, #raw + 1, "read_varint offset " .. vec.value)
  eq(proto.encode_varint(num_from_dec(vec.value)), raw, "encode_varint " .. vec.value)
end

-- ---- negative int64 vectors ----
for _, vec in ipairs(v.int64) do
  local raw = hex2bin(vec.hex)
  local val = proto.decode_int64(proto.read_varint(raw, 1))
  eq(cstr(val), vec.value, "decode_int64 " .. vec.value)
  eq(
    proto.encode_varint(proto.signed_int64_value(num_from_dec(vec.value))),
    raw,
    "encode int64 " .. vec.value
  )
end

-- ---- int32 -1: 10-byte field encoding ----
do
  local raw = hex2bin(v.int32_neg1_field.hex)
  eq(proto.int32_field(1, -1), raw, "int32_field(1, -1)")
  local fn, wt, off = proto.read_key(raw, 1)
  eq(fn, 1, "int32 field number")
  eq(wt, 0, "int32 wire type")
  local w, _ = proto.read_varint(raw, off)
  eq(proto.decode_int32(w), -1, "decode_int32(-1)")
end

-- ---- encode errors ----
expect_error(function()
  proto.encode_varint(-1)
end, "encode_varint rejects negative")
expect_error(function()
  proto.encode_varint(2 ^ 64)
end, "encode_varint rejects >= 2^64")
expect_error(function()
  proto.encode_key(19000, 0)
end, "encode_key rejects reserved field 19000")
expect_error(function()
  proto.encode_key(0, 0)
end, "encode_key rejects field 0")
expect_error(function()
  proto.encode_key(1, 3)
end, "encode_key rejects wire type 3")
expect_error(function()
  proto.uint32_field(1, 4294967296)
end, "uint32_field rejects > 2^32-1")
expect_error(function()
  proto.decode_int32(proto.read_varint(hex2bin("8080808008"), 1))
end, "decode_int32 rejects out-of-range value")
expect_error(function()
  proto.decode_uint32(proto.read_varint(hex2bin("8080808010"), 1))
end, "decode_uint32 rejects 2^32")

-- ---- read errors ----
expect_error(function()
  proto.read_varint("\128", 1)
end, "truncated varint errors")
expect_error(function()
  proto.read_varint(string.rep("\255", 9) .. "\002", 1)
end, "malformed 10-byte varint errors")
expect_error(function()
  proto.read_key(proto.encode_varint(19000 * 8), 1)
end, "read_key rejects reserved field number")
expect_error(function()
  proto.read_delimited("\005ab", 1)
end, "truncated delimited errors")

-- ---- skip_field over all four wire types ----
do
  local data = proto.encode_key(1, proto.WIRE_FIXED64)
    .. string.rep("\171", 8)
    .. proto.encode_key(2, proto.WIRE_FIXED32)
    .. string.rep("\205", 4)
    .. proto.varint_field(3, 300)
    .. proto.delimited_field(4, "xy")
  local off = 1
  local fn, wt
  fn, wt, off = proto.read_key(data, off)
  eq(fn, 1, "skip fixed64 field")
  off = proto.skip_field(data, off, wt)
  fn, wt, off = proto.read_key(data, off)
  eq(fn, 2, "skip fixed32 field")
  off = proto.skip_field(data, off, wt)
  fn, wt, off = proto.read_key(data, off)
  eq(fn, 3, "skip varint field")
  off = proto.skip_field(data, off, wt)
  fn, wt, off = proto.read_key(data, off)
  eq(fn, 4, "skip delimited field")
  off = proto.skip_field(data, off, wt)
  eq(off, #data + 1, "skip_field consumed all")
end

-- ---- NoiseTransportFrame with negative chunk_id ----
do
  local fvec = v.frame_neg_chunk_id
  local raw = hex2bin(fvec.hex)
  local f = framing.decode_noise_frame(raw)
  eq(cstr(f.chunk_id), fvec.chunk_id, "frame chunk_id")
  eq(f.chunk_index, fvec.chunk_index, "frame chunk_index")
  eq(f.total_chunks, fvec.total_chunks, "frame total_chunks")
  eq(bin2hex(f.payload), fvec.payload_hex, "frame payload")
  eq(framing.encode_noise_frame(f), raw, "frame re-encode")
  -- encode omits zero fields: chunk_id 0, index 0, total 0, empty payload
  eq(framing.encode_noise_frame({ chunk_id = 0, chunk_index = 0, total_chunks = 0, payload = "" }), "", "frame all-zero encodes empty")
  -- decode of empty bytes defaults total_chunks to 1
  local empty = framing.decode_noise_frame("")
  eq(empty.total_chunks, 1, "frame decode defaults total_chunks to 1")
  eq(cstr(empty.chunk_id), "0", "frame decode defaults chunk_id to 0")
end

-- ---- 200,000-byte split: same chunk count and bytes as Python ----
local payload_200k
do
  local parts = {}
  for i = 0, 199999 do
    parts[i + 1] = string.char(i % 256)
  end
  payload_200k = table.concat(parts)
end
local split_frames
do
  local svec = v.split_200k
  split_frames = framing.encode_noise_frames(payload_200k, svec.chunk_id)
  eq(#split_frames, svec.chunk_count, "split chunk count")
  eq(split_frames[1], hex2bin(svec.first_frame_hex), "split first frame bytes")
  eq(split_frames[#split_frames], hex2bin(svec.last_frame_hex), "split last frame bytes")
  for i, fb in ipairs(split_frames) do
    local f = framing.decode_noise_frame(fb)
    eq(f.chunk_index, i - 1, "split frame " .. i .. " index")
    eq(f.total_chunks, svec.chunk_count, "split frame " .. i .. " total")
    eq(cstr(f.chunk_id), tostring(svec.chunk_id), "split frame " .. i .. " chunk_id")
  end
end

-- ---- empty payload split ----
do
  local ef = framing.encode_noise_frames("", v.split_empty.chunk_id)
  eq(#ef, v.split_empty.chunk_count, "empty split count")
  eq(ef[1], hex2bin(v.split_empty.hex), "empty split bytes")
end

-- ---- oversize payload rejected ----
expect_error(function()
  framing.encode_noise_frames(string.rep("x", framing.MAX_CHUNK_PAYLOAD * 256 + 1))
end, "payload over 256 chunks rejected")

-- ---- decoder: out-of-order reassembly, nil until complete ----
do
  local dec = framing.NoiseFrameDecoder.new()
  for i = #split_frames, 1, -1 do
    local out = dec:decode(split_frames[i])
    if i > 1 then
      eq(out, nil, "decoder pending at reverse step " .. i)
    else
      eq(out, payload_200k, "decoder reassembled out-of-order payload")
    end
  end
end

-- ---- decoder: duplicate chunk_index rejected, then poisoned ----
do
  local dec = framing.NoiseFrameDecoder.new()
  eq(dec:decode(split_frames[1]), nil, "dup setup pending")
  expect_error(function()
    dec:decode(split_frames[1])
  end, "duplicate chunk_index rejected")
  expect_error(function()
    dec:decode(split_frames[2])
  end, "decoder poisoned after failure")
end

-- ---- decoder: inconsistent total_chunks rejected ----
do
  local dec = framing.NoiseFrameDecoder.new()
  eq(dec:decode(split_frames[1]), nil, "inconsistent setup pending")
  local bad = framing.encode_noise_frame({
    chunk_id = v.split_200k.chunk_id,
    chunk_index = 1,
    total_chunks = 99,
    payload = "x",
  })
  expect_error(function()
    dec:decode(bad)
  end, "inconsistent total_chunks rejected")
end

-- ---- decoder: invalid frames rejected ----
do
  local dec = framing.NoiseFrameDecoder.new()
  expect_error(function()
    dec:decode("\255")
  end, "decoder rejects truncated frame")
  local bad_total = framing.encode_noise_frame({
    chunk_id = 777,
    chunk_index = 0,
    total_chunks = 0,
    payload = "x",
  })
  expect_error(function()
    dec:decode(bad_total)
  end, "decoder rejects total_chunks 0")
  local bad_index = framing.encode_noise_frame({
    chunk_id = 778,
    chunk_index = 5,
    total_chunks = 2,
    payload = "x",
  })
  expect_error(function()
    dec:decode(bad_index)
  end, "decoder rejects chunk_index out of range")
end

-- ---- ApplicationRequest vector ----
do
  local avec = v.app_request
  local raw = hex2bin(avec.hex)
  local req = envelope.decode_application_request(raw)
  eq(req.verb, avec.verb, "app_request verb")
  eq(req.path, avec.path, "app_request path")
  eq(#req.headers, #avec.headers, "app_request header count")
  for i, h in ipairs(avec.headers) do
    eq(req.headers[i].key, h.key, "app_request header " .. i .. " key")
    eq(req.headers[i].value, h.value, "app_request header " .. i .. " value")
  end
  eq(bin2hex(req.body), avec.body_hex, "app_request body")
  eq(req.end_body, avec.end_body, "app_request end_body")
  eq(envelope.encode_application_request(req), raw, "app_request re-encode")
end

-- ---- ApplicationResponse vector ----
do
  local rvec = v.app_response
  local raw = hex2bin(rvec.hex)
  local resp = envelope.decode_application_response(raw)
  eq(resp.status, rvec.status, "app_response status")
  eq(#resp.headers, #rvec.headers, "app_response header count")
  eq(resp.headers[1].key, rvec.headers[1].key, "app_response header key")
  eq(resp.headers[1].value, rvec.headers[1].value, "app_response header value")
  eq(bin2hex(resp.body), rvec.body_hex, "app_response body")
  eq(resp.end_body, rvec.end_body, "app_response end_body")
  eq(envelope.encode_application_response(resp), raw, "app_response re-encode")
end

-- ---- ServiceFrame vectors, one per kind ----
do
  local req_raw = hex2bin(v.service_frames.request.hex)
  local req_frame = envelope.decode_service_frame(req_raw)
  eq(req_frame.kind, "request", "service frame request kind")
  eq(cstr(req_frame.stream_id), "7", "service frame request stream_id")
  eq(req_frame.value.verb, "POST", "service frame request verb")
  eq(envelope.encode_service_frame(req_frame), req_raw, "service frame request re-encode")

  local resp_raw = hex2bin(v.service_frames.response.hex)
  local resp_frame = envelope.decode_service_frame(resp_raw)
  eq(resp_frame.kind, "response", "service frame response kind")
  eq(cstr(resp_frame.stream_id), "7", "service frame response stream_id")
  eq(resp_frame.value.status, 200, "service frame response status")
  eq(envelope.encode_service_frame(resp_frame), resp_raw, "service frame response re-encode")

  local chunk_raw = hex2bin(v.service_frames.body_chunk.hex)
  local chunk_frame = envelope.decode_service_frame(chunk_raw)
  eq(chunk_frame.kind, "body_chunk", "service frame body_chunk kind")
  eq(cstr(chunk_frame.stream_id), "7", "service frame body_chunk stream_id")
  eq(bin2hex(chunk_frame.value.data), v.body_chunk.data_hex, "service frame body_chunk data")
  eq(chunk_frame.value.end_body, v.body_chunk.end_body, "service frame body_chunk end_body")
  eq(envelope.encode_service_frame(chunk_frame), chunk_raw, "service frame body_chunk re-encode")

  local reset_raw = hex2bin(v.service_frames.reset.hex)
  local reset_frame = envelope.decode_service_frame(reset_raw)
  eq(reset_frame.kind, "reset", "service frame reset kind")
  eq(cstr(reset_frame.stream_id), "7", "service frame reset stream_id")
  eq(reset_frame.value.code, v.reset.code, "service frame reset code")
  eq(reset_frame.value.reason, v.reset.reason, "service frame reset reason")
  eq(envelope.encode_service_frame(reset_frame), reset_raw, "service frame reset re-encode")

  -- bare frame with no kind encodes to just the stream id
  eq(
    envelope.encode_service_frame(envelope.ServiceFrame({ stream_id = 7 })),
    proto.int64_field(1, 7),
    "bare service frame encodes stream_id only"
  )
  expect_error(function()
    envelope.encode_service_frame({ stream_id = 7, value = {} })
  end, "service frame value without kind rejected")
end

-- ---- ServiceRequest / ServiceResponse vectors ----
do
  local svec = v.service_request_vault
  local raw = hex2bin(svec.hex)
  local req = envelope.decode_service_request(raw)
  eq(req.service, "vault", "service_request service")
  eq(bin2hex(req.payload), svec.payload_hex, "service_request payload")
  eq(envelope.encode_service_request(req), raw, "service_request re-encode")

  local dvec = v.service_request_daemon
  local draw = hex2bin(dvec.hex)
  local dreq = envelope.decode_service_request(draw)
  eq(dreq.service, "daemon", "service_request daemon default")
  eq(bin2hex(dreq.payload), dvec.payload_hex, "service_request daemon payload")
  eq(envelope.encode_service_request(dreq), draw, "service_request daemon re-encode")

  local rvec = v.service_response
  local rraw = hex2bin(rvec.hex)
  local resp = envelope.decode_service_response(rraw)
  eq(bin2hex(resp.payload), rvec.payload_hex, "service_response payload")
  eq(envelope.encode_service_response(resp), rraw, "service_response re-encode")
  eq(envelope.encode_service_response({ payload = "" }), "", "empty service_response encodes empty")
  eq(v.service_response_empty_hex, "", "python empty service_response is empty")
  expect_error(function()
    envelope.decode_service_request(proto.varint_field(1, 9))
  end, "unknown service type rejected")
  expect_error(function()
    envelope.decode_reset(proto.int32_field(1, 99))
  end, "unknown reset code rejected")
end

-- ---- wrong wire types rejected ----
do
  expect_error(function()
    envelope.decode_header(proto.varint_field(1, 5))
  end, "Header.key wrong wire type rejected")
  expect_error(function()
    envelope.decode_application_request(proto.varint_field(1, 5))
  end, "ApplicationRequest.verb wrong wire type rejected")
  expect_error(function()
    envelope.decode_service_frame(proto.delimited_field(1, "x"))
  end, "ServiceFrame.stream_id wrong wire type rejected")
  -- unknown fields are skipped on decode
  local with_unknown = proto.varint_field(9, 42) .. hex2bin(v.app_response.hex)
  local resp = envelope.decode_application_response(with_unknown)
  eq(resp.status, 200, "unknown field skipped on decode")
end

print(string.format("test_proto: %d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
