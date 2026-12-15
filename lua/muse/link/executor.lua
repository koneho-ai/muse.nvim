-- muse.link.executor: the commands Muse can invoke on this device.
--
-- Mirrors the SDK's executor.py COMMAND_SPECS shape plus the nvim.* commands
-- the plugin's mock daemon already speaks (see app/mock_muse.py). run() is
-- callback-based for every command: run(command, params, timeout_ms, cb)
-- calls cb({ok=true, payload=...}) or cb({ok=false, error=...}) and never
-- raises across the callback boundary. nvim.* and file.* commands call back
-- synchronously; system.run is async via vim.system.
--
-- Buffer writes are BUFFER ONLY, never :w. Shell-like nvim.exec commands
-- ("!", "terminal", "shell") are blocked, mirroring the mock.

local context = require("muse.context")
local crypto = require("muse.link.crypto")

local M = {}

M.VERSION = "0.1.0"
local MAX_OUTPUT_BYTES = 96 * 1024
local MAX_CHUNK_BYTES = 64 * 1024
local DEFAULT_TIMEOUT_MS = 120000
local MAX_TIMEOUT_MS = 600000

M.COMMAND_SPECS = {
  ["system.run"] = {
    description = "Run a shell command on this Linux device with bash and return its "
      .. "stdout, stderr and exit code. Output over 96 KiB per stream is truncated.",
    required = {
      command = { type = "string", description = "Shell command line to run." },
    },
    optional = {
      cwd = { type = "string", description = "Working directory. Default: the editor's cwd." },
      timeout_ms = { type = "integer", description = "Kill the command after this long. Default 120000, max 600000." },
    },
    timeout_ms = MAX_TIMEOUT_MS + 5000,
  },
  ["file.read"] = {
    description = "Read up to 64 KiB of a file, base64-encoded. Call again with next_offset until eof.",
    required = {
      path = { type = "string", description = "Absolute path." },
    },
    optional = {
      offset = { type = "integer", description = "Byte offset. Default 0." },
      limit = { type = "integer", description = "Max bytes, up to 65536." },
    },
  },
  ["file.write"] = {
    description = "Write a file in chunks of up to 64 KiB (base64). Start at offset 0, "
      .. "send chunks in order, and set final=true on the last one; the file "
      .. "is replaced atomically, and only if sha256 (when given) matches.",
    required = {
      path = { type = "string", description = "Absolute destination path." },
      data_b64 = { type = "string", description = "This chunk's bytes, base64-encoded." },
    },
    optional = {
      offset = { type = "integer", description = "Byte offset of this chunk. Default 0." },
      final = { type = "boolean", description = "True on the last chunk. Default false." },
      sha256 = { type = "string", description = "Hex SHA-256 of the whole file, checked on the final chunk." },
      create_parents = { type = "boolean", description = "Create missing parent directories. Default false." },
      overwrite = { type = "boolean", description = "Replace an existing file. Default true." },
    },
  },
  ["device.health"] = {
    description = "Device status: uptime, load, memory, disk, temperature, software version.",
    required = {},
    optional = {},
  },
  ["nvim.list_buffers"] = {
    description = "List the open editor buffers with their id, name, listed/modified state, line count and which is current.",
    required = {},
    optional = {},
  },
  ["nvim.read_buffer"] = {
    description = "Read lines from an editor buffer (default: the buffer being edited).",
    required = {},
    optional = {
      buffer = { type = "integer", description = "Buffer id. Default: the buffer being edited." },
      start = { type = "integer", description = "First line (0-based). Default 0." },
      ["end"] = { type = "integer", description = "Last line (exclusive, -1 = end). Default -1." },
    },
  },
  ["nvim.write_buffer"] = {
    description = "Write lines into an editor buffer (default: the buffer being edited). "
      .. "No range appends at the end. BUFFER ONLY — never writes the file to disk.",
    required = {
      lines = { type = "array", description = "Lines to write." },
    },
    optional = {
      buffer = { type = "integer", description = "Buffer id. Default: the buffer being edited." },
      start = { type = "integer", description = "First line to replace (0-based). Default: append at end." },
      ["end"] = { type = "integer", description = "Last line to replace (exclusive). Default: same as start." },
    },
  },
  ["nvim.open_file"] = {
    description = "Open a file in the editor window (never in a panel window), optionally at a line.",
    required = {
      path = { type = "string", description = "Path to open." },
    },
    optional = {
      line = { type = "integer", description = "Line to move the cursor to (1-based)." },
    },
  },
  ["nvim.get_cursor"] = {
    description = "Cursor position (line, col) and file of the buffer being edited.",
    required = {},
    optional = {},
  },
  ["nvim.set_cursor"] = {
    description = "Move the cursor in the buffer being edited.",
    required = {
      line = { type = "integer", description = "Line (1-based)." },
    },
    optional = {
      col = { type = "integer", description = "Column (0-based). Default 0." },
    },
  },
  ["nvim.exec"] = {
    description = "Run one arbitrary editor command (e.g. :%s/.../.../, :set number, :sort) in the editor window. "
      .. "Shell-like commands are blocked.",
    required = {
      command = { type = "string", description = "Editor command to run." },
    },
    optional = {},
  },
  ["nvim.diagnostics"] = {
    description = "Diagnostics (counts and up to 10 items) for a buffer, default the one being edited.",
    required = {},
    optional = {
      buffer = { type = "integer", description = "Buffer id. Default: the buffer being edited." },
    },
  },
  ["nvim.get_context"] = {
    description = "Full editor context: cwd, current file + cursor, open buffers, current file content, diagnostics. "
      .. "Call this first when the user refers to the open file, the current buffer, or 'this file' without naming it — "
      .. "editor state is never sent with the chat message, so query it here when you need it.",
    required = {},
    optional = {},
  },
}

