-- How long everything takes and how many tokens it needs: each answer, each tool, each subagent and the whole chat. The side
-- column shows it, and the status bar where the window is too narrow for the column.
-- Tokens: ↑ is all the model read, over every step and with what came from the cache, ↓ is what it wrote.
local util = require("nominal.util")
local motion = require("nominal.motion")
local changes = require("nominal.changes")
local M = {}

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
    c = { turns = f and (util.read_json(f) or {}).turns or {}, agents = {} }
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
function M.column(_)
  return false
end

local function spent(session, subscription)
  if subscription then
    local b = bridge(session)
    return b.read or 0, b.written or 0, b
  end
  local s = maki.session.read({ session = session })
  local u = s and s.usage or {}
  return (u.input_tokens or 0) + (u.cache_read_input_tokens or 0) + (u.cache_creation_input_tokens or 0), u.output_tokens or 0
end

local function update(session, now)
  local up, down, b = spent(session, now.subscription)
  now.up, now.down = math.max(up - now.up0, 0), math.max(down - now.down0, 0)
  if b and (b.started or 0) >= now.at - 1000 then -- else it hasn't begun yet
    now.running, now.steps, now.context = {}, b.steps or {}, b.context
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
      segment(session, M.sum(now))
      maki.async.sleep(1000)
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
      c.background = {}
      for _, t in ipairs(b.background or {}) do
        c.background[#c.background + 1] = { name = t.name, s = math.max(os.time() - (t.at or 0) / 1000, 0) }
      end
      quiet = #c.background == 0 and quiet + 1 or 0
      if b.news == 1 and util.status(session) == "idle" then
        maki.session.notify("A command in the background has ended.", { session = session, wake = true, display = "▸ a background command ended" })
        break
      end
      if quiet <= 1 then
        M.changed(session)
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
  local now = { at = motion.clock(),  s = 0, up = 0, down = 0, steps = {}, running = {}, tools = 0, text = util.short(data.text, 120) }
  now.subscription = spec:match("^(claude%-sub)/") or spec:match("^(antigravity)/")
  now.up0, now.down0 = spent(session, now.subscription)
  c.now, c.last, c.agents = now, nil, {}
  watch(session, now)
end)

on("ToolStart", function(_, c, data)
  if c.now then
    c.now.running[data.tool_id] = { name = data.tool, at = motion.clock() }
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
    local i = data.input or {}
    local what = i.path or i.file_path or i.command or i.pattern or i.query or i.url or i.description or ""
    -- About four characters are one token
    now.steps[#now.steps + 1] = { name = data.tool, what = tostring(what), ms = ms, tokens = (data.bytes or 0) / 4, failed = data.is_error }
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
  local a = c.agents[data.id]
  if not a then
    a = { name = data.name, at = motion.clock(), nr = 0 }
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
  end
end)

local function finish(session, c)
  local now = c.now
  if not now then
    return
  end
  update(session, now)
  now.s = (motion.clock() - now.at) / 1000
  now.running = {}
  c.now, c.last = nil, now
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
    finish(session, c)
  end
end)
on("SessionEnd", function(session)
  chats[session] = nil
end)

return M
