-- Side panel: three stacked windows in a right-hand column.
--   avatar window (top, fixed height) | chat window (middle, flexible)
--   prompt window (bottom, fixed height)
-- Layout uses nvim_open_win({split=...}) (Neovim 0.10+). One buffer per
-- window; the chat buffer is re-rendered from M.messages so streaming
-- replies can update the last assistant message in place.
local avatar = require("muse.avatar")

local M = {}

M.width = 48
M.avatar_height = avatar.height + 2 -- sprite rows + title/status lines
M.prompt_height = 3

M.messages = {} -- { {role="you"|"muse"|"system", text=...}, ... }
M.mode = "idle" -- idle | thinking | talking | listening | happy | sleeping | error
M.status = "not connected"
M.link_state = "mock"

local wins = {} -- avatar, chat, prompt (window ids)
local bufs = {} -- avatar, chat, prompt (buffer ids)
local frame_idx = 0
local timer = nil

local function new_buf(name, filetype)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, "muse://" .. name)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = filetype or "muse"
  return buf
end

local function set_lines(buf, lines)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
end

local function wrap(text, width)
  local out = {}
  for _, para in ipairs(vim.split(text, "\n", { plain = true })) do
    if para == "" then
      out[#out + 1] = ""
    else
      local line = ""
      for word in para:gmatch("%S+") do
        if line == "" then
          line = word
        elseif #line + 1 + #word <= width then
          line = line .. " " .. word
        else
          out[#out + 1] = line
          line = word
        end
      end
      if line ~= "" then out[#out + 1] = line end
    end
  end
  return out
end

local function render_chat()
  if not bufs.chat or not vim.api.nvim_buf_is_valid(bufs.chat) then return end
  local width = M.width - 2
  if width < 10 then width = 10 end
  local lines = {}
  for _, msg in ipairs(M.messages) do
    local header = msg.role == "you" and "You" or msg.role == "system" and "—" or "Koneho"
    lines[#lines + 1] = header
    for _, l in ipairs(wrap(msg.text, width)) do
      lines[#lines + 1] = "  " .. l
    end
    lines[#lines + 1] = ""
  end
  if M.mode == "thinking" then
    lines[#lines + 1] = "Koneho"
    lines[#lines + 1] = "  …"
  end
  if #lines == 0 then
    lines = { "Koneho", "  Hi, I'm in your editor now.", "  Ask me about the file you're on,", "  or tell me to change it.", "" }
  end
  set_lines(bufs.chat, lines)
  -- follow the bottom, unless the user scrolled up (keep it simple: always follow on new message)
  if wins.chat and vim.api.nvim_win_is_valid(wins.chat) then
    local n = vim.api.nvim_buf_line_count(bufs.chat)
    pcall(vim.api.nvim_win_set_cursor, wins.chat, { n, 0 })
  end
end

local function render_avatar()
  if not bufs.avatar or not vim.api.nvim_buf_is_valid(bufs.avatar) then return end
  local frames = avatar.frames_for(M.mode)
  frame_idx = frame_idx + 1
  local frame = frames[(frame_idx - 1) % #frames + 1]
  local rendered = avatar.render(frame)
  local pad = math.max(0, math.floor((M.width - avatar.width) / 2))
  local prefix = string.rep(" ", pad)
  local lines = { "  Jolly  ·  " .. M.status }
  for _, l in ipairs(rendered.lines) do
    lines[#lines + 1] = prefix .. l
  end
  set_lines(bufs.avatar, lines)
  vim.api.nvim_buf_clear_namespace(bufs.avatar, -1, 0, -1)
  for _, span in ipairs(rendered.spans) do
    -- sprite rows start at line index 1 (after the title line)
    pcall(vim.api.nvim_buf_add_highlight, bufs.avatar, -1, span.hl, span.row + 1, pad + span.col, pad + span.col + span.len)
  end
end

local function start_timer()
  if timer then return end
  timer = vim.loop.new_timer()
  -- 200ms: Jolly's state loops are 6-10 frames, so a full loop is ~1.5s.
  timer:start(200, 200, vim.schedule_wrap(function()
    if M.is_open() then render_avatar() end
  end))
end

function M.is_open()
  return wins.chat ~= nil and vim.api.nvim_win_is_valid(wins.chat)
end

function M.open()
  if M.is_open() then
    if wins.prompt and vim.api.nvim_win_is_valid(wins.prompt) then
      vim.api.nvim_set_current_win(wins.prompt)
      vim.cmd("startinsert")
    end
    return
  end
  bufs.avatar = bufs.avatar or new_buf("avatar", "muse-avatar")
  bufs.chat = bufs.chat or new_buf("chat", "muse-chat")
  bufs.prompt = bufs.prompt or new_buf("prompt", "muse-prompt")
  -- wrap/linebreak are window-local; set on the windows below, not the buffers.

  -- Anchor: chat window on the right.
  wins.chat = vim.api.nvim_open_win(bufs.chat, true, { split = "right", width = M.width, win = 0 })
  wins.avatar = vim.api.nvim_open_win(bufs.avatar, false, { split = "above", win = wins.chat, height = M.avatar_height })
  wins.prompt = vim.api.nvim_open_win(bufs.prompt, false, { split = "below", win = wins.chat, height = M.prompt_height })
  for _, w in pairs(wins) do
    vim.wo[w].winfixwidth = true
    vim.wo[w].number = false
    vim.wo[w].relativenumber = false
    vim.wo[w].signcolumn = "no"
    vim.wo[w].foldcolumn = "0"
  end
  vim.wo[wins.avatar].winfixheight = true
  vim.wo[wins.prompt].winfixheight = true
  vim.wo[wins.avatar].cursorline = false
  vim.wo[wins.chat].wrap = true

  -- Prompt keymaps (buffer-local).
  vim.keymap.set("i", "<CR>", function() require("muse").send_prompt() end, { buffer = bufs.prompt, silent = true })
  vim.keymap.set("n", "<CR>", function() require("muse").send_prompt() end, { buffer = bufs.prompt, silent = true })
  vim.keymap.set("n", "q", function() M.close() end, { buffer = bufs.prompt, silent = true })
  vim.keymap.set("n", "q", function() M.close() end, { buffer = bufs.chat, silent = true })

  render_avatar()
  render_chat()
  start_timer()
  vim.api.nvim_set_current_win(wins.prompt)
  vim.cmd("startinsert")
end

function M.close()
  if timer then timer:stop(); timer:close(); timer = nil end
  for _, w in pairs(wins) do
    if w and vim.api.nvim_win_is_valid(w) then
      pcall(vim.api.nvim_win_close, w, true)
    end
  end
  wins = {}
end

function M.toggle()
  if M.is_open() then M.close() else M.open() end
end

--- Append a message and re-render. `role`: "you" | "muse" | "system".
function M.append(role, text)
  M.messages[#M.messages + 1] = { role = role, text = text }
  render_chat()
end

--- Replace the last assistant message (streaming updates), or append one.
function M.set_last_assistant(text)
  for i = #M.messages, 1, -1 do
    if M.messages[i].role == "muse" then
      M.messages[i].text = text
      render_chat()
      return
    end
  end
  M.append("muse", text)
end

--- State pushed by the daemon (real SDK daemon later, mock now).
--- snapshot: { reply_text=..., status_text=..., link_state=..., mode=... }
function M.update_state(snapshot)
  if not snapshot then return end
  if snapshot.link_state then M.link_state = snapshot.link_state end
  if snapshot.status_text and snapshot.status_text ~= "" then
    M.status = snapshot.status_text
    M.mode = snapshot.status_text == "thinking" and "thinking" or M.mode
  end
  if snapshot.mode then M.mode = snapshot.mode end
  if snapshot.reply_text and snapshot.reply_text ~= "" then
    M.set_last_assistant(snapshot.reply_text)
    M.mode = "talking"
    M.status = "replying"
  end
  if M.is_open() then
    render_avatar()
    render_chat()
  end
end

function M.set_mode(mode, status)
  -- Unknown modes fall back to idle (avatar.frames_for does the same).
  local known = { idle = true, thinking = true, talking = true, listening = true,
    happy = true, sleeping = true, error = true }
  M.mode = known[mode] and mode or "idle"
  if status then M.status = status end
  if M.is_open() then render_avatar() end
end

function M.clear()
  M.messages = {}
  render_chat()
end

-- Exposed for tests / daemon RPC.
M._render_chat = render_chat
M._render_avatar = render_avatar

return M