local function ok(payload)
  return { ok = true, payload = payload }
end

local function err(message)
  return { ok = false, error = message }
end

-- -- helpers ---------------------------------------------------------------

local function read_file_bytes(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

local function clip_output(data)
  -- Cut to 96 KiB, then shrink while the JSON-encoded form still exceeds
  -- it (non-ASCII escapes grow up to sixfold), mirroring executor.py _clip.
  local cut = #data > MAX_OUTPUT_BYTES
  local text = data:sub(1, MAX_OUTPUT_BYTES)
  while true do
    local ok_enc, encoded = pcall(vim.json.encode, text)
    if not ok_enc then
      -- Invalid UTF-8: replace non-ASCII bytes and retry once.
      text = text:gsub("[^\t\n\32-\126]", "?")
      cut = true
      ok_enc, encoded = pcall(vim.json.encode, text)
      if not ok_enc then
        return "", true
      end
    end
    if #encoded - 2 <= MAX_OUTPUT_BYTES then
      return text, cut
    end
    text = text:sub(1, math.floor(#text * 3 / 4))
    cut = true
  end
end

-- -- nvim.* commands (synchronous) ------------------------------------------

local function editor_buf_or(params)
  if params.buffer ~= nil then
    local bufnr = tonumber(params.buffer)
    if bufnr == nil or not vim.api.nvim_buf_is_valid(bufnr) then
      return nil, "invalid buffer: " .. tostring(params.buffer)
    end
    return bufnr
  end
  local buf = context.editor_buf()
  return buf
end

local function cmd_list_buffers(_params)
  return ok({ buffers = context.list_buffers() })
end

local function cmd_read_buffer(params)
  local bufnr, berr = editor_buf_or(params)
  if not bufnr then
    return err(berr)
  end
  local start = tonumber(params.start) or 0
  local vend = tonumber(params["end"]) or -1
  local lines = vim.api.nvim_buf_get_lines(bufnr, start, vend, false)
  return ok({ id = bufnr, name = vim.api.nvim_buf_get_name(bufnr), lines = lines })
end

local function cmd_write_buffer(params)
  if type(params.lines) ~= "table" then
    return err("lines is required")
  end
  local bufnr, berr = editor_buf_or(params)
  if not bufnr then
    return err(berr)
  end
  local lines = params.lines
  local start, vend
  if params.start == nil then
    start = vim.api.nvim_buf_line_count(bufnr)
    vend = start
  else
    start = tonumber(params.start) or 0
    vend = tonumber(params["end"]) or start
  end
  local ok_set, set_err = pcall(vim.api.nvim_buf_set_lines, bufnr, start, vend, false, lines)
  if not ok_set then
    return err("write_buffer failed: " .. tostring(set_err))
  end
  return ok({ id = bufnr, lines_written = #lines })
end

local function cmd_open_file(params)
  if type(params.path) ~= "string" or params.path == "" then
    return err("path is required")
  end
  local _, win = context.editor_buf()
  local ok_win = pcall(vim.api.nvim_set_current_win, win)
  if not ok_win then
    return err("no editor window")
  end
  local ok_edit, edit_err = pcall(vim.cmd.edit, vim.fn.fnameescape(params.path))
  if not ok_edit then
    return err("open_file failed: " .. tostring(edit_err))
  end
  if params.line ~= nil then
    local _, win2 = context.editor_buf()
    pcall(vim.api.nvim_win_set_cursor, win2, { tonumber(params.line) or 1, 0 })
  end
  return ok({ name = params.path })
end

local function cmd_get_cursor(_params)
  local buf, win = context.editor_buf()
  local cursor = vim.api.nvim_win_get_cursor(win)
  return ok({ line = cursor[1], col = cursor[2], file = vim.api.nvim_buf_get_name(buf) })
end

local function cmd_set_cursor(params)
  local line = tonumber(params.line)
  if line == nil then
    return err("line is required")
  end
  local col = tonumber(params.col) or 0
  local _, win = context.editor_buf()
  local ok_set, set_err = pcall(vim.api.nvim_win_set_cursor, win, { line, col })
  if not ok_set then
    return err("set_cursor failed: " .. tostring(set_err))
  end
  return ok({ line = line, col = col })
end

local function cmd_exec(params)
  local command = params.command
  if type(command) ~= "string" or command == "" then
    return err("command is required")
  end
  -- Emulation guardrail, mirroring the mock: no shelling out.
  local stripped = vim.trim(command)
  if stripped:sub(1, 1) == "!" or stripped:match("^terminal") or stripped:match("^shell") then
    return err("shell commands are blocked")
  end
  -- Run in the EDITOR window, not the panel: invokes arrive while the
  -- panel has focus, so a bare vim.cmd would act on the panel buffer
  -- (:%s searched the wrong buffer, :set number set the wrong window).
  -- nvim_win_call restores the previous window afterwards.
  local _, win = context.editor_buf()
  if win == nil or not vim.api.nvim_win_is_valid(win) then
    return err("no editor window")
  end
  local ok_cmd, cmd_err = pcall(vim.api.nvim_win_call, win, function()
    vim.cmd(command)
  end)
  if not ok_cmd then
    return err("exec failed: " .. tostring(cmd_err))
  end
  return ok({ command = command })
end

local function cmd_diagnostics(params)
  local bufnr
  if params.buffer ~= nil then
    bufnr = tonumber(params.buffer)
    if bufnr == nil or not vim.api.nvim_buf_is_valid(bufnr) then
      return err("invalid buffer: " .. tostring(params.buffer))
    end
  end
  return ok(context.diagnostics_summary(bufnr))
end

local function cmd_get_context(_params)
  return ok(context.snapshot())
end

-- -- system.run (async) ------------------------------------------------------

local function cmd_system_run(params, timeout_ms, cb)
  local command = params.command
  if type(command) ~= "string" or vim.trim(command) == "" then
    cb(err("command is required"))
    return
  end
  local requested = tonumber(params.timeout_ms) or tonumber(timeout_ms)
  local timeout = DEFAULT_TIMEOUT_MS
  if requested then
    timeout = math.min(math.floor(requested), MAX_TIMEOUT_MS)
    if timeout <= 0 then
      timeout = DEFAULT_TIMEOUT_MS
    end
  end
  local started = vim.uv.hrtime()
  local sys_opts = { text = true, timeout = timeout }
  if type(params.cwd) == "string" and params.cwd ~= "" then
    sys_opts.cwd = params.cwd
  end
  vim.system({ "bash", "-c", command }, sys_opts, function(result)
    local duration_ms = math.floor((vim.uv.hrtime() - started) / 1e6)
    -- vim.system timeout semantics (verified on Neovim 0.13): a process
    -- killed by the timeout reports code 124 with signal 15 (SIGTERM).
    -- A process that kills itself with SIGTERM reports code 0, signal 15,
    -- so the code — not the signal — is the timeout marker. code -1 is
    -- kept as a fallback for other kill paths.
    local timed_out = result.code == 124 or result.code == -1
    local exit_code = result.code
    if result.code == -1 and result.signal and result.signal ~= 0 then
      exit_code = -result.signal
    end
    local stdout, out_cut = clip_output(result.stdout or "")
    local stderr, err_cut = clip_output(result.stderr or "")
    vim.schedule(function()
      cb(ok({
        stdout = stdout,
        stderr = stderr,
        exit_code = exit_code,
        timed_out = timed_out,
        truncated = out_cut or err_cut,
        duration_ms = duration_ms,
      }))
    end)
  end)
end

-- -- file.* commands (synchronous) -------------------------------------------

local function cmd_file_read(params)
  local path = params.path
  if type(path) ~= "string" or path == "" then
    return err("path is required")
  end
  if path:sub(1, 1) ~= "/" then
    return err("path must be an absolute path")
  end
  local offset = tonumber(params.offset) or 0
  local limit = tonumber(params.limit) or MAX_CHUNK_BYTES
  if limit > MAX_CHUNK_BYTES then
    limit = MAX_CHUNK_BYTES
  end
  if offset < 0 or limit <= 0 then
    return err("offset must be >= 0 and limit > 0")
  end
  local f = io.open(path, "rb")
  if not f then
    return err("cannot open file: " .. path)
  end
  local size = f:seek("end")
  f:seek("set", offset)
  -- Read one byte past the limit to detect EOF on procfs/sysfs files,
  -- whose reported size is not the content length.
  local data = f:read(limit + 1) or ""
  f:close()
  local eof = #data <= limit
  data = data:sub(1, limit)
  return ok({
    path = path,
    size = size,
    offset = offset,
    next_offset = offset + #data,
    eof = eof,
    data_b64 = vim.base64.encode(data),
  })
end

-- Per-path staging for chunked writes: path -> accumulated bytes string.
-- A write is staged in memory (chunks are at most 64 KiB each and the
-- whole file is bounded by what the VM sends) and only touches disk on
-- the final chunk, where it is written to a temp file and renamed.
local staging = {}

local function partial_path(path)
  local dir, tail = path:match("^(.*/)([^/]*)$")
  if not dir then
    return "." .. path .. ".muse-partial"
  end
  return dir .. "." .. tail .. ".muse-partial"
end

local function cmd_file_write(params)
  local path = params.path
  if type(path) ~= "string" or path == "" then
    return err("path is required")
  end
  if path:sub(1, 1) ~= "/" then
    return err("path must be an absolute path")
  end
  local offset = tonumber(params.offset) or 0
  local ok_b64, data = pcall(vim.base64.decode, params.data_b64 or "")
  if not ok_b64 or type(data) ~= "string" then
    return err("data_b64 is not valid base64")
  end
  if #data > MAX_CHUNK_BYTES then
    return err("chunk larger than 65536 bytes")
  end
  if offset == 0 then
    if params.create_parents then
      local dir = path:match("^(.*)/[^/]*$")
      if dir and dir ~= "" then
        local ok_mk, mk_err = pcall(vim.fn.mkdir, dir, "p")
        if not ok_mk then
          return err("cannot create parent directories: " .. tostring(mk_err))
        end
      end
    end
    staging[path] = ""
  else
    if staging[path] == nil then
      return err("no write in progress; start at offset 0")
    end
  end
  if offset ~= #staging[path] then
    return err("expected offset " .. #staging[path] .. ", got " .. offset)
  end
  staging[path] = staging[path] .. data
  local written = #staging[path]
  if not params.final then
    return ok({ path = path, bytes_written = written, complete = false })
  end
  local content = staging[path]
  staging[path] = nil
  if type(params.sha256) == "string" and params.sha256 ~= "" then
    local digest = crypto.sha256(content)
    local hex = digest:gsub(".", function(c) return string.format("%02x", c:byte()) end)
    if hex ~= params.sha256:lower() then
      return err("sha256 mismatch; write discarded")
    end
  end
  if vim.fn.filereadable(path) == 1 and params.overwrite == false then
    return err("file exists and overwrite is false")
  end
  local partial = partial_path(path)
  local fd, open_err = vim.uv.fs_open(partial, "w", 384) -- 0600 while staging
  if not fd then
    return err("cannot write partial file: " .. tostring(open_err))
  end
  local _, werr = vim.uv.fs_write(fd, content, -1)
  if werr then
    vim.uv.fs_close(fd)
    vim.uv.fs_unlink(partial)
    return err("cannot write partial file: " .. tostring(werr))
  end
  vim.uv.fs_close(fd)
  -- Keep the replaced file's permission bits; a new file gets 0644 less umask.
  local stat = vim.uv.fs_stat(path)
  local mode
  if stat then
    mode = stat.mode % 512 -- permission bits only (0o777)
  else
    mode = 420 -- 0644
  end
  vim.uv.fs_chmod(partial, mode)
  local renamed, rerr = vim.uv.fs_rename(partial, path)
  if not renamed then
    vim.uv.fs_unlink(partial)
    return err("cannot replace file: " .. tostring(rerr))
  end
  local digest = crypto.sha256(content)
  local hex = digest:gsub(".", function(c) return string.format("%02x", c:byte()) end)
  return ok({ path = path, bytes_written = written, sha256 = hex, complete = true })
end

-- -- device.health (synchronous, best effort) ---------------------------------

local function cmd_device_health(_params)
  local health = {
    version = M.VERSION,
    hostname = vim.uv.os_gethostname(),
  }
  local uptime = read_file_bytes("/proc/uptime")
  if uptime then
    local secs = tonumber(uptime:match("^(%S+)"))
    if secs then
      health.uptime_s = math.floor(secs)
    end
  end
  local load1, load5, load15 = vim.uv.loadavg()
  if load1 then
    health.load = {
      math.floor(load1 * 100 + 0.5) / 100,
      math.floor(load5 * 100 + 0.5) / 100,
      math.floor(load15 * 100 + 0.5) / 100,
    }
  end
  local meminfo = read_file_bytes("/proc/meminfo")
  if meminfo then
    local total = meminfo:match("MemTotal:%s*(%d+)")
    local avail = meminfo:match("MemAvailable:%s*(%d+)")
    if total and avail then
      health.memory_mb = {
        total = math.floor(tonumber(total) / 1024),
        available = math.floor(tonumber(avail) / 1024),
      }
    end
  end
  local fs = vim.uv.fs_statfs("/")
  if fs then
    local bsize = fs.bsize or 4096
    health.disk_gb = {
      total = math.floor(((fs.blocks or 0) * bsize) / 1e9 * 10 + 0.5) / 10,
      free = math.floor(((fs.bavail or 0) * bsize) / 1e9 * 10 + 0.5) / 10,
    }
  end
  local temp = read_file_bytes("/sys/class/thermal/thermal_zone0/temp")
  if temp then
    local milli = tonumber(vim.trim(temp))
    if milli then
      health.temperature_c = milli / 1000
    end
  end
  return ok(health)
end

-- -- dispatch ------------------------------------------------------------------

local SYNC_COMMANDS = {
  ["nvim.list_buffers"] = cmd_list_buffers,
  ["nvim.read_buffer"] = cmd_read_buffer,
  ["nvim.write_buffer"] = cmd_write_buffer,
  ["nvim.open_file"] = cmd_open_file,
  ["nvim.get_cursor"] = cmd_get_cursor,
  ["nvim.set_cursor"] = cmd_set_cursor,
  ["nvim.exec"] = cmd_exec,
  ["nvim.diagnostics"] = cmd_diagnostics,
  ["nvim.get_context"] = cmd_get_context,
  ["file.read"] = cmd_file_read,
  ["file.write"] = cmd_file_write,
  ["device.health"] = cmd_device_health,
}

--- Run a command. cb(result) is always called exactly once, synchronously
--- for the fast commands and asynchronously for system.run. Never raises.
function M.run(command, params, timeout_ms, cb)
  if type(cb) ~= "function" then
    cb = function() end
  end
  params = params or {}
  if type(params) ~= "table" then
    cb(err("params must be a table"))
    return
  end
  if command == "system.run" then
    local ok_run, run_err = pcall(cmd_system_run, params, timeout_ms, cb)
    if not ok_run then
      vim.schedule(function() cb(err("system.run failed: " .. tostring(run_err))) end)
    end
    return
  end
  local handler = SYNC_COMMANDS[command]
  if not handler then
    cb(err("unsupported command: " .. tostring(command)))
    return
  end
  local ok_run, result = pcall(handler, params)
  if not ok_run then
    cb(err(tostring(result)))
    return
  end
  cb(result)
end

-- Exposed for tests: drop all staged (unfinalised) file writes.
function M._clear_staging()
  staging = {}
end

return M
