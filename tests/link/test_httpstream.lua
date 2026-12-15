-- tests/link/test_httpstream.lua: HttpStream must deliver response data
-- promptly, not only in 16 KiB chunks or at stream end.
--
-- Regression (live 2026-12-15): a chat subscription is a long-lived
-- NDJSON stream whose events are far smaller than 16 KiB and whose end
-- never comes, so the old 16 KiB coalescing starved the subscriber —
-- the panel stayed on "thinking…" while the reply already existed
-- server-side. The fake-VM e2e never showed it because the fake VM
-- ends the stream, flushing the tail.
--
-- Run from the repo root:
--   /opt/nvim/bin/nvim --headless -u NONE --noplugin \
--     -c "luafile tests/link/test_httpstream.lua" -c "qa"
-- Prints PASS/FAIL per case and exits nonzero on any failure. No
-- network, no credentials: the transport is stubbed.

package.path = package.path .. ";lua/?.lua;lua/?/init.lua"

local client_mod = require("muse.link.client")

local failures = 0

local function check(name, ok, detail)
  if ok then
    print("PASS " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

local function open_stream(cbs)
  local session = client_mod.LinkSession.new({
    url = "ws://127.0.0.1:1/v1/noise?vm_id=x",
    vm_auth_token = "fake",
    device = { node_id = "homelink-abcdef" },
  })
  -- Stub the transport: canned stream id, no frames to send.
  session._transport = {
    encrypt_http_request = function(_, _, _, _, _)
      return { stream_id = 7, frames = {} }
    end,
  }
  local stream, err = session:stream_http("POST", "/chat/subscribe", "{}",
    { { key = "Content-Type", value = "application/json" } }, 1024 * 1024, cbs)
  if not stream then
    check("stream opens", false, err)
    return nil
  end
  return stream
end

-- 1. A small event on a live stream (no end_body) reaches on_data at once.
do
  local got = {}
  local stream = open_stream({
    on_ready = function(status) got.ready = status end,
    on_data = function(chunk) got[#got + 1] = chunk end,
    on_end = function() got.ended = true end,
    on_error = function(e) got.error = e end,
  })
  if stream then
    local line = '{"type":"event","event":"delta.text_append",'
      .. '"payload":{"message_id":"r1","text":"hello "}}\n'
    stream:on_frame({ kind = "response",
      value = { status = 200, headers = {}, body = line, end_body = false } })
    check("live stream delivers a small event promptly",
      #got == 1 and got[1] == line, "got " .. #got .. " chunks")
    check("live stream did not end early", got.ended ~= true)
  end
end

-- 2. A partial line arrives in two frames; both are delivered, and the
-- tail is flushed when the stream ends.
do
  local got = {}
  local stream = open_stream({
    on_data = function(chunk) got[#got + 1] = chunk end,
    on_end = function() got.ended = true end,
    on_error = function(e) got.error = e end,
  })
  if stream then
    stream:on_frame({ kind = "response",
      value = { status = 200, headers = {}, body = '{"type":', end_body = false } })
    stream:on_frame({ kind = "body_chunk",
      value = { data = '"event"}\n', end_body = true } })
    check("split frame delivers both parts",
      #got == 2 and got[1] == '{"type":' and got[2] == '"event"}\n',
      vim.inspect(got))
    check("stream ends after end_body", got.ended == true)
  end
end

-- 3. A large body still arrives whole (no truncation at any boundary).
do
  local got = {}
  local stream = open_stream({
    on_data = function(chunk) got[#got + 1] = chunk end,
    on_end = function() got.ended = true end,
    on_error = function(e) got.error = e end,
  })
  if stream then
    local big = string.rep("x", 100 * 1024)
    stream:on_frame({ kind = "response",
      value = { status = 200, headers = {}, body = big, end_body = true } })
    check("100 KiB body arrives whole",
      #got == 1 and got[1] == big, "got " .. #got .. " chunks")
    check("large body stream ends", got.ended == true)
  end
end

if failures > 0 then
  print("test_httpstream: " .. failures .. " FAILURES")
  os.exit(1)
else
  print("test_httpstream: all PASS")
  os.exit(0)
end
