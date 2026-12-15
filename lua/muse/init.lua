-- muse.nvim: talk to Muse from a side panel inside Neovim.
-- The plugin is only the face: it renders the panel and sends prompts to
-- a local daemon over HTTP (POST /say). The daemon — a mock for now, the
-- real gadget-SDK daemon later — answers with a reply and, in the mock,
-- can itself drive Neovim over RPC to run the nvim.* commands.
local panel = require("muse.panel")
local context = require("muse.context")

local M = {}

-- vim.uv exists since 0.10; vim.loop is the older name for the same
-- bindings. Prefer uv, fall back to loop, so an old Neovim degrades
-- instead of crashing on a nil index (see the version guard in setup()).
local uv = vim.uv or vim.loop

M.config = {
  width = 48,
  daemon_url = "http://127.0.0.1:8322",
  mock_script = nil, -- set by setup(): <repo>/app/mock_muse.py
}

local mock_job = nil

local mock_job = nil

local function prompt_text()
  -- prompt buffer is the only prompt source; find it by name
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_name(buf) == "muse://prompt" then
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      return vim.trim(table.concat(lines, "\n"))
    end
  end
  return ""
end

local function clear_prompt()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_name(buf) == "muse://prompt" then
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
    end
  end
end

-- -- real Muse link ---------------------------------------------------------
-- Lazy: only created by :MuseLinkStart. When the link service is running
-- and its session is registered, M.ask sends over the link instead of to
-- the mock daemon; otherwise the mock path below is unchanged.

local link_service = nil
local link_turn = nil -- current muse.link.turn, or nil when no ask is open
local link_sub = nil -- active chat subscription, or nil
local link_sub_session = nil -- session the subscription belongs to
local link_watch_timer = nil
local link_complete_timer = nil

-- -- bridge mode ------------------------------------------------------------
-- Talk to the real Muse through a bridge daemon on backpack (Tailscale
-- 100.100.10.10:8323). This VM cannot reach api.muse.ai, so the plugin
-- never uses the in-VM link client for the real Muse; instead it POSTs
-- /say to the bridge and answers the bridge's /invoke-queue with the
-- same executor the link client uses. One live identity: bridge and
-- link refuse to start while the other is running.

local bridge_active = false
local bridge_url = nil
local bridge_poll_timer = nil
local bridge_reachable = nil -- nil: unknown/checking, true/false: last known
local bridge_poll_failures = 0
local BRIDGE_POLL_DOWN_AFTER = 3

local DEFAULT_BRIDGE_URL = "http://100.100.10.10:8323"

local function default_bridge_url()
  local env_url = os.getenv("MUSE_BRIDGE_URL")
  if env_url and env_url ~= "" then
    return (env_url:gsub("/+$", ""))
  end
  return DEFAULT_BRIDGE_URL
end

-- Tunnel proxy for reaching the tailnet bridge daemon. The terminal
-- shell (and the artifact server behind it) carries NO proxy env vars,
-- so deriving the proxy from HTTPS_PROXY alone silently left the plugin
-- with no route to backpack — every /say failed with "No daemon".
-- The tunnel proxy at port 3130 needs NO credentials (only the host
-- matters), and the egress host is the stable internal name
-- hatch-egress-proxy. Resolution order: MUSE_TUNNEL_PROXY override,
-- then the host of HTTPS_PROXY, then the hatch-egress-proxy fallback;
-- always port 3130, userinfo always stripped. The proxy value is NEVER
-- logged — only the words "via tunnel proxy" may appear in a log line,
-- never the value.
local TUNNEL_PROXY_PORT = 3130
local TUNNEL_PROXY_HOST_FALLBACK = "hatch-egress-proxy"

local function strip_userinfo(authority)
  return (authority:gsub("^[^@/]*@", ""))
end

local function tunnel_proxy()
  local override = os.getenv("MUSE_TUNNEL_PROXY") or ""
  if override ~= "" then
    override = strip_userinfo(override:gsub("^https?://", "")):match("^[^/]+") or ""
    if override ~= "" then
      if override:find(":", 1, true) then
        return "http://" .. override
      end
      return "http://" .. override .. ":" .. TUNNEL_PROXY_PORT
    end
  end
  local https_proxy = os.getenv("HTTPS_PROXY") or os.getenv("https_proxy") or ""
  if https_proxy ~= "" then
    local host = strip_userinfo(https_proxy:gsub("^https?://", "")):match("^[^/:]+") or ""
    if host ~= "" then
      return "http://" .. host .. ":" .. TUNNEL_PROXY_PORT
    end
  end
  return "http://" .. TUNNEL_PROXY_HOST_FALLBACK .. ":" .. TUNNEL_PROXY_PORT
