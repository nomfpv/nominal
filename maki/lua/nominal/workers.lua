-- Everything known about the workers of a chat, wherever they come from: started by the workers tool or by Claude and Gemini with
-- `nominal agent run` (~/.nominal/agents), subagents of Claude itself (the bridge writes them down), and maki's own tasks.
-- They all look the same to the board above the input, the overview (Alt+W) and the card in the chat.
local util = require("nominal.util")
local motion = require("nominal.motion")
local meter = require("nominal.meter")
local shader = require("nominal.shader")
local info = require("nominal.info")
local sent = require("nominal.sent")
local C = motion.COLORS
local M = {}

local home = maki.fs.joinpath(maki.uv.os_homedir(), ".nominal")
M.DIR = util.env("NOMINAL_AGENTS_DIR") or maki.fs.joinpath(home, "agents")
local FRESH = 350 -- ms: how old what we know may be
local QUIET = 20000 -- ms without a sign of life: it has ended without saying so
local WAVE = 15000 -- ms: later than this after the last one ended it is a new group. Those of one call of the tool belong together anyway.
local STAYS = (tonumber(util.env("NOMINAL_WORKERS_STAY")) or 180) * 1000 -- ms an ended one stays on the lists
M.YELLOW, M.BLUE = "#e8cfa0", "#a4bcff"

M.STATES = {
  waiting = { "starting", M.YELLOW, "○", light = "waiting" },
  running = { "working", C.teal, "spin" },
  done = { "done", C.green, "✓", light = "done" },
  failed = { "failed", C.red, "✗", light = "failed" },
  stopped = { "stopped", C.dim, "■", light = "rest" },
}
local SPIN = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
-- What may be stopped by a click: a worker of nominal or a task of maki. One of Claude's stops with its answer
function M.stoppable(w)
  return not w.ended and (w.source == "agent" or w.source == "task")
end
-- Whether it is on the screen: a worker open in the main window, a command with its output in the live panel
function M.in_sight(session, w, open)
  if w.who == "command" then
    return require("nominal.live").showing(session, w.id)
  end
  return w.id == open
