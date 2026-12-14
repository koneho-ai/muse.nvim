-- lua/muse/link/transport.lua
-- Noise transport: encrypts ServiceFrames into Noise frames and decrypts
-- incoming frames back into ServiceFrames. Ported from the Muse gadget SDK
-- (musegadget/noise/transport.py).
--
-- No crypto lives here: the send/recv ciphers are duck-typed objects passed
-- to NoiseTransport.new, providing :encrypt_with_ad(ad, plaintext) and
-- :decrypt_with_ad(ad, ciphertext) (the CipherState interface from
-- noise_xx.py: initialize_key, encrypt_with_ad, decrypt_with_ad, has_key).
-- Associated data is always empty bytes.
--
-- Batch atomicity: the Lua send path is synchronous — a ServiceRequest is
-- encoded, split into Noise frames and encrypted in one call with no awaits
-- in between, so a multi-frame message is naturally atomic; there is no
-- partial-send window to guard.

local ffi = require("ffi")
local envelope = require("muse.link.envelope")
local framing = require("muse.link.framing")

local M = {}

M.EMPTY_AD = ""
M.SERVICE_MAP = { daemon = 0, sentinel = 1, vault = 2, authd = 3 }
M.ResetCode = envelope.ResetCode

local function err(msg)
  error("transport: " .. msg, 2)
end

local function coerce_service(service)
  if service == nil then
    return 0
  end
  if type(service) == "string" then
    local v = M.SERVICE_MAP[service]
    if v == nil then
      err("unknown noise service: " .. service)
    end
    return v
  elseif type(service) == "number" then
    if service < 0 or service > 3 or service ~= math.floor(service) then
      err("unknown noise service: " .. tostring(service))
    end
    return service
  end
  err("unknown noise service")
end

local Transport = {}
Transport.__index = Transport
M.NoiseTransport = Transport

function M.NoiseTransport.new(send_cipher, recv_cipher)
  return setmetatable({
    _send = send_cipher,
    _recv = recv_cipher,
    _decoder = framing.NoiseFrameDecoder.new(),
    _next_stream_id = ffi.new("int64_t", 1),
    _dead = false,
  }, Transport)
end

function Transport:_assert_alive()
  if self._dead then
    err("NoiseTransport dead after prior failure")
  end
end

-- Runs fn, killing the transport (poisoning it) and re-raising on failure.
-- Returns fn's result on success.
local function guarded(self, fn)
  local ok, result = pcall(fn)
  if not ok then
    self._dead = true
    error(result, 0)
  end
  return result
end

function Transport:_encrypt_request(service, frame)
  local frame_bytes = envelope.encode_service_frame(frame)
  local request_bytes = envelope.encode_service_request(
    envelope.ServiceRequest({ service = service, payload = frame_bytes })
  )
  local proto_frames = framing.encode_noise_frames(request_bytes)
  local out = {}
  for i, f in ipairs(proto_frames) do
    out[i] = self._send:encrypt_with_ad(M.EMPTY_AD, f)
  end
  return out
end

function Transport:_send_application_request(method, path, body, service, headers, end_body)
  self:_assert_alive()
  return guarded(self, function()
    local stream_id = self._next_stream_id
    self._next_stream_id = self._next_stream_id + 1
    local hdrs = {}
    for i, h in ipairs(headers or {}) do
      hdrs[i] = envelope.Header(h)
    end
    local request = envelope.ApplicationRequest({
      verb = method,
      path = path,
      headers = hdrs,
      body = body or "",
      end_body = end_body,
    })
    local frame = envelope.ServiceFrame.request(stream_id, request)
    local frames = self:_encrypt_request(coerce_service(service), frame)
    return { stream_id = stream_id, frames = frames }
  end)
end

-- Returns {stream_id (int64_t cdata), frames (list of byte strings)}.
function Transport:encrypt_http_request(method, path, body, service, headers)
  return self:_send_application_request(method, path, body or "", service, headers, true)
end

-- Returns {stream_id (int64_t cdata), frames (list of byte strings)}.
function Transport:start_stream_request(method, path, service, headers)
  return self:_send_application_request(method, path, "", service, headers, false)
end

-- Returns a list of encrypted frame byte strings.
function Transport:encrypt_body_chunk(stream_id, data, service, end_body)
  self:_assert_alive()
  return guarded(self, function()
    local frame = envelope.ServiceFrame.body_chunk(
      stream_id,
      envelope.BodyChunk({ data = data or "", end_body = end_body or false })
    )
    return self:_encrypt_request(coerce_service(service), frame)
  end)
end

-- Returns a list of encrypted frame byte strings. code defaults to
-- CANCELLED (1).
function Transport:encrypt_reset(stream_id, service, reason, code)
  self:_assert_alive()
  return guarded(self, function()
    local frame = envelope.ServiceFrame.reset(
      stream_id,
      envelope.Reset({
        code = code or envelope.ResetCode.CANCELLED,
        reason = reason or "",
      })
    )
    return self:_encrypt_request(coerce_service(service), frame)
  end)
end

-- Decrypts one incoming ciphertext frame. Returns nil while more chunks of
-- a multi-chunk message are pending, or {kind, stream_id, value} with kind
-- "response" | "body_chunk" | "reset" once a message is complete. A "request"
-- frame from the server, an empty ServiceResponse payload, or any other
-- failure is an error and kills (poisons) the transport.
function Transport:decrypt_frame(ciphertext)
  self:_assert_alive()
  return guarded(self, function()
    local plain_frame = self._recv:decrypt_with_ad(M.EMPTY_AD, ciphertext)
    local reassembled = self._decoder:decode(plain_frame)
    if reassembled == nil then
      return nil
    end
    local response = envelope.decode_service_response(reassembled)
    if #response.payload == 0 then
      err("empty ServiceResponse payload")
    end
    local frame = envelope.decode_service_frame(response.payload)
    if frame.kind == "response" then
      return { kind = "response", stream_id = frame.stream_id, value = frame.value }
    elseif frame.kind == "body_chunk" then
      return { kind = "body_chunk", stream_id = frame.stream_id, value = frame.value }
    elseif frame.kind == "reset" then
      return { kind = "reset", stream_id = frame.stream_id, value = frame.value }
    elseif frame.kind == "request" then
      err("NoiseTransport: unexpected request frame from server")
    end
    return nil
  end)
end

-- Decodes a raw ServiceRequest envelope into its ServiceFrame.
function M.decode_request_envelope(data)
  local request = envelope.decode_service_request(data)
  return envelope.decode_service_frame(request.payload)
end

-- Encodes a ServiceFrame as a raw ServiceResponse envelope.
function M.encode_response_envelope(frame)
  return envelope.encode_service_response(
    envelope.ServiceResponse({ payload = envelope.encode_service_frame(frame) })
  )
end

return M
