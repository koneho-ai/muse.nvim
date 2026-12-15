-- tests/bridge/test_bridge_mode.lua: headless tests for muse.nvim bridge mode.
--
-- Run from the repo root via tests/bridge/run_bridge_tests.sh, which starts
-- tests/bridge/stub_bridge.py on 127.0.0.1 and passes its URL + state file
-- through the environment (MUSE_BRIDGE_URL, MUSE_BRIDGE_TEST_STATE).
-- HTTPS_PROXY must be unset so no tunnel proxy is used.
--
-- Asserts: :MuseBridgeStart starts the poller, the canned invoke
-- (nvim.list_buffers) is executed and its result POSTed back, M.ask shows
-- the stub reply in the panel, and :MuseBridgeStop stops the poller.
-- Prints PASS/FAIL per case and exits nonzero on any failure.

local repo = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h:h")
vim.opt.runtimepath:append(repo)
package.path = package.path .. ";" .. repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua"

local muse = require("muse")
local failures = 0

local function check(name, ok, detail)
  if ok then
    print("PASS " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

local state_path = os.getenv("MUSE_BRIDGE_TEST_STATE") or ""
local bridge_url = os.getenv("MUSE_BRIDGE_URL") or ""

local function read_state()
  local f = io.open(state_path, "r")
  if not f then
    return nil
  end
  local raw = f:read("*a")
  f:close()
  local ok, data = pcall(vim.json.decode, raw)
  if not ok then
    return nil
  end
  return data
end

-- -- setup: a scratch buffer with content, so the buffers payload is real ---

muse.setup({})
vim.cmd("enew")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "bridge test buffer", "second line" })
local scratch = vim.api.nvim_get_current_buf()
check("scratch buffer is loaded", vim.api.nvim_buf_is_loaded(scratch))

-- -- tunnel proxy resolution (regression: the terminal shell carries no
-- -- proxy env vars, so the fallback must still route to backpack) --------

local function proxy_arg(argv)
  for i, a in ipairs(argv) do
    if a == "--proxy" then
      return argv[i + 1]
    end
  end
  return nil
end

-- Runner unsets HTTPS_PROXY: the fallback host must be used.
check("tunnel proxy falls back to hatch-egress-proxy:3130 with no HTTPS_PROXY",
  muse._test.tunnel_proxy() == "http://hatch-egress-proxy:3130", muse._test.tunnel_proxy())
local tailnet_args = muse._test.bridge_curl_args("GET", "http://100.100.10.10:8323/healthz")
check("tailnet curl args carry the fallback proxy",
  proxy_arg(tailnet_args) == "http://hatch-egress-proxy:3130", vim.inspect(tailnet_args))
local local_args = muse._test.bridge_curl_args("GET", bridge_url .. "/healthz")
check("localhost curl args carry no proxy", proxy_arg(local_args) == nil, vim.inspect(local_args))

-- A credentialed HTTPS_PROXY must never leak userinfo into the argv.
vim.fn.setenv("HTTPS_PROXY", "http://someone:secret@hatch-egress-proxy:8080")
check("credentialed HTTPS_PROXY is stripped to host:3130",
  muse._test.tunnel_proxy() == "http://hatch-egress-proxy:3130", muse._test.tunnel_proxy())
check("proxy argv from a credentialed HTTPS_PROXY has no userinfo",
  (proxy_arg(muse._test.bridge_curl_args("GET", "http://100.100.10.10:8323/healthz")) or ""):find("@", 1, true) == nil)
vim.fn.setenv("HTTPS_PROXY", "")

-- Explicit override wins, with or without an explicit port, userinfo stripped.
vim.fn.setenv("MUSE_TUNNEL_PROXY", "custom-proxy:9999")
check("MUSE_TUNNEL_PROXY host:port override is used as-is",
  muse._test.tunnel_proxy() == "http://custom-proxy:9999", muse._test.tunnel_proxy())
vim.fn.setenv("MUSE_TUNNEL_PROXY", "http://someone:secret@bare-host")
check("MUSE_TUNNEL_PROXY bare host gets :3130 and loses userinfo",
  muse._test.tunnel_proxy() == "http://bare-host:3130", muse._test.tunnel_proxy())
vim.fn.setenv("MUSE_TUNNEL_PROXY", "")

-- -- mutual exclusion: bridge and link are one live identity ----------------

muse.start_bridge()
local on1 = vim.wait(10000, function() return muse.bridge_status() == "on" end, 100)
check("bridge_status is on after :MuseBridgeStart", on1, muse.bridge_status())
muse.start_link()
check("start_link refuses while the bridge is running",
  muse.link_status() == "off" and muse.bridge_status() == "on")
