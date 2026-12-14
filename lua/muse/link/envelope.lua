-- lua/muse/link/envelope.lua
-- Service envelope messages, ported byte-for-byte from the Muse gadget SDK
-- (musegadget/noise/envelope.py).
--
-- Service is a string: "daemon" (0), "sentinel" (1), "vault" (2), "authd" (3).
-- Reset codes are numbers: 0 unspecified, 1 cancelled, 2 timeout,
-- 3 protocol_error, 4 refused_stream, 5 internal, 6 unavailable.
-- stream_id values are int64_t cdata (see proto.lua). Unknown fields are
-- skipped on decode; wrong wire types raise errors.

local proto = require("muse.link.proto")

local M = {}

M.SERVICE_VALUES = { daemon = 0, sentinel = 1, vault = 2, authd = 3 }
M.SERVICE_NAMES = { [0] = "daemon", [1] = "sentinel", [2] = "vault", [3] = "authd" }

M.ResetCode = {
  UNSPECIFIED = 0,
  CODE_UNSPECIFIED = 0,
  CANCELLED = 1,
  TIMEOUT = 2,
  PROTOCOL_ERROR = 3,
  REFUSED_STREAM = 4,
  INTERNAL = 5,
  INTERNAL_ERROR = 5,
  UNAVAILABLE = 6,
  SERVICE_UNAVAILABLE = 6,
}

local function err(msg)
  error("proto: " .. msg, 2)
end

-- Best-effort UTF-8 validation, mirroring Python's str decode. If the utf8
-- library is unavailable the check is skipped.
local function decode_string(raw)
  if utf8 and utf8.len and utf8.len(raw) == nil then
    err("invalid utf-8 string")
  end
  return raw
end

local function coerce_service(service)
  if type(service) == "string" then
    local v = M.SERVICE_VALUES[service]
    if v == nil then
      err("unknown service type")
    end
    return v
  elseif type(service) == "number" then
    if M.SERVICE_NAMES[service] == nil then
      err("unknown service type")
    end
    return service
  end
  err("unknown service type")
end

local function coerce_reset_code(code)
  if type(code) ~= "number" or code ~= math.floor(code) or code < 0 or code > 6 then
    err("unknown reset code")
  end
  return code
end

-- Constructors. Each accepts a table of fields (with defaults) or, for the
-- small types, positional arguments.
function M.Header(key, value)
  if type(key) == "table" then
    return { key = key.key or "", value = key.value or "" }
  end
  return { key = key or "", value = value or "" }
end

function M.ApplicationRequest(t)
  t = t or {}
  return {
    verb = t.verb or "",
    path = t.path or "",
    headers = t.headers or {},
    body = t.body or "",
    end_body = t.end_body or false,
  }
end

function M.ApplicationResponse(t)
  t = t or {}
  return {
    status = t.status or 0,
    headers = t.headers or {},
    body = t.body or "",
    end_body = t.end_body or false,
  }
end

function M.BodyChunk(t, end_body)
  if type(t) == "table" then
    return { data = t.data or "", end_body = t.end_body or false }
  end
  return { data = t or "", end_body = end_body or false }
end

function M.Reset(t, reason)
  if type(t) == "table" then
    return { code = t.code or 0, reason = t.reason or "" }
  end
  return { code = t or 0, reason = reason or "" }
end

local function service_frame_new(t)
  t = t or {}
  return { stream_id = t.stream_id or 0, kind = t.kind, value = t.value }
end

-- A callable table (plain functions cannot hold fields in Lua), so
-- ServiceFrame(t) constructs and ServiceFrame.request/response/... attach.
M.ServiceFrame = setmetatable({}, {
  __call = function(_, t)
    return service_frame_new(t)
  end,
})

function M.ServiceFrame.request(stream_id, request)
  return { stream_id = stream_id or 0, kind = "request", value = request }
end

function M.ServiceFrame.response(stream_id, response)
  return { stream_id = stream_id or 0, kind = "response", value = response }
end

