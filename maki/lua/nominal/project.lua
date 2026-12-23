-- What makes an answer better and quicker without a second model, for Claude and every API model alike:
-- the first message of a chat comes with a map of the project and the places it is about, so the model doesn't look for them
-- round by round. After changes the fitting check runs by itself, and the model fixes what it broke before it is done.
-- And which build and test commands work here is remembered for the next chat. The work is done by the launcher (project.rs).
-- NOMINAL_PROJECT=off turns all of it off.
local util = require("nominal.util")
local meter = require("nominal.meter")
local M = {}

local bin = util.env("NOMINAL_BIN") or ""
if bin == "" or util.env("NOMINAL_PROJECT") == "off" then
  return M
end

local EDITS = { write = true, edit = true, multiedit = true, edit_lines = true, insert_lines = true }
local SHELLS = { bash = true, powershell = true }
local FIND_TIME = 2500 -- a message never waits longer
local CHECK_TIME = 24000 -- maki gives up after 30 seconds. What takes longer goes on and speaks up later.
local LONGEST = 300000
local ROUNDS = 2 -- how often one message is sent back

-- session -> { began, rounds, files = { path }, ran = { command }, known = { id of a call }, since, seen = { turn, steps }, last = errors, job }
local chats = {}
local function chat(session)
  chats[session] = chats[session] or { rounds = 0, files = {}, ran = {}, known = {} }
  return chats[session]
end

local function decode(result)
  local ok, v = pcall(maki.json.decode, result and result.stdout or "")
  return ok and type(v) == "table" and v or nil
end