muse.stop_bridge()
check("bridge_status is off after stop", muse.bridge_status() == "off")
muse.start_link()
check("link starts once the bridge is stopped", muse.link_status() ~= "off")
muse.start_bridge()
check("start_bridge refuses while the link is running", muse.bridge_status() == "off")
muse.stop_link()
check("link_status is off after :MuseLinkStop", muse.link_status() == "off")

-- -- honest status: a dead bridge must say so, and the ask error must
-- -- name the cause ----------------------------------------------------------

muse.stop_bridge()
vim.fn.setenv("MUSE_BRIDGE_URL", "http://127.0.0.1:1")
muse.start_bridge()
-- Healthz retries 15x every 2s before declaring unreachable (~30s).
local unreach = vim.wait(40000, function() return muse.bridge_status() == "unreachable" end, 100)
check("bridge_status is unreachable against a dead port", unreach, muse.bridge_status())
muse.ask("hi")
local cause_ok = vim.wait(15000, function()
  local chat = vim.fn.bufnr("muse://chat")
  if chat == -1 then
    return false
  end
  for _, l in ipairs(vim.api.nvim_buf_get_lines(chat, 0, -1, false)) do
    if l:find("No route to the bridge daemon", 1, true) then
      return true
    end
  end
  return false
end, 100)
check("ask error names the missing route (not bare 'No daemon')", cause_ok)
muse.stop_bridge()
check("bridge_status is off after :MuseBridgeStop", muse.bridge_status() == "off")
vim.fn.setenv("MUSE_BRIDGE_URL", bridge_url)

-- -- start the bridge (for real this time) -----------------------------------

check("bridge url comes from the environment", bridge_url ~= "" and bridge_url:match("^http://127%.0%.0%.1:%d+$") ~= nil, bridge_url)
muse.start_bridge()
local on2 = vim.wait(10000, function() return muse.bridge_status() == "on" end, 100)
check("bridge_status is on after :MuseBridgeStart", on2, muse.bridge_status())

-- -- the canned invoke is executed and its result POSTed back -----------------

local result_ok = vim.wait(30000, function()
  local st = read_state()
  if not st or type(st.results) ~= "table" then
    return false
  end
  for _, r in ipairs(st.results) do
    if r.id == "inv-1" then
      return true
    end
  end
  return false
end, 100)
check("stub recorded a result for inv-1", result_ok)

local st = read_state()
local inv1 = nil
if st and type(st.results) == "table" then
  for _, r in ipairs(st.results) do
    if r.id == "inv-1" then
      inv1 = r
    end
  end
end
check("inv-1 result has ok=true", inv1 ~= nil and inv1.ok == true, vim.inspect(inv1))
check("inv-1 payload contains a buffers list",
  inv1 ~= nil and type(inv1.payload) == "table" and type(inv1.payload.buffers) == "table"
    and #inv1.payload.buffers >= 1,
  vim.inspect(inv1 and inv1.payload))
local saw_scratch = false
if inv1 and type(inv1.payload) == "table" and type(inv1.payload.buffers) == "table" then
  for _, b in ipairs(inv1.payload.buffers) do
    if b.id == scratch then
      saw_scratch = true
    end
  end
end
check("inv-1 payload lists the scratch buffer", saw_scratch)

-- -- /say round-trip lands in the panel ---------------------------------------

muse.ask("hi")
local reply_ok = vim.wait(30000, function()
  local chat = vim.fn.bufnr("muse://chat")
  if chat == -1 then
    return false
  end
  local lines = vim.api.nvim_buf_get_lines(chat, 0, -1, false)
  for _, l in ipairs(lines) do
    if l:find("stub reply", 1, true) then
      return true
    end
  end
  return false
end, 100)
check("panel shows the stub reply", reply_ok)

-- -- stop: the poller must go quiet -------------------------------------------

local polls_before = (read_state() or {}).polls or 0
muse.stop_bridge()
check("bridge_status is off after :MuseBridgeStop", muse.bridge_status() == "off")
vim.wait(3000)
local polls_after = (read_state() or {}).polls or 0
check("no further /invoke-queue hits after stop", polls_after == polls_before,
  "polls before=" .. polls_before .. " after=" .. polls_after)

if failures > 0 then
  print("test_bridge_mode: " .. failures .. " FAILURES")
  os.exit(1)
else
  print("test_bridge_mode: all PASS")
  os.exit(0)
end
