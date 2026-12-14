-- tests/link/test_transport.lua
-- Structure tests for lua/muse/link/transport.lua using fake (identity-style)
-- ciphers, since Lua has no AES-GCM yet (another worker builds crypto.lua).
--
-- The fake cipher prefixes ciphertext with "E:" and strips it on decrypt, so
-- these tests verify the transport's framing, envelope encoding, stream-id
-- allocation, end_body/reset handling and poisoning — but NOT real
-- encryption. Wire compatibility of the envelopes and frames themselves is
-- proven byte-for-byte against the Python reference by test_proto.lua; the
-- real cross-language encrypted round-trip belongs to the integration test
-- once crypto.lua lands.
--
-- Run from the repo root:
--   nvim --headless -u NONE -c "luafile tests/link/test_transport.lua" -c "qa"
-- Exits 0 when every assertion passes, 1 otherwise.

local src = debug.getinfo(1, "S").source:sub(2)
if src:sub(1, 1) ~= "/" then
  src = vim.fn.getcwd() .. "/" .. src
end
local repo = src:match("^(.*)/tests/link/test_transport%.lua$")
assert(repo, "cannot locate repo root from " .. src)
package.path = package.path .. ";" .. repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua"

local envelope = require("muse.link.envelope")
local framing = require("muse.link.framing")
local transport = require("muse.link.transport")

-- tostring() on int64/uint64 cdata yields e.g. "1LL"; strip that.
local function cstr(v)
  if type(v) == "cdata" then
    return tostring(v):gsub("ULL$", ""):gsub("LL$", "")
  end
  return tostring(v)
end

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
  local ok = pcall(fn)
  check(not ok, msg .. (ok and " (no error raised)" or ""))
end

-- Fake cipher: "encrypt" prefixes with "E:", "decrypt" strips it.
-- Duck-types the CipherState interface (encrypt_with_ad / decrypt_with_ad).
local function fake_cipher()
  return {
    encrypt_with_ad = function(self, ad, pt)
      assert(ad == "", "AD must be empty")
      return "E:" .. pt
    end,
    decrypt_with_ad = function(self, ad, ct)
      assert(ad == "", "AD must be empty")
      assert(ct:sub(1, 2) == "E:", "fake ciphertext must start with E:")
      return ct:sub(3)
    end,
  }
end

-- Decrypt the fake layer and reassemble the Noise frames of one request,
-- returning the decoded ServiceRequest and its ServiceFrame.
local function decode_sent_frames(frames)
  local dec = framing.NoiseFrameDecoder.new()
  local reassembled = nil
  for _, ct in ipairs(frames) do
    eq(ct:sub(1, 2), "E:", "sent frame has fake-cipher prefix")
    local out = dec:decode(ct:sub(3))
    if out ~= nil then
      reassembled = out
    end
  end
  assert(reassembled ~= nil, "sent frames did not reassemble")
  local req = envelope.decode_service_request(reassembled)
  local frame = envelope.decode_service_frame(req.payload)
  return req, frame
end

-- Build fake-encrypted server-side frames for one ServiceFrame.
local function server_frames_for(frame, chunk_id)
  local env_bytes = transport.encode_response_envelope(frame)
  local pframes = framing.encode_noise_frames(env_bytes, chunk_id or 1234)
  local out = {}
  for i, f in ipairs(pframes) do
    out[i] = "E:" .. f
  end
  return out
end

local t = transport.NoiseTransport.new(fake_cipher(), fake_cipher())

