-- muse.link.service: keep a paired device connected to its Muse.
--
-- Port of the SDK's service.py Service loop, driven by vim.uv timers
-- (no blocking sleeps). Each round: load pairing (nil -> wait 30 s),
-- maybe refresh the device token (3 h age, 300 s retry floor; one
-- SDK-token report refresh per start), fetch VMs (401 -> force one
-- refresh, then retry), pick the default VM else the first, and run a
-- LinkSession until it ends. Outcomes: STOPPED -> stop; UNPAIRED ->
-- delete pairing.json and keep polling; AUTH_REJECTED/FORBIDDEN ->
-- backoff floor 15 s; a healthy session (>= 30 s) resets the backoff;
-- otherwise 2 s * 2^failures capped at 60 s.
--
-- Log via vim.notify (INFO) and an internal log table; no token values
-- in any log line, ever.

local api = require("muse.link.api")
local client = require("muse.link.client")
local executor = require("muse.link.executor")

local M = {}

local DEFAULT_NOISE_HOST = "hatch.metaaivm.com"
local BACKOFF_BASE_S = 2.0
local BACKOFF_MAX_S = 60.0
local AUTH_BACKOFF_MIN_S = 15.0
local HEALTHY_SESSION_S = 30.0
local UNPAIRED_POLL_S = 30.0
local TOKEN_REFRESH_AGE_S = 3 * 3600
local TOKEN_RETRY_S = 300

local Service = {}
Service.__index = Service
M.Service = Service

--- new(opts): opts.state_dir (default ~/.muse), executor (default
--- muse.link.executor), on_status=fn(msg), node_id?, display_name?,
--- sdk_token?
function M.Service.new(opts)
  opts = opts or {}
  local self = setmetatable({
    state_dir = opts.state_dir,
    executor = opts.executor or executor,
    on_status = opts.on_status,
    node_id = opts.node_id,
    display_name = opts.display_name or vim.uv.os_gethostname(),
    sdk_token = opts.sdk_token,
    session = nil,
    log = {},
    _running = false,
    _timer = nil,
    _failures = 0,
    _floor = 0,
    _last_refresh_attempt = -1e18, -- monotonic seconds
    _sdk_token_report_attempted = false,
  }, Service)
  return self
end

