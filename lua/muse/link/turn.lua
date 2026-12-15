-- muse.link.turn: follow one request to Muse through its chat events.
--
-- A simplified port of the SDK's muse_turn.py MuseTurn for the MAIN chat:
-- owns_chat=false, no replay scope, no dedicated side chat, no follow-ups.
--
-- Create a Turn before sending the request, feed it every event from
-- LinkSession.subscribe_chat, and acknowledge it with the send_chat
-- response. It returns plain tables for this request only:
--   {type="status", activity_code=..., activity_text=...}
--   {type="reply", message_id=..., text=..., streamed=..., done=..., bound=...}
--   {type="task_finished"}
--
-- Events arriving before the acknowledgement are held (max 64 events /
-- 64 KiB text) and returned by :acknowledge. Events on another session_id
-- are dropped; when session_id is nil it is learned from the ack.
-- Monotonic time comes from vim.uv.hrtime(); pass opts.now_fn to inject a
-- fake clock in tests.

local M = {}

local ACTIVITY_CODES = {
  working = true, responding = true, idle = true, online = true,
  thinking = true, researching = true, planning = true, listening = true,
  speaking = true, processing = true, generating = true, executing = true,
}
local TERMINAL_TASK_STATUSES = {
  completed = true, failed = true, errored = true, cancelled = true, canceled = true,
}
local STATUS_EVENTS = { ["agent.status"] = true, ["task.status"] = true }
local MESSAGE_EVENTS = {
  ["delta.message_start"] = true, ["delta.text_append"] = true,
  ["delta.message_done"] = true, ["message.assistant"] = true,
}
local MAX_PENDING_EVENTS = 64
local MAX_TEXT_BYTES = 64 * 1024
local MAX_MESSAGES = 32
local MAX_IGNORED_MESSAGES = 256
local REPLY_QUIET_S = 3.0
local EMPTY_REPLY_GRACE_S = 1.0

