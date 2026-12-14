-- End-to-end handshake test: Lua NoiseXXInitiator against the Python
-- fake responder (tests/link/fake_responder.py).
-- Run from the repo root with the responder port in NOISE_TEST_PORT:
--   NOISE_TEST_PORT=<port> nvim --headless -u NONE \
--     -c "luafile tests/link/test_handshake.lua" -c "qa"
-- Connects via vim.uv TCP, runs the handshake, encrypts "hello-from-lua"
-- with the send cipher (AD empty), sends it raw, reads the reply frame,
-- decrypts with the recv cipher and asserts it equals "hello-from-python".
-- Prints HANDSHAKE OK or HANDSHAKE FAIL and exits nonzero on failure.
package.path = package.path .. ";lua/?.lua;lua/?/init.lua"

local noise = require("muse.link.noise")

local PORT = tonumber(os.getenv("NOISE_TEST_PORT"))
if not PORT then
  print("HANDSHAKE FAIL: NOISE_TEST_PORT not set")
  os.exit(1)
end

local LUA_MSG = "hello-from-lua"
local PY_MSG = "hello-from-python"

local function fail(msg)
  print("HANDSHAKE FAIL: " .. msg)
  os.exit(1)
end

local sock = vim.uv.new_tcp()
local connected = false
local connect_err = nil
sock:connect("127.0.0.1", PORT, function(err)
  connect_err = err
  connected = true
end)
if not vim.wait(5000, function() return connected end) or connect_err then
  fail("connect failed: " .. tostring(connect_err))
end

-- Buffered reader: read_exact(n) blocks (via vim.wait) until n bytes arrive.
local buf = ""
local read_err = nil
sock:read_start(function(err, data)
  if err then
    read_err = err
    return
  end
  if data then
    buf = buf .. data
  end
end)

local function read_exact(n)
  local ok = vim.wait(5000, function()
    return #buf >= n or read_err ~= nil
  end)
  if read_err then
    fail("read error: " .. tostring(read_err))
  end
  if not ok or #buf < n then
    fail("timeout waiting for " .. n .. " bytes (got " .. #buf .. ")")
  end
  local out = buf:sub(1, n)
  buf = buf:sub(n + 1)
  return out
end

local function write_all(data)
  local done = false
  local werr = nil
  sock:write(data, function(err)
    werr = err
    done = true
  end)
  if not vim.wait(5000, function() return done end) or werr then
    fail("write failed: " .. tostring(werr))
  end
end

local ok, err = pcall(function()
  local initiator = noise.NoiseXXInitiator.new()
  initiator:initialize()

  local msg1 = initiator:write_message1()
  assert(#msg1 == 32, "msg1 must be 32 bytes")
  write_all(msg1)

  local msg2 = read_exact(96)
  local payload = initiator:read_message2(msg2)
  assert(payload == "", "msg2 payload must be empty, got " .. #payload .. " bytes")

  local msg3 = initiator:write_message3()
  assert(#msg3 == 64, "msg3 must be 64 bytes")
  write_all(msg3)

  local send_cipher, recv_cipher = initiator:split()

  local frame = send_cipher:encrypt_with_ad("", LUA_MSG)
  write_all(frame)

  local reply = read_exact(#PY_MSG + 16)
  local plaintext = recv_cipher:decrypt_with_ad("", reply)
  assert(plaintext == PY_MSG,
    "reply mismatch: got " .. vim.inspect(plaintext))
end)
if not ok then
  fail(tostring(err))
end

sock:shutdown(function()
  sock:close()
end)
vim.wait(1000, function() return false end)
print("HANDSHAKE OK")
os.exit(0)
