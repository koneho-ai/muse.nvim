-- tests/link/test_executor.lua: unit tests for lua/muse/link/executor.lua.
--
-- Run from the repo root:
--   /opt/nvim/bin/nvim --headless -u NONE --noplugin \
--     -c "luafile tests/link/test_executor.lua" -c "qa"
--
-- Exercises the nvim.* commands against a real scratch buffer, system.run
-- (echo + timeout), and file.read/write round-trips in /tmp. Never touches
-- user files. Prints PASS/FAIL per case and exits nonzero on failure.

package.path = package.path .. ";lua/?.lua;lua/?/init.lua"

local executor = require("muse.link.executor")
local crypto = require("muse.link.crypto")

local failures = 0

local function check(name, ok, detail)
  if ok then
    print("PASS " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

-- run() is callback-based; this helper blocks (via vim.wait) until the
-- callback fires, so the async system.run case can be tested inline.
local function run_sync(command, params, timeout_ms)
  local result = nil
  executor.run(command, params, timeout_ms, function(r)
    result = r
  end)
  local ok = vim.wait(30000, function() return result ~= nil end, 50)
  if not ok then
    return { ok = false, error = "callback never fired (timeout in test)" }
  end
  return result
end

-- -- spec shape ---------------------------------------------------------------

do
  local specs = executor.COMMAND_SPECS
  for _, name in ipairs({
    "system.run", "file.read", "file.write", "device.health",
    "nvim.list_buffers", "nvim.read_buffer", "nvim.write_buffer",
    "nvim.open_file", "nvim.get_cursor", "nvim.set_cursor", "nvim.exec",
    "nvim.diagnostics", "nvim.get_context",
  }) do
    local spec = specs[name]
    check("spec exists: " .. name, type(spec) == "table" and type(spec.description) == "string"
      and type(spec.required) == "table" and type(spec.optional) == "table")
  end
  check("write_buffer spec says buffer-only",
    (specs["nvim.write_buffer"].description:find("BUFFER ONLY") ~= nil))
  local encoded = vim.json.encode(specs)
  check("specs are JSON-encodable (for link.register)", encoded ~= nil and #encoded > 0)
end

-- -- scratch buffer for the nvim.* commands ------------------------------------

local buf = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "alpha", "beta", "gamma" })
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_name(buf, "/tmp/muse-executor-test.txt")

do
  local r = run_sync("nvim.list_buffers", {})
  local found = false
  if r.ok then
    for _, b in ipairs(r.payload.buffers or {}) do
      if b.id == buf and b.lines == 3 and b.current == true then
        found = true
      end
    end
  end
  check("list_buffers finds the scratch buffer (current, 3 lines)", found, vim.inspect(r))
end