function M.ServiceFrame.body_chunk(stream_id, body_chunk)
  return { stream_id = stream_id or 0, kind = "body_chunk", value = body_chunk }
end

function M.ServiceFrame.reset(stream_id, reset)
  return { stream_id = stream_id or 0, kind = "reset", value = reset }
end

function M.ServiceRequest(t)
  t = t or {}
  return { service = t.service or "daemon", payload = t.payload or "" }
end

function M.ServiceResponse(t)
  t = t or {}
  return { payload = t.payload or "" }
end

function M.encode_header(header)
  local out = {}
  local key = header.key or ""
  local value = header.value or ""
  if key ~= "" then
    out[#out + 1] = proto.string_field(1, key)
  end
  if value ~= "" then
    out[#out + 1] = proto.string_field(2, value)
  end
  return table.concat(out)
end

function M.decode_header(data)
  local key = ""
  local value = ""
  local offset = 1
  while offset <= #data do
    local field_number, wire_type
    field_number, wire_type, offset = proto.read_key(data, offset)
    if field_number == 1 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("Header.key wrong wire type")
      end
      local raw
      raw, offset = proto.read_delimited(data, offset)
      key = decode_string(raw)
    elseif field_number == 2 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("Header.value wrong wire type")
      end
      local raw
      raw, offset = proto.read_delimited(data, offset)
      value = decode_string(raw)
    else
      offset = proto.skip_field(data, offset, wire_type)
    end
  end
  return M.Header(key, value)
end

function M.encode_application_request(request)
  local out = {}
  if (request.verb or "") ~= "" then
    out[#out + 1] = proto.string_field(1, request.verb)
  end
  if (request.path or "") ~= "" then
    out[#out + 1] = proto.string_field(2, request.path)
  end
  for _, header in ipairs(request.headers or {}) do
    out[#out + 1] = proto.delimited_field(3, M.encode_header(header))
  end
  local body = request.body or ""
  if body ~= "" then
    out[#out + 1] = proto.bytes_field(4, body)
  end
  if request.end_body then
    out[#out + 1] = proto.bool_field(5, true)
  end
  return table.concat(out)
end

function M.decode_application_request(data)
  local verb = ""
  local path = ""
  local headers = {}
  local body = ""
  local end_body = false
  local offset = 1
  while offset <= #data do
    local field_number, wire_type
    field_number, wire_type, offset = proto.read_key(data, offset)
    if field_number == 1 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("ApplicationRequest.verb wrong wire type")
      end
      local raw
      raw, offset = proto.read_delimited(data, offset)
      verb = decode_string(raw)
    elseif field_number == 2 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("ApplicationRequest.path wrong wire type")
      end
      local raw
      raw, offset = proto.read_delimited(data, offset)
      path = decode_string(raw)
    elseif field_number == 3 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("ApplicationRequest.headers wrong wire type")
      end
      local raw
      raw, offset = proto.read_delimited(data, offset)
      headers[#headers + 1] = M.decode_header(raw)
    elseif field_number == 4 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("ApplicationRequest.body wrong wire type")
      end
      body, offset = proto.read_delimited(data, offset)
    elseif field_number == 5 then
      if wire_type ~= proto.WIRE_VARINT then
        err("ApplicationRequest.end_body wrong wire type")
      end
      local raw
      raw, offset = proto.read_varint(data, offset)
      end_body = raw ~= 0
    else
      offset = proto.skip_field(data, offset, wire_type)
    end
  end
  return M.ApplicationRequest({
    verb = verb,
    path = path,
    headers = headers,
    body = body,
    end_body = end_body,
  })
end

function M.encode_application_response(response)
  local out = {}
  if (response.status or 0) ~= 0 then
    out[#out + 1] = proto.int32_field(1, response.status)
  end
  for _, header in ipairs(response.headers or {}) do
    out[#out + 1] = proto.delimited_field(2, M.encode_header(header))
  end
  local body = response.body or ""
  if body ~= "" then
    out[#out + 1] = proto.bytes_field(3, body)
  end
  if response.end_body then
    out[#out + 1] = proto.bool_field(4, true)
  end
  return table.concat(out)
end

function M.decode_application_response(data)
  local status = 0
  local headers = {}
  local body = ""
  local end_body = false
  local offset = 1
  while offset <= #data do
    local field_number, wire_type
    field_number, wire_type, offset = proto.read_key(data, offset)
    if field_number == 1 then
      if wire_type ~= proto.WIRE_VARINT then
        err("ApplicationResponse.status wrong wire type")
      end
      local raw
      raw, offset = proto.read_varint(data, offset)
      status = proto.decode_int32(raw)
    elseif field_number == 2 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("ApplicationResponse.headers wrong wire type")
      end
      local raw
      raw, offset = proto.read_delimited(data, offset)
      headers[#headers + 1] = M.decode_header(raw)
    elseif field_number == 3 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("ApplicationResponse.body wrong wire type")
      end
      body, offset = proto.read_delimited(data, offset)
    elseif field_number == 4 then
      if wire_type ~= proto.WIRE_VARINT then
        err("ApplicationResponse.end_body wrong wire type")
      end
      local raw
      raw, offset = proto.read_varint(data, offset)
      end_body = raw ~= 0
    else
      offset = proto.skip_field(data, offset, wire_type)
    end
  end
  return M.ApplicationResponse({
    status = status,
    headers = headers,
    body = body,
    end_body = end_body,
  })
end

function M.encode_body_chunk(chunk)
  local out = {}
  local data = chunk.data or ""
  if data ~= "" then
    out[#out + 1] = proto.bytes_field(1, data)
  end
  if chunk.end_body then
    out[#out + 1] = proto.bool_field(2, true)
  end
  return table.concat(out)
end

function M.decode_body_chunk(data)
  local chunk_data = ""
  local end_body = false
  local offset = 1
  while offset <= #data do
    local field_number, wire_type
    field_number, wire_type, offset = proto.read_key(data, offset)
    if field_number == 1 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("BodyChunk.data wrong wire type")
      end
      chunk_data, offset = proto.read_delimited(data, offset)
    elseif field_number == 2 then
      if wire_type ~= proto.WIRE_VARINT then
        err("BodyChunk.end_body wrong wire type")
      end
      local raw
      raw, offset = proto.read_varint(data, offset)
      end_body = raw ~= 0
    else
      offset = proto.skip_field(data, offset, wire_type)
    end
  end
  return M.BodyChunk(chunk_data, end_body)
end

function M.encode_reset(reset)
  local out = {}
  local code = coerce_reset_code(reset.code or 0)
  if code ~= 0 then
    out[#out + 1] = proto.int32_field(1, code)
  end
  if (reset.reason or "") ~= "" then
    out[#out + 1] = proto.string_field(2, reset.reason)
  end
  return table.concat(out)
end

function M.decode_reset(data)
  local code = 0
  local reason = ""
  local offset = 1
  while offset <= #data do
    local field_number, wire_type
    field_number, wire_type, offset = proto.read_key(data, offset)
    if field_number == 1 then
      if wire_type ~= proto.WIRE_VARINT then
        err("Reset.code wrong wire type")
      end
      local raw
      raw, offset = proto.read_varint(data, offset)
      code = coerce_reset_code(proto.decode_int32(raw))
    elseif field_number == 2 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("Reset.reason wrong wire type")
      end
      local raw
      raw, offset = proto.read_delimited(data, offset)
      reason = decode_string(raw)
    else
      offset = proto.skip_field(data, offset, wire_type)
    end
  end
  return M.Reset(code, reason)
end

function M.encode_service_frame(frame)
  local out = {}
  local stream_id = frame.stream_id or 0
  if stream_id ~= 0 then
    out[#out + 1] = proto.int64_field(1, stream_id)
  end
  local kind = frame.kind
  if kind == nil then
    if frame.value ~= nil then
      err("ServiceFrame value provided without kind")
    end
    return table.concat(out)
  elseif kind == "request" then
    out[#out + 1] = proto.delimited_field(2, M.encode_application_request(frame.value))
  elseif kind == "response" then
    out[#out + 1] = proto.delimited_field(3, M.encode_application_response(frame.value))
  elseif kind == "body_chunk" then
    out[#out + 1] = proto.delimited_field(4, M.encode_body_chunk(frame.value))
  elseif kind == "reset" then
    out[#out + 1] = proto.delimited_field(5, M.encode_reset(frame.value))
  else
    err("unknown ServiceFrame kind")
  end
  return table.concat(out)
end

function M.decode_service_frame(data)
  local stream_id = 0
  local kind = nil
  local value = nil
  local offset = 1
  while offset <= #data do
    local field_number, wire_type
    field_number, wire_type, offset = proto.read_key(data, offset)
    if field_number == 1 then
      if wire_type ~= proto.WIRE_VARINT then
        err("ServiceFrame.stream_id wrong wire type")
      end
      local raw
      raw, offset = proto.read_varint(data, offset)
      stream_id = proto.decode_int64(raw)
    elseif field_number == 2 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("ServiceFrame.request wrong wire type")
      end
      local raw
      raw, offset = proto.read_delimited(data, offset)
      kind = "request"
      value = M.decode_application_request(raw)
    elseif field_number == 3 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("ServiceFrame.response wrong wire type")
      end
      local raw
      raw, offset = proto.read_delimited(data, offset)
      kind = "response"
      value = M.decode_application_response(raw)
    elseif field_number == 4 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("ServiceFrame.body_chunk wrong wire type")
      end
      local raw
      raw, offset = proto.read_delimited(data, offset)
      kind = "body_chunk"
      value = M.decode_body_chunk(raw)
    elseif field_number == 5 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("ServiceFrame.reset wrong wire type")
      end
      local raw
      raw, offset = proto.read_delimited(data, offset)
      kind = "reset"
      value = M.decode_reset(raw)
    else
      offset = proto.skip_field(data, offset, wire_type)
    end
  end
  return M.ServiceFrame({ stream_id = stream_id, kind = kind, value = value })
end

function M.encode_service_request(request)
  local service = coerce_service(request.service or "daemon")
  local out = {}
  if service ~= 0 then
    out[#out + 1] = proto.varint_field(1, service)
  end
  local payload = request.payload or ""
  if payload ~= "" then
    out[#out + 1] = proto.bytes_field(2, payload)
  end
  return table.concat(out)
end

function M.decode_service_request(data)
  local service = "daemon"
  local payload = ""
  local offset = 1
  while offset <= #data do
    local field_number, wire_type
    field_number, wire_type, offset = proto.read_key(data, offset)
    if field_number == 1 then
      if wire_type ~= proto.WIRE_VARINT then
        err("ServiceRequest.service wrong wire type")
      end
      local raw
      raw, offset = proto.read_varint(data, offset)
      service = M.SERVICE_NAMES[coerce_service(tonumber(raw))]
    elseif field_number == 2 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("ServiceRequest.payload wrong wire type")
      end
      payload, offset = proto.read_delimited(data, offset)
    else
      offset = proto.skip_field(data, offset, wire_type)
    end
  end
  return M.ServiceRequest({ service = service, payload = payload })
end

function M.encode_service_response(response)
  local payload = response.payload or ""
  if payload == "" then
    return ""
  end
  return proto.bytes_field(1, payload)
end

function M.decode_service_response(data)
  local payload = ""
  local offset = 1
  while offset <= #data do
    local field_number, wire_type
    field_number, wire_type, offset = proto.read_key(data, offset)
    if field_number == 1 then
      if wire_type ~= proto.WIRE_DELIMITED then
        err("ServiceResponse.payload wrong wire type")
      end
      payload, offset = proto.read_delimited(data, offset)
    else
      offset = proto.skip_field(data, offset, wire_type)
    end
  end
  return M.ServiceResponse({ payload = payload })
end

return M
