-- Editor context sent with every prompt, so Muse knows what you're
-- looking at without a round-trip. Kept small and explicit: cwd, current
-- file + cursor, open buffers, current file content (truncated), and a
-- diagnostics summary. Nothing outside the editor is included.
local M = {}

local MAX_FILE_CHARS = 4000
local MAX_FILE_LINES = 80

function M.list_buffers()
  local out = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      local name = vim.api.nvim_buf_get_name(buf)
      if name:match("^muse://") then goto continue end
      out[#out + 1] = {
        id = buf,
        name = name,
        listed = vim.bo[buf].buflisted,
        modified = vim.bo[buf].modified,
        lines = vim.api.nvim_buf_line_count(buf),
        current = buf == M.editor_buf(),
        filetype = vim.bo[buf].filetype,
      }
    end
    ::continue::
  end
  return out
end

function M.diagnostics_summary(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local counts = { error = 0, warn = 0, info = 0, hint = 0 }
  local items = {}
  for _, d in ipairs(vim.diagnostic.get(bufnr)) do
    local sev = d.severity
    if sev == vim.diagnostic.severity.ERROR then counts.error = counts.error + 1
    elseif sev == vim.diagnostic.severity.WARN then counts.warn = counts.warn + 1
    elseif sev == vim.diagnostic.severity.INFO then counts.info = counts.info + 1
    else counts.hint = counts.hint + 1 end
    if #items < 10 then
      items[#items + 1] = { line = d.lnum + 1, col = d.col + 1, severity = sev, message = d.message }
    end
  end
  return { counts = counts, items = items }
end

--- The buffer the user was editing, not one of the panel's own buffers.
--- Finds the first window whose buffer isn't a muse:// panel buffer.
function M.editor_buf()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local buf = vim.api.nvim_win_get_buf(win)
    local name = vim.api.nvim_buf_get_name(buf)
    if not name:match("^muse://") then
      return buf, win
    end
  end
  return vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
end

function M.snapshot()
  local cur, editor_win = M.editor_buf()
  local name = vim.api.nvim_buf_get_name(cur)
  local cursor = vim.api.nvim_win_get_cursor(editor_win)
  local lines = {}
  if name ~= "" and vim.api.nvim_buf_is_valid(cur) then
    local all = vim.api.nvim_buf_get_lines(cur, 0, -1, false)
    local text = table.concat(all, "\n")
    if #text > MAX_FILE_CHARS then text = text:sub(1, MAX_FILE_CHARS) .. "\n…[truncated]" end
    -- keep at most MAX_FILE_LINES lines in the snapshot text
    local kept = vim.split(text, "\n", { plain = true })
    if #kept > MAX_FILE_LINES then
      local cut = {}
      for i = 1, MAX_FILE_LINES do cut[#cut + 1] = kept[i] end
      cut[#cut + 1] = "…[truncated]"
      text = table.concat(cut, "\n")
    end
    lines = vim.split(text, "\n", { plain = true })
  end
  return {
    cwd = vim.fn.getcwd(),
    file = name,
    filetype = vim.bo[cur].filetype,
    cursor = { line = cursor[1], col = cursor[2] },
    modified = vim.bo[cur].modified,
    buffers = M.list_buffers(),
    current_file_lines = lines,
    diagnostics = M.diagnostics_summary(cur),
  }
end

--- Human-readable context block, prepended to the message the daemon sees.
function M.format(snapshot)
  local parts = { "[nvim context]" }
  parts[#parts + 1] = "cwd: " .. snapshot.cwd
  parts[#parts + 1] = "file: " .. (snapshot.file ~= "" and snapshot.file or "(no file)")
    .. "  cursor: " .. snapshot.cursor.line .. ":" .. snapshot.cursor.col
    .. (snapshot.modified and "  (modified)" or "")
  local names = {}
  for _, b in ipairs(snapshot.buffers) do
    if b.listed and b.name ~= "" then
      names[#names + 1] = (b.current and "* " or "") .. vim.fn.fnamemodify(b.name, ":t")
        .. (b.modified and " [+]" or "")
    end
  end
  parts[#parts + 1] = "open buffers: " .. table.concat(names, ", ")
  local d = snapshot.diagnostics.counts
  if d.error + d.warn + d.info + d.hint > 0 then
    parts[#parts + 1] = string.format("diagnostics: %d errors, %d warnings", d.error, d.warn)
  end
  if #snapshot.current_file_lines > 0 then
    parts[#parts + 1] = "--- current file ---"
    for _, l in ipairs(snapshot.current_file_lines) do parts[#parts + 1] = l end
    parts[#parts + 1] = "--- end file ---"
  end
  return table.concat(parts, "\n")
end

return M
