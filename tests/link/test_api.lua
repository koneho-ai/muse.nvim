-- tests/link/test_api.lua: exercises lua/muse/link/api.lua against the
-- local HTTP stub (tests/link/stub_api.py).
--
-- Run from the repo root:
--   MUSE_API_TEST_DIR=<temp dir> MUSE_API_STUB_PORT=<port> \
--   MUSE_API_REPORT=<report file> \
--     /opt/nvim/bin/nvim --headless -u NONE --noplugin \
--       -c "luafile tests/link/test_api.lua" -c "qa"
--
-- The test writes its own fake identity/pairing/sdk_token files into the
-- temp dir (fake values only, e.g. "fake-access-token"). It never reads
-- ~/.muse/. Prints PASS/FAIL per case, exits nonzero on any failure.

package.path = package.path .. ";lua/?.lua;lua/?/init.lua"

local api = require("muse.link.api")

local failures = 0

local function check(name, ok, detail)
  if ok then
    print("PASS " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

local dir = os.getenv("MUSE_API_TEST_DIR")
local stub_port = os.getenv("MUSE_API_STUB_PORT")
local report_path = os.getenv("MUSE_API_REPORT")
if not dir or not stub_port or not report_path then
  print("FAIL setup: set MUSE_API_TEST_DIR, MUSE_API_STUB_PORT, MUSE_API_REPORT")
  os.exit(2)
end

local stub_root = "http://127.0.0.1:" .. stub_port
local fake_mac = "aa:bb:cc:dd:ee:ff"
local fake_sdk = "mgst_" .. string.rep("A", 42) .. "A" -- valid shape, fake value

local function write_file(path, content)
  local f = assert(io.open(path, "w"))
  f:write(content)
  f:close()
end

local function read_report()
  local f = io.open(report_path, "r")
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

-- Seed the temp state dir with fake credentials.
write_file(dir .. "/identity.json", vim.json.encode({ mac = fake_mac }))
write_file(dir .. "/pairing.json", vim.json.encode({
  access_token = "fake-access-token",
  refresh_token = "fake-refresh-token",
  token_type = "Bearer",
  username = "fake-user",
  api_url = "http://api-url.example.invalid/ignored",
  api_url_v2 = stub_root .. "/",
  noise_host = "noise.example.invalid",
  access_token_saved_at = 0,
}))
write_file(dir .. "/sdk_token", fake_sdk .. "\n")

-- 1. Identity derivation.
check("node_id", api.node_id(fake_mac) == "homelink-ddeeff", api.node_id(fake_mac))
check("device_id", api.device_id(fake_mac) == "hatch-link:aa:bb:cc:dd:ee:ff")
check("ble_name", api.ble_name(fake_mac) == "MuseGadgetDDEEFF")

-- 2. State file loading.
local identity = api.load_identity(dir)
check("load_identity", identity ~= nil and identity.mac == fake_mac)
local pairing = api.load_pairing(dir)
check("load_pairing", pairing ~= nil and pairing.access_token == "fake-access-token")
check("load_pairing missing file", api.load_pairing(dir .. "/nope") == nil)
local token, terr = api.load_sdk_token(dir)
check("load_sdk_token valid", token == fake_sdk, terr)
write_file(dir .. "/sdk_token", "not-a-real-token\n")
local bad, berr = api.load_sdk_token(dir)
check("load_sdk_token invalid -> nil, err", bad == nil and berr ~= nil, berr)
os.remove(dir .. "/sdk_token")
local missing = api.load_sdk_token(dir)
check("load_sdk_token missing -> nil, no err", missing == nil)
write_file(dir .. "/sdk_token", fake_sdk .. "\n")

-- 3. api_root prefers api_url_v2, ignores api_url, strips trailing slash.
check("api_root prefers api_url_v2", api.api_root(pairing) == stub_root,
  api.api_root(pairing))
check("api_root ignores api_url",
  api.api_root({ api_url = "http://x.invalid", api_url_v2 = "" }) == api.API_BASE)
check("api_root default", api.api_root({}) == "https://api.muse.ai")

-- 4. User-Agent shape.
local ua = api.user_agent()
check("user_agent shape",
  ua:match("^musegadget/0.1.0 %(Linux x86_64%) LuaJIT/2.1$") ~= nil, ua)

-- 5. fetch_vms against the stub.
local vms, status, ferr = api.fetch_vms(pairing)
check("fetch_vms status 200", status == 200, tostring(status) .. " " .. tostring(ferr))
check("fetch_vms returns 2 VMs (tokenless entry skipped)",
  type(vms) == "table" and #vms == 2, "got " .. tostring(vms and #vms))
if type(vms) == "table" and #vms == 2 then
  check("fetch_vms vm 1 fields",
    vms[1].vm_url == "wss://vm1.example.invalid/v1/noise"
      and vms[1].vm_auth_token == "fake-vm-token-1"
      and vms[1].vm_name == "VM One"
      and vms[1].vm_id == "vm-1"
      and vms[1].is_default == true)
  check("fetch_vms vm 2 fields (vm_url fallback, not default)",
    vms[2].vm_url == "wss://vm2.example.invalid/v1/noise"
      and vms[2].vm_auth_token == "fake-vm-token-2"
      and vms[2].vm_name == "VM Two"
      and vms[2].vm_id == "vm-2"
      and vms[2].is_default == false)
end
local report = read_report()
check("fetch_vms sent Bearer auth",
  report and report.fetch_vms and report.fetch_vms.auth_prefix == "Bearer",
  vim.inspect(report and report.fetch_vms))

-- 6. Refresh against the stub (payload envelope unwrapped).
local node = api.node_id(fake_mac)
local tokens, rstatus, rerr = api.refresh(pairing, fake_sdk, node)
check("refresh status 200", rstatus == 200, tostring(rstatus) .. " " .. tostring(rerr))
check("refresh returns new tokens",
  tokens ~= nil
    and tokens.access_token == "fake-new-access-token"
    and tokens.refresh_token == "fake-new-refresh-token",
  vim.inspect(tokens))
report = read_report()
check("refresh sent hatch_refresh: auth",
  report and report.refresh and report.refresh.auth_prefix == "Bearer hatch_refresh:",
  vim.inspect(report and report.refresh))
check("refresh body had sdk_token and device_id",
  report and report.refresh
    and report.refresh.has_sdk_token == true
    and report.refresh.has_device_id == true)
check("refresh did not double the prefix",
  report and report.refresh and report.refresh.double_prefix == false)

-- 7. Refresh with an already-prefixed refresh token is not doubled.
local prefixed = vim.tbl_extend("force", pairing, {
  refresh_token = "hatch_refresh:fake-refresh-token",
})
local tokens2, rstatus2 = api.refresh(prefixed, fake_sdk, node)
check("refresh with prefixed token still 200", rstatus2 == 200
  and tokens2 ~= nil and tokens2.access_token == "fake-new-access-token")
report = read_report()
check("prefixed refresh not doubled",
  report and report.refresh and report.refresh.double_prefix == false)

-- 8. Refresh with a revoked token answers 401, tokens nil.
local revoked = vim.tbl_extend("force", pairing, { refresh_token = "revoked-token" })
local tokens3, rstatus3 = api.refresh(revoked, fake_sdk, node)
check("refresh revoked -> nil tokens, 401", tokens3 == nil and rstatus3 == 401,
  "tokens=" .. tostring(tokens3) .. " status=" .. tostring(rstatus3))

-- 9. fetch_vms with no access token fails without a status.
local vms2, status2, err2 = api.fetch_vms({})
check("fetch_vms without token -> {}, nil, err",
  type(vms2) == "table" and #vms2 == 0 and status2 == nil and err2 ~= nil, err2)

-- 10. fetch_vms against a dead port is a transport failure (status nil).
local dead = vim.tbl_extend("force", pairing, { api_url_v2 = "http://127.0.0.1:1" })
local vms3, status3, err3 = api.fetch_vms(dead)
check("fetch_vms transport failure -> {}, nil, err",
  type(vms3) == "table" and #vms3 == 0 and status3 == nil and err3 ~= nil, err3)

-- 11. save_pairing round-trips atomically with mode 600.
local saved, serr = api.save_pairing(pairing, dir)
check("save_pairing ok", saved == true, serr)
local st = vim.uv.fs_stat(dir .. "/pairing.json")
check("pairing.json mode 600",
  st ~= nil and bit.band(st.mode, 511) == 384,
  st and string.format("mode %o", st.mode))
check("pairing.json.tmp is gone", vim.uv.fs_stat(dir .. "/pairing.json.tmp") == nil)
local reloaded = api.load_pairing(dir)
check("save_pairing round-trip",
  reloaded ~= nil and reloaded.access_token == "fake-access-token"
    and reloaded.api_url_v2 == stub_root .. "/")

-- 12. delete_pairing removes the file; a second delete is fine.
local del1, derr1 = api.delete_pairing(dir)
check("delete_pairing ok", del1 == true, derr1)
check("pairing.json gone after delete", vim.uv.fs_stat(dir .. "/pairing.json") == nil)
local del2 = api.delete_pairing(dir)
check("delete_pairing missing file ok", del2 == true)

if failures > 0 then
  print("test_api: " .. failures .. " FAILURES")
  os.exit(1)
else
  print("test_api: all PASS")
  os.exit(0)
end
