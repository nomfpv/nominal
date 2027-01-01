-- How long everything takes and how many tokens it needs: each answer, each tool, each subagent and the whole chat. The live
-- line above the input and the details on the right side show it.
-- Tokens: ↑ is all the model read, over every step and with what came from the cache, ↓ is what it wrote.
local util = require("nominal.util")
local motion = require("nominal.motion")
local changes = require("nominal.changes")
local info = require("nominal.info")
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
    c = { turns = f and (util.read_json(f) or {}).turns or {}, agents = {}, tasks = {}, calls = {}, tool_of = {}, moved = {}, inside = {}, results = {} }
    chats[session] = c
  end
  return c
end

-- The subscriptions run in claude and agy, so maki doesn't see their steps. The bridge writes down what it sees.
local function bridge_file(session, what)
  local name = session:gsub("[^%w%-]", ""):sub(1, 80)
  return maki.fs.joinpath(maki.uv.os_homedir(), ".nominal", "bridge", what .. "-" .. name)
end
M.bridge_file = bridge_file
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

-- Messages that claude has got but not taken yet
function M.steer(session)
  return bridge(session).steer or 0
end

-- What claude runs in the background, as the bridge last saw it
local function inside(c, b)
  local before = c.inside
  c.inside = {}
  -- What the bridge doesn't know is JSON null, which Lua takes for true: only text counts
  local function str(v)
    return type(v) == "string" and v ~= "" and v or nil
  end
  for i, t in ipairs(b.background or {}) do
    local id = str(t.id) or "inside-" .. i
    -- An agent of Claude's own is on the board of workers already
    local worker = (b.workers or {})[id] ~= nil
    c.inside[id] = { id = id, name = str(t.what) or str(t.name) or "command", at = tonumber(t.at) or motion.clock(), inside = true, worker = worker,
      output = str(t.output), task = str(t.task) }
  end
  -- Workers are done and claude reads what they found, without a new message
  if b.own == 1 then
    c.inside.own = before.own or { id = "own", name = "Claude reads the results", at = motion.clock(), inside = true }
  end
  for id, t in pairs(before) do
    if not c.inside[id] and id ~= "own" then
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
function M.asked(session, id)
  return M.chat(session).tasks[id] or {}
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
  if not now.up0 then
    return -- it has just begun
  end
  local up, down, b = spent(session, now.subscription)
  now.up, now.down = math.max(up - now.up0, 0), math.max(down - now.down0, 0)
  if b and (b.started or 0) >= now.at - 1000 then -- else it hasn't begun yet
    local c = M.chat(session)
    now.running, now.steps, now.context = {}, b.steps or {}, b.context
    local pace = b.pace or {}
    -- tonumber: what isn't known yet is null, and that isn't nil here
    now.steer = b.steer or 0
    now.doing, now.lines = pace.doing or "", tonumber(pace.lines) or 0
    now.phase, now.rate, now.first, now.measured = pace.phase, tonumber(pace.rate), tonumber(pace.first), pace.measured
    now.down += pace.writing or 0 -- of the step going on, the real number follows
    inside(c, b)
    c.todo = b.todo or {}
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

-- What the answer does right now, for the lights: a state of the shader, and tokens a second
function M.phase(session)
  local now = M.chat(session).now
  if not now then
    return nil
  elseif next(now.running) then
    return "tool", now.rate
  elseif now.subscription then
    return now.phase ~= "tool" and now.phase or "waiting", now.rate
  end
  local known = info.speed(now.model)
  return now.phase or "waiting", now.rate or known and known.rate
end

-- The list of what is to do, with how many are done
function M.todo(session)
  local list, done = M.chat(session).todo or {}, 0
  for _, t in ipairs(list) do
    done += t.state == "completed" and 1 or 0
  end
  return list, done
end

-- The whole chat: only the time in which it worked
function M.total(session)
  local all = { s = 0, up = 0, down = 0 }
  for _, t in ipairs(M.chat(session).turns) do
    all.s, all.up, all.down = all.s + t.s, all.up + t.up, all.down + t.down
  end
  return all
end

M.update = update
local function watch(session, now)
  maki.async.spawn(function()
    local c = M.chat(session)
    while c.now == now do
      update(session, now)
      now.s = (motion.clock() - now.at) / 1000
      maki.async.sleep(now.subscription and 120 or 1000)
    end
  end)
end

