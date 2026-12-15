-- tests/bridge/test_e2e.lua: joint end-to-end of the whole bridge loop.
--
-- Plugin (bridge mode) <-> bridge daemon on backpack <-> Python fake VM.
-- Run via tests/bridge/run_e2e.sh, which starts the fake VM + daemon on
-- backpack, then this driver. Two-phase: the driver starts the bridge
-- poller, writes READY, waits for the GO file, then sends :MuseAsk("hi")
-- and expects the fake VM's "hello world" reply in the panel.
--
-- Env: MUSE_BRIDGE_URL, MUSE_BRIDGE_E2E_READY, MUSE_BRIDGE_E2E_GO,
-- MUSE_BRIDGE_E2E_RESULT. HTTPS_PROXY must be set (tunnel proxy derivation).
-- Exits 0 on success, 1 on any failure.

local ready_path = os.getenv("MUSE_BRIDGE_E2E_READY") or "/tmp/muse_bridge_e2e_ready"
local go_path = os.getenv("MUSE_BRIDGE_E2E_GO") or "/tmp/muse_bridge_e2e_go"
local result_path = os.getenv("MUSE_BRIDGE_E2E_RESULT") or "/tmp/muse_bridge_e2e_result.json"

local failures = 0
local function check(name, ok, detail)
  if ok then
    print("PASS " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

local function write_file(path, text)
  local f = io.open(path, "w")
  if f then
    f:write(text)
    f:close()
  end
end

-- A scratch buffer so the fake VM's nvim.list_buffers invoke finds something.
local buf = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "e2e line" })
vim.api.nvim_set_current_buf(buf)

local muse = require("muse")
muse.start_bridge()
-- The daemon does not exist yet (the runner starts it after READY), so
-- "on" cannot be true here; signal readiness at once and check the
-- status only after GO, when the daemon is registered. The healthz
-- retry loop bridges the gap so the poller is waiting by then.
write_file(ready_path, "ready\n")

-- Wait for the runner to signal that the daemon is registered.
local go = vim.wait(120000, function()
  return vim.fn.filereadable(go_path) == 1
end, 200)
check("daemon ready (GO signal)", go)
if not go then
  muse.stop_bridge()
  write_file(result_path, vim.json.encode({ failures = failures, reply = nil }))
  os.exit(1)
end

local on = vim.wait(30000, function() return muse.bridge_status() == "on" end, 100)
check("bridge mode on", on)

muse.ask("hi")
local panel = require("muse.panel")
local got = vim.wait(90000, function()
  for _, m in ipairs(panel.messages) do
    if m.role == "muse" and m.text == "hello world" then
      return true
    end
  end
  return false
end, 200)
check("panel reply is 'hello world'", got)
local reply = nil
for _, m in ipairs(panel.messages) do
  if m.role == "muse" then
    reply = m.text
  end
end
muse.stop_bridge()
write_file(result_path, vim.json.encode({ failures = failures, reply = reply }))
os.exit(failures == 0 and 0 or 1)