do
  local r = run_sync("nvim.read_buffer", {})
  check("read_buffer defaults to editor buffer",
    r.ok and r.payload.id == buf and r.payload.lines[2] == "beta", vim.inspect(r))
  local r2 = run_sync("nvim.read_buffer", { buffer = buf, start = 1, ["end"] = 2 })
  check("read_buffer range works",
    r2.ok and #r2.payload.lines == 1 and r2.payload.lines[1] == "beta", vim.inspect(r2))
end

do
  local r = run_sync("nvim.write_buffer", { lines = { "delta" } })
  check("write_buffer appends by default",
    r.ok and r.payload.lines_written == 1, vim.inspect(r))
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  check("append landed at end", lines[4] == "delta", table.concat(lines, "|"))
  local r2 = run_sync("nvim.write_buffer", { lines = { "BETA" }, start = 1, ["end"] = 2 })
  check("write_buffer range replace works", r2.ok and r2.payload.lines_written == 1, vim.inspect(r2))
  local lines2 = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  check("replace landed in place", lines2[2] == "BETA", table.concat(lines2, "|"))
  check("buffer still un-written (no :w)", vim.bo[buf].modified == true)
end

do
  local r = run_sync("nvim.get_cursor", {})
  check("get_cursor returns line/col/file",
    r.ok and r.payload.line == 1 and r.payload.file:find("muse%-executor%-test") ~= nil,
    vim.inspect(r))
  local r2 = run_sync("nvim.set_cursor", { line = 2, col = 1 })
  check("set_cursor moves", r2.ok and r2.payload.line == 2 and r2.payload.col == 1, vim.inspect(r2))
  local r3 = run_sync("nvim.get_cursor", {})
  check("get_cursor reflects the move", r3.ok and r3.payload.line == 2 and r3.payload.col == 1, vim.inspect(r3))
  local r4 = run_sync("nvim.set_cursor", { line = 9999 })
  check("set_cursor out of range errors", r4.ok == false, vim.inspect(r4))
end

do
  local r = run_sync("nvim.exec", { command = "let g:muse_exec_test = 42" })
  check("exec runs an editor command", r.ok and vim.g.muse_exec_test == 42, vim.inspect(r))
  local r2 = run_sync("nvim.exec", { command = "!echo hi" })
  check("exec blocks shell commands", r2.ok == false, vim.inspect(r2))
  local r3 = run_sync("nvim.exec", { command = "terminal" })
  check("exec blocks terminal", r3.ok == false, vim.inspect(r3))
end

do
  -- exec must act on the EDITOR window, not the focused (panel-like) one:
  -- open a second window holding a muse:// panel buffer (like the real
  -- panel), focus it, then :%s. editor_buf() skips muse:// buffers, so
  -- the editor buffer is the target. (A plain second buffer would sort
  -- first in nvim_list_wins and be picked as "editor" — that is why the
  -- other window must be a panel buffer.)
  -- Buffer is {"alpha", "BETA", "gamma", "delta"} at this point.
  local panel_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(panel_buf, 0, -1, false, { "gamma" })
  vim.api.nvim_buf_set_name(panel_buf, "muse://chat")
  vim.cmd("split")
  vim.api.nvim_set_current_buf(panel_buf)
  local r = run_sync("nvim.exec", { command = "%s/gamma/GAMMA/g" })
  local editor_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local panel_lines = vim.api.nvim_buf_get_lines(panel_buf, 0, -1, false)
  check("exec :%s acts on the editor buffer, not the focused panel window",
    r.ok and editor_lines[3] == "GAMMA" and panel_lines[1] == "gamma",
    vim.inspect(r) .. " editor=" .. table.concat(editor_lines, "|")
      .. " panel=" .. table.concat(panel_lines, "|"))
end

do
  local ns = vim.api.nvim_create_namespace("muse_executor_test")
  vim.diagnostic.set(ns, buf, {
    { lnum = 0, col = 0, severity = vim.diagnostic.severity.ERROR, message = "boom" },
    { lnum = 1, col = 0, severity = vim.diagnostic.severity.WARN, message = "careful" },
  })
  local r = run_sync("nvim.diagnostics", { buffer = buf })
  check("diagnostics counts + items",
    r.ok and r.payload.counts.error == 1 and r.payload.counts.warn == 1
      and #r.payload.items == 2 and r.payload.items[1].message == "boom",
    vim.inspect(r))
  vim.diagnostic.reset(ns, buf)
end

do
  local r = run_sync("nvim.get_context", {})
  check("get_context returns a snapshot table",
    r.ok and type(r.payload.cwd) == "string" and type(r.payload.buffers) == "table",
    vim.inspect(r))
end

do
  local r = run_sync("nvim.open_file", { path = "/tmp/muse-executor-open.txt", line = 1 })
  check("open_file opens in the editor window",
    r.ok and r.payload.name == "/tmp/muse-executor-open.txt", vim.inspect(r))
  check("open_file switched the editor buffer",
    vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf()):find("muse%-executor%-open") ~= nil)
  vim.api.nvim_set_current_buf(buf) -- back to the scratch buffer
end

do
  local r = run_sync("nvim.nope", {})
  check("unknown command errors", r.ok == false and r.error:find("unsupported") ~= nil, vim.inspect(r))
end

-- -- system.run ------------------------------------------------------------------