-- C0/C1 controls except tab and newline, so reply text cannot drive a
-- terminal. UTF-8 aware: a byte-wise pattern over \127-\159 also eats
-- the continuation bytes of multibyte characters (em dash is
-- E2 80 94, both continuation bytes in that range), leaving a lone
-- lead byte the panel renders as "<e2>" — seen in the demo video
-- 2026-12-15. Valid multibyte sequences pass through whole; stray
-- continuation/C1 bytes are dropped.
local function strip_controls(text)
  local out, i, n = {}, 1, #text
  while i <= n do
    local b = text:byte(i)
    if b < 128 then
      if b == 9 or b == 10 or (b >= 32 and b ~= 127) then
        out[#out + 1] = text:sub(i, i)
      end
      i = i + 1
    else
      local len = (b >= 194 and b <= 223 and 2)
        or (b >= 224 and b <= 239 and 3)
        or (b >= 240 and b <= 244 and 4) or 0
      local valid = len > 0 and i + len - 1 <= n
      if valid then
        for j = i + 1, i + len - 1 do
          local cb = text:byte(j)
          if cb < 128 or cb > 191 then valid = false break end
        end
      end
      if valid then
        out[#out + 1] = text:sub(i, i + len - 1)
        i = i + len
      else
        i = i + 1
      end
    end
  end
  return table.concat(out)
end

local function transcript_text(value, message_id)
  if type(value) == "string" then
    return value
  end
  if type(value) ~= "table" then
    return ""
  end
  local messages = value.messages
  if type(messages) ~= "table" then
    return ""
  end
  local assistants = {}
  for _, message in ipairs(messages) do
    if type(message) == "table" and message.role == "assistant" then
      if message_id == nil or message.id == message_id then
        assistants[#assistants + 1] = message
      end
    end
  end
  if #assistants == 0 then
    return ""
  end
  local content = assistants[#assistants].content
  if type(content) ~= "table" then
    return ""
  end
  local texts = {}
  for _, item in ipairs(content) do
    if type(item) == "table" and item.type == "text" and type(item.text) == "string" then
      texts[#texts + 1] = item.text
    end
  end
  return table.concat(texts, "\n")
end

local function acknowledged_message_ids(response)
  local result = response.result or response
  if type(result) ~= "table" then
    error("turn: invalid chat acknowledgement", 0)
  end
  local ids = {}
  for _, key in ipairs({ "message_id", "reply_to_message_id" }) do
    local value = result[key]
    if type(value) == "string" and value ~= "" then
      ids[value] = true
    end
  end
  if next(ids) == nil then
    error("turn: chat acknowledgement omitted the user message ID", 0)
  end
  return ids, result
end

local Turn = {}
Turn.__index = Turn

--- new(session_id?, opts?) — opts.now_fn injects a clock (tests).
function M.new(session_id, opts)
  opts = opts or {}
  local now_fn = opts.now_fn
  if not now_fn then
    now_fn = function() return vim.uv.hrtime() / 1e9 end
  end
  local self = setmetatable({
    session_id = session_id,
    acknowledged = false,
    busy = false,
    task_finished = false,
    activity_code = nil,
    last_activity = now_fn(),
    _now = now_fn,
    _user_ids = {},
    _replies = {}, -- message_id -> reply table (arrival order kept in _reply_order)
    _reply_order = {},
    _pending = {},
    _pending_text_bytes = 0,
    _ignored_messages = {}, -- message_id -> true (insertion-ordered via _ignored_order)
    _ignored_order = {},
  }, Turn)
  return self
end

--- Read-only view of the replies bound to this request, in arrival order.
function Turn:replies()
  local out = {}
  for _, id in ipairs(self._reply_order) do
    out[#out + 1] = self._replies[id]
  end
  return out
end

--- Bind the turn to the user message in Muse's acknowledgement; returns
--- the held events (each already fed through :feed).
function Turn:acknowledge(response)
  local user_ids, result = acknowledged_message_ids(response)
  self._user_ids = user_ids
  if self.session_id == nil and type(result.session_id) == "string" then
    self.session_id = result.session_id
  end
  self.acknowledged = true
  local held = {}
  local pending = self._pending
  self._pending = {}
  self._pending_text_bytes = 0
  for _, event in ipairs(pending) do
    for _, out in ipairs(self:feed(event)) do
      held[#held + 1] = out
    end
  end
  return held
end

--- Read one raw chat event; returns what it means for this request.
function Turn:feed(event)
  if type(event) ~= "table" or event.type ~= "event" then
    return {}
  end
  local payload = event.payload
  if type(payload) ~= "table" then
    return {}
  end
  local event_session = payload.session_id or event.session_id
  if event_session and self.session_id and event_session ~= self.session_id then
    return {}
  end
  if not self.acknowledged then
    if #self._pending >= MAX_PENDING_EVENTS then
      error("turn: too many chat events before Muse acknowledged the turn", 0)
    end
    for _, key in ipairs({ "text", "display_text", "content", "transcript" }) do
      if type(payload[key]) == "string" then
        self._pending_text_bytes = self._pending_text_bytes + #payload[key]
      end
    end
    if self._pending_text_bytes > MAX_TEXT_BYTES then
      error("turn: more than 64 KiB of pending reply text", 0)
    end
    self._pending[#self._pending + 1] = event
    return {}
  end
  -- Scoped to this turn's chat: the event's session is the one the ack
  -- bound this turn to. The message handler needs it: the real server
  -- sends deltas whose parent is the message itself (see _message).
  local scoped = self.session_id ~= nil and event_session == self.session_id
  local name = event.event
  if STATUS_EVENTS[name] then
    return self:_status(name, payload)
  end
  if MESSAGE_EVENTS[name] then
    return self:_message(name, event, payload, scoped)
  end
  return {}
end

function Turn:_status(name, payload)
  local activity = payload.activity_code
  local status = payload.status
  local terminal = type(status) == "string" and TERMINAL_TASK_STATUSES[status] == true
  local was_finished = self.task_finished
  if name == "task.status" and type(status) == "string" then
    self.task_finished = terminal
  end
  if type(activity) == "string" then
    self.busy = activity ~= "" and activity ~= "online" and activity ~= "idle"
      and TERMINAL_TASK_STATUSES[activity] == nil
    if name == "agent.status" then
      self.activity_code = ACTIVITY_CODES[activity] and activity or "other"
    end
  elseif type(status) == "string" then
    self.busy = status ~= "" and status ~= "idle" and not terminal
  end
  if name == "task.status" and self.task_finished then
    self.busy = false
  end
  self.last_activity = self._now()
  if name == "agent.status" and not self.task_finished then
    -- Main-chat simplification (no owned chat, so no scope): the plugin only
    -- ever has one turn open at a time, so a bare agent.status on this
    -- turn's session is attributed to it and reported for the panel.
    local text = payload.activity_text
    return { {
      type = "status",
      activity_code = type(activity) == "string" and activity or nil,
      activity_text = type(text) == "string" and strip_controls(text) or nil,
    } }
  end
  if self.task_finished and not was_finished then
    return { { type = "task_finished" } }
  end
  return {}
end

function Turn:_ignore(message_id)
  if self._ignored_messages[message_id] == nil then
    self._ignored_order[#self._ignored_order + 1] = message_id
  end
  self._ignored_messages[message_id] = true
  while #self._ignored_order > MAX_IGNORED_MESSAGES do
    local oldest = table.remove(self._ignored_order, 1)
    self._ignored_messages[oldest] = nil
  end
end

function Turn:_message(name, event, payload, scoped)
  local message_id = payload.message_id or event.message_id or payload.id
  if type(message_id) ~= "string" or message_id == "" or payload.role == "user" then
    return {}
  end
  -- The parent is the first NON-EMPTY id: the real server sends
  -- reply_to_message_id as "" (empty, but truthy in Lua) with
  -- parent_message_id set to the message's own id, and a naive `or`
  -- takes the "" — which matches no user id, so every delta was
  -- ignored and the panel showed an empty reply (seen live 2026-12-15;
  -- the fake VM sent reply_to_message_id="user-1", so the e2e never
  -- showed it). A message whose parent is itself is a top-level reply
  -- of this turn, accepted when the event is scoped to this turn's
  -- chat — mirroring the SDK's `scoped and parent == message_id`.
  local function nonempty(s)
    return (type(s) == "string" and s ~= "") and s or nil
  end
  local parent = nonempty(payload.reply_to_message_id)
    or nonempty(payload.parent_message_id)
  local reply = self._replies[message_id]
  if parent and self._user_ids[parent] ~= true and self._replies[parent] == nil
      and not (scoped and parent == message_id) then
    if reply == nil then
      self:_ignore(message_id)
    end
    return {}
  end
  if reply == nil then
    if self._ignored_messages[message_id] then
      return {}
    end
    if #self._reply_order >= MAX_MESSAGES then
      error("turn: too many messages for one request", 0)
    end
    reply = { type = "reply", message_id = message_id, text = "", streamed = "", done = false, bound = false }
    self._replies[message_id] = reply
    self._reply_order[#self._reply_order + 1] = message_id
  end
  local bound = reply.bound or scoped
  if parent then
    local parent_reply = self._replies[parent]
    bound = scoped
      or self._user_ids[parent] == true
      or (parent_reply ~= nil and parent_reply.bound)
  end
  local text, streamed, done = reply.text, reply.streamed, reply.done
  self.last_activity = self._now()
  if name == "delta.text_append" and payload.text and not done then
    if type(payload.text) == "string" then
      local delta = strip_controls(payload.text)
      text = text .. delta
      streamed = streamed .. delta
    end
  end
  if name == "delta.message_done" or name == "message.assistant" then
    local completed_text = payload.display_text
    if type(completed_text) ~= "string" then
      local transcript = payload.transcript
      if type(transcript) == "string" then
        completed_text = transcript
      else
        completed_text = transcript_text(transcript, message_id)
        if completed_text == "" then
          completed_text = payload.content
        end
      end
    end
    if type(completed_text) == "string" then
      text = strip_controls(completed_text)
    end
    if name == "delta.message_done" or payload.display_text_ready ~= false then
      done = true
    end
  end
  reply.text = text
  reply.streamed = streamed
  reply.done = done
  reply.bound = bound
  if #text > MAX_TEXT_BYTES or #streamed > MAX_TEXT_BYTES then
    error("turn: more than 64 KiB of reply text", 0)
  end
  return { reply }
end

--- Muse is done answering: every reply is done and Muse is idle, finished or quiet.
function Turn:complete(now)
  now = now or self._now()
  if self.busy then
    return false
  end
  for _, reply in pairs(self._replies) do
    if not reply.done then
      return false
    end
  end
  return self.task_finished or (now - self.last_activity >= REPLY_QUIET_S)
end

--- Muse finished the task, every reply is done, and no late text arrived
--- within the grace period (1s with replies, 3s without).
function Turn:settled(now)
  now = now or self._now()
  if not self.task_finished or self.busy then
    return false
  end
  for _, reply in pairs(self._replies) do
    if not reply.done then
      return false
    end
  end
  local grace = #self._reply_order > 0 and EMPTY_REPLY_GRACE_S or REPLY_QUIET_S
  return now - self.last_activity >= grace
end

M.Turn = Turn

return M
