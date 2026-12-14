-- tests/link/test_ws.lua: exercises lua/muse/link/ws.lua against the
-- local echo servers (tests/link/echo_server.py).
--
-- Run from the repo root:
--   MUSE_WS_TEST_PORT=<echo port> MUSE_WS_QUIET_PORT=<quiet port> \
--     /opt/nvim/bin/nvim --headless -u NONE --noplugin \
--       -c "luafile tests/link/test_ws.lua" -c "qa"
--
-- Start the servers first (they print their port):
--   .verify-venv/bin/python tests/link/echo_server.py
--   .verify-venv/bin/python tests/link/echo_server.py --quiet
--
-- Prints PASS/FAIL per case and exits nonzero on any failure. Uses only
-- fake data; no credentials involved.

package.path = package.path .. ";lua/?.lua;lua/?/init.lua"

local ws = require("muse.link.ws")

local failures = 0

local function check(name, ok, detail)
  if ok then
    print("PASS " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

local echo_port = os.getenv("MUSE_WS_TEST_PORT")
local quiet_port = os.getenv("MUSE_WS_QUIET_PORT")
if not echo_port or not quiet_port then
  print("FAIL setup: set MUSE_WS_TEST_PORT and MUSE_WS_QUIET_PORT")
  os.exit(2)
end

-- 1. Small binary message echoes back byte-identically.
do
  local client, err = ws.connect("ws://127.0.0.1:" .. echo_port .. "/", { timeout_ms = 5000 })
  check("connect echo server", client ~= nil, err)
  if client then
    check("is_open after connect", client:is_open())
    local ok, serr = client:send("hello-ws")
    check("send hello-ws", ok == true, serr)
    local data, rerr = client:recv(5000)
    check("echo hello-ws byte-identical", data == "hello-ws", rerr or ("got " .. tostring(data and #data)))
    local pok, perr = client:ping()
    check("ping succeeds", pok == true, perr)
    client:close()
    check("is_open false after close", not client:is_open())
    client:close() -- idempotent
    check("second close is safe", true)
    local _, cerr = client:send("after close")
    check("send after close fails", cerr ~= nil)
    local _, rerr2 = client:recv(100)
    check("recv after close reports closed", rerr2 == "closed", rerr2)
  end
end

-- 2. A 200 KiB binary message echoes back whole (CONT-frame reassembly).
do
  local client, err = ws.connect("ws://127.0.0.1:" .. echo_port .. "/", { timeout_ms = 5000 })
  check("connect for large message", client ~= nil, err)
  if client then
    local parts = {}
    for i = 1, 200 do
      -- "block-%03d-" is 10 bytes; pad to exactly 1024 per block.
      parts[i] = string.format("block-%03d-", i) .. string.rep("x", 1014)
    end
    local big = table.concat(parts) -- 200 * 1024 = 204800 bytes
    check("large fixture is 200 KiB", #big == 200 * 1024, #big)
    local ok, serr = client:send(big)
    check("send 200 KiB", ok == true, serr)
    local data, rerr = client:recv(10000)
    check("echo 200 KiB whole", data == big,
      rerr or ("got " .. tostring(data and #data) .. " bytes, want " .. #big))
    client:close()
  end
end

-- 3. recv() against a server that sends nothing times out in ~200 ms,
--    not instantly and not hanging.
do
  local client, err = ws.connect("ws://127.0.0.1:" .. quiet_port .. "/", { timeout_ms = 5000 })
  check("connect quiet server", client ~= nil, err)
  if client then
    local t0 = vim.uv.hrtime()
    local data, rerr = client:recv(200)
    local wall_ms = (vim.uv.hrtime() - t0) / 1e6
    check("quiet recv returns timeout", data == nil and rerr == "timeout",
      "data=" .. tostring(data) .. " err=" .. tostring(rerr))
    check("quiet recv wall time ~200ms (got " .. string.format("%.1f", wall_ms) .. "ms)",
      wall_ms >= 150 and wall_ms <= 1000, string.format("%.1f ms", wall_ms))
    client:close()
  end
end

-- 4. Connecting to a closed port fails cleanly.
do
  local client, err = ws.connect("ws://127.0.0.1:1/", { timeout_ms = 3000 })
  check("connect to closed port fails", client == nil, "unexpectedly connected")
  check("closed-port error mentions failure", err ~= nil and err ~= "", err)
end

if failures > 0 then
  print("test_ws: " .. failures .. " FAILURES")
  os.exit(1)
else
  print("test_ws: all PASS")
  os.exit(0)
end
