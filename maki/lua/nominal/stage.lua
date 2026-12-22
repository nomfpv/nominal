-- The strip above the input: one line for everything that is going on, with its state in words for as long as it lasts. Running,
-- in the background, waiting, stopping, a goal, plan mode, workers: what it is, what it is doing, how long, and the key for it.
-- A line stays the same line when its state changes, so you see a command go to the background or end.
-- The movement says something too: light runs through what works right now, what is in the background only breathes, and what
-- waits stands still. Without anything going on there is no strip and nothing runs.
local util = require("nominal.util")
local motion = require("nominal.motion")
local meter = require("nominal.meter")
local C = motion.COLORS

local MAX = 6 -- lines
local FAST, SLOW = 50, 250 -- ms between frames: while something runs, and with only calm lines
local CHANGE = 420 -- ms for a change of state
local SHOW = 350 -- a tool that is done sooner gets no line: they would only flicker
local STAY = { done = 1400, failed = 5000, stopped = 2600, told = 2600 } -- how long an ended line stays
local BLUE, YELLOW, VIOLET = "#8cbcf5", "#e5c890", "#ca9ee6"

local STATES = {
  working = { "working", C.accent, "spin", sweep = true },
  running = { "running", C.accent, "spin", sweep = true },
  worker = { "worker", VIOLET, "spin", sweep = true },
  background = { "in the background", BLUE, "↗", breathe = true },
  waiting = { "waiting", YELLOW, "●" },
  stopping = { "stopping", C.red, "spin", sweep = true },
  shortening = { "summarizing", VIOLET, "spin", sweep = true },
  goal = { "goal", C.green, "◆", breathe = true },
  paused = { "goal paused", YELLOW, "◆" },
  plan = { "plan mode", BLUE, "○" },
  done = { "done", C.green, "✓", ended = true },
  failed = { "failed", C.red, "✗", ended = true },
  stopped = { "stopped", C.red, "✗", ended = true },
  told = { "now", C.green, "▸", ended = true },
}
local SPIN = { "▘", "▝", "▗", "▖" }
local TAG = 18 -- cells for the state

local M = {}
local still = util.env("NOMINAL_STILL") ~= nil
local win, buf, owner, height
local shrink_at
local ticking = false
local strips = {} -- session -> { lines, slow }

local function strip(session)
  local s = strips[session]
  if not s then
    s = { lines = {}, notes = {}, slow = 0 }
    strips[session] = s
  end
  return s
end

-- ---- What is going on