do
  local r = run_sync("system.run", { command = "echo hello" })
  check("system.run echo",
    r.ok and r.payload.stdout == "hello\n" and r.payload.exit_code == 0
      and r.payload.timed_out == false,
    vim.inspect(r))
  local r2 = run_sync("system.run", { command = "echo out; echo err >&2; exit 3" })
  check("system.run captures stderr + exit code",
    r2.ok and r2.payload.stdout == "out\n" and r2.payload.stderr == "err\n"
      and r2.payload.exit_code == 3,
    vim.inspect(r2))
  local r3 = run_sync("system.run", { command = "sleep 5" }, 300)
  check("system.run timeout kills the command",
    r3.ok and r3.payload.timed_out == true, vim.inspect(r3))
  local r4 = run_sync("system.run", {})
  check("system.run without command errors", r4.ok == false, vim.inspect(r4))
end

-- -- file.read / file.write -------------------------------------------------------

local tmp_path = "/tmp/muse-executor-roundtrip.txt"

do
  local data = "hello file world\nsecond line\n"
  local b64 = vim.base64.encode(data)
  local sha = crypto.sha256(data):gsub(".", function(c) return string.format("%02x", c:byte()) end)
  local r1 = run_sync("file.write", { path = tmp_path, data_b64 = vim.base64.encode("hello ") })
  check("file.write first chunk stages",
    r1.ok and r1.payload.bytes_written == 6 and r1.payload.complete == false, vim.inspect(r1))
  local r2 = run_sync("file.write", {
    path = tmp_path, data_b64 = vim.base64.encode("file world\nsecond line\n"),
    offset = 6, final = true, sha256 = sha, overwrite = true,
  })
  check("file.write final chunk commits with sha256",
    r2.ok and r2.payload.bytes_written == #data and r2.payload.complete == true, vim.inspect(r2))
  local r3 = run_sync("file.read", { path = tmp_path })
  check("file.read round-trips the written file",
    r3.ok and vim.base64.decode(r3.payload.data_b64) == data and r3.payload.eof == true,
    vim.inspect(r3))
  local r4 = run_sync("file.read", { path = tmp_path, offset = 6, limit = 4 })
  check("file.read offset+limit",
    r4.ok and vim.base64.decode(r4.payload.data_b64) == "file" and r4.payload.next_offset == 10
      and r4.payload.eof == false,
    vim.inspect(r4))
end

do
  local data = "second version"
  local bad_sha = string.rep("0", 64)
  run_sync("file.write", { path = tmp_path, data_b64 = vim.base64.encode(data) })
  local r = run_sync("file.write", {
    path = tmp_path, data_b64 = "", offset = #data, final = true, sha256 = bad_sha,
  })
  check("file.write rejects a sha256 mismatch", r.ok == false, vim.inspect(r))
  local after = vim.fn.readfile(tmp_path)
  check("mismatched write leaves the old file intact",
    table.concat(after, "\n") == "hello file world\nsecond line", vim.inspect(after))
end

do
  local r = run_sync("file.write", {
    path = tmp_path, data_b64 = vim.base64.encode("x"), final = true, overwrite = false,
  })
  check("file.write respects overwrite=false", r.ok == false, vim.inspect(r))
  local r2 = run_sync("file.read", { path = "/tmp/muse-executor-does-not-exist.txt" })
  check("file.read on a missing file errors", r2.ok == false, vim.inspect(r2))
  local r3 = run_sync("file.read", { path = "relative/path.txt" })
  check("file.read rejects a relative path", r3.ok == false, vim.inspect(r3))
  local r4 = run_sync("file.write", { path = tmp_path, data_b64 = vim.base64.encode("x"), offset = 5 })
  check("file.write without offset 0 first errors", r4.ok == false, vim.inspect(r4))
end

-- -- device.health ------------------------------------------------------------------

do
  local r = run_sync("device.health", {})
  check("device.health returns version + hostname",
    r.ok and r.payload.version == "0.1.0" and type(r.payload.hostname) == "string"
      and r.payload.hostname ~= "",
    vim.inspect(r))
  check("device.health has uptime/load/memory/disk",
    r.ok and type(r.payload.uptime_s) == "number" and type(r.payload.load) == "table"
      and type(r.payload.memory_mb) == "table" and type(r.payload.disk_gb) == "table",
    vim.inspect(r))
end

vim.fn.delete(tmp_path)
vim.fn.delete("/tmp/muse-executor-open.txt")
executor._clear_staging()

if failures > 0 then
  print("test_executor: " .. failures .. " FAILURES")
  os.exit(1)
else
  print("test_executor: all PASS")
  os.exit(0)
end