end
function M.mark(w, now)
  local mark = M.STATES[w.state][3]
  return mark ~= "spin" and mark or shader.on() and SPIN[math.floor(now / 90) % #SPIN + 1] or "▸"
end

local chats = {} -- session -> { by = id -> worker, list, read }
local function chat(session)
  local c = chats[session]
  if not c then
    c = { by = {}, list = {}, read = -math.huge, asked = {} }
    chats[session] = c
  end
  return c
end

-- As the launcher and the bridge name a chat
function M.chat_name(session)
  return (session:gsub("[^%w%-]", ""):sub(1, 80))
end

local WHO = { claude = "Claude", gemini = "Gemini" }
-- Who works: the model by its name, or whose agent it is
local function who(agent, model)
  agent = type(agent) == "string" and agent or nil -- what the file doesn't know is JSON null, and that is no nil
  if type(model) == "string" and model ~= "" then
    return info.name(model), shader.family((agent == "gemini" and "gemini " or agent == "claude" and "claude " or "") .. model)
  end
  return WHO[agent] or "nominal", shader.family(agent == "gemini" and "gemini" or agent or "")
end

-- on: what it really works with, once that is known. asked: the effort that was wanted
local function runs(w, on, model, asked)
  on = type(on) == "table" and on or {}
  w.sure = type(on.effort) == "string"
  w.model = type(on.model) == "string" and on.model or type(model) == "string" and model ~= "" and model or w.model
  w.asked_effort = type(asked) == "string" and asked ~= "" and asked or w.asked_effort
  w.effort = w.sure and on.effort or w.asked_effort
end

local ENDS = { done = "done", completed = "done", error = "failed", failed = "failed", timeout = "failed", stopped = "stopped", died = "stopped", killed = "stopped" }
local function text(v)
  return type(v) == "string" and v or ""
end

local function name_of(name, task)
  name = util.trim(text(name))
  return name ~= "" and name or util.short(text(task), 40)
end

-- From the file of an agent
local function agent(w, a, now)
  local ended = tonumber(a.ended)
  w.state = a.status == "running" and "running" or ENDS[a.status] or "stopped"
  if w.state == "running" and now - (tonumber(a.seen) or tonumber(a.started) or 0) > QUIET then
    w.state, ended = "stopped", tonumber(a.seen) or now
  end
  w.at, w.ended = tonumber(a.started) or w.at or now, w.state ~= "running" and (ended or now) or nil
  w.name, w.task = name_of(a.name, a.task), text(a.task)
  runs(w, a.runs_on, a.model, a.effort)
  w.who, w.family = who(a.agent, w.model)
  w.tools, w.cost = tonumber(a.tools) or 0, tonumber(a.cost) or 0
  local used = (tonumber(a.read) or 0) + (tonumber(a.written) or 0)
  w.tokens = used > 0 and w.ended and used or tonumber(a.context) or used
  w.step, w.report, w.error = text(a.step), text(a.report), text(a.error)
  if a.status == "timeout" then
    w.error = "it ran out of time"
  end
  -- Of an answer in JSON only what it says
  w.error = w.error:match('"message"%s*:%s*"([^"]+)"') or w.error
  w.read_only, w.cwd = a.read_only == true, text(a.cwd)
end

local function read_agents(session, c, now)
  local dir = maki.fs.joinpath(M.DIR, "chat-" .. M.chat_name(session))
  for _, e in ipairs(maki.fs.metadata(dir) and maki.fs.dir(dir) or {}) do
    local id = e[1]
    if not c.by[id] then
      c.by[id] = { id = id, source = "agent", state = "waiting", at = now, name = id, tools = 0 }
    end
  end
  for id, w in pairs(c.by) do
    if w.source == "agent" then
      local f = maki.fs.joinpath(M.DIR, id .. ".json")
      -- Also one that has ended, but only when its file has changed since: --resume runs it again under the same id
      local meta = maki.fs.metadata(f)
      local a = meta and (not meta.mtime or not w.ended or w.stamp ~= meta.mtime or w.bytes ~= meta.size) and util.read_json(f) or nil
      if a and w.cut and (tonumber(a.started) or 0) < w.cut then
        a = nil -- the run it belonged to was stopped with the answer; only one with a newer started comes back
      end
      if a then
        w.stamp, w.bytes = meta.mtime, meta.size
        local ended = w.ended
        agent(w, a, now)
        if w.state == "running" then
          w.cut = nil
          if ended then
            require("nominal.stage").wake() -- the board may have ended while it was away
          end
        end
      elseif not meta and not w.asked and not w.ended then -- only its mark is left
        w.state, w.ended = "stopped", w.at
      end
    end
  end
end

local function read_claude(session, c, now)
  local f = maki.fs.joinpath(home, "bridge", "spent-" .. M.chat_name(session) .. ".json")
  local all = maki.fs.metadata(f) and (util.read_json(f) or {}).workers
  if type(all) ~= "table" then
    return
  end
  local works = meter.chat(session).now ~= nil
  for id, a in pairs(all) do
    local w = c.by[id] or { id = id, source = "claude" }
    c.by[id] = w
    a.agent, a.seen = "claude", now
    agent(w, a, now)
    w.steps = type(a.steps) == "table" and a.steps or {}
    if w.state == "running" and not works and a.background ~= true and a.live ~= true then
      w.state, w.ended = "stopped", now -- the answer it belonged to was stopped
    end
  end
  for id, w in pairs(c.by) do
    if w.source == "claude" and not w.ended and not all[id] then
      w.state, w.ended = "stopped", now
    end
  end
end

local function read_tasks(session, c)
  local model, listed = nil, {}
  for _, a in ipairs(meter.workers(session)) do
    listed[a.id] = true
    local w = c.by[a.id] or { id = a.id, source = "task", tools = 0 }
    c.by[a.id] = w
    if a.plugin == "batch" or a.plugin == "bash" then
      -- A command that went to the background: no model works on it
      w.who, w.family, w.sure = "command", "default", true
    elseif not w.sure then
      local asked = meter.asked(session, a.id)
      model = model or (maki.session.read({ session = session }) or {}).model or ""
      local front = maki.model.get() or {}
      local same = not asked.model and not asked.model_tier and front.spec == model -- as the chat itself
      runs(w, sent.of(asked.prompt), asked.model or not asked.model_tier and model or nil, asked.thinking or same and front.thinking_shown)
      w.who, w.family = who(nil, w.model)
    end
    local r = a.ended and meter.result(session, a.id)
    w.name, w.at, w.ended, w.tokens = a.name, a.at, a.ended, a.tokens
    w.state = not a.ended and "running" or type(r) == "table" and r.state or "done"
  end
  -- A task can end and leave the list between two looks: it is over, with the result that was noted for it
  for id, w in pairs(c.by) do
    if w.source == "task" and not w.ended and not listed[id] then
      local r = meter.result(session, id)
      w.state, w.ended = type(r) == "table" and r.state or "done", motion.clock()
    end
  end
end

-- All workers of a chat, the oldest first
function M.list(session)
  local c, now = chat(session), motion.clock()
  if now - c.read < FRESH then
    return c.list
  end
  c.read = now
  read_agents(session, c, now)
  read_claude(session, c, now)
  read_tasks(session, c)
  local out = {}
  for _, w in pairs(c.by) do
    w.born = w.born or w.at -- its place stays
    out[#out + 1] = w
  end
  table.sort(out, function(a, b)
    if a.born ~= b.born then
      return a.born < b.born
    end
    return a.id < b.id
  end)
  c.list = out
  return out
end

-- Those worth a place on a list: they work, or ended a moment ago. keep: the one that is looked at right now
function M.recent(list, now, keep)
  local out = {}
  for _, w in ipairs(list) do
    if not w.ended or now - w.ended < STAYS or w.id == keep then
      out[#out + 1] = w
    end
  end
  return out
end

-- Those that belong together: all that started while others of them were still working
function M.wave(session)
  local out, busy = {}, -math.huge
  for _, w in ipairs(M.list(session)) do
    if w.born > busy + (w.asked and 0 or WAVE) then
      out = {}
    end
    out[#out + 1] = w
    busy = math.max(busy, w.ended or math.huge)
  end
  return out
end

function M.count(list)
  local n = { all = #list, waiting = 0, running = 0, done = 0, failed = 0, stopped = 0, tools = 0, tokens = 0, cost = 0 }
  for _, w in ipairs(list) do
    n[w.state] += 1
    n.tools += w.tools or 0
    n.tokens += w.tokens or 0
    n.cost += w.cost or 0
    n.from = math.min(n.from or w.at, w.at)
    n.to = math.max(n.to or 0, w.ended or 0)
  end
  n.works = n.waiting + n.running
  n.ended = n.all - n.works
  return n
end

-- One that is about to start: it is there at once, not when its program is
function M.expect(session, id, w)
  w.id, w.source, w.state, w.at, w.tools, w.asked = id, "agent", "waiting", motion.clock(), 0, true
  runs(w, nil, w.model, w.effort)
  w.who, w.family = who(w.agent, w.model)
  local c = chat(session)
  c.nr = (c.nr or 0) + 1
  w.born = w.at + c.nr / 1000 -- in the order they were asked for
  c.by[id] = w
  c.read = -math.huge
end
-- Its program has ended. why: what it said if it never got to work
function M.gone(session, id, state, why)
  local c = chat(session)
  local w = c.by[id]
  c.read = -math.huge
  M.list(session)
  if w and not w.ended then
    w.state, w.ended, w.error = state, motion.clock(), why or w.error
  end
  return w
end

-- Stopped together with the answer. Called where nothing may wait, so no files are read here.
function M.cut(session, id)
  local w = chat(session).by[id]
  if w and not w.ended then
    w.state, w.ended, w.cut = "stopped", motion.clock(), motion.clock()
  end
end

function M.stop(session, w)
  if w.ended then
    return nil, "It has already ended"
  elseif w.who == "command" then -- as kill in the live panel: the model hears that the user stopped it
    return require("nominal.live").stop(session, w.id)
  elseif w.source == "agent" then
    return maki.fs.write(maki.fs.joinpath(M.DIR, w.id .. ".stop"), "")
  elseif w.source == "task" then
    return maki.task.stop(w.id, { session = session })
  end
  return nil, "This one belongs to Claude's answer. Esc Esc stops the answer and all of them."
end

-- What it did so far, a line for each step
function M.steps(w)
  if w.source == "agent" then
    local all = maki.split(util.trim(maki.fs.read(maki.fs.joinpath(M.DIR, w.id .. ".log")) or ""), "\n")
    if all[#all] and not all[#all]:find("^%s*%d+s ") then
      all[#all] = nil -- how it ended is known
    end
    return all
  end
  return w.steps or {}
end

function M.time(w, now)
  return util.time(math.max((w.ended or now) - w.at, 0) // 1000)
end

-- The exact model, and the effort
function M.model(w)
  return w.model and w.model:match("([^/]+)$") or w.who or "not known yet"
end
function M.effort(w)
  if not w.effort then
    return "effort not known" .. (w.ended and "" or " yet")
  elseif w.effort == "off" then
    return "no thinking"
  end
  local other = w.sure and w.asked_effort and w.asked_effort ~= w.effort and w.asked_effort
  return "effort " .. w.effort .. (other and (" (asked: %s)"):format(other) or not w.sure and " (asked)" or "")
end
-- "Opus 5.6 · high"
function M.short(w)
  return (w.who or "") .. (w.effort and " · " .. w.effort or "")
end

-- A click on its icon: the line tells what it runs on, until the next click. The worker itself doesn't notice.
function M.flip(session, id)
  for _, w in ipairs(M.list(session)) do
    if w.id == id then
      w.facts = not w.facts
    end
  end
  meter.changed(session)
  require("nominal.stage").wake()
end
function M.icon(w)
  local icon, color = shader.icon(w.family)
  return { icon, { fg = color } }
end

-- What is worth saying about it in one line: what it does now, or how it ended
function M.says(w)
  local s
  if w.state == "failed" then
    s = w.error ~= "" and w.error or "failed"
  elseif w.state == "done" then
    s = (w.report or ""):match("[^\r\n]*%w[^\r\n]*") or "done"
  elseif w.state == "stopped" then
    s = "stopped"
  elseif w.state == "waiting" then
    s = "starting"
  else
    s = w.step or ""
  end
  return (tostring(s):gsub("^[#%s>*-]+", ""):gsub("%*%*", ""):gsub("`", ""):gsub("^▸%s*", ""):gsub("%s+", " "))
end

function M.forget(session)
  chats[session] = nil
end
maki.api.create_autocmd("SessionEnd", {
  callback = function(ev)
    M.forget(ev.data.session_id)
  end,
})

-- ---- Drawing

function M.fit(s, cells)
  s = util.short(s, math.max(cells, 1))
  while maki.ui.display_width(s) > cells and #s > 0 do
    s = util.short(s, math.max((utf8.len(s) or 2) - 2, 1))
  end
  return s .. (" "):rep(math.max(cells - maki.ui.display_width(s), 0))
end

local function rgb(c, k)
  local g = 14
  return ("#%02x%02x%02x"):format(g + (c[1] - g) * k + 0.5, g + (c[2] - g) * k + 0.5, g + (c[3] - g) * k + 0.5)
end

-- The light of a worker: it runs while it works, and stands still in the colour of how it ended. In the Nominal window of
-- Windows Terminal the graphics card draws it, elsewhere it is made of characters.
function M.lane(w, cells, now, row)
  local state = M.STATES[w.state]
  if shader.gpu() then
    return shader.area(row % 2 == 0 and shader.LANE or shader.LANE2, state.light or w.family, w.state == "running" and 1 or 0.6, cells, 1)[1]
  end
  if state.light or not shader.on() then
    return { { ("─"):rep(cells), { fg = motion.mix(C.ground, state[2], 0.55) } } }
  end
  local spans, light = {}, shader.light(w.family)
  local head = ((now + (w.at % 1700)) % 1700) / 1700 * (cells + 9) - 1
  for x = 0, cells - 1 do
    local behind = head - x
    spans[#spans + 1] = { "━", { fg = rgb(light, behind < 0 and 0.12 or math.max(1 - behind / 8, 0.12)) } }
  end
  return spans
end

-- How far they are: all of them as one bar
function M.progress(n, cells, now)
  local share = n.all > 0 and n.ended / n.all or 0
  local color = n.works > 0 and "default" or n.failed > n.done and "failed" or n.done > 0 and "done" or "rest"
  if shader.gpu() then
    return shader.area(shader.BAR, color, share, cells, 1)[1]
  end
  local full = math.floor(share * cells + 0.5)
  return {
    { ("━"):rep(full), { fg = color == "default" and C.accent or color == "failed" and C.red or color == "rest" and C.dim or C.green } },
    { ("─"):rep(cells - full), { fg = C.line } },
  }
end

local function join(out, spans)
  for _, s in ipairs(spans) do
    out[#out + 1] = s
  end
end

-- "5 of 12 done · 6 working · 1 failed"
function M.sum(n)
  local out = { { ("%d of %d done"):format(n.done, n.all), { fg = n.works == 0 and n.done == n.all and C.green or C.text } } }
  for _, k in ipairs({ "running", "waiting", "failed", "stopped" }) do
    if n[k] > 0 then
      out[#out + 1] = { "  ·  ", { fg = C.line } }
      out[#out + 1] = { n[k] .. " " .. M.STATES[k][1], { fg = M.STATES[k][2] } }
    end
  end
  return out
end

-- In a line that begins with " ▸ ◆  ": the icon and the cells next to it
function M.on_icon(col)
  return col >= 3 and col <= 6
end

-- One worker in one line of that many cells
local BLANK = "\u{2800}" -- empty, but no whitespace

function M.row(w, width, now, row, seen)
  local state = M.STATES[w.state]
  width -= 3 -- room for its ✕
  -- As on the right side: filled when it is shown, a ring while it works, else how it ended
  local mark = seen and "●" or state[3] == "spin" and "○" or state[3]
  local out = { { " " }, { mark .. " ", { fg = seen and C.bright or state[2], bold = true } } }
  local name = math.clamp(width // 5, 12, 26)
  out[#out + 1] = M.icon(w)
  -- Filled up with a blank that is no space: under the mouse the row lights up to its end as with a long name, not only
  -- up to the first wide gap
  local fitted = M.fit(w.name, name)
  local text = fitted:gsub("%s+$", "")
  out[#out + 1] = { text .. BLANK:rep(maki.ui.display_width(fitted) - maki.ui.display_width(text)) .. "  ", { fg = w.ended and C.text or C.bright, bold = not w.ended } }
  local used = 6 + name + 2
  if width >= 76 then
    join(out, M.lane(w, 10, now, row))
    out[#out + 1] = { "  " }
    used += 12
  end
  if width >= 104 and not w.facts then -- the exact words need the room
    out[#out + 1] = { M.fit(w.who or "", 19) .. "  ", { fg = rgb(shader.light(w.family), 0.8) } }
    used += 21
  end
  local right = {}
  if width >= 92 then
    right[#right + 1] = (w.tools or 0) > 0 and ("%3d tool%s"):format(w.tools, w.tools == 1 and " " or "s") or (" "):rep(9)
    right[#right + 1] = ("%7s"):format((w.tokens or 0) > 0 and meter.count(w.tokens) or "")
  end
  local time = ("%8s "):format(M.time(w, now))
  local facts = table.concat(right, " ")
  -- Three blanks at least before the numbers: under the mouse the row lights up only to the first wide gap, and they are
  -- no part of it, also when what it does fills its room and the count of tools has three digits
  local gap = (" "):rep(math.max(3 - #facts:match("^ *"), 1))
  local room = math.max(width - used - #facts - #time - #gap, 1)
  out[#out + 1] = w.facts and { M.fit(M.model(w) .. "  ·  " .. M.effort(w), room), { fg = C.bright } }
    or { M.fit(M.says(w), room), { fg = w.state == "failed" and C.red or w.ended and C.dim or C.text } }
  out[#out + 1] = { gap .. facts, "dim" }
  out[#out + 1] = { time, { fg = w.state == "running" and C.text or state[2] } }
  out[#out + 1] = M.stoppable(w) and { "  ✕", "tool_error" } or { "   " }
  return out
end

-- The same without movement, for the card in the chat
function M.line(w, width, now)
  local state = M.STATES[w.state]
  local mark = state[3] == "spin" and "▸" or state[3]
  local name, time = math.clamp(width // 4, 12, 26), ("%8s"):format(M.time(w, now))
  local who_ = width >= 90 and M.fit(w.who or "", 19) .. "  " or ""
  return {
    { mark .. " ", { fg = state[2], bold = true } },
    M.icon(w),
    { M.fit(w.name, name) .. "  ", { fg = C.text } },
    { who_, "dim" },
    { M.fit(M.says(w), math.max(width - name - 7 - maki.ui.display_width(who_) - #time, 1)), { fg = w.state == "failed" and C.red or C.dim } },
    { time, { fg = state[2] } },
  }
end

-- Many workers: a small tile for each
function M.tile(w, cells, now, seen)
  local state = M.STATES[w.state]
  local time = M.time(w, now)
  -- As in a row of its own: filled when it is shown, a ring while it works, else how it ended
  return {
    { " " .. (seen and "●" or state[3] == "spin" and "○" or state[3]) .. " ", { fg = seen and C.bright or state[2], bold = true } },
    M.icon(w),
    { M.fit(w.facts and M.short(w) or w.name, math.max(cells - 9 - #time, 4)) .. " ", { fg = w.ended and C.dim or rgb(shader.light(w.family), 0.9) } },
    { time .. "  ", { fg = w.ended and C.line or C.dim } },
  }
end

-- The board: how far all of them are, then each one. rows: how many lines it may have.
-- {left}: where it begins, like the chat. {open}: the one that is in the main window. Also returns who is on which line: a
-- function of the column, that also tells whether its icon is there; and per line of tiles the columns where each begins,
-- so that each answers the mouse on its own.
function M.board(list, width, now, rows, left, open, session)
  local at, tiles = {}, {}
  local pad = { (" "):rep(math.max((left or 0) - 1, 0)) }
  width -= #pad[1] + (left and left > 0 and left or 0)
  local n, out = M.count(list), {}
  list = M.recent(list, now, open) -- the head goes on counting all of them
  local head = { { " " }, { "Workers  ", { fg = C.bright, bold = true } } }
  local used = 10
  if width >= 70 then
    local cells = math.clamp(width // 7, 12, 26)
    join(head, M.progress(n, cells, now))
    head[#head + 1] = { "   " }
    used += cells + 3
  end
  for _, s in ipairs(M.sum(n)) do
    head[#head + 1] = s
    used += maki.ui.display_width(s[1])
  end
  local key, does = util.keys(" Alt+W "), "all of them "
  local facts = util.time(math.max((n.works > 0 and now or n.to) - n.from, 0) // 1000) .. "  "
  if width - used > 60 and n.tokens > 0 then
    facts = meter.count(n.tokens) .. " tokens  ·  " .. facts
  end
  local room = width - used - maki.ui.display_width(facts .. key) - #does
  if room >= 1 then
    head[#head + 1] = { (" "):rep(room) }
    head[#head + 1] = { facts, "dim" }
    head[#head + 1] = { key, "keybind_key" }
    head[#head + 1] = { does, "dim" }
  end
  table.insert(head, 1, pad)
  out[1] = head
  rows -= 1
  if #list <= rows then
    for i, w in ipairs(list) do
      local line = M.row(w, width, now, i, M.in_sight(session, w, open))
      table.insert(line, 1, pad)
      out[#out + 1] = line
      local cells = 0
      for _, span in ipairs(line) do
        cells += maki.ui.display_width(span[1])
      end
      at[#out] = function(col)
        if M.stoppable(w) and col >= cells - 1 then
          return w.id, "stop"
        end
        return w.id, M.on_icon(col - #pad[1]) and "icon" or nil
      end
    end
    return out, at, tiles
  end
  -- Too many for a line each: those that work come first, then what went wrong, then the rest
  local order, rank = table.clone(list), { running = 1, failed = 2, waiting = 3, stopped = 4, done = 5 }
  local columns = math.clamp(math.ceil(#list / rows), 1, math.max(width // 30, 1))
  if columns * rows < #list then
    table.sort(order, function(a, b)
      if rank[a.state] ~= rank[b.state] then
        return rank[a.state] < rank[b.state]
      elseif a.born ~= b.born then
        return a.born < b.born
      end
      return a.id < b.id
    end)
  end
  local shown = columns * rows < #list and columns * (rows - 1) or #list
  local cells, lines = width // columns, math.ceil(shown / columns)
  for y = 1, lines do
    local line = { pad }
    at[#out + 1] = function(col)
      local x = math.clamp((col - 1 - #pad[1]) // cells, 0, columns - 1)
      local w = x * lines + y <= shown and order[x * lines + y]
      return w and w.id, M.on_icon(col - #pad[1] - x * cells) and "icon" or nil
    end
    tiles[#out + 1] = {}
    for x = 0, columns - 1 do
      local w = order[x * lines + y]
      if w and x * lines + y <= shown then
        tiles[#out + 1][x + 1] = #pad[1] + x * cells
        join(line, M.tile(w, cells, now, M.in_sight(session, w, open)))
      end
    end
    out[#out + 1] = line
  end
  if shown < #list then
    out[#out + 1] = { { util.keys("   and %d more, Alt+W shows all of them"):format(#list - shown), "dim" } }
  end
  return out, at, tiles
end

return M