-- ---- encrypt_http_request: stream ids start at 1 and increment ----
do
  local req1 = t:encrypt_http_request(
    "POST",
    "/chat/stream",
    '{"message":"hello"}',
    "vault",
    { { key = "content-type", value = "application/json" } }
  )
  eq(cstr(req1.stream_id), "1", "first stream_id is 1")
  check(#req1.frames >= 1, "http request produced frames")
  local sreq, frame = decode_sent_frames(req1.frames)
  eq(sreq.service, "vault", "http request service vault")
  eq(frame.kind, "request", "http request frame kind")
  eq(cstr(frame.stream_id), "1", "http request frame stream_id")
  eq(frame.value.verb, "POST", "http request verb")
  eq(frame.value.path, "/chat/stream", "http request path")
  eq(frame.value.body, '{"message":"hello"}', "http request body")
  eq(frame.value.end_body, true, "http request end_body true")
  eq(#frame.value.headers, 1, "http request header count")
  eq(frame.value.headers[1].key, "content-type", "http request header key")
  eq(frame.value.headers[1].value, "application/json", "http request header value")

  local req2 = t:encrypt_http_request("GET", "/chat/subscribe", "", "daemon", {})
  eq(cstr(req2.stream_id), "2", "second stream_id is 2")
  local _, frame2 = decode_sent_frames(req2.frames)
  eq(frame2.value.end_body, true, "second http request end_body true")
  eq(frame2.value.body, "", "second http request empty body")
end

-- ---- start_stream_request: end_body false ----
do
  local req = t:start_stream_request("POST", "/chat/stream", "daemon", {})
  eq(cstr(req.stream_id), "3", "stream request stream_id is 3")
  local _, frame = decode_sent_frames(req.frames)
  eq(frame.kind, "request", "stream request kind")
  eq(frame.value.end_body, false, "stream request end_body false")
  eq(frame.value.body, "", "stream request empty body")
end

-- ---- encrypt_body_chunk ----
do
  local frames = t:encrypt_body_chunk(3, "more-data", "daemon", true)
  local _, frame = decode_sent_frames(frames)
  eq(frame.kind, "body_chunk", "body chunk kind")
  eq(cstr(frame.stream_id), "3", "body chunk stream_id")
  eq(frame.value.data, "more-data", "body chunk data")
  eq(frame.value.end_body, true, "body chunk end_body true")

  local frames2 = t:encrypt_body_chunk(3, "part", "daemon", false)
  local _, frame2 = decode_sent_frames(frames2)
  eq(frame2.value.end_body, false, "body chunk end_body false")
end

-- ---- encrypt_reset: explicit code, and default CANCELLED ----
do
  local frames = t:encrypt_reset(3, "daemon", "bye", 3)
  local _, frame = decode_sent_frames(frames)
  eq(frame.kind, "reset", "reset kind")
  eq(cstr(frame.stream_id), "3", "reset stream_id")
  eq(frame.value.code, 3, "reset code protocol_error")
  eq(frame.value.reason, "bye", "reset reason")

  local frames2 = t:encrypt_reset(3, "daemon", "x")
  local _, frame2 = decode_sent_frames(frames2)
  eq(frame2.value.code, 1, "reset default code CANCELLED")
  eq(frame2.value.reason, "x", "reset default reason kept")
end

-- ---- unknown service rejected, and transport dies on failure ----
do
  local t_bad = transport.NoiseTransport.new(fake_cipher(), fake_cipher())
  expect_error(function()
    t_bad:encrypt_http_request("GET", "/x", "", "nope")
  end, "unknown service rejected")
  expect_error(function()
    t_bad:encrypt_http_request("GET", "/x", "")
  end, "transport dead after failure")
end

-- ---- decrypt_frame: response ----
do
  local t2 = transport.NoiseTransport.new(fake_cipher(), fake_cipher())
  local frames = server_frames_for(
    envelope.ServiceFrame.response(
      2,
      envelope.ApplicationResponse({ status = 200, body = "ok", end_body = true })
    )
  )
  local got = nil
  for _, ct in ipairs(frames) do
    got = t2:decrypt_frame(ct)
  end
  check(got ~= nil, "decrypt_frame returned response")
  eq(got.kind, "response", "decrypted kind response")
  eq(cstr(got.stream_id), "2", "decrypted stream_id")
  eq(got.value.status, 200, "decrypted status")
  eq(got.value.body, "ok", "decrypted body")
  eq(got.value.end_body, true, "decrypted end_body")
end

-- ---- decrypt_frame: body_chunk and reset ----
do
  local t2 = transport.NoiseTransport.new(fake_cipher(), fake_cipher())
  local frames = server_frames_for(
    envelope.ServiceFrame.body_chunk(5, envelope.BodyChunk({ data = "chunk!", end_body = false }))
  )
  local got = nil
  for _, ct in ipairs(frames) do
    got = t2:decrypt_frame(ct)
  end
  eq(got.kind, "body_chunk", "decrypted kind body_chunk")
  eq(cstr(got.stream_id), "5", "decrypted body_chunk stream_id")
  eq(got.value.data, "chunk!", "decrypted body_chunk data")
  eq(got.value.end_body, false, "decrypted body_chunk end_body")

  local frames2 = server_frames_for(
    envelope.ServiceFrame.reset(5, envelope.Reset({ code = 2, reason = "slow" }))
  )
  local got2 = nil
  for _, ct in ipairs(frames2) do
    got2 = t2:decrypt_frame(ct)
  end
  eq(got2.kind, "reset", "decrypted kind reset")
  eq(got2.value.code, 2, "decrypted reset code")
  eq(got2.value.reason, "slow", "decrypted reset reason")
end

-- ---- decrypt_frame: multi-chunk response returns nil until complete ----
do
  local t2 = transport.NoiseTransport.new(fake_cipher(), fake_cipher())
  local big_body = string.rep("abcdefgh", 20000) -- 160,000 bytes -> 3 chunks
  local frames = server_frames_for(
    envelope.ServiceFrame.response(
      9,
      envelope.ApplicationResponse({ status = 200, body = big_body, end_body = true })
    ),
    4242
  )
  check(#frames > 1, "multi-chunk response has several frames")
  local got = nil
  for i, ct in ipairs(frames) do
    got = t2:decrypt_frame(ct)
    if i < #frames then
      eq(got, nil, "decrypt_frame nil while chunks pending (" .. i .. ")")
    end
  end
  check(got ~= nil, "decrypt_frame returned after last chunk")
  eq(got.kind, "response", "multi-chunk kind")
  eq(got.value.body, big_body, "multi-chunk body reassembled")
end

-- ---- decrypt_frame: request frame from server is an error, transport dies ----
do
  local t2 = transport.NoiseTransport.new(fake_cipher(), fake_cipher())
  local frames = server_frames_for(
    envelope.ServiceFrame.request(
      1,
      envelope.ApplicationRequest({ verb = "GET", path = "/x", end_body = true })
    )
  )
  expect_error(function()
    for _, ct in ipairs(frames) do
      t2:decrypt_frame(ct)
    end
  end, "request frame from server rejected")
  expect_error(function()
    t2:decrypt_frame(frames[1])
  end, "transport dead after bad server frame")
end

-- ---- decrypt_frame: empty ServiceResponse payload is an error ----
do
  local t2 = transport.NoiseTransport.new(fake_cipher(), fake_cipher())
  local pframes = framing.encode_noise_frames("", 77)
  expect_error(function()
    for _, f in ipairs(pframes) do
      t2:decrypt_frame("E:" .. f)
    end
  end, "empty ServiceResponse payload rejected")
end

-- ---- decrypt_frame: corrupt ciphertext kills the transport ----
do
  local t2 = transport.NoiseTransport.new(fake_cipher(), fake_cipher())
  expect_error(function()
    t2:decrypt_frame("garbage-no-prefix")
  end, "corrupt ciphertext rejected")
  expect_error(function()
    t2:decrypt_frame("E:xx")
  end, "transport dead after corrupt ciphertext")
end

-- ---- decode_request_envelope / encode_response_envelope round-trip ----
do
  local frame = envelope.ServiceFrame.request(
    4,
    envelope.ApplicationRequest({ verb = "POST", path = "/chat/stream", body = "hi", end_body = true })
  )
  local req_bytes = envelope.encode_service_request(
    envelope.ServiceRequest({ service = "vault", payload = envelope.encode_service_frame(frame) })
  )
  local decoded = transport.decode_request_envelope(req_bytes)
  eq(decoded.kind, "request", "decode_request_envelope kind")
  eq(cstr(decoded.stream_id), "4", "decode_request_envelope stream_id")
  eq(decoded.value.path, "/chat/stream", "decode_request_envelope path")

  local resp_frame = envelope.ServiceFrame.response(
    4,
    envelope.ApplicationResponse({ status = 201, body = "created", end_body = true })
  )
  local env_bytes = transport.encode_response_envelope(resp_frame)
  local resp = envelope.decode_service_response(env_bytes)
  local back = envelope.decode_service_frame(resp.payload)
  eq(back.kind, "response", "encode_response_envelope kind")
  eq(back.value.status, 201, "encode_response_envelope status")
  eq(back.value.body, "created", "encode_response_envelope body")
end

-- ---- Lua round-trip: encrypt with one transport, decrypt the payload side
--      with another transport's decoder path (fake cipher is stateless, so
--      the request direction is verified structurally above; here we verify
--      a full encrypt->decrypt cycle through the response path) ----
do
  local sender = transport.NoiseTransport.new(fake_cipher(), fake_cipher())
  local receiver = transport.NoiseTransport.new(fake_cipher(), fake_cipher())
  local req = sender:encrypt_http_request("POST", "/chat/stream", "ping", "daemon", {})
  eq(cstr(req.stream_id), "1", "round-trip stream_id")
  -- Simulate the server replying on the same stream id.
  local reply = server_frames_for(
    envelope.ServiceFrame.response(
      req.stream_id,
      envelope.ApplicationResponse({ status = 200, body = "pong", end_body = true })
    )
  )
  local got = nil
  for _, ct in ipairs(reply) do
    got = receiver:decrypt_frame(ct)
  end
  eq(got.value.body, "pong", "round-trip reply body")
  eq(cstr(got.stream_id), "1", "round-trip reply stream_id")
end

print(string.format("test_transport: %d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
