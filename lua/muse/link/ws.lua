-- muse.link.ws: a minimal WebSocket client over libcurl (FFI).
--
-- The curl CLI cannot hold a WebSocket session, so this module drives
-- libcurl directly through LuaJIT FFI. It implements the documented
-- libcurl WebSocket flow:
--
--   curl_easy_init -> set URL, headers, User-Agent, HTTP/1.1,
--   CURLOPT_CONNECT_ONLY = 2 (connect-only + websocket mode) ->
--   curl_easy_perform (TLS handshake + HTTP Upgrade) -> curl_ws_send /
--   curl_ws_recv for frames.
--
-- LIBCURL BUILD NOTE (2026-12-14): the system libcurl 8.5.0
-- (Ubuntu 8.5.0-2ubuntu10.16, both the OpenSSL and GnuTLS flavours) was
-- built WITHOUT USE_WEBSOCKETS: `curl -V` lists no ws/wss protocols,
-- ws:// URLs fail with CURLE_UNSUPPORTED_PROTOCOL, and the exported
-- curl_ws_send/curl_ws_recv are stubs returning CURLE_NOT_BUILT_IN.
-- The mere presence of the symbols does NOT mean WebSocket works.
-- This module therefore loads a workspace-local libcurl built from the
-- official 8.5.0 tarball with --enable-websockets --with-openssl, at
-- <repo>/.deps/curl/lib/libcurl.so.4 (built by tools/build-libcurl-ws.sh,
-- reproducible from https://curl.se/download/curl-8.5.0.tar.gz). If that
-- file is absent it falls back to the system libcurl, and connect() fails
-- fast with a clear error when the loaded library has no ws protocol
-- (checked via curl_version_info at load time).
--
-- Polling model: every call is synchronous. The caller drives the client
-- from a vim.uv timer: it calls :recv(timeout_ms) on each tick and treats
-- a "timeout" return as "no data yet", not an error. :recv never blocks
-- longer than its timeout_ms argument (verified empirically, see below).
--
-- Timeout finding (2026-12-14, local libcurl 8.5.0, verified against a
-- server that sends nothing AND against libcurl's own docs
-- docs/libcurl/curl_ws_recv.3): curl_ws_recv does NOT block and does NOT
-- honour CURLOPT_TIMEOUT_MS. It returns CURLE_AGAIN immediately when no
-- data is available ("Instead of blocking, the function returns
-- CURLE_AGAIN. The correct behavior is then to wait for the socket to
-- signal readability before calling this function again."). The first
-- probe returned in 0.1 ms. So :recv(timeout_ms) implements the wait
-- itself with vim.wait(): it retries curl_ws_recv every 10 ms until a
-- complete message arrives, an error/close arrives, or the deadline
-- passes. vim.wait keeps processing editor events while waiting, so the
-- editor never freezes; a recv(200) against a silent server returns
-- nil, "timeout" after ~200 ms. Partial messages are kept on the client
-- and completed by the next :recv call.
--
-- Only binary frames are returned to the caller. Text frames are ignored
-- (the Muse link protocol is binary-only), ping frames are answered by
-- libcurl itself and skipped here, pong frames are skipped.
--
-- Never log or return credential values: headers are caller-supplied and
-- are never echoed in error strings.

local ffi = require("ffi")

local M = {}

ffi.cdef[[
typedef long curl_off_t;
typedef int CURLcode;

typedef void CURL;
typedef struct curl_slist curl_slist;

struct curl_ws_frame {
  int age;
  int flags;
  curl_off_t offset;
  curl_off_t bytesleft;
  size_t len;
};

typedef struct {
  int age;
  const char *version;
  unsigned int version_num;
  const char *host;
  int features;
  const char *ssl_version;
  long ssl_version_num;
  const char *libz_version;
  const char * const *protocols;
  const char *ares;
  int ares_num;
  const char *libidn;
  long iconv_ver_num;
  const char *libssh_version;
  unsigned int brotli_ver_num;
  const char *brotli_version;
  unsigned int nghttp2_ver_num;
  const char *nghttp2_version;
  const char *quic_version;
  const char *cainfo;
  const char *capath;
  unsigned int zstd_ver_num;
  const char *zstd_version;
  const char *hyper_version;
  const char *gsasl_version;
  const char * const *feature_names;
} curl_version_info_data;

curl_version_info_data *curl_version_info(int age);

CURL *curl_easy_init(void);
int curl_easy_setopt(void *curl, int option, ...);
int curl_easy_perform(void *curl);
void curl_easy_cleanup(void *curl);
int curl_easy_getinfo(void *curl, int info, ...);
curl_slist *curl_slist_append(curl_slist *list, const char *data);
void curl_slist_free_all(curl_slist *list);
const char *curl_easy_strerror(int errornum);
int curl_ws_send(void *curl, const void *buffer, size_t buflen,
                 size_t *sent, curl_off_t fragsize, unsigned int flags);
int curl_ws_recv(void *curl, void *buffer, size_t buflen, size_t *recv,
                 const struct curl_ws_frame **metap);
const struct curl_ws_frame *curl_ws_meta(void *curl);
]]

-- Resolve the libcurl to load: the repo-local build with WebSocket support
-- first (<repo>/.deps/curl/lib/libcurl.so.4, resolved from this file),
-- then the system library. A missing local build falls back silently;
-- connect() reports clearly if the loaded library cannot do ws://.
local function file_exists(path)
  local f = io.open(path, "rb")
  if f then
    f:close()
    return true
  end
  return false
end

local function local_libcurl_path()
  local src = debug.getinfo(1, "S").source:gsub("^@", "")
  if src:sub(1, 1) ~= "/" then
    -- Relative chunkname (vim.loader reports the path as loaded, e.g.
    -- "lua/muse/link/ws.lua"). Resolve it to an absolute path: prefer
    -- the runtime path (correct when loaded as a plugin from any cwd),
    -- fall back to the process cwd (correct for the headless tests,
    -- which run from the repo root).
    local abs = nil
    if vim and vim.api and vim.api.nvim_get_runtime_file then
      local found = vim.api.nvim_get_runtime_file("lua/muse/link/ws.lua", false)
      if found and found[1] then
        abs = found[1]
      end
    end
    if not abs and vim and vim.fn then
      abs = vim.fn.getcwd() .. "/" .. src
    end
    if not abs then
      return nil
    end
    src = abs
  end
  -- .../lua/muse/link/ws.lua -> repo root is three levels up.
  local dir = src:match("^(.*)/[^/]*$")
  if not dir then
    return nil
  end
  for _ = 1, 3 do
    dir = dir:match("^(.*)/[^/]*$") or ""
  end
  local candidate = dir .. "/.deps/curl/lib/libcurl.so.4"
  if file_exists(candidate) then
    return candidate
  end
  return nil
end

local libcurl_path = local_libcurl_path() or "libcurl.so.4"
local curl = ffi.load(libcurl_path)
M.libcurl_path = libcurl_path

-- Capability check: is "ws" in the loaded library's protocol list?
-- The system libcurl exports curl_ws_* symbols but stubs them out, so
-- symbol presence alone proves nothing; the protocol list is the truth.
local function has_ws_protocol()
  local info = curl.curl_version_info(3)
  if info == nil then
    return false
  end
  local protos = info.protocols
  if protos == nil then
    return false
  end
  local i = 0
  while protos[i] ~= nil do
    if ffi.string(protos[i]) == "ws" then
      return true
    end
    i = i + 1
  end
  return false
end

M.ws_supported = has_ws_protocol()


-- curl option numbers (libcurl 8.5.0, curl/curl.h).
local OPT = {
  URL = 10002, -- CURLOPT_URL (string)
  HTTPHEADER = 10023, -- CURLOPT_HTTPHEADER (slist*)
  USERAGENT = 10018, -- CURLOPT_USERAGENT (string)
  CONNECT_ONLY = 141, -- CURLOPT_CONNECT_ONLY (long)
  TIMEOUT_MS = 155, -- CURLOPT_TIMEOUT_MS (long)
  VERBOSE = 41, -- CURLOPT_VERBOSE (long)
  SSL_VERIFYPEER = 64, -- CURLOPT_SSL_VERIFYPEER (long)
  SSL_VERIFYHOST = 81, -- CURLOPT_SSL_VERIFYHOST (long)
  NOSIGNAL = 99, -- CURLOPT_NOSIGNAL (long)
  HTTP_VERSION = 84, -- CURLOPT_HTTP_VERSION (long)
}
local INFO = {
  RESPONSE_CODE = 0x200002, -- CURLINFO_RESPONSE_CODE (long*)
}
local HTTP_VERSION_1_1 = 2 -- CURL_HTTP_VERSION_1_1; the Upgrade needs 1.1

-- WebSocket frame flags (curl/curl.h).
local WS = {
  TEXT = 1,
  BINARY = 2,
  CONT = 4,
  CLOSE = 8,
  PING = 16,
  PONG = 32,
}

-- CURLcode values.
local CURLE_OK = 0
local CURLE_OPERATION_TIMEDOUT = 28
local CURLE_AGAIN = 81
local CURLE_GOT_NOTHING = 8 -- peer closed the connection (EOF)

local RECV_BUF_SIZE = 65536 -- 64 KiB; large messages arrive in chunks

-- A non-nil empty buffer for zero-length frames (ping/close). Passing Lua
-- nil through a vararg FFI call is not a reliable NULL.
M._empty = ffi.new("char[1]")

local function strerror(code)
  local msg = curl.curl_easy_strerror(code)
  if msg == nil then
    return "curl error " .. tostring(code)
  end
  return ffi.string(msg)
end

local function setopt_long(handle, option, value)
  return curl.curl_easy_setopt(handle, option, ffi.new("long", value))
end

local function setopt_str(handle, option, value)
  return curl.curl_easy_setopt(handle, option, value)
end

local function setopt_ptr(handle, option, value)
  return curl.curl_easy_setopt(handle, option, value)
end

local function response_code(handle)
  local code = ffi.new("long[1]")
  if curl.curl_easy_getinfo(handle, INFO.RESPONSE_CODE, code) == CURLE_OK then
    return tonumber(code[0])
  end
  return nil
end

--- Connect a WebSocket.
--- @param url string ws:// or wss:// URL (query string included by caller)
--- @param opts table|nil { headers: {"Key: value", ...}, user_agent: string,
---   timeout_ms: number (default 20000), verbose: boolean (default false) }
--- @return table|nil client, string|nil err, number|nil http_status
function M.connect(url, opts)
  if not M.ws_supported then
    return nil,
      "loaded libcurl (" .. libcurl_path .. ") has no WebSocket support; "
        .. "build the repo-local one with tools/build-libcurl-ws.sh"
  end
  opts = opts or {}
  local timeout_ms = opts.timeout_ms or 20000

  local handle = curl.curl_easy_init()
  if handle == nil then
    return nil, "curl_easy_init failed"
  end

  local slist = nil
  local function fail(err, status)
    if slist ~= nil then
      curl.curl_slist_free_all(slist)
    end
    curl.curl_easy_cleanup(handle)
    return nil, err, status
  end

  for _, header in ipairs(opts.headers or {}) do
    slist = curl.curl_slist_append(slist, header)
    if slist == nil then
      return fail("curl_slist_append failed")
    end
  end

  local rc
  rc = setopt_str(handle, OPT.URL, url)
  if rc ~= CURLE_OK then return fail("setopt URL: " .. strerror(rc)) end
  if slist ~= nil then
    rc = setopt_ptr(handle, OPT.HTTPHEADER, slist)
    if rc ~= CURLE_OK then return fail("setopt HTTPHEADER: " .. strerror(rc)) end
  end
  if opts.user_agent then
    rc = setopt_str(handle, OPT.USERAGENT, opts.user_agent)
    if rc ~= CURLE_OK then return fail("setopt USERAGENT: " .. strerror(rc)) end
  end
  rc = setopt_long(handle, OPT.HTTP_VERSION, HTTP_VERSION_1_1)
  if rc ~= CURLE_OK then return fail("setopt HTTP_VERSION: " .. strerror(rc)) end
  -- 2 = connect-only AND websocket mode: perform() returns after the
  -- HTTP Upgrade instead of transferring a body.
  rc = setopt_long(handle, OPT.CONNECT_ONLY, 2)
  if rc ~= CURLE_OK then return fail("setopt CONNECT_ONLY: " .. strerror(rc)) end
  rc = setopt_long(handle, OPT.TIMEOUT_MS, timeout_ms)
  if rc ~= CURLE_OK then return fail("setopt TIMEOUT_MS: " .. strerror(rc)) end
  -- NOTE: this timeout bounds the connect/upgrade perform() only.
  -- curl_ws_recv ignores it (see the timeout finding in the header);
  -- :recv implements its own deadline with vim.wait().
  rc = setopt_long(handle, OPT.NOSIGNAL, 1)
  if rc ~= CURLE_OK then return fail("setopt NOSIGNAL: " .. strerror(rc)) end
  if opts.verbose then
    rc = setopt_long(handle, OPT.VERBOSE, 1)
    if rc ~= CURLE_OK then return fail("setopt VERBOSE: " .. strerror(rc)) end
  end

  rc = curl.curl_easy_perform(handle)
  local status = response_code(handle)
  if rc ~= CURLE_OK then
    if status and status ~= 0 then
      return fail(
        string.format("websocket upgrade failed: HTTP %d (%s)", status, strerror(rc)),
        status
      )
    end
    return fail("websocket connect failed: " .. strerror(rc), status)
  end
  if status and status ~= 101 then
    -- perform() succeeded but the server did not switch protocols.
    return fail(
      string.format("websocket upgrade failed: HTTP %d (expected 101)", status),
      status
    )
  end

  local client = {
    _handle = handle,
    _slist = slist,
    _open = true,
    _buf = ffi.new("char[?]", RECV_BUF_SIZE),
    _rx_chunks = {}, -- fragments of a message still being reassembled
    _rx_first_flags = nil,
  }

  --- Send a complete message as one binary frame.
  --- @param data string
  --- @return boolean|nil ok, string|nil err
  function client:send(data)
    if not self._open then
      return nil, "websocket closed"
    end
    local total = #data
    local sent_total = 0
    local again = 0
    while sent_total < total do
      local sent = ffi.new("size_t[1]")
      -- Pass the unsent tail: ffi.string pointer arithmetic via char*.
      local chunk = ffi.cast("const char *", data) + sent_total
      local code = curl.curl_ws_send(
        self._handle, chunk, total - sent_total, sent, 0, WS.BINARY
      )
      if code == CURLE_OK then
        again = 0
        sent_total = sent_total + tonumber(sent[0])
      elseif code == CURLE_AGAIN then
        -- Blocking socket: should not happen, but never spin forever.
        again = again + 1
        if again > 1000 then
          return nil, "websocket send would block"
        end
      else
        return nil, "websocket send failed: " .. strerror(code)
      end
    end
    return true
  end

  --- Receive one complete message.
  ---
  --- Blocks at most timeout_ms (default 1000). curl_ws_recv itself is
  --- non-blocking, so the wait is done here with vim.wait() polling the
  --- socket every 10 ms; editor events keep being processed while
  --- waiting. Returns nil, "timeout" when nothing arrived in time (not
  --- an error), nil, "closed" on a close frame or a dead connection.
  --- A message that arrives in fragments is reassembled; a partial
  --- message interrupted by the deadline is kept and completed by the
  --- next :recv call.
  --- @param timeout_ms number
  --- @return string|nil data, string|nil err
  function client:recv(timeout_ms)
    if not self._open then
      return nil, "closed"
    end
    timeout_ms = timeout_ms or 1000
    local result, rerr, done = nil, nil, false
    local function try()
      if done then
        return true
      end
      local d, e = self:_drain()
      if d ~= nil then
        result, done = d, true
        return true
      end
      if e ~= "timeout" then
        rerr, done = e, true
        return true
      end
      return false
    end
    if try() then
      return result, rerr
    end
    if timeout_ms > 0 then
      vim.wait(timeout_ms, try, 10)
    end
    if done then
      return result, rerr
    end
    return nil, "timeout"
  end

  --- Non-blocking drain: pull whatever complete message is already
  --- available (or already partially accumulated) from libcurl.
  --- Returns data on a complete binary message, nil, "timeout" when no
  --- more data is available right now, nil, "closed" on close/EOF, or
  --- nil, <error> on failure. Never blocks.
  --- @return string|nil data, string|nil err
  function client:_drain()
    local chunks = self._rx_chunks
    local first_flags = self._rx_first_flags
    while true do
      local got = ffi.new("size_t[1]")
      local meta = ffi.new("const struct curl_ws_frame *[1]")
      local code = curl.curl_ws_recv(
        self._handle, self._buf, RECV_BUF_SIZE, got, meta
      )
      if code == CURLE_OPERATION_TIMEDOUT or code == CURLE_AGAIN then
        -- No (more) data available right now.
        return nil, "timeout"
      end
      if code == CURLE_GOT_NOTHING then
        self._rx_chunks = {}
        self._rx_first_flags = nil
        return nil, "closed"
      end
      if code ~= CURLE_OK then
        self._rx_chunks = {}
        self._rx_first_flags = nil
        return nil, "websocket recv failed: " .. strerror(code)
      end
      local m = meta[0]
      local flags = 0
      local bytesleft = 0
      if m ~= nil then
        flags = tonumber(m.flags)
        bytesleft = tonumber(m.bytesleft)
      end
      if first_flags == nil then
        first_flags = flags
        self._rx_first_flags = flags
      end
      local n = tonumber(got[0])
      if n > 0 then
        chunks[#chunks + 1] = ffi.string(self._buf, n)
      end
      -- libcurl answers ping frames itself; the ping frame delivered here
      -- carries no payload for the caller. Same for pong.
      if bit.band(flags, WS.CLOSE) ~= 0 then
        self._rx_chunks = {}
        self._rx_first_flags = nil
        return nil, "closed"
      end
      local more = bit.band(flags, WS.CONT) ~= 0 or bytesleft > 0
      if not more then
        self._rx_chunks = {}
        self._rx_first_flags = nil
        if bit.band(first_flags, WS.BINARY) ~= 0 then
          return table.concat(chunks)
        end
        -- Text frame (ignored: the link protocol is binary-only), ping or
        -- pong: discard and keep draining what is already buffered.
        chunks = {}
        self._rx_chunks = chunks
        first_flags = nil
      end
    end
  end

  --- Send an empty ping frame (libcurl answers the peer's pings itself;
  --- this is for our own keepalive, mirroring the 20 s ping interval).
  --- @return boolean|nil ok, string|nil err
  function client:ping()
    if not self._open then
      return nil, "websocket closed"
    end
    local sent = ffi.new("size_t[1]")
    local code = curl.curl_ws_send(self._handle, M._empty, 0, sent, 0, WS.PING)
    if code ~= CURLE_OK then
      return nil, "websocket ping failed: " .. strerror(code)
    end
    return true
  end

  --- Close the connection. Idempotent: safe to call twice.
  function client:close()
    if not self._open then
      return
    end
    self._open = false
    self._rx_chunks = {}
    self._rx_first_flags = nil
    -- Best-effort close frame; ignore failure (the peer may be gone).
    pcall(function()
      setopt_long(self._handle, OPT.TIMEOUT_MS, 1000)
      local sent = ffi.new("size_t[1]")
      curl.curl_ws_send(self._handle, M._empty, 0, sent, 0, WS.CLOSE)
    end)
    curl.curl_easy_cleanup(self._handle)
    if self._slist ~= nil then
      curl.curl_slist_free_all(self._slist)
      self._slist = nil
    end
    self._handle = nil
  end

  --- @return boolean
  function client:is_open()
    return self._open == true
  end

  return client
end

return M