-- Every source gives { key, state, text, at, info, hint }
local function collect(session, s, now)
  local out = {}
  local function add(line)
    out[#out + 1] = line
  end
  local m = meter.chat(session)
  if now - s.slow > 400 then -- these ask maki, the rest is known here
    s.slow = now
    local info = maki.session.read({ session = session }) or {}
    s.plan = info.mode == "plan"
    s.queue = info.queue and info.queue.count or 0
  end
  local commands = require("nominal.commands")
  local goal = require("nominal.goal").state(session)
  if s.plan then
    add({ key = "plan", state = "plan", text = "only reads and plans, changes nothing", hint = { "Tab", "build" } })
  end
  if goal then
    add({ key = "goal", state = goal.state, text = goal.text, info = goal.info, hint = goal.hint })
  end
  local turn = m.now
  if s.shortening then
    add({ key = "shortening", state = "shortening", text = "the older part of this chat, to make room", at = s.shortening })
  end
  if turn then
    local stopping = commands.stopping(session)
    add({
      key = "turn",
      state = stopping and "stopping" or "working",
      text = stopping and "the answer, then your message is sent" or turn.text ~= "" and turn.text or "on the answer",
      at = turn.at,
      info = meter.tokens(turn.up, turn.down),
      hint = not stopping and { "Esc Esc", "stop" } or nil,
    })
    local running = {}
    for id, r in pairs(turn.running) do
      if now - r.at > SHOW or s.lines[id] then
        running[#running + 1] = { key = id, state = "running", text = util.trim(r.name .. " " .. (r.what or "")), at = r.at }
        if meter.SHELLS[r.name] and turn.subscription ~= "antigravity" then
          running[#running].hint = { "Ctrl+B", "background" }
        end
      end
    end
    table.sort(running, function(a, b)
      return a.at < b.at
    end)
    for _, r in ipairs(running) do
      add(r)
    end
  end
  for _, a in ipairs(meter.workers(session)) do
    if not a.ended then
      add({ key = a.id, state = "worker", text = a.name, at = a.at, info = a.tokens and meter.count(a.tokens) .. " tokens" })
    end
  end
  for _, b in ipairs(meter.behind(session)) do
    add({ key = b.id, state = "background", text = b.name, at = b.at, hint = not b.inside and { "Ctrl+X", "tasks" } or nil })
  end
  if (s.queue or 0) > 0 and turn then
    add({
      key = "queue",
      state = "waiting",
      text = s.queue == 1 and "your message, until the answer is done" or s.queue .. " messages, until the answer is done",
      hint = { "Alt+S", "send now" },
    })
  end
  for _, n in ipairs(s.notes) do
    add(n)
  end
  s.notes = {}
  return out
end

-- Brings the known lines in step with what goes on. Lines keep their place; what is gone turns into its result first.
local function follow(session, s, now)
  local present = {}
  for _, new in ipairs(collect(session, s, now)) do
    present[new.key] = true
    local line = s.lines[new.key]
    if not line then
      s.count = (s.count or 0) + 1
      line = { born = now, nr = s.count, changed = now }
      s.lines[new.key] = line
    elseif line.state ~= new.state then
      line.from, line.changed = line.state, now
    end
    line.state, line.text, line.at, line.info, line.hint = new.state, new.text, new.at, new.info, new.hint
    line.took = nil
  end
  for key, line in pairs(s.lines) do
    local ends = STATES[line.state].ended
    if not present[key] and not ends then
      local result = meter.result(session, key)
      if result == "soon" then -- it may be on its way to the background
        present[key] = true
      elseif result then
        line.from, line.changed, line.hint = line.state, now, nil
        line.state = result.state
        line.took = result.s
      else
        s.lines[key] = nil
      end
    elseif ends and now - line.changed > STAY[line.state] then
      s.lines[key] = nil
    end
  end
  local lines = {}
  for _, line in pairs(s.lines) do
    lines[#lines + 1] = line
  end
  table.sort(lines, function(a, b)
    return a.nr < b.nr
  end)
  return lines
end

-- ---- Drawing

-- The old word turns into the new one from left to right, its colour with it
local function tag(line, now)
  local to = STATES[line.state]
  local t = still and 1 or math.clamp((now - line.changed) / CHANGE, 0, 1)
  local from = line.from and STATES[line.from] or nil
  if t >= 1 or not from then
    return { { ("%-" .. TAG .. "s"):format(to[1]), { fg = to[2], bold = true } } }
  end
  local edge = math.floor(motion.out(t) * TAG)
  local a, b = ("%-" .. TAG .. "s"):format(to[1]), ("%-" .. TAG .. "s"):format(from[1])
  return {
    { a:sub(1, edge), { fg = motion.mix(C.bright, to[2], t), bold = true } },
    { edge < TAG and "▌" or "", { fg = C.bright } },
    { b:sub(edge + 2), { fg = from[2] } },
  }
end

local function body(line, text, now)
  local state = STATES[line.state]
  local since = now - line.changed
  if still then
    return { { text, state.ended and "dim" or "foreground" } }
  end
  -- A result runs through the line once, then the line steps back. A move to the background does the same in its colour.
  local wave = (state.ended or line.from) and since < CHANGE
  if not wave and not state.sweep then
    local base = state.ended and C.dim or C.text
    if state.breathe then
      base = motion.mix(C.dim, C.text, 0.5 + 0.5 * math.sin(now / 900))
    end
    return { { text, { fg = base } } }
  end
  local spans, x, cells = {}, 0, math.max(utf8.len(text) or #text, 1)
  local edge = wave and motion.out(since / CHANGE) * (cells + 12) or (now % 2200) / 2200 * (cells + 40) - 6
  local last, run
  for _, code in utf8.codes(text) do
    local color
    if wave then
      local behind = edge - x
      color = behind <= 0 and C.text or motion.mix(state[2], state.ended and C.dim or C.text, behind / 12)
    else
      -- A white head with a tail in the colour of the state
      local behind = edge - x
      color = behind < 0 and motion.mix(C.bright, C.dim, -behind / 2)
        or behind < 3 and motion.mix(C.bright, state[2], behind / 3)
        or motion.mix(state[2], C.dim, (behind - 3) / 11)
    end
    if color == last then
      run[1] ..= utf8.char(code)
    else
      run = { utf8.char(code), { fg = color } }
      spans[#spans + 1], last = run, color
    end
    x += 1
  end
  return spans
end

local function draw(lines, width, now)
  local out = {}
  local shown = #lines > MAX and MAX - 1 or #lines
  for i = 1, shown do
    local line = lines[i]
    local state = STATES[line.state]
    local mark = state[3]
    if mark == "spin" then
      mark = still and "▸" or SPIN[math.floor(now / 110) % #SPIN + 1]
    end
    -- A new line comes in from the left
    local slide = still and 0 or math.floor((1 - motion.out(math.clamp((now - line.born) / 260, 0, 1))) * 8)
    local time = line.took and util.time(line.took) or line.at and util.time(math.max(now - line.at, 0) // 1000) or ""
    local right = {}
    if (line.info or "") ~= "" and width > 80 then
      right[#right + 1] = { line.info .. "  ", "dim" }
    end
    right[#right + 1] = { ("%7s"):format(time), { fg = line.took and state[2] or C.text } }
    if width > 70 then
      local key, does = table.unpack(line.hint or { "", "" })
      right[#right + 1] = { "  " .. key .. " ", "keybind_key" }
      right[#right + 1] = { does .. (" "):rep(math.max(18 - #key - #does, 0)), "dim" }
    end
    local used = 0
    for _, r in ipairs(right) do
      used += maki.ui.display_width(r[1])
    end
    local room = math.max(width - used - TAG - 6 - slide, 4)
    local text = util.short(line.text, room - 1)
    local spans = { { (" "):rep(1 + slide) }, { mark .. " ", { fg = state[2], bold = true } } }
    table.move(tag(line, now), 1, 3, #spans + 1, spans)
    table.move(body(line, text, now), 1, room, #spans + 1, spans)
    spans[#spans + 1] = { (" "):rep(math.max(room - maki.ui.display_width(text), 1)) }
    table.move(right, 1, #right, #spans + 1, spans)
    out[i] = spans
  end
  if shown < #lines then
    out[#out + 1] = { { ("   and %d more"):format(#lines - shown), "dim" } }
  end
  return out
end

-- ---- The window

local function close()
  if win then
    win:close()
  end
  win, owner, height, shrink_at = nil, nil, nil, nil
end

-- Grows at once but shrinks late: the chat above must not jump with every short command
local function place(session, rows, now)
  if owner ~= session or not win or not win:is_open() then
    close()
    buf = maki.ui.buf()
    win = maki.ui.open_win(buf, { split = "panel", height = rows, border = "none", focus = false, session = session })
    owner, height = session, rows
  elseif rows > height then
    win:set_config({ height = rows })
    height, shrink_at = rows, nil
  elseif rows < height then
    shrink_at = shrink_at or now + 900
    if now >= shrink_at then
      win:set_config({ height = rows })
      height, shrink_at = rows, nil
    end
  else
    shrink_at = nil
  end
end

local function wake()
  if ticking then
    return
  end
  ticking = true
  maki.async.spawn(function()
    local ok, err = pcall(function()
      while true do
        local session, size = maki.session.current(), maki.ui.terminal_size()
        if not session or not size or size.rows < 16 then
          return close()
        end
        local now = motion.clock()
        local lines = follow(session, strip(session), now)
        if #lines == 0 then
          return close()
        end
        place(session, math.min(#lines, MAX), now)
        -- The windows on the right take their part of the width
        local side = require("nominal.live").width(session) or meter.column(session) or 0
        buf:set_lines(draw(lines, size.cols - side, now))
        local fast = shrink_at ~= nil
        for _, l in ipairs(lines) do
          local st = STATES[l.state]
          fast = fast or st.sweep or now - l.changed < CHANGE or now - l.born < 300
        end
        maki.async.sleep(still and 500 or fast and FAST or SLOW)
      end
    end)
    ticking = false
    if not ok then
      maki.log.warn("activity strip: " .. tostring(err))
      close()
    end
  end)
end
M.wake = wake

-- Something that has just happened, for a moment
function M.tell(session, key, text)
  local s = strip(session)
  s.lines[key] = nil
  s.notes[#s.notes + 1] = { key = key, state = "told", text = text }
  wake()
end

-- ---- Events

maki.api.create_autocmd({
  "TurnStart", "ToolStart", "ToolDone", "TaskStatusChanged", "SessionStatusChanged", "SessionFocusChanged", "ModeChanged", "InputChanged",
}, {
  pattern = "*",
  callback = function(ev)
    if ev.event == "InputChanged" then -- Tab switches to plan mode without an event of its own
      local s = strips[owner or ""]
      if s then
        s.slow = 0
      end
    end
    wake()
  end,
})
maki.api.create_autocmd("ModelChanged", {
  callback = function(ev)
    local session = ev.data.session_id
    local model = ev.data.model
    if session and model then
      M.tell(session, "model", "answers come from " .. (model.spec or model.id or "?"))
    end
  end,
})
maki.api.create_autocmd("AutoCompacting", {
  callback = function(ev)
    strip(ev.data.session_id).shortening = motion.clock()
    wake()
  end,
})
maki.api.create_autocmd({ "CompactionDone", "TurnEnd", "TurnError" }, {
  callback = function(ev)
    local s = strip(ev.data.session_id)
    s.shortening = nil
    if ev.event == "CompactionDone" then
      local d = ev.data
      M.tell(d.session_id, "short", ("the chat is shorter: %s → %s tokens"):format(
        meter.count(d.context_size_before or 0), meter.count(d.context_size_after or 0)))
    end
  end,
})
maki.api.create_autocmd("SessionEnd", {
  callback = function(ev)
    strips[ev.data.session_id] = nil
  end,
})

return M
