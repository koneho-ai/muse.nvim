-- muse.link.client: one Noise session with a Muse VM.
--
-- Port of the SDK's link_client.py LinkSession, adapted to headless Neovim:
-- no async/await, so the read loop is a vim.uv timer draining the socket
-- every 25 ms (ws:_drain, non-blocking), and every request/stream is
-- callback-driven. Nothing here blocks the UI except the (bounded,
-- connect-time) WebSocket upgrade and Noise handshake inside :run().
--
-- NOTE on the read loop: ws:recv must NOT be called from the timer — it
-- waits with vim.wait, the timer fires again inside that wait, and the
-- scheduled poll re-enters recv until the stack overflows (reproduced
-- 2026-12-14). _drain is pure FFI + Lua tables and cannot nest.
--
-- Send atomicity: encryption + ws:send are synchronous in the main loop,
-- so a multi-frame message cannot interleave with another send. A boolean
-- send lock + queue guards re-entrant calls from callbacks anyway.
--
-- Stream ids are int64_t cdata (see proto.lua): cdata is not a stable table
-- key, so pending requests/streams are keyed by tostring(stream_id).
--
-- Outcome is delivered via opts.on_outcome(outcome) and stored in
-- self.outcome; :run() itself only starts the session and returns
-- true, or nil, err when the upgrade/handshake fails synchronously.

local ws_mod = require("muse.link.ws")
local noise = require("muse.link.noise")
local transport_mod = require("muse.link.transport")
local envelope = require("muse.link.envelope")
local crypto = require("muse.link.crypto")
local api = require("muse.link.api")

local M = {}

local NOISE_PATH = "/v1/noise"
local CONTROL_PATH = "/link-control"
local CHAT_PATH = "/chat/stream"
local SUBSCRIBE_PATH = "/chat/subscribe"
local APP_ID = "musegadget"
local REQUEST_TIMEOUT_S = 60
local MAX_RESPONSE_BYTES = 1024 * 1024
local HANDSHAKE_TIMEOUT_MS = 20000
local PING_INTERVAL_MS = 20000
local MAX_CONCURRENT_INVOKES = 4
local MAX_INBOUND_MESSAGE = 4 * 1024 * 1024
local MAX_CHAT_EVENT_BYTES = 256 * 1024
local MAX_STREAM_BUFFER_BYTES = 1024 * 1024
local MAX_TTS_BUFFER_BYTES = 8 * 1024 * 1024
local MAX_INLINE_REQUEST_BYTES = 64 * 1024
local REQUEST_CHUNK_BYTES = 16 * 1024
-- Matches JavaScript's encodeURIComponent, as the firmware does.
local URI_COMPONENT_SAFE = "-_.!~*'()"

local function uuid4()
  local bytes = crypto.random(16)
  local b = { bytes:byte(1, 16) }
  b[7] = bit.band(b[7], 0x0F) + 0x40 -- version 4
  b[9] = bit.band(b[9], 0x3F) + 0x80 -- variant 10
  local hex = {}
  for i = 1, 16 do
    hex[i] = string.format("%02x", b[i])
  end
  return table.concat(hex, "", 1, 4) .. "-" .. table.concat(hex, "", 5, 6) .. "-"
    .. table.concat(hex, "", 7, 8) .. "-" .. table.concat(hex, "", 9, 10) .. "-"
    .. table.concat(hex, "", 11, 16)
end

local function encode_uri_component(s)
  return (s:gsub(".", function(c)
    if c:match("[A-Za-z0-9]") or URI_COMPONENT_SAFE:find(c, 1, true) then
      return c
    end
    return string.format("%%%02X", c:byte())
  end))
end

local function noise_url(noise_host, vm_id)
  return "wss://" .. noise_host .. NOISE_PATH .. "?vm_id=" .. encode_uri_component(vm_id)
end

--- LE u32 length + compact JSON, mirroring link_client.encode_message.
local function encode_message(obj)
  local data = vim.json.encode(obj)
  local n = #data
  local prefix = string.char(
    bit.band(n, 0xFF),
    bit.band(bit.rshift(n, 8), 0xFF),
    bit.band(bit.rshift(n, 16), 0xFF),
    bit.band(bit.rshift(n, 24), 0xFF)
  )
  return prefix .. data