end

-- Build a curl argv for a bridge request. Adds --proxy <tunnel proxy>
-- only when the target host is the tailnet IP; localhost targets (tests)
-- get no proxy.
local function bridge_curl_args(method, url, body, timeout_s)
  local args = { "curl", "-s", "-m", tostring(timeout_s or 30) }
  local host = url:match("^https?://([^:/]+)")
  if host == "100.100.10.10" then
    args[#args + 1] = "--proxy"
    args[#args + 1] = tunnel_proxy()
  end
  if method == "POST" then
    args[#args + 1] = "-X"
    args[#args + 1] = "POST"
    args[#args + 1] = "-H"
    args[#args + 1] = "Content-Type: application/json"
    args[#args + 1] = "-d"
    args[#args + 1] = body or ""
  end
  args[#args + 1] = url
  return args
end

-- -- invoke poller ----------------------------------------------------------
-- Sequential, never overlapping: the next poll is scheduled only after
-- the previous one completes (or its batch is fully answered). All
-- vim.system callbacks check bridge_active and do nothing once stopped.

local bridge_poll_once -- forward declaration (mutual recursion with the scheduler)

local function bridge_schedule_poll(delay_ms)
  if not bridge_active then
    return
  end
  if bridge_poll_timer then
    bridge_poll_timer:stop()
    bridge_poll_timer:close()
    bridge_poll_timer = nil
  end
  bridge_poll_timer = uv.new_timer()
  bridge_poll_timer:start(delay_ms, 0, vim.schedule_wrap(function()
    bridge_poll_timer = nil
    bridge_poll_once()
  end))
end

local function bridge_post_result(id, result)
  if not bridge_active then
    return
  end
  local body
  if result.ok then
    body = vim.json.encode({ id = id, ok = true, payload = result.payload })
  else
    body = vim.json.encode({ id = id, ok = false, error = result.error or "unknown error" })
  end
  vim.system(bridge_curl_args("POST", bridge_url .. "/invoke-result", body, 30),
    { text = true }, function() end)
end

local function bridge_handle_invokes(invokes)
  local executor = require("muse.link.executor")
  local i = 0
  local function next_invoke()
    if not bridge_active then
      return
    end
    i = i + 1
    if i > #invokes then
      -- Whole batch answered: poll again immediately.
      bridge_schedule_poll(0)
      return
    end
    local inv = invokes[i]
    local answered = false
    local function done(result)
      if answered then
        return
      end
      answered = true
      vim.schedule(function()
        if not bridge_active then
          return
        end
        bridge_post_result(inv.id, result)
        next_invoke()
      end)
    end
    local ok_run, run_err = pcall(executor.run, inv.command, inv.params or {}, inv.timeout_ms, done)
    if not ok_run and not answered then
      -- executor.run never raises across the callback boundary, but
      -- answer the invoke rather than stalling the batch.
      answered = true
      vim.schedule(function()
        if not bridge_active then
          return
        end
        bridge_post_result(inv.id, { ok = false, error = tostring(run_err) })
        next_invoke()
      end)
    end
  end
  next_invoke()
end

-- Poll outcome bookkeeping: after a few consecutive failures the
-- bridge is marked down (status "unreachable", panel mode updated)
-- instead of silently retrying forever. It keeps a slow retry so it
-- recovers on its own when the daemon comes back.
local function bridge_note_poll_failure()
  bridge_poll_failures = bridge_poll_failures + 1
  if bridge_poll_failures >= BRIDGE_POLL_DOWN_AFTER and bridge_reachable ~= false then
    bridge_reachable = false
    panel.set_mode("idle", "bridge unreachable")
  end
  if bridge_reachable == false then
    bridge_schedule_poll(10000)
  else
    bridge_schedule_poll(2000)
  end
end

local function bridge_note_poll_success()
  bridge_poll_failures = 0
  if bridge_reachable == false then
    bridge_reachable = true
    panel.set_mode("idle", "bridge connected")
  end
end

bridge_poll_once = function()
  if not bridge_active then
    return
  end
  local url = bridge_url
  vim.system(bridge_curl_args("GET", url .. "/invoke-queue", nil, 30), { text = true },
    function(result)
      vim.schedule(function()
        if not bridge_active then
          return
        end
        if result.code ~= 0 then
          bridge_note_poll_failure()
          return
        end
        local ok, data = pcall(vim.json.decode, result.stdout or "")
        if not ok or type(data) ~= "table" or type(data.invokes) ~= "table" then
          bridge_note_poll_failure()
          return
        end
        bridge_note_poll_success()
        if #data.invokes == 0 then
          bridge_schedule_poll(1000)
          return
        end
        bridge_handle_invokes(data.invokes)
      end)
    end)
end

local MODE_FOR_ACTIVITY = {
  thinking = "thinking", researching = "thinking", planning = "thinking",
  working = "thinking", processing = "thinking", generating = "thinking",
  executing = "thinking",
  speaking = "talking", responding = "talking",
  listening = "listening",
  idle = "idle", online = "idle",
}

local function apply_turn_event(ev)
  if ev.type == "status" then
    local mode = MODE_FOR_ACTIVITY[ev.activity_code] or "thinking"
    panel.set_mode(mode, ev.activity_text or ev.activity_code or "link connected")
  elseif ev.type == "reply" then
    panel.set_last_assistant(ev.text)
  end
  -- "task_finished" needs no panel action; the completion watcher below
  -- returns the panel to idle once the turn is complete.
end

local function on_link_event(event)
  if not link_turn then
    return -- no ask in flight; events outside a turn are dropped
  end
  local ok, events = pcall(function() return link_turn:feed(event) end)
  if not ok then
    return
  end
  for _, ev in ipairs(events) do
    apply_turn_event(ev)
  end
end

local function watch_turn_complete()
  if link_complete_timer then
    link_complete_timer:stop()
    link_complete_timer:close()
    link_complete_timer = nil
  end
  link_complete_timer = uv.new_timer()
  link_complete_timer:start(250, 250, vim.schedule_wrap(function()
    if not link_turn then
      if link_complete_timer then
        link_complete_timer:stop()
        link_complete_timer:close()
        link_complete_timer = nil
      end
      return
    end
    local ok, done = pcall(function() return link_turn:complete() end)
    if ok and done then
      link_turn = nil
      if link_complete_timer then
        link_complete_timer:stop()
        link_complete_timer:close()
        link_complete_timer = nil
      end
      panel.set_mode("idle", "link connected")
    end
  end))
end

-- (Re)subscribe to the chat stream for the current session, once per
-- session. Called by the watcher and defensively from M.ask.
local function ensure_link_subscription()
  if not link_service or not link_service.session or not link_service.session.registered then
    return
  end
  if link_sub_session == link_service.session and link_sub ~= nil then
    return
  end
  if link_sub then
    pcall(function() link_sub:close() end)
    link_sub = nil
  end
  local sub, err = link_service.session:subscribe_chat(nil, on_link_event)
  if not sub then
    vim.notify("could not subscribe to Muse chat: " .. tostring(err), vim.log.levels.WARN)
    return
  end
  link_sub = sub
  link_sub_session = link_service.session
  panel.link_state = "link"
  panel.set_mode("idle", "link connected")
end

function M.start_link()
  if bridge_active then
    vim.notify("Muse bridge is running — stop it before starting the link", vim.log.levels.ERROR)
    return
  end
  if link_service then
    vim.notify("Muse link already running", vim.log.levels.INFO)
    return
  end
  local ok, service_mod = pcall(require, "muse.link.service")
  if not ok then
    vim.notify("could not load link service: " .. tostring(service_mod), vim.log.levels.ERROR)
    return
  end
  link_service = service_mod.Service.new()
  link_service:start()
  panel.set_mode("idle", "link starting…")
  -- Watch for the session to register, then subscribe once per session.
  link_watch_timer = uv.new_timer()
  link_watch_timer:start(500, 500, vim.schedule_wrap(function()
    if not link_service then
      if link_watch_timer then
        link_watch_timer:stop()
        link_watch_timer:close()
        link_watch_timer = nil
      end
      return
    end
    ensure_link_subscription()
  end))
end

function M.stop_link()
  if link_watch_timer then
    link_watch_timer:stop()
    link_watch_timer:close()
    link_watch_timer = nil
  end
  if link_complete_timer then
    link_complete_timer:stop()
    link_complete_timer:close()
    link_complete_timer = nil
  end
  if link_sub then
    pcall(function() link_sub:close() end)
    link_sub = nil
    link_sub_session = nil
  end
  link_turn = nil
  if link_service then
    link_service:stop()
    link_service = nil
  end
  panel.link_state = "mock"
  panel.set_mode("idle", "not connected")
end

local bridge_check_health -- forward declaration (defined below start_bridge)

function M.start_bridge()
  if bridge_active then
    vim.notify("Muse bridge already running", vim.log.levels.INFO)
    return
  end
  if link_service then
    vim.notify("Muse link is running — stop it before starting the bridge", vim.log.levels.ERROR)
    return
  end
  bridge_url = default_bridge_url()
  bridge_active = true
  bridge_reachable = nil
  bridge_poll_failures = 0
  panel.set_mode("idle", "connecting to bridge…")
  -- Verify the daemon is actually reachable from THIS shell before
  -- claiming to be connected: with no tunnel proxy the panel used to
  -- say "bridge connected" while every /say failed with "No daemon".
  bridge_check_health(1)
end

-- Healthz probe with a short retry loop: the daemon may still be
-- starting (backpack bridge restarting, e2e daemon not up yet), so a
-- single failed probe must not declare it unreachable. Only after the
-- window is exhausted is the bridge marked down — and the slow poller
-- keeps retrying so it still recovers on its own.
local BRIDGE_HEALTHZ_RETRIES = 15
local BRIDGE_HEALTHZ_RETRY_MS = 2000

bridge_check_health = function(attempt)
  if not bridge_active then
    return
  end
  vim.system(bridge_curl_args("GET", bridge_url .. "/healthz", nil, 5), { text = true },
    function(result)
      vim.schedule(function()
        if not bridge_active then
          return
        end
        if result.code == 0 then
          local ok, data = pcall(vim.json.decode, result.stdout or "")
          if ok and type(data) == "table" and data.ok then
            bridge_reachable = true
            panel.set_mode("idle", "bridge connected")
            vim.notify("Muse bridge started (via backpack)", vim.log.levels.INFO)
            bridge_schedule_poll(0)
            return
          end
        end
        if attempt < BRIDGE_HEALTHZ_RETRIES then
          vim.defer_fn(function() bridge_check_health(attempt + 1) end, BRIDGE_HEALTHZ_RETRY_MS)
          return
        end
        bridge_reachable = false
        panel.set_mode("idle", "bridge unreachable")
        vim.notify("Muse bridge not reachable at " .. bridge_url
          .. " — no route to the bridge daemon from this shell. "
          .. "Start the daemon on backpack, then :MuseBridgeStart again.",
          vim.log.levels.ERROR)
        -- Keep a slow retry so it recovers on its own when the daemon
        -- comes back; the poller flips the status back to "on".
        bridge_schedule_poll(10000)
      end)
    end)
end

function M.stop_bridge()
  bridge_active = false
  bridge_reachable = nil
  bridge_poll_failures = 0
  bridge_url = nil
  if bridge_poll_timer then
    bridge_poll_timer:stop()
    bridge_poll_timer:close()
    bridge_poll_timer = nil
  end
  panel.set_mode("idle", "not connected")
  vim.notify("Muse bridge stopped", vim.log.levels.INFO)
end

-- For tests / status checks. "on" means the daemon answered /healthz
-- from this shell — not just that the poller was started.
function M.bridge_status()
  if not bridge_active then
    return "off"
  end
  if bridge_reachable == true then
    return "on"
  end
  if bridge_reachable == false then
    return "unreachable"
  end
  return "connecting"
end

-- For tests / status checks.
function M.link_status()
  if not link_service then
    return "off"
  end
  if link_service.session and link_service.session.registered then
    return "connected"
  end
  return "connecting"
end

--- Send a message to the daemon. `text` defaults to the prompt buffer.
function M.ask(text)
  text = text and vim.trim(text) or prompt_text()
  if text == "" then return end
  panel.open()
  clear_prompt()
  panel.append("you", text)
  -- Real link path: registered session -> send over the Noise link and
  -- drive a turn from the chat subscription.
  if link_service then
    if link_service.session and link_service.session.registered then
      ensure_link_subscription()
      local turn_mod = require("muse.link.turn")
      local turn = turn_mod.new(nil)
      link_turn = turn
      panel.append("muse", "")
      panel.set_mode("thinking", "thinking…")
      local snap = context.snapshot()
      local full = context.format(snap) .. "\n\n" .. text
      link_service:send_chat(full, nil, function(result)
        vim.schedule(function()
          if not result.ok then
            panel.set_mode("idle", "link error")
            panel.append("system", "Muse link error: " .. tostring(result.error or result.status))
            link_turn = nil
            return
          end
          local ok_ack, held = pcall(function() return turn:acknowledge(result.response) end)
          if ok_ack then
            for _, ev in ipairs(held) do
              apply_turn_event(ev)
            end
          end
          watch_turn_complete()
        end)
      end)
      return
    end
    vim.notify("Muse link is still connecting — try again in a moment", vim.log.levels.INFO)
    return
  end
  -- Mock path (unchanged for the local daemon): POST to the daemon over
  -- HTTP. In bridge mode the same path POSTs to the bridge instead, via
  -- the bridge curl helper (which adds the tunnel proxy for the tailnet
  -- IP); the non-bridge argv below is byte-identical to before.
  panel.set_mode("thinking", "thinking…")
  local snap = context.snapshot()
  local body = vim.json.encode({
    message = text,
    context = context.format(snap),
    context_json = snap,
  })
  local via_bridge = bridge_active
  local say_url = via_bridge and (bridge_url .. "/say") or (M.config.daemon_url .. "/say")
  local say_base = via_bridge and bridge_url or M.config.daemon_url
  local on_done = function(result)
    vim.schedule(function()
      if via_bridge and not bridge_active then
        return -- bridge stopped while the reply was in flight; drop it
      end
      if result.code ~= 0 then
        panel.set_mode("idle", "daemon unreachable")
        if via_bridge then
          bridge_reachable = false
          panel.append("system", "No route to the bridge daemon at " .. say_base
            .. " — this shell can't reach backpack. Check the bridge daemon is running "
            .. "and the tunnel proxy is up, or run :MuseMockStart for the offline mock, then send again.")
        else
          panel.append("system", "No daemon at " .. say_base
            .. " — run :MuseMockStart (mock) or start the real daemon, then send again.")
        end
        return
      end
      local ok, data = pcall(vim.json.decode, result.stdout or "")
      if not ok or type(data) ~= "table" or not data.ok then
        panel.set_mode("idle", "daemon error")
        panel.append("system", "Daemon error: " .. (data and data.error or "unreadable reply"))
        return
      end
      panel.set_mode("talking", "replying")
      panel.append("muse", data.reply or "(empty reply)")
      if data.actions and #data.actions > 0 then
        panel.append("system", "did in the editor: " .. table.concat(data.actions, "; "))
      end
      panel.set_mode("idle", via_bridge and "bridge connected" or "mock connected")
    end)
  end
  if vim.system then
    local argv
    if via_bridge then
      argv = bridge_curl_args("POST", say_url, body, 120)
    else
      argv = { "curl", "-s", "-m", "120", "-X", "POST", M.config.daemon_url .. "/say",
        "-H", "Content-Type: application/json", "-d", body }
    end
    vim.system(argv, { text = true }, on_done)
  else
    vim.fn.jobstart({ "curl", "-s", "-m", "120", "-X", "POST", say_url,
      "-H", "Content-Type: application/json", "-d", body }, {
      stdout_buffered = true,
      on_stdout = function(_, data) on_done({ code = 0, stdout = table.concat(data, "\n") }) end,
      on_exit = function(_, code) if code ~= 0 then on_done({ code = code, stdout = "" }) end end,
    })
  end
end

function M.setup(opts)
  -- Hard version guard: the plugin needs vim.uv / vim.system (0.10+).
  -- A VM replacement can silently drop /opt/nvim and fall back to the
  -- distro 0.9.5, which used to die here with a cryptic
  -- "attempt to index field 'uv' (a nil value)" plus a press-ENTER
  -- prompt. On an old Neovim, say so plainly and load nothing.
  if vim.fn.has("nvim-0.10") ~= 1 then
    local ver = vim.fn.execute("version"):match("NVIM v([%d%.]+)") or "?"
    -- Defer the notice: an ERROR-level notify during startup is framed
    -- as "Error detected while processing ..." and blocks the launch
    -- behind a press-ENTER prompt. Scheduled after startup it just
    -- shows in the message line and the editor opens normally.
    vim.schedule(function()
      vim.notify("muse.nvim needs Neovim 0.10+, found " .. ver .. " — reinstall 0.13",
        vim.log.levels.ERROR)
    end)
    return
  end
  opts = opts or {}
  M.config = vim.tbl_deep_extend("force", M.config, opts)
  -- The avatar is truecolour pixel art; without this the highlights fall
  -- back to the 256-colour palette and the ears/eyes lose their colours.
  if vim.fn.has("termguicolors") == 1 then
    vim.o.termguicolors = true
  end
  panel.width = M.config.width
  -- Resolve the mock script relative to this file: lua/muse/init.lua -> ../../app/mock_muse.py
  if not M.config.mock_script then
    local here = debug.getinfo(1, "S").source:sub(2)
    M.config.mock_script = vim.fn.fnamemodify(here, ":h:h:h") .. "/app/mock_muse.py"
  end
  vim.api.nvim_create_user_command("MuseToggle", function() panel.toggle() end, {})
  vim.api.nvim_create_user_command("MuseOpen", function() panel.open() end, {})
  vim.api.nvim_create_user_command("MuseClose", function() panel.close() end, {})
  vim.api.nvim_create_user_command("MuseClear", function() panel.clear() end, {})
  vim.api.nvim_create_user_command("MuseAsk", function(o) M.ask(o.args) end, { nargs = "+" })
  vim.api.nvim_create_user_command("MuseSend", function() M.send_prompt() end, {})
  vim.api.nvim_create_user_command("MuseMockStart", function() M.start_mock() end, {})
  vim.api.nvim_create_user_command("MuseMockStop", function() M.stop_mock() end, {})
  vim.api.nvim_create_user_command("MuseLinkStart", function() M.start_link() end, {})
  vim.api.nvim_create_user_command("MuseLinkStop", function() M.stop_link() end, {})
  vim.api.nvim_create_user_command("MuseBridgeStart", function() M.start_bridge() end, {})
  vim.api.nvim_create_user_command("MuseBridgeStop", function() M.stop_bridge() end, {})
  vim.api.nvim_create_user_command("MuseContext", function()
    panel.open()
    panel.append("system", context.format(context.snapshot()))
  end, {})
  -- Preview one avatar state: :MuseFace thinking | idle | listening |
  -- speaking | happy | sleeping | error (also accepts "talking").
  vim.api.nvim_create_user_command("MuseFace", function(o)
    local mode = vim.trim(o.args or "")
    if mode == "" then
      vim.notify("states: " .. table.concat(require("muse.avatar").states(), ", "), vim.log.levels.INFO)
      return
    end
    panel.open()
    panel.set_mode(mode, mode)
  end, { nargs = "?" })
  -- Installed as a plugin, plain `nvim` just works: connect the bridge in
  -- the background once a UI is attached, so the panel is live whenever it
  -- is opened. Headless runs (tests) have no UI and never auto-connect.
  -- Opt out with setup({ auto_bridge = false }).
  if opts.auto_bridge ~= false then
    vim.schedule(function()
      if #vim.api.nvim_list_uis() > 0 then
        M.start_bridge()
      end
    end)
  end
end

function M.start_mock()
  if mock_job then
    vim.notify("mock Muse daemon already running", vim.log.levels.INFO)
    return
  end
  local nvim_addr = vim.v.servername or ""
  -- Prefer the repo venv (has pynvim, needed for the RPC bridge); fall
  -- back to system python3, which needs pynvim installed.
  local repo = vim.fn.fnamemodify(M.config.mock_script, ":h:h")
  local venv_python = repo .. "/.venv/bin/python"
  local python = vim.fn.executable(venv_python) == 1 and venv_python or "python3"
  mock_job = vim.fn.jobstart({
    python, M.config.mock_script,
    "--port", "8322",
    "--nvim", nvim_addr,
  }, {
    on_exit = function(_, code)
      mock_job = nil
      vim.schedule(function()
        panel.append("system", "mock daemon exited (" .. code .. "). :MuseMockStart to restart it.")
      end)
    end,
  })
  if mock_job <= 0 then
    mock_job = nil
    vim.notify("could not start mock daemon", vim.log.levels.ERROR)
    return
  end
  panel.set_mode("idle", "mock starting…")
  vim.defer_fn(function()
    panel.set_mode("idle", "mock connected")
  end, 800)
end

function M.stop_mock()
  if mock_job then vim.fn.jobstop(mock_job) mock_job = nil end
end

function M.send_prompt()
  -- Leave insert mode first so the prompt text is settled, then send.
  vim.cmd("stopinsert")
  M.ask(nil)
  -- back to the prompt for the next message
  vim.schedule(function()
    panel.open()
  end)
end

--- For the daemon (via RPC) and tests: full editor context as a table.
function M.get_context()
  return context.snapshot()
end

M.panel = panel
M.context = context

-- Test-only hook: pure helpers for the bridge-mode tests (proxy
-- resolution is environment-dependent and must be asserted directly).
M._test = { bridge_curl_args = bridge_curl_args, tunnel_proxy = tunnel_proxy }

return M
