-- tests/link/test_turn.lua: unit tests for lua/muse/link/turn.lua.
--
-- Run from the repo root:
--   /opt/nvim/bin/nvim --headless -u NONE --noplugin \
--     -c "luafile tests/link/test_turn.lua" -c "qa"
--
-- Prints PASS/FAIL per case and exits nonzero on any failure. Uses a fake
-- clock (opts.now_fn) for the complete/settled timing cases.

package.path = package.path .. ";lua/?.lua;lua/?/init.lua"

local turn_mod = require("muse.link.turn")

local failures = 0

local function check(name, ok, detail)
  if ok then
    print("PASS " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

local function event(name, payload, extra)
  local e = { type = "event", event = name, payload = payload or {} }
  if extra then
    for k, v in pairs(extra) do
      e[k] = v
    end
  end
  return e
end

local function ack(ids, session_id)
  local result = { message_id = ids[1], reply_to_message_id = ids[1] }
  if session_id then
    result.session_id = session_id
  end
  return { result = result }
end

-- 1. Ack binding: a reply naming the user message is bound.
do
  local t = turn_mod.new(nil)
  t:acknowledge(ack({ "user-1" }))
  local out = t:feed(event("delta.text_append", {
    message_id = "reply-1", reply_to_message_id = "user-1", text = "hello ",
  }))
  check("ack binds reply to user message",
    #out == 1 and out[1].type == "reply" and out[1].bound == true
      and out[1].text == "hello " and out[1].message_id == "reply-1",
    vim.inspect(out))
end

-- 2. Events arriving before acknowledge are held and returned by acknowledge.
do
  local t = turn_mod.new(nil)
  local held_before = t:feed(event("delta.text_append", {
    message_id = "reply-1", reply_to_message_id = "user-1", text = "early ",
  }))
  check("pre-ack events are held, not emitted", #held_before == 0)
  local held = t:acknowledge(ack({ "user-1" }))
  check("acknowledge returns held events",
    #held == 1 and held[1].type == "reply" and held[1].text == "early ",
    vim.inspect(held))
end

-- 3. Parent filtering: a message whose parent is not the request is
-- dropped, and later events for the same id stay dropped.
do
  local t = turn_mod.new(nil)
  t:acknowledge(ack({ "user-1" }))
  local out = t:feed(event("delta.text_append", {
    message_id = "other-1", reply_to_message_id = "someone-else", text = "nope",
  }))
  check("unbound parent is dropped", #out == 0)
  local out2 = t:feed(event("delta.text_append", {
    message_id = "other-1", text = "still nope",
  }))
  check("ignored id stays ignored", #out2 == 0)
  check("ignored message never becomes a reply", #t:replies() == 0)
end

-- 4. Delta accumulation: text_append appends to text and streamed.
do
  local t = turn_mod.new(nil)
  t:acknowledge(ack({ "user-1" }))
  t:feed(event("delta.text_append", {
    message_id = "reply-1", reply_to_message_id = "user-1", text = "hello ",
  }))
  local out = t:feed(event("delta.text_append", {
    message_id = "reply-1", reply_to_message_id = "user-1", text = "world",
  }))
  check("deltas accumulate",
    #out == 1 and out[1].text == "hello world" and out[1].streamed == "hello world"
      and out[1].done == false,
    vim.inspect(out))
end

-- 5. delta.message_done finalizes from display_text; done=true.
do
  local t = turn_mod.new(nil)
  t:acknowledge(ack({ "user-1" }))
  t:feed(event("delta.text_append", {
    message_id = "reply-1", reply_to_message_id = "user-1", text = "draft",
  }))
  local out = t:feed(event("delta.message_done", {
    message_id = "reply-1", reply_to_message_id = "user-1", display_text = "FINAL",
  }))
  check("message_done replaces text with display_text and marks done",
    #out == 1 and out[1].text == "FINAL" and out[1].done == true
      and out[1].streamed == "draft",
    vim.inspect(out))
end

-- 6. message.assistant finalizes from the transcript when no display_text.
do
  local t = turn_mod.new(nil)
  t:acknowledge(ack({ "user-1" }))
  local out = t:feed(event("message.assistant", {
    message_id = "reply-1",
    reply_to_message_id = "user-1",
    transcript = {
      messages = {
        { role = "assistant", id = "reply-1",
          content = { { type = "text", text = "from transcript" } } },
        { role = "user", id = "user-1", content = { { type = "text", text = "q" } } },
      },
    },
  }))
  check("message.assistant finalizes from transcript",
    #out == 1 and out[1].text == "from transcript" and out[1].done == true,
    vim.inspect(out))
end

-- 7. Control characters are stripped from streamed text (tab/newline kept).
do
  local t = turn_mod.new(nil)
  t:acknowledge(ack({ "user-1" }))
  local out = t:feed(event("delta.text_append", {
    message_id = "reply-1", reply_to_message_id = "user-1",
    text = "a\x01b\tc\nd\x1b[2J",
  }))
  check("control chars stripped, tab/newline kept",
    #out == 1 and out[1].text == "ab\tc\nd[2J", vim.inspect(out))
end

-- 7b. Multibyte UTF-8 survives strip_controls whole. Regression: the old
-- byte pattern stripped \127-\159, eating continuation bytes — an em
-- dash (E2 80 94) reached the panel as a lone E2, shown as "<e2>".
do
  local t = turn_mod.new(nil)
  t:acknowledge(ack({ "user-1" }))
  local text = "Done — renamed, “quoted”, niño, 🐰"
  local out = t:feed(event("delta.text_append", {
    message_id = "reply-1", reply_to_message_id = "user-1",
    text = text .. "\x85\x7f",
  }))
  check("utf-8 kept whole, stray C1/DEL stripped",
    #out == 1 and out[1].text == text, vim.inspect(out))
end

-- 8. agent.status sets busy/activity; task.status terminal finishes.
do
  local now = 1000
  local t = turn_mod.new(nil, { now_fn = function() return now end })
  t:acknowledge(ack({ "user-1" }))
  local out = t:feed(event("agent.status", { activity_code = "thinking", activity_text = "Thinking" }))
  check("agent.status thinking -> busy, activity_code, status event",
    #out == 1 and out[1].type == "status" and out[1].activity_code == "thinking"
      and t.busy == true and t.activity_code == "thinking",
    vim.inspect(out))
  local out2 = t:feed(event("agent.status", { activity_code = "nonsense" }))
  check("unknown activity code -> 'other'",
    #out2 == 1 and out2[1].activity_code == "nonsense" and t.activity_code == "other",
    vim.inspect(out2))
  local out3 = t:feed(event("agent.status", { activity_code = "idle" }))
  check("agent.status idle -> not busy", t.busy == false)
  local out4 = t:feed(event("task.status", { status = "completed" }))
  check("task.status completed -> task_finished event, busy false",
    #out4 == 1 and out4[1].type == "task_finished" and t.task_finished == true
      and t.busy == false,
    vim.inspect(out4))
end

-- 9. complete/settled timing with a fake clock.
do
  local now = 1000
  local t = turn_mod.new(nil, { now_fn = function() return now end })
  t:acknowledge(ack({ "user-1" }))
  t:feed(event("delta.text_append", {
    message_id = "reply-1", reply_to_message_id = "user-1", text = "hi",
  }))
  check("not complete while a reply is undone", t:complete() == false)
  check("not settled without terminal task", t:settled() == false)
  t:feed(event("delta.message_done", {
    message_id = "reply-1", reply_to_message_id = "user-1", display_text = "hi",
  }))
  check("not complete while busy=false but <3s silence and no task finish",
    t:complete() == false)
  now = now + 3.5
  check("complete after 3s silence without terminal task", t:complete() == true)
  check("not settled without terminal task even after silence", t:settled() == false)
  t:feed(event("task.status", { status = "completed" }))
  now = now + 0.5
  check("not settled within 1s grace after task finish", t:settled() == false)
  now = now + 1.0
  check("settled 1s after task finish with replies done", t:settled() == true)
  check("complete once task finished", t:complete() == true)
end

-- 10. Session filtering: events on another session_id are dropped;
-- session_id is learned from the ack when nil.
do
  local t = turn_mod.new("s1")
  t:acknowledge(ack({ "user-1" }))
  local out = t:feed(event("delta.text_append", {
    message_id = "reply-1", reply_to_message_id = "user-1", text = "x", session_id = "s2",
  }))
  check("event on another session dropped", #out == 0)
  local out2 = t:feed(event("delta.text_append", {
    message_id = "reply-1", reply_to_message_id = "user-1", text = "x", session_id = "s1",
  }))
  check("event on own session accepted", #out2 == 1)

  local t2 = turn_mod.new(nil)
  t2:acknowledge(ack({ "user-1" }, "learned-session"))
  check("session_id learned from ack", t2.session_id == "learned-session")
  local out3 = t2:feed(event("delta.text_append", {
    message_id = "reply-1", reply_to_message_id = "user-1", text = "x", session_id = "other",
  }))
  check("learned session filters other sessions", #out3 == 0)
end

-- 11. User-role messages are ignored.
do
  local t = turn_mod.new(nil)
  t:acknowledge(ack({ "user-1" }))
  local out = t:feed(event("message.assistant", {
    message_id = "user-1", role = "user", content = "echo",
  }))
  check("user-role message ignored", #out == 0 and #t:replies() == 0)
end

-- 12. Parentless assistant message on the main chat is accepted unbound.
do
  local t = turn_mod.new(nil)
  t:acknowledge(ack({ "user-1" }))
  local out = t:feed(event("delta.text_append", { message_id = "reply-9", text = "free" }))
  check("parentless assistant message accepted (bound=false)",
    #out == 1 and out[1].bound == false and out[1].text == "free", vim.inspect(out))
end

-- 13. Ack without a user message id errors.
do
  local t = turn_mod.new(nil)
  local ok = pcall(function() t:acknowledge({ result = {} }) end)
  check("ack without message id errors", ok == false)
end

-- 14. Real-server delta shape: reply_to_message_id is "" (empty, but
-- truthy in Lua) and parent_message_id is the message's own id. The
-- naive `or` took the "" as the parent, which matched no user id, so
-- every delta was ignored and the panel showed an empty reply (live
-- 2026-12-15). A self-parented message on this turn's chat is a
-- top-level reply: accepted and bound.
do
  local t = turn_mod.new(nil)
  t:acknowledge(ack({ "user-1" }, "side-1"))
  local out = t:feed(event("delta.text_append", {
    message_id = "reply-1", reply_to_message_id = "",
    parent_message_id = "reply-1", text = "hello ", session_id = "side-1",
  }))
  check("self-parented delta on own session accepted (bound=true)",
    #out == 1 and out[1].type == "reply" and out[1].bound == true
      and out[1].text == "hello " and out[1].message_id == "reply-1",
    vim.inspect(out))
  -- Same shape on another session is still dropped by the filter.
  local out2 = t:feed(event("delta.text_append", {
    message_id = "reply-2", reply_to_message_id = "",
    parent_message_id = "reply-2", text = "nope", session_id = "other",
  }))
  check("self-parented delta on another session dropped", #out2 == 0)
  -- And without a session (unscoped), a self-parent is still dropped:
  -- the exception needs the event scoped to this turn's chat.
  local t2 = turn_mod.new(nil)
  t2:acknowledge(ack({ "user-1" }))
  local out3 = t2:feed(event("delta.text_append", {
    message_id = "reply-1", reply_to_message_id = "",
    parent_message_id = "reply-1", text = "nope",
  }))
  check("self-parented delta without a session dropped", #out3 == 0)
end

if failures > 0 then
  print("test_turn: " .. failures .. " FAILURES")
  os.exit(1)
else
  print("test_turn: all PASS")
  os.exit(0)
end