-- After an answer claude stays open and may still run commands in the background. When one ends it says so by itself, and
-- the chat is woken up to show that. The bridge answers this message, it costs nothing.
local QUIET = 600 -- seconds without anything in the background. It only reads a small file, so it may well take long.
local function stay(session)
  maki.async.spawn(function()
    local c = M.chat(session)
    local last, quiet = c.last, 0
    while c.last == last and chats[session] == c and quiet < QUIET do
      local b = bridge(session)
      inside(c, b)
      local works = next(c.inside) ~= nil
      for _, w in pairs(b.workers or {}) do
        works = works or not tonumber(w.ended)
      end
      quiet = works and 0 or quiet + 1
      if b.news == 1 and util.status(session) == "idle" then
        maki.session.notify("A command in the background has ended.", { session = session, wake = true, display = "▸ news from the background" })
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
  -- First of all the turn is there: while this asks for the model, the first tool may start already
  local now = { at = motion.clock(), s = 0, up = 0, down = 0, steps = {}, running = {}, tools = 0, text = util.short(data.text, 120) }
  now.model, now.asked, now.tokens, now.seconds = "", now.at, 0, 0
  c.now, c.last = now, nil
  -- The ended ones go, the ones still at work stay: a command in the background goes on across turns, and its end must still find it
  local still = {}
  for id, a in pairs(c.agents or {}) do
    if not a.ended then
      still[id] = a
    end
  end
  c.agents = still
  c.results.turn = nil
  for id in pairs(c.calls) do
    if c.results[id] then
      c.calls[id], c.tool_of[id] = nil, nil
    end
  end
  local model = maki.session.read({ session = session })
  local spec = model and model.model or ""
  now.model = spec
  now.subscription = spec:match("^(claude%-sub)/") or spec:match("^(antigravity)/")
  now.up0, now.down0 = spent(session, now.subscription)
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
    c.tool_of[ctx.tool_id] = c.tool_of[ctx.tool_id] or ctx.tool
    local r = c.now and c.now.running[ctx.tool_id]
    if r then
      r.what = c.calls[ctx.tool_id]
    end
  end
  return prev(input, ctx)
end)