end

-- -- MessageDecoder ---------------------------------------------------------
-- Buffer bytes, split on LE u32 lengths, skip empty (keepalive), drop
-- malformed JSON, max message 4 MiB. Mirrors link_client.MessageDecoder.

local MessageDecoder = {}
MessageDecoder.__index = MessageDecoder

function MessageDecoder.new()
  return setmetatable({ _buf = "" }, MessageDecoder)
end

function MessageDecoder:feed(data)
  self._buf = self._buf .. data
  local messages = {}
  while #self._buf >= 4 do
    local b1, b2, b3, b4 = self._buf:byte(1, 4)
    local length = b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
    if length > MAX_INBOUND_MESSAGE then
      error("client: inbound message too large: " .. length, 0)
    end
    if #self._buf < 4 + length then
      break
    end
    local raw = self._buf:sub(5, 4 + length)
    self._buf = self._buf:sub(5 + length)
    if raw ~= "" then
      local ok, message = pcall(vim.json.decode, raw)
      if ok and type(message) == "table" then
        messages[#messages + 1] = message
      end
      -- malformed JSON is dropped, like the SDK
    end
  end
  return messages
end

M.MessageDecoder = MessageDecoder
M.encode_message = encode_message
M.uuid4 = uuid4
M.noise_url = noise_url

local function sid_key(stream_id)
  return tostring(stream_id)
end

-- -- HttpStream --------------------------------------------------------------
-- One HTTP response carried by the Noise session. The read loop feeds it
-- frames; the consumer gets synchronous on_data callbacks (promptly, one
-- per received frame), on_ready(status, headers) once headers arrive,
-- and on_end / on_error exactly once. Bounded by max_buffer_bytes of
-- total received bytes: the consumer here is synchronous (the read loop
-- calls on_data directly), so there is no pending queue to bound the way
-- the Python HttpStream bounds its deque — the cap applies to the whole
-- response instead.
--
-- Prompt delivery matters: a chat subscription is a live NDJSON stream
-- whose events are far smaller than 16 KiB and whose end never comes.
-- An earlier version coalesced on_data into 16 KiB chunks, which
-- starved the subscriber — the panel stayed on "thinking…" while the
-- reply already existed server-side (seen live 2026-12-15; the fake VM
-- never showed it because it ends the stream, flushing the tail).

local HttpStream = {}
HttpStream.__index = HttpStream

function HttpStream.new(session, stream_id, max_buffer_bytes, cbs)
  return setmetatable({
    _session = session,
    stream_id = stream_id,
    status = 0,
    headers = {},
    ended = false,
    reset_requested = false,
    _finished = false,
    _ready = false,
    _total_received = 0,
    _max_buffer_bytes = max_buffer_bytes or MAX_STREAM_BUFFER_BYTES,
    _pending = "", -- bytes not yet delivered as a full 16 KiB chunk
    _cbs = cbs or {},
  }, HttpStream)
end

function HttpStream:_deliver(data)
  if data == "" or self._finished then
    return
  end
  local cb = self._cbs.on_data
  if cb then
    local ok, err = pcall(cb, data)
    if not ok then
      self:fail("consumer error: " .. tostring(err))
    end
  end
end

function HttpStream:_finish_ok()
  if self._finished then
    return
  end
  -- Deliver the tail BEFORE marking finished: _deliver refuses to run
  -- on a finished stream, so setting the flag first would silently drop
  -- the final partial chunk (every sub-16 KiB stream end).
  if self._pending ~= "" then
    local tail = self._pending
    self._pending = ""
    self:_deliver(tail)
  end
  self._finished = true
  self.ended = true
  if self._cbs.on_end then
    pcall(self._cbs.on_end)
  end
end

function HttpStream:fail(err)
  if self._finished then
    return
  end
  self._finished = true
  self.ended = true
  self._pending = ""
  if self._cbs.on_error then
    pcall(self._cbs.on_error, err)
  end
end

--- Feed one decrypted frame. Returns false when the stream must be reset
--- (consumer fell behind); the session then sends the reset.
function HttpStream:on_frame(frame)
  if self._finished then
    return true
  end
  if frame.kind == "reset" then
    self:fail("response stream reset: " .. tostring(frame.value.reason or ""))
    return true
  end
  local data, ended
  if frame.kind == "response" then
    self.status = frame.value.status
    self.headers = frame.value.headers or {}
    data, ended = frame.value.body, frame.value.end_body
    if not self._ready then
      self._ready = true
      if self._cbs.on_ready then
        pcall(self._cbs.on_ready, self.status, self.headers)
      end
    end
  else -- body_chunk
    if not self._ready then
      self:fail("response body arrived without headers")
      return false
    end
    data, ended = frame.value.data, frame.value.end_body
  end
  if data and data ~= "" then
    self._total_received = self._total_received + #data
    if self._total_received > self._max_buffer_bytes then
      self:fail("response exceeded buffer budget")
      return false
    end
    -- Deliver promptly, one callback per frame: the subscriber buffers
    -- partial lines itself, and holding bytes for full chunks would
    -- starve a live stream (see the class comment). The tail is still
    -- flushed by _finish_ok when the stream ends.
    self._pending = self._pending .. data
    local pending = self._pending
    self._pending = ""
    self:_deliver(pending)
    if self._finished then
      return true
    end
  end
  if ended then
    self:_finish_ok()
  end
  return true
end

function HttpStream:close()
  if self._finished then
    return
  end
  self._finished = true
  self.ended = true
  self._pending = ""
  if not self.reset_requested then
    self.reset_requested = true
    self._session:_reset_stream(self.stream_id)
  end
end

-- -- _Request ----------------------------------------------------------------
-- Collects the response to one request stream (send_chat etc.).

local Request = {}
Request.__index = Request

function Request.new(stream_id, timeout_s, on_done)
  local self = setmetatable({
    stream_id = stream_id,
    status = 0,
    body = "",
    _done = false,
    _on_done = on_done,
  }, Request)
  self._timer = vim.uv.new_timer()
  self._timer:start(timeout_s * 1000, 0, vim.schedule_wrap(function()
    self:_timeout()
  end))
  return self
end

function Request:_timeout()
  if self._done then
    return
  end
  self._done = true
  if self._timer then
    self._timer:stop()
    self._timer:close()
    self._timer = nil
  end
  self._on_done(nil, "request timed out")
end

function Request:complete(status, body)
  if self._done then
    return
  end
  self._done = true
  if self._timer then
    self._timer:stop()
    self._timer:close()
    self._timer = nil
  end
  self._on_done({ status = status, body = body }, nil)
end

function Request:fail(err)
  if self._done then
    return
  end
  self._done = true
  if self._timer then
    self._timer:stop()
    self._timer:close()
    self._timer = nil
  end
  self._on_done(nil, err)
end

function Request:on_frame(frame)
  if self._done then
    return
  end
  if frame.kind == "reset" then
    self:fail("stream reset: " .. tostring(frame.value.reason or ""))
    return
  end
  local data, ended
  if frame.kind == "response" then
    self.status = frame.value.status
    data, ended = frame.value.body, frame.value.end_body
  else
    data, ended = frame.value.data, frame.value.end_body
  end
  self.body = self.body .. (data or "")
  if #self.body > MAX_RESPONSE_BYTES then
    self:fail("response too large")
  elseif ended then
    self:complete(self.status, self.body)
  end
end

-- -- LinkSession ---------------------------------------------------------------

local Session = {}
Session.__index = Session
M.LinkSession = Session

--- new(opts): opts.noise_host, vm_id, vm_auth_token, device={node_id,
--- display_name, version, commands}, run_command=executor.run,
--- on_event=fn, on_status=fn, on_outcome=fn, url=override (tests).
function M.LinkSession.new(opts)
  opts = opts or {}
  local url = opts.url or noise_url(opts.noise_host or "", opts.vm_id or "")
  return setmetatable({
    _url = url,
    _token = opts.vm_auth_token or "",
    _device = opts.device or {},
    _run_command = opts.run_command,
    _on_event = opts.on_event,
    _on_status = opts.on_status,
    _on_outcome = opts.on_outcome,
    _ws = nil,
    _transport = nil,
    _control_stream_id = nil,
    _register_id = nil,
    _decoder = MessageDecoder.new(),
    _requests = {},
    _streams = {},
    _read_timer = nil,
    _ping_timer = nil,
    _sending = false,
    _send_queue = {},
    _invokes_running = 0,
    _invoke_queue = {},
    _stopped = false,
    _outcome = nil,
    registered = false,
    registered_at = nil,
    chat_subscribed = false,
    outcome = nil,
  }, Session)
end

function Session:_log_status(msg)
  if self._on_status then
    pcall(self._on_status, msg)
  end
end

function Session:_set_outcome(outcome)
  if self._outcome ~= nil then
    return
  end
  self._outcome = outcome
  self.outcome = outcome
  self.registered = false
  self.chat_subscribed = false
  self:_stop_timers()
  if self._ws then
    pcall(function() self._ws:close() end)
    self._ws = nil
  end
  -- Fail pending requests/streams so no callback hangs.
  for _, req in pairs(self._requests) do
    req:fail("session ended")
  end
  self._requests = {}
  for _, stream in pairs(self._streams) do
    stream:fail("session ended")
  end
  self._streams = {}
  if self._on_outcome then
    vim.schedule(function()
      pcall(self._on_outcome, outcome)
    end)
  end
end

function Session:_stop_timers()
  if self._read_timer then
    self._read_timer:stop()
    self._read_timer:close()
    self._read_timer = nil
  end
  if self._ping_timer then
    self._ping_timer:stop()
    self._ping_timer:close()
    self._ping_timer = nil
  end
end

--- Stop the session. Idempotent. Outcome is "stopped" unless one was
--- already set (e.g. "unpaired" from the read loop).
function Session:close()
  if self._stopped then
    return
  end
  self._stopped = true
  self:_set_outcome(self._outcome or "stopped")
end

-- -- sending -------------------------------------------------------------------

function Session:_send_frames(frames)
  -- Frames are queued and drained synchronously; encryption has already
  -- advanced the Noise nonce, so a batch must go out whole before the
  -- next sender can run — the lock + queue gives that in a re-entrant
  -- world, and plain single-threaded execution gives it anyway.
  for _, frame in ipairs(frames) do
    self._send_queue[#self._send_queue + 1] = frame
  end
  if self._sending then
    return
  end
  self._sending = true
  while #self._send_queue > 0 do
    local frame = table.remove(self._send_queue, 1)
    if not self._ws or not self._ws:is_open() then
      self._send_queue = {}
      break
    end
    local ok, err = self._ws:send(frame)
    if not ok then
      self._send_queue = {}
      self._sending = false
      self:_set_outcome("closed")
      return
    end
  end
  self._sending = false
end

function Session:_reset_stream(stream_id)
  if not self._transport or self._outcome ~= nil then
    return
  end
  local ok, frames = pcall(function()
    return self._transport:encrypt_reset(stream_id, "daemon", "consumer closed")
  end)
  if ok and frames then
    self:_send_frames(frames)
  end
end

--- Send a JSON message on the control stream (length-prefixed).
function Session:send(message)
  if not self._transport or self._control_stream_id == nil then
    return nil, "not connected"
  end
  local ok, frames = pcall(function()
    return self._transport:encrypt_body_chunk(
      self._control_stream_id, encode_message(message), "daemon", false)
  end)
  if not ok then
    return nil, tostring(frames)
  end
  self:_send_frames(frames)
  return true
end

local function http_headers(extra)
  local headers = {}
  for _, h in ipairs(extra or {}) do
    headers[#headers + 1] = envelope.Header(h)
  end
  headers[#headers + 1] = envelope.Header("x-request-id", uuid4())
  headers[#headers + 1] = envelope.Header("x-app-id", APP_ID)
  return headers
end

--- Internal primitive: open a bounded HTTP response stream. Returns the
--- HttpStream, or nil, err. cbs: on_ready(status, headers), on_data(chunk),
--- on_end(), on_error(err).
function Session:stream_http(method, path, body, headers, max_buffer_bytes, cbs)
  if not self._transport or self._outcome ~= nil then
    return nil, "not connected"
  end
  local ok, encrypted = pcall(function()
    return self._transport:encrypt_http_request(
      method, path, body or "", "daemon", http_headers(headers))
  end)
  if not ok then
    return nil, tostring(encrypted)
  end
  local stream = HttpStream.new(self, encrypted.stream_id, max_buffer_bytes, cbs)
  self._streams[sid_key(encrypted.stream_id)] = stream
  local orig_on_end = cbs.on_end
  local orig_on_error = cbs.on_error
  -- Wrap the terminal callbacks so the stream unregisters itself.
  cbs.on_end = function(...)
    self._streams[sid_key(encrypted.stream_id)] = nil
    if orig_on_end then
      pcall(orig_on_end, ...)
    end
  end
  cbs.on_error = function(...)
    self._streams[sid_key(encrypted.stream_id)] = nil
    if orig_on_error then
      pcall(orig_on_error, ...)
    end
  end
  self:_send_frames(encrypted.frames)
  return stream
end

-- -- device-originated requests ------------------------------------------------

--- send_chat(message, session_id?, opts?, cb): cb({ok, status, response})
--- or cb({ok=false, error=...}). opts.output_modality defaults "text".
--- 60 s timeout; the stream is reset on expiry. Never blocks the UI.
function Session:send_chat(message, session_id, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  if type(cb) ~= "function" then
    cb = function() end
  end
  if not self._transport or self._outcome ~= nil then
    cb({ ok = false, error = "not connected" })
    return
  end
  local request_body = {
    message = message,
    output_modality = opts.output_modality or "text",
    device_id = self._device.node_id,
  }
  if session_id then
    request_body.session_id = session_id
  end
  local body = vim.json.encode(request_body)
  local headers = http_headers({ { key = "Content-Type", value = "application/json" } })
  local encrypted, enc_err
  local upload_in_parts = #body > MAX_INLINE_REQUEST_BYTES
  if upload_in_parts then
    local ok, res = pcall(function()
      return self._transport:start_stream_request("POST", CHAT_PATH, "daemon", headers)
    end)
    if not ok then
      cb({ ok = false, error = tostring(res) })
      return
    end
    encrypted = res
  else
    local ok, res = pcall(function()
      return self._transport:encrypt_http_request("POST", CHAT_PATH, body, "daemon", headers)
    end)
    if not ok then
      cb({ ok = false, error = tostring(res) })
      return
    end
    encrypted = res
  end
  local stream_id = encrypted.stream_id
  local request = Request.new(stream_id, REQUEST_TIMEOUT_S, function(result, err)
    self._requests[sid_key(stream_id)] = nil
    if err then
      self:_reset_stream(stream_id)
      cb({ ok = false, error = err })
      return
    end
    local decoded = nil
    if result.body and result.body ~= "" then
      local ok_dec, value = pcall(vim.json.decode, result.body)
      if ok_dec then
        decoded = value
      else
        decoded = (result.body):sub(1, 2000)
      end
    end
    cb({ ok = result.status >= 200 and result.status < 300, status = result.status, response = decoded })
  end)
  self._requests[sid_key(stream_id)] = request
  self:_send_frames(encrypted.frames)
  if upload_in_parts then
    local ok, send_err = pcall(function()
      for offset = 1, #body, REQUEST_CHUNK_BYTES do
        local part = body:sub(offset, offset + REQUEST_CHUNK_BYTES - 1)
        local frames = self._transport:encrypt_body_chunk(
          stream_id, part, "daemon", offset + #part > #body)
        self:_send_frames(frames)
      end
    end)
    if not ok then
      request:fail(tostring(send_err))
    end
  end
end

--- subscribe_chat(session_id?, on_event_cb) -> subscription {close()} or
--- nil, err. Delivers parsed NDJSON events ({type="event", ...}) to
--- on_event_cb(event) as they arrive; split UTF-8 across chunks is safe
--- because bytes are buffered until a newline. on_event_cb may also be
--- called with {type="error", error=...} on stream failure (status,
--- reset, oversize event); the subscription then closes itself.
function Session:subscribe_chat(session_id, on_event_cb)
  if type(on_event_cb) ~= "function" then
    return nil, "on_event_cb is required"
  end
  -- NOTE: vim.json.encode({}) yields "[]" (an empty table has no keys to
  -- prove it is an object), but the VM expects "{}" here, so build the
  -- empty body literally.
  local body
  if session_id then
    body = vim.json.encode({ session_id = session_id })
  else
    body = "{}"
  end
  local buffered = ""
  local failed = false
  local stream = nil
  local subscription = {}
  local function emit_error(err)
    if failed then
      return
    end
    failed = true
    self.chat_subscribed = false
    pcall(on_event_cb, { type = "error", error = tostring(err) })
  end
  local function handle_line(line)
    if line:match("^%s*$") then
      return
    end
    local ok, event = pcall(vim.json.decode, line)
    if not ok or type(event) ~= "table" or event.type ~= "event" then
      return -- malformed chat event is dropped, like the SDK
    end
    pcall(on_event_cb, event)
  end
  stream, err = self:stream_http("POST", SUBSCRIBE_PATH, body, {
    { key = "Content-Type", value = "application/json" },
    { key = "Accept", value = "application/x-ndjson" },
  }, MAX_STREAM_BUFFER_BYTES, {
    on_ready = function(status, _headers)
      if status < 200 or status >= 300 then
        emit_error("chat subscribe failed: HTTP " .. status)
        if stream then
          stream:close()
        end
        return
      end
      self.chat_subscribed = true
    end,
    on_data = function(chunk)
      if failed then
        return
      end
      buffered = buffered .. chunk
      while true do
        local nl = buffered:find("\n", 1, true)
        if not nl then
          if #buffered > MAX_CHAT_EVENT_BYTES then
            emit_error("Muse chat event exceeds 256 KiB")
            if stream then
              stream:close()
            end
          end
          break
        end
        local line = buffered:sub(1, nl - 1)
        buffered = buffered:sub(nl + 1)
        handle_line(line)
      end
    end,
    on_end = function()
      self.chat_subscribed = false
      if buffered ~= "" then
        handle_line(buffered)
        buffered = ""
      end
    end,
    on_error = function(e)
      emit_error(e)
    end,
  })
  if not stream then
    return nil, err
  end
  function subscription:close()
    if stream then
      stream:close()
      stream = nil
    end
    self.chat_subscribed = false
  end
  return subscription
end

--- stream_tts(message_id, on_chunk_cb, on_done_cb): yields MP3 chunks to
--- on_chunk_cb(data); on_done_cb(err_or_nil) at end/error. Tries
--- /api/voice/tts-stream first, then /voice/tts-stream on 404.
function Session:stream_tts(message_id, on_chunk_cb, on_done_cb)
  if type(on_chunk_cb) ~= "function" then
    return nil, "on_chunk_cb is required"
  end
  on_done_cb = on_done_cb or function() end
  local prefixes = { "/api/voice/tts-stream", "/voice/tts-stream" }
  local attempt = 0
  local done = false
  local function finish(err)
    if done then
      return
    end
    done = true
    pcall(on_done_cb, err)
  end
  local function try_next()
    attempt = attempt + 1
    if attempt > #prefixes then
      finish("tts stream failed")
      return
    end
    local path = prefixes[attempt] .. "?message_id=" .. encode_uri_component(message_id)
    local stream = nil
    stream = self:stream_http("GET", path, "", {
      { key = "Accept", value = "audio/mpeg" },
    }, MAX_TTS_BUFFER_BYTES, {
      on_ready = function(status, _headers)
        if status == 404 and attempt == 1 then
          if stream then
            stream:close()
          end
          try_next()
          return
        end
        if status < 200 or status >= 300 then
          finish("tts stream failed: HTTP " .. status)
          if stream then
            stream:close()
          end
        end
      end,
      on_data = function(chunk)
        pcall(on_chunk_cb, chunk)
      end,
      on_end = function()
        finish(nil)
      end,
      on_error = function(e)
        finish(tostring(e))
      end,
    })
    if not stream then
      finish("tts stream failed: not connected")
    end
  end
  try_next()
  return true
end

-- -- connection setup ----------------------------------------------------------

--- Start the session: WebSocket upgrade, Noise handshake, control stream,
--- link.register, then the timer-driven read loop. Returns true on start,
--- or nil, err when the upgrade/handshake fails synchronously. The final
--- outcome arrives via opts.on_outcome and self.outcome.
function Session:run()
  if self._ws ~= nil then
    return nil, "session already running"
  end
  local client, err, http_status = ws_mod.connect(self._url, {
    headers = { "Authorization: Bearer " .. self._token },
    user_agent = api.user_agent(),
    timeout_ms = 20000,
  })
  if not client then
    if http_status == 401 then
      self:_set_outcome("auth_rejected")
    elseif http_status == 403 then
      self:_set_outcome("forbidden")
    else
      self:_log_status("link connect failed: " .. tostring(err))
      self:_set_outcome("closed")
    end
    return nil, err or "connect failed"
  end
  self._ws = client
  local ok, handshake_err = pcall(function()
    local initiator = noise.NoiseXXInitiator.new()
    initiator:initialize()
    local msg1 = initiator:write_message1()
    local sent = client:send(msg1)
    if not sent then
      error("client: could not send handshake message 1", 0)
    end
    local msg2, recv_err = client:recv(HANDSHAKE_TIMEOUT_MS)
    if not msg2 then
      error("client: handshake message 2 not received: " .. tostring(recv_err), 0)
    end
    initiator:read_message2(msg2)
    local msg3 = initiator:write_message3()
    local sent3 = client:send(msg3)
    if not sent3 then
      error("client: could not send handshake message 3", 0)
    end
    local send_cipher, recv_cipher = initiator:split()
    self._transport = transport_mod.NoiseTransport.new(send_cipher, recv_cipher)
  end)
  if not ok then
    self:_log_status("link handshake failed: " .. tostring(handshake_err))
    self:_set_outcome("closed")
    return nil, handshake_err
  end
  local ok_open, open_err = pcall(function()
    local encrypted = self._transport:start_stream_request("POST", CONTROL_PATH, "daemon")
    self._control_stream_id = encrypted.stream_id
    self:_send_frames(encrypted.frames)
    self._register_id = uuid4()
    self:send({
      type = "req",
      id = self._register_id,
      method = "link.register",
      params = {
        node_id = self._device.node_id,
        display_name = self._device.display_name,
        platform = "linux",
        version = self._device.version or "0.1.0",
        device_family = "homehub",
        model_id = "linux",
        is_wakeup_supported = false,
        commands_v2 = self._device.commands or {},
      },
    })
  end)
  if not ok_open then
    self:_log_status("link control stream failed: " .. tostring(open_err))
    self:_set_outcome("closed")
    return nil, open_err
  end
  self:_log_status("Noise session established; link.register sent")
  self._read_timer = vim.uv.new_timer()
  self._read_timer:start(25, 25, vim.schedule_wrap(function()
    self:_poll()
  end))
  self._ping_timer = vim.uv.new_timer()
  self._ping_timer:start(PING_INTERVAL_MS, PING_INTERVAL_MS, vim.schedule_wrap(function()
    if self._ws and self._ws:is_open() then
      pcall(function() self._ws:ping() end)
    end
  end))
  return true
end

-- -- receiving -------------------------------------------------------------------

function Session:_poll()
  if self._outcome ~= nil or not self._ws then
    return
  end
  -- Non-blocking drain only. ws:recv must NOT be called here: it waits
  -- with vim.wait, and the uv timer fires again inside that wait, so a
  -- scheduled _poll re-enters recv re-entrantly until the stack overflows
  -- (reproduced 2026-12-14 against the echo server: nested
  -- wait -> loop_poll -> recv -> wait frames, "stack overflow (not enough
  -- stack slots)"). _drain is pure FFI + Lua tables, so it cannot nest.
  -- Up to 64 frames per tick so a flood cannot starve the UI; the rest
  -- waits for the next tick 25 ms later.
  for _ = 1, 64 do
    local data, err = self._ws:_drain()
    if data == nil then
      if err ~= nil and err ~= "timeout" then
        -- "closed" or a transport error ends the session.
        self:_set_outcome("closed")
      end
      return
    end
    self:_on_frame_bytes(data)
    if self._outcome ~= nil then
      return
    end
  end
end

function Session:_on_frame_bytes(data)
  local ok, frame = pcall(function()
    return self._transport:decrypt_frame(data)
  end)
  if not ok then
    self:_log_status("link decrypt failed: " .. tostring(frame))
    self:_set_outcome("closed")
    return
  end
  if frame == nil then
    return -- more chunks of a multi-chunk message are pending
  end
  local stream_id = frame.stream_id
  if self._control_stream_id ~= nil and stream_id == self._control_stream_id then
    self:_on_control_frame(frame)
    return
  end
  local key = sid_key(stream_id)
  local stream = self._streams[key]
  if stream ~= nil then
    local keep = stream:on_frame(frame)
    if not keep then
      self:_reset_stream(stream_id)
    end
    return
  end
  local request = self._requests[key]
  if request ~= nil then
    request:on_frame(frame)
    return
  end
  -- Unknown stream: ignore (the VM may have reset a stream we already forgot).
end

function Session:_on_control_frame(frame)
  if frame.kind == "reset" then
    self:_log_status("control stream reset: " .. tostring(frame.value.reason or ""))
    self:_set_outcome("closed")
    return
  end
  local data, ended
  if frame.kind == "response" then
    if frame.value.status >= 400 then
      self:_log_status("/link-control refused: HTTP " .. frame.value.status)
      self:_set_outcome(frame.value.status == 403 and "forbidden" or "closed")
      return
    end
    data, ended = frame.value.body, frame.value.end_body
  elseif frame.kind == "body_chunk" then
    data, ended = frame.value.data, frame.value.end_body
  else
    return
  end
  if data and data ~= "" then
    local ok, messages = pcall(function()
      return self._decoder:feed(data)
    end)
    if not ok then
      self:_log_status("control decoder failed: " .. tostring(messages))
      self:_set_outcome("closed")
      return
    end
    for _, message in ipairs(messages) do
      local outcome = self:_handle(message)
      if outcome ~= nil then
        self:_set_outcome(outcome)
        return
      end
    end
  end
  if ended then
    self:_log_status("control stream ended by VM")
    self:_set_outcome("closed")
  end
end

function Session:_handle(message)
  if type(message) ~= "table" then
    return nil
  end
  if message.id == self._register_id and message.method == nil then
    if message.error ~= nil or message.ok == false then
      self:_log_status("link.register rejected")
      return "forbidden"
    end
    self.registered = true
    self.registered_at = vim.uv.hrtime() / 1e9
    self:_log_status("registered with the Muse")
    return nil
  end
  local event = message.event
  if event == "link.unpaired" or event == "node.unpaired" then
    self:_log_status("the Muse removed this device")
    return "unpaired"
  end
  if message.method == "link.invoke" then
    self:_invoke(message)
  end
  return nil
end

function Session:_invoke(message)
  if not message.id then
    return
  end
  if self._invokes_running >= MAX_CONCURRENT_INVOKES then
    self._invoke_queue[#self._invoke_queue + 1] = message
    return
  end
  self:_run_invoke(message)
end

function Session:_run_invoke(message)
  local invoke_id = message.id
  local command = message.command or ""
  local params = type(message.params) == "table" and message.params or {}
  local timeout_ms = message.timeout_ms
  self._invokes_running = self._invokes_running + 1
  local started = vim.uv.hrtime()
  local function done(result)
    self._invokes_running = self._invokes_running - 1
    local ms = math.floor((vim.uv.hrtime() - started) / 1e6)
    -- Log how it ended, never what ran or returned.
    local summary
    if result.ok then
      local payload = result.payload
      if type(payload) == "table" and type(payload.exit_code) == "number" then
        summary = "ok, exit " .. payload.exit_code
          .. (payload.timed_out and ", timed out" or "")
      else
        summary = "ok"
      end
    else
      summary = "failed"
    end
    self:_log_status("invoke " .. summary .. " in " .. ms .. " ms")
    local reply = { method = "link.result", id = invoke_id, ok = result.ok }
    if result.ok then
      reply.payload = result.payload
    else
      reply.error = result.error
    end
    self:send(reply)
    -- Start the next queued invoke, if any.
    if #self._invoke_queue > 0 then
      self:_run_invoke(table.remove(self._invoke_queue, 1))
    end
  end
  local ok_run, run_err = pcall(self._run_command, command, params, timeout_ms, done)
  if not ok_run then
    done({ ok = false, error = tostring(run_err) })
  end
end

return M
