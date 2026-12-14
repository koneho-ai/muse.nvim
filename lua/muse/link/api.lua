-- muse.link.api: the plain-HTTPS Muse device API (fetch_vms, token refresh)
-- plus the local credential files, in pure Lua.
--
-- This mirrors musegadget/muse_api.py, config.py and identity.py from the
-- Linux gadget SDK:
--   fetch_vms_with_status -> M.fetch_vms
--   refresh_device_token  -> M.refresh
--   api_root / user_agent -> M.api_root / M.user_agent
--   load/save/delete_json -> M.load_pairing / M.save_pairing / ...
--   node_id / device_id   -> M.node_id / M.device_id
--
-- Transport is the curl CLI via vim.system (blocking). These calls are
-- infrequent and happen at connect time, never in the UI poll loop, so
-- blocking here is acceptable. The WebSocket itself lives in
-- muse.link.ws and never goes through this module.
--
-- Credential hygiene: token values are NEVER included in error strings,
-- logs or return values beyond the values the caller already holds.
-- Tests use a temp state dir with obviously fake values; this module
-- never reads ~/.muse/ unless the caller passes no state dir.

local M = {}

M.VERSION = "0.1.0"
M.API_BASE = "https://api.muse.ai"
M.FETCH_PATH = "/fetch_vms"
M.REFRESH_PATH = "/device_token/refresh"

-- mgst_ plus 43 canonical base64url characters; the last one is
-- restricted to [AEIMQUYcgkosw048], as issued by gadgets.muse.ai.
local SDK_TOKEN_PATTERN = "^mgst_"
  .. string.rep("[A-Za-z0-9_-]", 42)
  .. "[AEIMQUYcgkosw048]$"

--- Default state dir (~/.muse), matching the SDK's state layout.
--- @return string
function M.default_state_dir()
  return vim.fn.expand("~/.muse")
end

local function state_dir_or_default(dir)
  if dir and dir ~= "" then
    return dir
  end
  return M.default_state_dir()
end

-- -- identity ---------------------------------------------------------------

--- "homelink-" + the MAC with colons removed, last 6 chars.
--- @param mac string e.g. "aa:bb:cc:dd:ee:ff"
--- @return string
function M.node_id(mac)
  local flat = mac:gsub(":", "")
  return "homelink-" .. flat:sub(-6)
end

--- "hatch-link:" + the MAC, as the server expects for device_id.
--- @param mac string
--- @return string
function M.device_id(mac)
  return "hatch-link:" .. mac
end

--- BLE name: "MuseGadget" + the node-id suffix in upper case, no hyphen.
--- @param mac string
--- @return string
function M.ble_name(mac)
  return "MuseGadget" .. mac:gsub(":", ""):sub(-6):upper()
end

-- -- user agent / api root ---------------------------------------------------

--- "musegadget/0.1.0 (Linux x86_64) LuaJIT/2.1", matching the Python
--- shape musegadget/<version> (<os> <arch>) <runtime>/<version>.
--- @return string
function M.user_agent()
  local uname = vim.uv.os_uname()
  local os_arch = (uname.sysname or "Linux") .. " " .. (uname.machine or "x86_64")
  local lj = "2.1"
  if jit and jit.version then
    lj = jit.version:match("LuaJIT (%d+%.%d+)") or lj
  end
  return string.format("musegadget/%s (%s) LuaJIT/%s", M.VERSION, os_arch, lj)
end

--- api_url_v2 when set, else https://api.muse.ai. api_url is ignored
--- (older firmware only). Trailing slashes are stripped.
--- @param pairing table
--- @return string
function M.api_root(pairing)
  local root = pairing.api_url_v2
  if type(root) ~= "string" or root:match("^%s*$") then
    root = M.API_BASE
  end
  return root:gsub("/+$", "")
end

-- -- state files --------------------------------------------------------------

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

local function load_json_file(path)
  local raw = read_file(path)
  if not raw then
    return nil
  end
  local ok, data = pcall(vim.json.decode, raw)
  if not ok or type(data) ~= "table" then
    return nil
  end
  return data
end

--- Load pairing.json from the state dir. nil on missing/invalid.
--- @param state_dir string|nil
--- @return table|nil
function M.load_pairing(state_dir)
  return load_json_file(state_dir_or_default(state_dir) .. "/pairing.json")
end

--- Load identity.json from the state dir. nil on missing/invalid.
--- @param state_dir string|nil
--- @return table|nil
function M.load_identity(state_dir)
  return load_json_file(state_dir_or_default(state_dir) .. "/identity.json")