function Service:_log(msg)
  self.log[#self.log + 1] = { time = os.time(), msg = msg }
  if self.on_status then
    pcall(self.on_status, msg)
  else
    vim.notify("[muse link] " .. msg, vim.log.levels.INFO)
  end
end

local function monotonic()
  return vim.uv.hrtime() / 1e9
end

function Service:_backoff_delay()
  local delay = math.min(BACKOFF_BASE_S * (2 ^ math.min(self._failures, 16)), BACKOFF_MAX_S)
  self._failures = self._failures + 1
  return math.max(delay, self._floor)
end

function Service:_backoff_reset()
  self._failures = 0
  self._floor = 0
end

function Service:_schedule(delay_s)
  if not self._running then
    return
  end
  if self._timer then
    self._timer:stop()
    self._timer:close()
    self._timer = nil
  end
  self._timer = vim.uv.new_timer()
  self._timer:start(math.max(1, math.floor(delay_s * 1000)), 0, vim.schedule_wrap(function()
    self._timer = nil
    self:_tick()
  end))
end

function Service:start()
  if self._running then
    return
  end
  self._running = true
  self:_log("link service starting")
  vim.schedule(function()
    if self._running then
      self:_tick()
    end
  end)
end

function Service:stop()
  if not self._running then
    return
  end
  self._running = false
  if self._timer then
    self._timer:stop()
    self._timer:close()
    self._timer = nil
  end
  if self.session then
    self.session:close()
    self.session = nil
  end
  self:_log("link service stopped")
end

--- Forward a chat message to the current session when registered.
--- cb({ok, status, response}) or cb({ok=false, error="not connected"}).
function Service:send_chat(message, session_id, cb)
  if type(cb) ~= "function" then
    cb = function() end
  end
  local session = self.session
  if session == nil or not session.registered then
    cb({ ok = false, error = "not connected" })
    return
  end
  session:send_chat(message, session_id, cb)
end

function Service:_tick()
  if not self._running then
    return
  end
  local pairing = api.load_pairing(self.state_dir)
  if not pairing then
    self:_log("not paired; pair with the Muse app to connect")
    self:_schedule(UNPAIRED_POLL_S)
    return
  end
  pairing = self:_maybe_refresh(pairing, false)
  if pairing == nil then
    -- A due refresh failed (or the pairing was revoked and deleted):
    -- retry after the token retry interval.
    self:_schedule(TOKEN_RETRY_S)
    return
  end
  local vms, status, fetch_err = api.fetch_vms(pairing)
  if status == 401 then
    self:_log("device token rejected by the API; refreshing")
    if self:_maybe_refresh(pairing, true) == nil then
      self:_schedule(TOKEN_RETRY_S)
    else
      self:_schedule(1)
    end
    return
  end
  if fetch_err then
    self:_log("fetch_vms failed: " .. fetch_err)
    self:_schedule(self:_backoff_delay())
    return
  end
  local vm = nil
  for _, entry in ipairs(vms) do
    if entry.is_default then
      vm = entry
      break
    end
  end
  vm = vm or vms[1]
  if vm == nil then
    self:_log("no Muse VMs available")
    self:_schedule(self:_backoff_delay())
    return
  end
  self:_run_session(vm, pairing)
end

function Service:_run_session(vm, pairing)
  local node_id = self.node_id
  if not node_id then
    local identity = api.load_identity(self.state_dir)
    if identity and type(identity.node_id) == "string" then
      node_id = identity.node_id
    elseif identity and type(identity.mac) == "string" then
      -- identity.json normally holds only the MAC ({"mac": ...}); the
      -- node id is derived from it, exactly as the SDK's Identity
      -- does ("homelink-" + the last 6 hex chars, no colons).
      node_id = api.node_id(identity.mac)
    elseif type(pairing.node_id) == "string" then
      node_id = pairing.node_id
    end
  end
  if not node_id or node_id == "" then
    self:_log("no node id: identity.json is missing; cannot register")
    self:_schedule(UNPAIRED_POLL_S)
    return
  end
  self.node_id = node_id
  local session = client.LinkSession.new({
    noise_host = pairing.noise_host or DEFAULT_NOISE_HOST,
    vm_id = (vm.vm_id ~= "" and vm.vm_id) and vm.vm_id or vm.vm_name,
    vm_auth_token = vm.vm_auth_token,
    device = {
      node_id = node_id,
      display_name = self.display_name,
      version = api.VERSION,
      commands = self.executor.COMMAND_SPECS,
    },
    run_command = function(command, params, timeout_ms, cb)
      return self.executor.run(command, params, timeout_ms, cb)
    end,
    on_status = function(msg)
      self:_log(msg)
    end,
    on_outcome = function(outcome)
      self:_on_session_outcome(outcome, session)
    end,
  })
  self.session = session
  self:_log("connecting to " .. (vm.vm_name ~= "" and vm.vm_name or vm.vm_id))
  local started_ok, start_err = session:run()
  if not started_ok then
    -- run() already set the outcome for upgrade/handshake failures, which
    -- calls _on_session_outcome via the callback; nothing more to do here
    -- except guard against a session that never reported.
    if session.outcome == nil then
      self:_log("session failed to start: " .. tostring(start_err))
      self.session = nil
      self:_schedule(self:_backoff_delay())
    end
  end
end

function Service:_on_session_outcome(outcome, session)
  if self.session ~= session then
    return
  end
  self.session = nil
  if not self._running then
    return
  end
  local lasted = 0
  if session.registered_at then
    lasted = monotonic() - session.registered_at
  end
  self:_log("session ended: " .. outcome .. " after " .. math.floor(lasted) .. "s")
  if outcome == "stopped" then
    self:stop()
    return
  end
  if outcome == "unpaired" then
    api.delete_pairing(self.state_dir)
    self:_log("pairing removed; pair with the Muse app to connect again")
    self:_schedule(1)
    return
  end
  if lasted >= HEALTHY_SESSION_S then
    self:_backoff_reset()
  end
  if outcome == "auth_rejected" or outcome == "forbidden" then
    self._floor = AUTH_BACKOFF_MIN_S
  end
  local delay = self:_backoff_delay()
  self:_log("reconnecting in " .. math.floor(delay) .. "s")
  self:_schedule(delay)
end

--- Return current pairing, rotating tokens first if they are due.
--- Returns nil only when a due refresh failed and the old token should
--- not be used yet; the pairing file is removed when revoked.
function Service:_maybe_refresh(pairing, force)
  local age = os.time() - (tonumber(pairing.access_token_saved_at) or 0)
  local report_due = self.sdk_token ~= nil and self.sdk_token ~= ""
    and not self._sdk_token_report_attempted
  local due = force or age >= TOKEN_REFRESH_AGE_S
  if not due and not report_due then
    return pairing
  end
  if not force and monotonic() - self._last_refresh_attempt < TOKEN_RETRY_S then
    return pairing
  end
  self._last_refresh_attempt = monotonic()
  if report_due then
    self._sdk_token_report_attempted = true
    self:_log("refreshing device token to report the SDK token")
  end
  local sdk_token = nil
  if self.sdk_token == nil or self.sdk_token == "" then
    local loaded = api.load_sdk_token(self.state_dir)
    if loaded then
      sdk_token = loaded
    end
  else
    sdk_token = self.sdk_token
  end
  local tokens, status, refresh_err = api.refresh(pairing, sdk_token, self.node_id)
  if tokens then
    pairing.access_token = tokens.access_token
    pairing.refresh_token = tokens.refresh_token
    pairing.access_token_saved_at = os.time()
    api.save_pairing(pairing, self.state_dir)
    self:_log("device token rotated")
    return pairing
  end
  if not due then
    -- Only reporting the SDK token: nothing has rejected the current
    -- token, so a refusal here must never unpair the device.
    self:_log("SDK token report refresh failed (HTTP " .. tostring(status) .. "); keeping the pairing")
    return pairing
  end
  if status == 401 then
    api.delete_pairing(self.state_dir)
    self:_log("pairing revoked; pair with the Muse app to connect again")
    return nil
  end
  -- Transient failure: keep using the current token while it still works.
  if force then
    self:_log("token refresh failed: " .. tostring(refresh_err))
    return nil
  end
  return pairing
end

return M