-- The answer as it comes, from nominal's own maki. For the subscriptions the bridge knows this
local function file_in(input)
  local raw = input:match('"path"%s*:%s*"(.-[^\\])"') or input:match('"file_path"%s*:%s*"(.-[^\\])"')
  if not raw then
    return nil
  end
  local path = raw:gsub("\\(.)", "%1"):gsub("\\", "/")
  local cwd = (maki.uv.cwd() or ""):gsub("\\", "/")
  if cwd ~= "" and path:sub(1, #cwd + 1):lower() == cwd:lower() .. "/" then
    path = path:sub(#cwd + 2)
  end
  return path
end

on("Streaming", function(_, c, data)
  local now, text = c.now, data.text or ""
  if not now or now.subscription then
    return
  elseif data.kind == "thinking" then
    now.thought = ((now.phase == "thinking" and now.thought or "") .. text):sub(-400):gsub("^[\128-\191]+", "")
    local thought = util.trim(now.thought)
    now.doing = util.short(thought:match("[%.\n]%s*([^%.\n]+[%.\n]*)$") or thought, 160)
    now.phase, now.lines = "thinking", 0
  elseif data.kind == "text" then
    if text:find("%S") then -- some send empty pieces beside their thoughts
      now.phase, now.doing, now.lines = "writing", "", 0
    end
  elseif data.kind == "tool" then
    now.phase, now.doing, now.lines = "preparing", data.tool or "", 0
    now.call = { id = data.tool_id, name = data.tool or "", input = "", rest = "" }
    c.tool_of[data.tool_id or ""] = data.tool
  elseif data.kind == "input" and now.call and now.call.id == data.tool_id then
    local call = now.call
    if not call.file and #call.input < 4000 then
      call.input ..= text
      call.file = file_in(call.input)
      if call.file then
        now.doing = call.name .. " " .. call.file
      end
    end
    -- Line ends stand in JSON as \n. A backslash at the very end belongs to the next piece
    local piece = (call.rest .. text):gsub("\\\\", "")
    call.rest = piece:sub(-1) == "\\" and "\\" or ""
    local _, n = piece:gsub("\\n", "")
    call.breaks = (call.breaks or 0) + n
    now.lines = call.breaks > 0 and call.breaks + 1 or 0
  end
end)

on("ToolStart", function(_, c, data)
  if c.now then
    c.now.running[data.tool_id] = { name = data.tool, what = c.calls[data.tool_id], at = motion.clock() }
  end
end)

local EDITS = { write = true, edit = true, multiedit = true, edit_lines = true, insert_lines = true }
on("ToolDone", function(_, c, data)
  local now = c.now or c.last
  if not now then
    return
  end
  local started = now.running[data.tool_id]
  now.running[data.tool_id] = nil
  now.asked = motion.clock() -- the model goes on from here
  if not now.subscription then
    now.phase, now.doing, now.lines = "waiting", "", 0
  end
  local todos = data.tool == "todo_write" and not data.is_error and type(data.input) == "table" and data.input.todos
  if type(todos) == "table" then
    c.todo = {}
    for _, t in ipairs(todos) do
      if type(t) == "table" and t.status ~= "cancelled" then
        c.todo[#c.todo + 1] = { text = tostring(t.content or ""), state = t.status }
      end
    end
  end
  now.edited = now.edited or not data.is_error and EDITS[data.tool]
  local ms = data.duration_ms or started and motion.clock() - started.at
  if ms then
    local what = argument(data.input or {})
    c.calls[data.tool_id] = c.calls[data.tool_id] or util.short(what, 200)
    c.tool_of[data.tool_id or ""] = c.tool_of[data.tool_id or ""] or data.tool
    c.begun = c.begun or {}
    c.begun[data.tool_id] = motion.clock() - ms
    c.results[data.tool_id] = { state = data.is_error and "failed" or "done", s = ms / 1000, at = motion.clock() }
    -- About four characters are one token
    now.steps[#now.steps + 1] = { name = data.tool, what = what, ms = ms, tokens = (data.bytes or 0) / 4, failed = data.is_error }
  end
end)

on("TurnComplete", function(session, c, data)
  -- What each subagent was asked for
  for _, part in ipairs(not data.id and type(data.message) == "table" and type(data.message.content) == "table" and data.message.content or {}) do
    if part.type == "tool_use" and part.name == "task" and type(part.input) == "table" then
      c.tasks[part.id] = part.input
    end
  end
  local agent = data.id and c.agents[data.id]
  if agent then
    agent.tokens = data.context_size or agent.tokens
  elseif c.now then
    local now, before = c.now, c.now.counted or 0
    update(session, now)
    if not now.subscription then
      local s = (motion.clock() - now.asked) / 1000
      if s > 0.25 and now.down - before > 10 then
        now.tokens, now.seconds = now.tokens + now.down - before, now.seconds + s
        now.rate, now.measured = now.tokens / now.seconds, true
      end
      now.counted = now.down
      now.phase, now.doing, now.lines = "waiting", "", 0
      now.asked = motion.clock()
    end
  end
end)

on("TaskStatusChanged", function(_, c, data)
  -- A tool that was moved to the background goes on as a task with the same id
  if c.moved[data.id] or (data.plugin and c.calls[data.id] and not c.agents[data.id]) then
    local b = c.moved[data.id]
    if data.status == "working" then
      c.moved[data.id] = b or { id = data.id, name = data.name == c.calls[data.id] and data.name or data.name .. " " .. c.calls[data.id], at = c.begun and c.begun[data.id] or motion.clock(), tool = c.tool_of[data.id] }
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
    a = { id = data.id, name = data.name, at = motion.clock(), nr = 0, plugin = data.plugin }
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

-- One line below an answer that did something: how long, which changes. A click opens the changes.
local results = 0
local function result(session, now, state)
  if #now.steps == 0 and now.s < 20 then
    return -- a plain answer needs no summary
  end
  results += 1
  local id = ("result-%d-%d"):format(motion.clock() // 1, results)
  maki.async.spawn(function()
    local parts = { util.time(now.s) }
    local files, plus, minus = 0, 0, 0
    local ok, changed = pcall(changes.count, session)
    for _, n in pairs(now.wrote and ok and changed or {}) do
      files, plus, minus = files + 1, plus + n[1], minus + n[2]
    end
    if files > 0 then
      parts[#parts + 1] = ("%d file%s  +%d -%d"):format(files, files == 1 and "" or "s", plus, minus)
    end
    if #now.steps > 0 then
      parts[#parts + 1] = ("%d step%s"):format(#now.steps, #now.steps == 1 and "" or "s")
    end
    parts[#parts + 1] = now.checked
    maki.ui.chat_item({ id = id, session = session, label = "result", title = table.concat(parts, "    ") .. (files > 0 and "    click for the changes" or ""), status = state })
  end)
end

local function finish(session, c, data)
  local now = c.now
  if not now then
    return
  end
  update(session, now)
  now.s = (motion.clock() - now.at) / 1000
  now.running = {}
  if now.measured and now.rate and (now.model or "") ~= "" then
    info.measured(now.model, now.rate, now.first)
  end
  c.now, c.last = nil, now
  now.checked, c.checked = c.checked, nil -- from project.lua, which may be ahead of the events
  c.results.turn = { state = not data.reason and (data.status and "stopped" or "failed") or data.reason == "cancelled" and "stopped" or "done", s = now.s }
  now.wrote = (now.changed or 0) > 0 or now.edited
  result(session, now, c.results.turn.state == "stopped" and "cancelled" or c.results.turn.state)
  c.turns[#c.turns + 1] = { text = now.text, s = now.s, up = now.up, down = now.down }
  if #c.turns > KEEP then
    table.remove(c.turns, 1)
  end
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
