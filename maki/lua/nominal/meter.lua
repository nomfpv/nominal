-- How long everything takes and how many tokens it needs: each answer, each tool, each subagent and the whole chat. The side
-- column shows it, and the status bar where the window is too narrow for the column.
-- Tokens: ↑ is all the model read, over every step and with what came from the cache, ↓ is what it wrote.
local util = require("nominal.util")
local motion = require("nominal.motion")
local changes = require("nominal.changes")
local M = {}

M.SHELLS = { bash = true, Bash = true, PowerShell = true }

local KEEP = 200 -- answers remembered per chat
local chats = {} -- session -> { turns, now, agents }

local function file(session)
  local dir = maki.session.data_dir({ session = session })
  return dir and maki.fs.joinpath(dir, "times.json")
end

function M.chat(session)
  local c = chats[session]
  if not c then
    local f = file(session)
    c = { turns = f and (util.read_json(f) or {}).turns or {}, agents = {}, calls = {}, moved = {}, inside = {}, results = {} }
    chats[session] = c
  end
  return c
end

-- The subscriptions run in claude and agy, so maki doesn't see their steps. The bridge writes down what it sees.
local function bridge_file(session, what)
  local name = session:gsub("[^%w%-]", ""):sub(1, 80)
  return maki.fs.joinpath(maki.uv.os_homedir(), ".nominal", "bridge", what .. "-" .. name)
end
local function bridge(session)
  return util.read_json(bridge_file(session, "spent") .. ".json") or {}
end

-- The side column sets these
function M.changed() end
function M.column(_) end

local function spent(session, subscription)
  if subscription then
    local b = bridge(session)
    return b.read or 0, b.written or 0, b
  end
  local s = maki.session.read({ session = session })
  local u = s and s.usage or {}
  return (u.input_tokens or 0) + (u.cache_read_input_tokens or 0) + (u.cache_creation_input_tokens or 0), u.output_tokens or 0
end

-- What claude runs in the background, as the bridge last saw it
local function inside(c, b)
  local before = c.inside
  c.inside = {}
  for i, t in ipairs(b.background or {}) do
    local id = t.id or "inside-" .. i
    c.inside[id] = { id = id, name = t.what or t.name or "command", at = t.at or motion.clock(), inside = true }
  end
  for id, t in pairs(before) do
    if not c.inside[id] then
      local how = (b.ended or {})[id]
      c.results[id] = { state = how == "failed" and "failed" or how == "stopped" and "stopped" or "done", s = (motion.clock() - t.at) / 1000 }
    end
  end
end

