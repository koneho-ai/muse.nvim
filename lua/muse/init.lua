-- muse.nvim: talk to Muse from a side panel inside Neovim.
-- The plugin is only the face: it renders the panel and sends prompts to
-- Muse directly over the pure-Lua link client (lua/muse/link/ — Noise
-- handshake, encrypted transport, chat + subscribe, nvim.* executor).
-- No bridge daemon, no HTTP shim: on a machine with direct internet
-- the link is the default path. In this VM the egress proxy
-- blocks api.muse.ai, so the link cannot connect here — the panel falls
-- back to the offline mock daemon (:MuseMockStart) instead.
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
-- Created by :MuseLinkStart (or automatically on startup when a UI is
-- present). When the link service is running and its session is
-- registered, M.ask sends over the link instead of to the mock daemon;
-- otherwise the mock path below is unchanged.

local link_service = nil
local link_turn = nil -- current muse.link.turn, or nil when no ask is open
local link_sub = nil -- active chat subscription, or nil
local link_sub_session = nil -- session the subscription belongs to
local link_watch_timer = nil
local link_complete_timer = nil

-- Side-chat routing: panel chats go to the "Neovim panel" side chat when
-- a session id is configured; unset means the main chat, as before.
-- Resolution order: MUSE_SESSION_ID env, then ~/.muse/session_id file.
-- The file fallback matters because a tmux server started before the
-- export keeps the old environment, so nvim launched as a tmux command
-- never sees .bashrc — the file is always there. The id is passed to
-- send_chat and subscribe_chat only — never preset on the turn, or the
-- reply events get filtered out when the ack's canonical id differs.
local function chat_session_id()
  local id = os.getenv("MUSE_SESSION_ID")
  if id and id ~= "" then
    return vim.trim(id)
  end
  local path = (os.getenv("HOME") or "") .. "/.muse/session_id"
  local f = io.open(path, "r")
  if f then
    local content = f:read("*a") or ""
    f:close()
    content = vim.trim(content)
    if content ~= "" then
      return content
    end
  end
  return nil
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
  -- A failed subscription must say so in the panel: without it the next
  -- ask's replies never arrive and the panel just sits on "thinking…"
  -- (the turn silently drops non-"event" payloads).
  if type(event) == "table" and event.type == "error" then
    panel.append("system", "Muse chat stream error: " .. tostring(event.error or "unknown"))
    panel.set_mode("idle", "link error")
    return
  end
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
  local sub, err = link_service.session:subscribe_chat(chat_session_id(), on_link_event)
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
  if link_service then
    vim.notify("Muse link already running", vim.log.levels.INFO)
    return
  end
  -- One clear line when there is nothing to connect with, instead of a
  -- reconnect loop that never says why. Pairing itself is still done
  -- with the SDK (`musegadget pair`), which writes ~/.muse/.
  local api_ok, api_mod = pcall(require, "muse.link.api")
  if api_ok and not api_mod.load_pairing() then
    vim.notify("no gadget credentials in ~/.muse/ — pair once with musegadget pair",
      vim.log.levels.WARN)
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
      -- Never fall back to the main chat: panel chats go to the side
      -- chat only. Without a session id, refuse to send instead of
      -- polluting Main.
      local session_id = chat_session_id()
      if not session_id then
        panel.set_mode("idle", "no side chat")
        panel.append("system", "No side chat configured — set MUSE_SESSION_ID or ~/.muse/session_id. Message not sent.")
        vim.notify("muse.nvim: no side chat configured, message not sent", vim.log.levels.WARN)
        return
      end
      ensure_link_subscription()
      local turn_mod = require("muse.link.turn")
      local turn = turn_mod.new(nil)
      link_turn = turn
      panel.append("muse", "")
      panel.set_mode("thinking", "thinking…")
      -- Send only the user's words. Editor context is NOT prepended:
      -- Muse queries it on demand through the nvim.* commands
      -- (nvim.get_context, nvim.read_buffer, ...), so the chat stays clean.
      link_service:send_chat(text, session_id, function(result)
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
    if not mock_job then
      vim.notify("Muse link is still connecting — try again in a moment", vim.log.levels.INFO)
      return
    end
    -- The mock was explicitly started (:MuseMockStart): fall through to
    -- the mock path below instead of waiting on a link that may never
    -- connect (e.g. the VM, where the egress proxy blocks api.muse.ai).
  end
  -- Mock path: POST to the local mock daemon over HTTP.
  panel.set_mode("thinking", "thinking…")
  local snap = context.snapshot()
  local body = vim.json.encode({
    message = text,
    context = context.format(snap),
    context_json = snap,
  })
  local on_done = function(result)
    vim.schedule(function()
      if result.code ~= 0 then
        panel.set_mode("idle", "daemon unreachable")
        panel.append("system", "No daemon at " .. M.config.daemon_url
          .. " — run :MuseMockStart (mock), then send again.")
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
      panel.set_mode("idle", "mock connected")
    end)
  end
  if vim.system then
    vim.system({ "curl", "-s", "-m", "120", "-X", "POST", M.config.daemon_url .. "/say",
      "-H", "Content-Type: application/json", "-d", body }, { text = true }, on_done)
  else
    vim.fn.jobstart({ "curl", "-s", "-m", "120", "-X", "POST", M.config.daemon_url .. "/say",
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
  -- Installed as a plugin, plain `nvim` just works: connect the link in
  -- the background once a UI is attached, so the panel is live whenever it
  -- is opened. Headless runs (tests) have no UI and never auto-connect.
  -- Where the network blocks api.muse.ai (this VM's egress proxy) the
  -- link fails gracefully — the service logs one line and keeps a slow
  -- retry — and the panel still works with the mock (:MuseMockStart).
  -- Opt out with setup({ auto_link = false }).
  if opts.auto_link ~= false then
    vim.schedule(function()
      if #vim.api.nvim_list_uis() > 0 then
        M.start_link()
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

return M