end

--- Load the SDK token from the sdk_token file. Missing/empty -> nil
--- (not an error). Present but malformed -> nil, err.
--- @param state_dir string|nil
--- @return string|nil token, string|nil err
function M.load_sdk_token(state_dir)
  local raw = read_file(state_dir_or_default(state_dir) .. "/sdk_token")
  if not raw then
    return nil
  end
  local token = raw:match("^%s*(.-)%s*$")
  if token == "" then
    return nil
  end
  if not token:match(SDK_TOKEN_PATTERN) then
    return nil, "sdk_token is not valid; copy it again from gadgets.muse.ai"
  end
  return token
end

--- Atomically save pairing.json (write tmp, fsync, rename) with mode 600.
--- Creates the state dir (mode 700) when needed.
--- @param pairing table
--- @param state_dir string|nil
--- @return boolean|nil ok, string|nil err
function M.save_pairing(pairing, state_dir)
  local dir = state_dir_or_default(state_dir)
  local ok, merr = pcall(vim.fn.mkdir, dir, "p", 448) -- 0700
  if not ok then
    return nil, "cannot create state dir: " .. tostring(merr)
  end
  local path = dir .. "/pairing.json"
  local tmp = path .. ".tmp"
  local json = vim.json.encode(pairing)
  local fd, err = vim.uv.fs_open(tmp, "w", 384) -- 0600
  if not fd then
    return nil, "cannot write pairing tmp file: " .. tostring(err)
  end
  local function fail(msg)
    vim.uv.fs_close(fd)
    vim.uv.fs_unlink(tmp)
    return nil, msg
  end
  local written, werr = vim.uv.fs_write(fd, json, -1)
  if not written then
    return fail("cannot write pairing tmp file: " .. tostring(werr))
  end
  local _, serr = vim.uv.fs_fsync(fd)
  if serr then
    return fail("cannot fsync pairing tmp file: " .. tostring(serr))
  end
  vim.uv.fs_close(fd)
  local renamed, rerr = vim.uv.fs_rename(tmp, path)
  if not renamed then
    vim.uv.fs_unlink(tmp)
    return nil, "cannot rename pairing file: " .. tostring(rerr)
  end
  return true
end

--- Remove pairing.json when present. Missing file is not an error.
--- @param state_dir string|nil
--- @return boolean|nil ok, string|nil err
function M.delete_pairing(state_dir)
  local path = state_dir_or_default(state_dir) .. "/pairing.json"
  local ok, err = vim.uv.fs_unlink(path)
  if not ok and err and not err:match("ENOENT") then
    return nil, "cannot delete pairing file: " .. tostring(err)
  end
  return true
end

-- -- HTTP plumbing -------------------------------------------------------------

-- Split a curl -w "\n%{http_code}" stdout into body and status.
-- Returns nil, nil when no status line is present.
local function split_status(stdout)
  local body, code = stdout:match("^(.*)\n(%d%d%d)%s*$")
  if not code then
    return nil, nil
  end
  return body, tonumber(code)
end

local function curl_run(args, timeout_ms)
  local res = vim.system(
    args,
    { text = true, timeout = timeout_ms or 20000 }
  ):wait()
  if res.code ~= 0 then
    -- Transport failure: no HTTP response was obtained. stderr carries
    -- curl's own diagnostic (never a token: tokens only travel in
    -- headers, which curl does not echo).
    local detail = vim.trim(res.stderr or "")
    if detail ~= "" then
      -- Keep it to one line; curl -S errors are single-line already.
      detail = detail:gsub("\n.*", "")
      return nil, nil, "curl failed (code " .. res.code .. "): " .. detail
    end
    return nil, nil, "curl failed (code " .. res.code .. ")"
  end
  local body, status = split_status(res.stdout or "")
  if not status then
    return nil, nil, "curl returned no HTTP status"
  end
  return body, status, nil
end

local function decode_body(body, status)
  if body == nil or body == "" then
    return nil, "empty response body"
  end
  local ok, data = pcall(vim.json.decode, body)
  if not ok then
    return nil, "response is not valid JSON"
  end
  return data, nil
end

-- -- fetch_vms ------------------------------------------------------------------