-- For the strip: what is behind the chat, who else works, and how something ended
function M.behind(session)
  local out, c = {}, M.chat(session)
  for _, list in ipairs({ c.moved, c.inside }) do
    for _, b in pairs(list) do
      out[#out + 1] = b
    end
  end
  table.sort(out, function(a, b)
    return a.at < b.at
  end)
  return out
end
function M.workers(session)
  local out = {}
  for _, a in pairs(M.chat(session).agents) do
    out[#out + 1] = a
  end
  table.sort(out, function(a, b)
    return a.nr < b.nr
  end)
  return out
end
function M.result(session, key)
  local r = M.chat(session).results[key]
  return r and r.at and motion.clock() - r.at < 150 and "soon" or r
end
-- The user's own background command, from /bg. state: nil while it runs
function M.job(session, id, name, state)
  local c = M.chat(session)
  local job = c.moved[id]
  if state then
    c.moved[id] = nil
    c.results[id] = { state = state, s = job and (motion.clock() - job.at) / 1000 }
  else
    c.moved[id] = { id = id, name = name, at = motion.clock() }
  end
end

local function update(session, now)
  local up, down, b = spent(session, now.subscription)
  now.up, now.down = math.max(up - now.up0, 0), math.max(down - now.down0, 0)
  if b and (b.started or 0) >= now.at - 1000 then -- else it hasn't begun yet
    local c = M.chat(session)
    now.running, now.steps, now.context = {}, b.steps or {}, b.context
    inside(c, b)
    for _, s in ipairs(now.steps) do
      if s.id then
        c.results[s.id] = { state = s.failed and "failed" or "done", s = s.ms / 1000 }
      end
    end
    if #(b.changed or {}) > (now.changed or 0) then
      now.changed = #b.changed
      if changes.adopt(session, b.changed) then
        M.changed(session)
      end
    end
    for id, t in pairs(b.running or {}) do
      now.running[id] = { name = t.name, what = t.what, at = t.at }
    end
  end
end

function M.count(n)
  if n >= 1e6 then
    return ("%.1fM"):format(n / 1e6)
  elseif n >= 1000 then
    return ("%.1fk"):format(n / 1000)
  end
  return tostring(math.floor(n + 0.5))
end

function M.tokens(up, down)
  if (up or 0) + (down or 0) == 0 then
    return ""
  end
  return M.count(up or 0) .. "↑ " .. M.count(down or 0) .. "↓"
end

-- "41s  84.2k↑ 1.3k↓"
function M.sum(t)
  return util.trim(util.time(t.s or 0) .. "  " .. M.tokens(t.up, t.down))
end

-- The whole chat: only the time in which it worked
function M.total(session)
  local all = { s = 0, up = 0, down = 0 }
  for _, t in ipairs(M.chat(session).turns) do
    all.s, all.up, all.down = all.s + t.s, all.up + t.up, all.down + t.down
  end
  return all
end

-- ---- The status bar

local function segment(session, text)
  if M.column(session) or not text then
    maki.ui.status_segment({ id = "time", session = session, remove = true })
  else
    maki.ui.status_segment({ id = "time", session = session, text = text })
  end
end

local function watch(session, now)
  maki.async.spawn(function()
    local c = M.chat(session)
    while c.now == now do
      update(session, now)
      now.s = (motion.clock() - now.at) / 1000
      segment(session, nil) -- the strip above the input has it while it runs
      maki.async.sleep(now.subscription and 400 or 1000)
    end
  end)
end

-- After an answer claude stays open and may still run commands in the background. When one ends it says so by itself, and
-- the chat is woken up to show that. The bridge answers this message, it costs nothing.
local function stay(session)
  maki.async.spawn(function()
    local c = M.chat(session)
    local last, quiet = c.last, 0
    while c.last == last and chats[session] == c and quiet < 30 do
      local b = bridge(session)
      inside(c, b)
      quiet = not next(c.inside) and quiet + 1 or 0
      if b.news == 1 and util.status(session) == "idle" then
        maki.session.notify("A command in the background has ended.", { session = session, wake = true, display = "▸ a background command ended" })
        break
      end
      maki.async.sleep(1000)
    end
  end)
end

-- Ctrl+B: true if the running command is now being moved, or why it can't be
function M.to_background(session)
  local now = M.chat(session).now
  if not now or not now.subscription then
    return maki.ui.action("background") or "No command is running"
  elseif now.subscription == "antigravity" then
    return "Commands of the Antigravity subscription can't be moved to the background"
  elseif not next(now.running) then
    return "No command is running"
  end
  maki.fs.write(bridge_file(session, "background"), "")
  return true
end

-- ---- Events

local function on(events, fn)
  maki.api.create_autocmd(events, {
    callback = function(ev)
      local session = ev.data and ev.data.session_id
      if session then
        fn(session, M.chat(session), ev.data)
      end
    end,
  })
end

on("TurnStart", function(session, c, data)
  local model = maki.session.read({ session = session })
  local spec = model and model.model or ""
  local now = { at = motion.clock(), s = 0, up = 0, down = 0, steps = {}, running = {}, tools = 0, text = util.short(data.text, 120) }
  now.subscription = spec:match("^(claude%-sub)/") or spec:match("^(antigravity)/")
  now.up0, now.down0 = spent(session, now.subscription)
  c.now, c.last, c.agents, c.calls = now, nil, {}, {}
  c.results.turn = nil
  watch(session, now)
end)

local function argument(i)
  return tostring(i.path or i.file_path or i.command or i.pattern or i.query or i.url or i.description or "")
end

-- The event that a tool starts doesn't tell with what
maki.api.set_slot("tool.*.input", function(prev, input, ctx)
  if ctx.session_id and not ctx.task_id and ctx.tool_id and type(input) == "table" then
    local c = M.chat(ctx.session_id)
    c.calls[ctx.tool_id] = util.short(argument(input), 200)
    local r = c.now and c.now.running[ctx.tool_id]
    if r then
      r.what = c.calls[ctx.tool_id]
    end
  end
  return prev(input, ctx)
end)

on("ToolStart", function(_, c, data)
  if c.now then
    c.now.running[data.tool_id] = { name = data.tool, what = c.calls[data.tool_id], at = motion.clock() }
  end
end)

on("ToolDone", function(_, c, data)
  local now = c.now or c.last
  if not now then
    return
  end
  local started = now.running[data.tool_id]
  now.running[data.tool_id] = nil
  local ms = data.duration_ms or started and motion.clock() - started.at
  if ms then
    local what = argument(data.input or {})
    c.calls[data.tool_id] = c.calls[data.tool_id] or util.short(what, 200)
    c.begun = c.begun or {}
    c.begun[data.tool_id] = motion.clock() - ms
    c.results[data.tool_id] = { state = data.is_error and "failed" or "done", s = ms / 1000, at = motion.clock() }
    -- About four characters are one token
    now.steps[#now.steps + 1] = { name = data.tool, what = what, ms = ms, tokens = (data.bytes or 0) / 4, failed = data.is_error }
  end
end)

on("TurnComplete", function(session, c, data)
  local agent = data.id and c.agents[data.id]
  if agent then
    agent.tokens = data.context_size or agent.tokens
  elseif c.now then
    update(session, c.now)
  end
end)

on("TaskStatusChanged", function(_, c, data)
  -- A tool that was moved to the background goes on as a task with the same id
  if c.moved[data.id] or (data.plugin and c.calls[data.id]) then
    local b = c.moved[data.id]
    if data.status == "working" then
      c.moved[data.id] = b or { id = data.id, name = data.name .. " " .. c.calls[data.id], at = c.begun and c.begun[data.id] or motion.clock() }
      c.results[data.id] = nil
    elseif b then
      c.moved[data.id] = nil
      local state = data.status == "error" and "failed" or data.status == "cancelled" and "stopped" or "done"
      c.results[data.id] = { state = state, s = (motion.clock() - b.at) / 1000 }
    end
    return
  end
  local a = c.agents[data.id]
  if not a then
    a = { id = data.id, name = data.name, at = motion.clock(), nr = 0 }
    for _ in pairs(c.agents) do
      a.nr += 1
    end
    c.agents[data.id] = a
  end
  local works = data.status == "working"
  if works and a.ended then
    a.at, a.ended = motion.clock() - (a.ended - a.at), nil -- goes on: without the pause
  elseif not works then
    a.ended = a.ended or motion.clock()
    c.results[data.id] = { state = data.status == "error" and "failed" or data.status == "cancelled" and "stopped" or "done", s = (a.ended - a.at) / 1000 }
  end
end)

local function finish(session, c, data)
  local now = c.now
  if not now then
    return
  end
  update(session, now)
  now.s = (motion.clock() - now.at) / 1000
  now.running = {}
  c.now, c.last = nil, now
  c.results.turn = { state = not data.reason and (data.status and "stopped" or "failed") or data.reason == "cancelled" and "stopped" or "done", s = now.s }
  c.turns[#c.turns + 1] = { text = now.text, s = now.s, up = now.up, down = now.down }
  if #c.turns > KEEP then
    table.remove(c.turns, 1)
  end
  segment(session, M.sum(now))
  if now.subscription == "claude-sub" then
    stay(session)
  end
  local f = file(session)
  if f then
    util.write_json(f, { turns = c.turns })
  end
end
on({ "TurnEnd", "TurnError" }, finish)
-- A cancelled turn may end without TurnEnd
on("SessionStatusChanged", function(session, c, data)
  if data.status == "idle" then
    finish(session, c, data)
  end
end)
on("SessionEnd", function(session)
  chats[session] = nil
end)

return M
