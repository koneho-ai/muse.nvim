-- Avatar renderer: Jolly pixel sprite -> terminal half-block cells.
-- Sprite is 56x59 art pixels (sampled from the SDK's jollybot.gif).
-- We downscale 2x (28 wide) then pair rows with U+2584 LOWER HALF BLOCK,
-- so one terminal cell = 2x4 sprite pixels (roughly square, given a
-- terminal cell is ~twice as tall as wide). Result: 28 wide x 15 tall.
-- Colours are truecolour highlights created on demand per (top, bottom)
-- palette pair. Sprite rows are one base36 char per pixel (23 colours).
local sprite = require("muse.sprite")

local M = {}

M.width = math.ceil(sprite.width / 2)
M.height = math.ceil(sprite.height / 4) -- cell rows

local function palette_hex(idx)
  -- palette[1] is transparent (nil)
  return sprite.palette[idx + 1]
end

local function pixel(frame, x, y)
  local row = frame[y + 1]
  if not row then return 0 end
  local ch = row:sub(x + 1, x + 1)
  if ch == "" then return 0 end
  return tonumber(ch, 36) or 0
end

local hl_cache = {}
local function hl_for(top_idx, bot_idx)
  local key = top_idx .. "_" .. bot_idx
  if hl_cache[key] then return hl_cache[key] end
  local name = "MuseAvatar_" .. key
  local top = palette_hex(top_idx)
  local bot = palette_hex(bot_idx)
  -- "▄": foreground = bottom pixel, background = top pixel.
  -- Transparent side -> no colour on that side.
  local opts = {}
  if bot and bot ~= vim.NIL then opts.fg = bot end
  if top and top ~= vim.NIL then opts.bg = top end
  if next(opts) ~= nil then
    pcall(vim.api.nvim_set_hl, 0, name, opts)
  end
  hl_cache[key] = name
  return name
end

--- Render one frame. Returns { lines = {string,...}, spans = { {row, col, len, hl}, ... } }
--- spans are byte-col ranges to highlight after setting the lines.
function M.render(frame_name)
  local frame = sprite.frames[frame_name] or sprite.frames.base
  local lines, spans = {}, {}
  for cy = 0, M.height - 1 do
    local chars = {}
    local byte_pos = 0 -- nvim_buf_add_highlight takes BYTE columns; "▄"/"▀" are 3 bytes
    for cx = 0, M.width - 1 do
      -- sample the 2x2 block's top-left and bottom-left sprite pixels
      local top = pixel(frame, cx * 2, cy * 4)
      local bot = pixel(frame, cx * 2, cy * 4 + 2)
      if top == 0 and bot == 0 then
        chars[#chars + 1] = " "
        byte_pos = byte_pos + 1
      elseif top ~= 0 and bot == 0 then
        chars[#chars + 1] = "▀"
        -- "▀" paints its top half with the FOREGROUND colour, so the top
        -- pixel goes in the fg slot (hl_for(0, top)), not the bg slot:
        -- bg=top left the fg at the terminal default (white) and every
        -- single-pixel edge/dots rendered as a white square.
        spans[#spans + 1] = { row = cy, col = byte_pos, len = 3, hl = hl_for(0, top) }
        byte_pos = byte_pos + 3
      elseif top == 0 and bot ~= 0 then
        chars[#chars + 1] = "▄"
        spans[#spans + 1] = { row = cy, col = byte_pos, len = 3, hl = hl_for(0, bot) }
        byte_pos = byte_pos + 3
      else
        chars[#chars + 1] = "▄"
        spans[#spans + 1] = { row = cy, col = byte_pos, len = 3, hl = hl_for(top, bot) }
        byte_pos = byte_pos + 3
      end
    end
    lines[#lines + 1] = table.concat(chars)
  end
  return { lines = lines, spans = spans }
end

--- Frame sequence for a mode, from sprite.states (built by
--- tools/sprite/build_sprite_jolly.py). "talking" is the panel's name
--- for the speaking state.
function M.frames_for(mode)
  if mode == "talking" then mode = "speaking" end
  if sprite.states and sprite.states[mode] then return sprite.states[mode] end
  return sprite.states.idle
end

--- All state names, for :MuseFace and tests.
function M.states()
  local out = {}
  if sprite.states then
    for name in pairs(sprite.states) do out[#out + 1] = name end
  end
  table.sort(out)
  return out
end

return M