local function add(list, what)
  if not table.find(list, what) then
    list[#list + 1] = what
  end
end

-- The mark that the chat shows as one line which opens with a click (maki: chat.rs)
local function marked(summary, text)
  return ('<nominal summary="%s">\n%s\n</nominal>'):format(summary:gsub('["<>\n]', " "), text)
end

-- ---- Before the first message

maki.api.set_slot("agent.user_message", function(prev, msg, ctx)
  local session = ctx.session_id
  if ctx.task_id or not session then
    return prev(msg, ctx)
  end
  local c = chat(session)
  if msg.source ~= "plugin" then
    c.rounds, c.last = 0, nil
  end
  c.since = c.since or os.time() * 1000
  if not c.began then
    c.began = true
    local before = maki.session.messages({ session = session, last = 1 }) or {}
    if #before == 0 and util.trim(msg.text) ~= "" then
      local id = maki.fn.jobstart({ bin, "_start", msg.text:sub(1, utf8.offset(msg.text, 6000) or -1) }, { tail = 50 })
      local v = decode(id and maki.fn.jobwait(id, FIND_TIME))
      if v and v.text then
        msg.text ..= "\n\n" .. marked(v.summary, v.text)
      end
    end
  end
  return prev(msg, ctx)
end)

-- ---- What was changed and run

local function edited(c, path)
  if path and path ~= "" then
    add(c.files, path)
    c.ran = {} -- what ran before this change proves nothing
  end
end

-- A call that worked, told once: the event and the history both know it
local function worked(c, id, tool, input)
  if c.known[id] then
    return
  end
  c.known[id] = true
  if EDITS[tool] then
    edited(c, input.path)
  elseif SHELLS[tool] and input.command then
    add(c.ran, input.command)
  end
end

-- The event of the last tool may come after the end of the answer. The history has everything by then.
local function from_history(session, c)
  if not c.since then
    return
  end
  local uses = {}
  for _, m in ipairs(maki.session.messages({ session = session, last = 200 }) or {}) do
    if (m.created_at or 0) < c.since then
      continue
    end
    for _, part in ipairs(m.content or {}) do
      if part.type == "tool_use" then
        uses[part.id] = part
      elseif part.type == "tool_result" and uses[part.tool_use_id] then
        local use = uses[part.tool_use_id]
        local moved = table.find(m.receipts or {}, use.id) -- it still runs in the background
        if part.is_error ~= true and not moved and type(use.input) == "table" then
          worked(c, use.id, use.name, use.input)
        end
      end
    end
  end
  c.since = os.time() * 1000
end

maki.api.create_autocmd("ToolDone", {
  callback = function(ev)
    local d = ev.data
    local input = type(d.input) == "table" and d.input or {}
    if not d.is_error then
      worked(chat(d.session_id), d.tool_id, d.tool, input)
    end
    if SHELLS[d.tool] and input.command then
      local command = input.workdir and ("cd %s && %s"):format(input.workdir, input.command) or input.command
      if d.duration_ms and #command < 400 then
        maki.async.spawn(function()
          maki.fn.jobstart({ bin, "_learn", d.is_error and "failed" or "ok", ("%.1f"):format(d.duration_ms / 1000), command }, { scope = "plugin" })
        end)
      end
    end
  end,
})

-- What claude did inside: maki has no events for that. The bridge has learned its commands already.
local function inside(session, c)
  local turn = meter.chat(session).now
  if not turn or not turn.subscription then
    return
  end
  maki.async.sleep(200) -- the last step is written down
  meter.update(session, turn)
  local from = c.seen and c.seen.turn == turn and c.seen.steps or 0
  for i = from + 1, #turn.steps do
    local s = turn.steps[i]
    if s.failed then
      continue
    elseif EDITS[s.name:lower()] then
      edited(c, s.what)
    elseif SHELLS[s.name:lower()] then
      add(c.ran, s.what)
    end
  end
  c.seen = { turn = turn, steps = #turn.steps }
end

-- ---- After the answer

local function names(v)
  local out, s = {}, 0
  for _, r in ipairs(v.ran or {}) do
    out[#out + 1] = r.name
    s += r.secs
  end
  return table.concat(out, ", "), s
end

local function broken(v)
  return marked("Check failed: " .. names(v) .. ". It goes back to fix that",
    "nominal checked the project after your changes and found this:\n\n" .. v.errors
      .. "\n\nFix what your changes caused. If something was wrong before and has nothing to do with them, leave it and say so in one "
      .. "sentence. Don't repeat your last answer, only add what is new.")
end

maki.api.set_slot("agent.stop", function(prev, stop, ctx)
  local session = ctx.session_id
  if ctx.task_id or not session or stop.reason ~= "finished" then
    return prev(stop, ctx)
  end
  local c = chat(session)
  inside(session, c)
  from_history(session, c)
  local files, ran = c.files, c.ran
  if #files == 0 or c.rounds >= ROUNDS then
    return prev(stop, ctx)
  end
  c.files, c.ran = {}, {}
  local args = { bin, "_check" }
  for i = 1, math.min(#files, 60) do
    args[#args + 1] = files[i]
  end
  for _, command in ipairs(ran) do
    args[#args + 1] = "--ran=" .. command:sub(1, 400)
  end
  local turn = meter.chat(session).now or {}
  local id = maki.fn.jobstart(args, { tail = 100, scope = { session = session } })
  if not id then
    return prev(stop, ctx)
  end
  c.job, turn.checking = id, true
  require("nominal.stage").wake()
  local v = decode(maki.fn.jobwait(id, CHECK_TIME))
  turn.checking = nil
  if not v then -- it takes longer: the answer is there, and only bad news comes later
    meter.chat(session).checked = "still checking"
    maki.async.spawn(function()
      local late = decode(maki.fn.jobwait(id, LONGEST))
      if c.job ~= id then
        return
      end
      c.job = nil
      maki.fn.jobstop(id)
      if late and (late.errors or "") ~= "" and c.last ~= late.errors and util.status(session) == "idle" then
        c.last = late.errors
        c.rounds += 1
        maki.session.notify(broken(late), { session = session, wake = true, display = "Check failed: " .. names(late) })
      end
    end)
    return prev(stop, ctx)
  end
  c.job = nil
  maki.fn.jobforget(id)
  if (v.errors or "") ~= "" then
    meter.chat(session).checked = "check failed"
    if c.last ~= v.errors then -- the same again: it can't, or it said why not
      c.last = v.errors
      c.rounds += 1
      for _, file in ipairs(files) do
        add(c.files, file) -- they are looked at again with what comes now
      end
      stop.continue = (stop.continue and stop.continue .. "\n" or "") .. broken(v)
    end
  elseif #(v.ran or {}) > 0 then
    meter.chat(session).checked = names(v) .. " passed"
  end
  return prev(stop, ctx)
end)

-- Something new begins, or the user stopped it: a check still running is of no use
local function forget(ev)
  local c = chats[ev.data.session_id]
  if c and c.job then
    maki.fn.jobstop(c.job)
    c.job = nil
  end
end
maki.api.create_autocmd("TurnStart", { callback = forget })
maki.api.create_autocmd("TurnEnd", {
  callback = function(ev)
    if ev.data.reason == "cancelled" then
      forget(ev)
    end
  end,
})
maki.api.create_autocmd("SessionEnd", {
  callback = function(ev)
    chats[ev.data.session_id] = nil
  end,
})

return M