--- GET {root}/fetch_vms with the pairing's access token.
--- Returns (vms, status): status is nil on transport failure.
--- On an HTTP error status, returns ({}, status). Each VM is
--- {vm_url, vm_auth_token, vm_name, vm_id, is_default}; entries without
--- a URL and a token are skipped. Token values never appear in errors.
--- @param pairing table
--- @return table vms, number|nil status, string|nil err
function M.fetch_vms(pairing)
  local token = pairing.access_token
  if type(token) ~= "string" or token == "" then
    return {}, nil, "fetch_vms: pairing has no access_token"
  end
  local url = M.api_root(pairing) .. M.FETCH_PATH
  local body, status, err = curl_run({
    "curl", "-s", "-S", "-m", "15", "-w", "\n%{http_code}",
    "-H", "Authorization: Bearer " .. token,
    "-H", "X-API-Version: 1.0.0",
    "-H", "User-Agent: " .. M.user_agent(),
    url,
  })
  if err then
    return {}, nil, err
  end
  if status ~= 200 then
    return {}, status
  end
  local data, derr = decode_body(body, status)
  if derr then
    return {}, status, "fetch_vms: " .. derr
  end
  if type(data) ~= "table" then
    return {}, status, "fetch_vms: unexpected response type"
  end
  if data.error_title or data.backend_error_code then
    return {}, status, "fetch_vms: server error "
      .. tostring(data.error_title or data.backend_error_code)
  end
  local vm_list = data.vm_list
  if type(vm_list) ~= "table" then
    return {}, status, "fetch_vms: missing vm_list"
  end
  local vms = {}
  for _, entry in ipairs(vm_list) do
    if type(entry) == "table" then
      local vm_url = entry.vm_ws_url or entry.vm_url
      local vm_token = entry.vm_auth_token
      if type(vm_url) == "string" and vm_url ~= ""
        and type(vm_token) == "string" and vm_token ~= "" then
        vms[#vms + 1] = {
          vm_url = vm_url,
          vm_auth_token = vm_token,
          vm_name = entry.vm_name or "",
          vm_id = entry.vm_id or "",
          is_default = entry.default == true,
        }
      end
    end
  end
  return vms, status
end

-- -- refresh ----------------------------------------------------------------------

--- POST {root}/device_token/refresh with the refresh token.
--- The access token is never presented. The refresh token is sent as
--- "Bearer hatch_refresh:<token after the LAST ':'>" so a token that
--- already carries the prefix is not doubled.
--- Returns (tokens, status): tokens nil on failure; status 401 means the
--- pairing is revoked and the device must be paired again.
--- @param pairing table
--- @param sdk_token string|nil
--- @param node_id string|nil "homelink-xxxxxx"; falls back to pairing.node_id
--- @return table|nil tokens, number|nil status, string|nil err
function M.refresh(pairing, sdk_token, node_id)
  local refresh_token = pairing.refresh_token
  if type(refresh_token) ~= "string" or refresh_token == "" then
    return nil, nil, "refresh: pairing has no refresh_token"
  end
  node_id = node_id or pairing.node_id
  if type(node_id) ~= "string" or node_id == "" then
    return nil, nil, "refresh: node_id required"
  end
  -- Strip any existing prefix: only the part after the last ':' is sent.
  local raw_refresh = refresh_token:match("([^:]*)$")
  local body_table = { device_id = node_id }
  if type(sdk_token) == "string" and sdk_token ~= "" then
    body_table.sdk_token = sdk_token
  end
  local url = M.api_root(pairing) .. M.REFRESH_PATH
  local body, status, err = curl_run({
    "curl", "-s", "-S", "-m", "15", "-w", "\n%{http_code}",
    "-X", "POST",
    "-H", "Authorization: Bearer hatch_refresh:" .. raw_refresh,
    "-H", "Content-Type: application/json",
    "-H", "User-Agent: " .. M.user_agent(),
    "--data", vim.json.encode(body_table),
    url,
  })
  if err then
    return nil, nil, err
  end
  if status == 401 then
    return nil, 401, "token refresh rejected (401): pairing revoked"
  end
  if status ~= 200 then
    return nil, status, "token refresh failed: HTTP " .. status
  end
  local data, derr = decode_body(body, status)
  if derr then
    return nil, status, "refresh: " .. derr
  end
  if type(data) ~= "table" then
    return nil, status, "refresh: unexpected response type"
  end
  if type(data.payload) == "table" then
    data = data.payload
  end
  if type(data.access_token) ~= "string" or data.access_token == ""
    or type(data.refresh_token) ~= "string" or data.refresh_token == "" then
    return nil, status, "token refresh response missing tokens"
  end
  return data, status
end

return M
