-- tests/link/test_e2e_fakevm.lua: full-stack end-to-end test of the link
-- client against the Python fake VM (tests/link/fake_vm.py).
--
-- Run from the repo root with the fake VM port and report path set:
--   MUSE_FAKEVM_PORT=<port> MUSE_FAKEVM_REPORT=<report.json> \
--     /opt/nvim/bin/nvim --headless -u NONE --noplugin \
--       -c "luafile tests/link/test_e2e_fakevm.lua" -c "qa"
--
-- Start the fake VM first:
--   PYTHONPATH=<sdk src> .verify-venv/bin/python tests/link/fake_vm.py \
--     --report <report.json>
--
-- Proves, encrypted against the Python reference implementation: ws +
-- handshake + transport + envelope + link.register + link.invoke +
-- send_chat + chat subscribe + turn. Prints PASS/FAIL per case and exits
-- nonzero on any failure. Uses only fake credentials (fake-vm/fake-token).

package.path = package.path .. ";lua/?.lua;lua/?/init.lua"

local client_mod = require("muse.link.client")
local turn_mod = require("muse.link.turn")
local executor = require("muse.link.executor")

local failures = 0

local function check(name, ok, detail)
  if ok then
    print("PASS " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

local port = os.getenv("MUSE_FAKEVM_PORT")
local report_path = os.getenv("MUSE_FAKEVM_REPORT")
if not port or not report_path then
  print("FAIL setup: set MUSE_FAKEVM_PORT and MUSE_FAKEVM_REPORT")
  os.exit(2)
end
-- Side-chat session id, when the runner sets one: the client must pass it
-- to both subscribe_chat and send_chat (run_e2e.sh sets
-- FAKEVM_SESSION_ID on the fake VM and MUSE_FAKEVM_SESSION_ID here).
local fake_session_id = os.getenv("MUSE_FAKEVM_SESSION_ID")

-- A scratch buffer so the VM's nvim.list_buffers invoke has something to find.
local buf = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "e2e line" })
vim.api.nvim_set_current_buf(buf)

local statuses = {}
local session = client_mod.LinkSession.new({
  url = "ws://127.0.0.1:" .. port .. "/v1/noise?vm_id=fake-vm",
  vm_auth_token = "fake-token",
  device = {
    node_id = "homelink-abcdef",
    display_name = "test-nvim",
    version = "0.1.0",
    commands = executor.COMMAND_SPECS,
  },
  run_command = executor.run,
  on_status = function(msg)
    statuses[#statuses + 1] = msg
  end,
  on_outcome = function(outcome)
    print("  [session outcome] " .. tostring(outcome))
  end,
})

local turn = turn_mod.new(nil)

local ok_run, run_err = session:run()
check("session run starts", ok_run == true, run_err)

local registered = vim.wait(10000, function() return session.registered end, 50)
check("registered with the fake VM", registered and session.registered == true,
  "statuses: " .. table.concat(statuses, " | "))

-- Subscribe before send_chat: the VM's NDJSON events arrive before the
-- ack, exercising the turn's pending-before-ack hold.
local sub_events = 0
local sub_err = nil
local sub, sub_serr = session:subscribe_chat(fake_session_id, function(event)
  if event.type == "error" then
    sub_err = event.error
    return
  end
  sub_events = sub_events + 1
  local ok, events = pcall(function() return turn:feed(event) end)
  if not ok then
    sub_err = tostring(events)
  end
end)
check("subscribe_chat opens", sub ~= nil, sub_serr)

local ack_result = nil
session:send_chat("hi", fake_session_id, function(result)
  ack_result = result
end)
local acked = vim.wait(10000, function() return ack_result ~= nil end, 50)
check("send_chat ack arrives", acked and ack_result ~= nil, "no ack in 10s")
check("send_chat ack is ok",
  ack_result ~= nil and ack_result.ok == true and ack_result.status == 200,
  vim.inspect(ack_result))

if ack_result and ack_result.ok then
  local ok_ack, held = pcall(function()
    return turn:acknowledge(ack_result.response)
  end)
  check("turn acknowledges the chat ack", ok_ack == true, vim.inspect(held))
end

local settled = vim.wait(15000, function() return turn:settled() end, 100)
check("turn settles", settled and turn:settled() == true,
  "sub_err=" .. tostring(sub_err) .. " events=" .. sub_events)
local replies = turn:replies()
check("final reply text is 'hello world'",
  #replies == 1 and replies[1].text == "hello world" and replies[1].done == true,
  vim.inspect(replies))
check("turn saw all 5 subscription events", sub_events == 5,
  "got " .. sub_events .. " events")
check("no subscription error", sub_err == nil, sub_err)

-- The fake VM's side of the story, from its report file.
local report = nil
local report_ok = vim.wait(5000, function()
  local f = io.open(report_path, "rb")
  if not f then
    return false
  end
  local raw = f:read("*a")
  f:close()
  local ok, data = pcall(vim.json.decode, raw)
  if ok and data and data.invoke_ok then
    report = data
    return true
  end
  return false
end, 100)
check("fake VM report complete", report_ok, "report never completed")
if report then
  check("VM verified link.register", report.register_ok == true, vim.inspect(report))
  check("VM verified link.invoke result (buffers list)",
    report.invoke_ok == true, vim.inspect(report))
  check("VM verified /chat/stream", report.chat_ok == true, vim.inspect(report))
  check("VM verified /chat/subscribe", report.subscribe_ok == true, vim.inspect(report))
  if fake_session_id then
    check("VM verified /chat/stream carried the side-chat session id",
      report.chat_session_ok == true, vim.inspect(report))
    check("VM verified /chat/subscribe carried the side-chat session id",
      report.subscribe_session_ok == true, vim.inspect(report))
  end
end

if sub then
  sub:close()
end
session:close()

if failures > 0 then
  print("test_e2e_fakevm: " .. failures .. " FAILURES")
  os.exit(1)
else
  print("test_e2e_fakevm: all PASS")
  os.exit(0)
end
