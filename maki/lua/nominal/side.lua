-- The right side of a wide window: the plan and the changed files, and nothing else. It comes with the first of them. Alt+B
-- goes on to all details (speed, tokens, steps, limits, your questions) and then to nothing. The live output takes its place
-- while there is some. It learns everything from events: a long chat is never read again and again.
local util = require("nominal.util")
local changes = require("nominal.changes")

-- A changed file: its changes here, or with Ctrl the whole file in the desktop's editor (a script too, it is read there,
-- not run). Over SSH there is no desktop.
local function open_change(full, ctrl)
  if ctrl and not (util.env("SSH_CONNECTION") or util.env("SSH_TTY")) then
    local ok, err = util.helper("_open", "--edit", full)
    if ok then
      return maki.ui.flash("Opened " .. maki.fs.basename(full))
    end
    maki.ui.flash(err == "a program" and "A program is not opened from here" or tostring(err))
  end
  changes.diff(full)
end
local live = require("nominal.live")
local motion = require("nominal.motion")
local honest = require("nominal.honest")
local meter = require("nominal.meter")
local shader = require("nominal.shader")
local info = require("nominal.info")
local workers = require("nominal.workers")
local C = motion.COLORS

local CHAT, LEAST = 118, 82 -- columns the chat likes to have, and those it keeps in a smaller window
local MIN, MAX = 34, 64 -- with all details
local CALM = 38
local FRAME = 33 -- ms between two frames while something moves, more on a slow computer
local PAD = "   "

local MODES = { "calm", "all", "off" }
local mode = "calm"
local win, buf, owner, width, rows
local clickable_key -- the rows maki lights up under the mouse, as last told
local ticking = false
local chats = {} -- session -> what is known about it

local function chat(session)
  local c = chats[session]
  if not c then
    c = { asked = {}, files = {}, seen = {}, tokens = 0, cost = 0, cached = 0, sent = 0, shown = { tokens = 0, cost = 0 }, pulse = shader.new_pulse() }
    chats[session] = c
  end
  return c
end

-- ---- What is known

local function read_asked(session, c)
  c.asked = {}
  for _, m in ipairs(maki.session.messages({ session = session }) or {}) do
    if m.role == "user" and m.kind ~= "observation" and m.kind ~= "context_update" and m.display_text ~= "" then
      local text = m.display_text
      for _, part in ipairs(m.content or {}) do
        text = text or (part.type == "text" and part.text) or nil
      end
      if text and util.trim(text) ~= "" then
        c.asked[#c.asked + 1] = { text = util.short(text, 120) }
      end
    end
  end
  -- What each took, from the last one back
  local turns = meter.chat(session).turns
  local at = #turns
  for i = #c.asked, 1, -1 do
    for k = at, 1, -1 do
      if turns[k].text == c.asked[i].text then
        c.asked[i].turn, at = turns[k], k - 1
        break
      end
    end
  end
end

local function read_numbers(session, c)
  local s = maki.session.read({ session = session })
  if not s then
    return
  end
  local u = s.usage or {}
  c.tokens, c.window, c.cost = s.context_size or 0, s.context_window, s.cost or 0
  c.cached = u.cache_read_input_tokens or 0
  c.model = s.model
  c.limits = info.limits(s.model or "")
  local m = maki.model.get() or {}
  c.effort = m.spec == s.model and m.supports_thinking and tostring(m.thinking_shown or m.thinking or "") or nil
  c.sent = c.cached + (u.input_tokens or 0) + (u.cache_creation_input_tokens or 0)
end

-- Lines added and taken out of each file. One count at a time, and one more if something changed meanwhile.
local wake
local function count_lines(session, c)
  if c.counting then
    c.counting = "again"
    return
  end
  c.counting = "once"
  maki.async.spawn(function()
    repeat
      c.counting = "once"
      local ok, counts = pcall(changes.count, session, true)
      c.counts = ok and counts or c.counts
    until c.counting == "once"
    c.counting = nil
    if session == owner then
      wake()
    end
  end)
end

local function read_files(session, c)
  c.files = changes.files(session)
  if #c.files > 0 then
    count_lines(session, c)
  end
  for _, path in ipairs(c.files) do
    c.seen[path] = c.seen[path] or motion.clock()
  end
end

-- ---- Drawing

local count = meter.count

local WORDS = {
  waiting = "Waiting for the model", thinking = "Thinking", preparing = "Preparing a step", writing = "Writing", tool = "Running",
}
local SPARK, GREEN, RED = { 123, 224, 207 }, { 134, 214, 165 }, { 240, 144, 154 }
local ICE, TEAL = { 164, 188, 255 }, { 123, 224, 207 }

local function gradient(share)
  if share > 0.85 then
    return RED, RED
  elseif share > 0.6 then
    return { 232, 207, 160 }, { 232, 207, 160 }
  end
  return ICE, TEAL
end

-- The plan and the changes. Every line has the thin line that sets this side apart.
local function calm(c, now)
  local lines, clicks = {}, {}
  c.clicks = clicks
  local room = width - 6
  local function add(...)
    lines[#lines + 1] = { { "│", { fg = "#26262c" } }, { "  " }, ... }
  end
  local function head(name, note)
    add({ name, { fg = C.bright, bold = true } }, { (" "):rep(math.max(room - #name - #note, 1)) .. note, "dim" })
  end
  add()
  local todo, finished = meter.todo(owner)
  if #todo > 0 then
    head("Plan", ("%d of %d"):format(finished, #todo))
    add(table.unpack(shader.bar(finished / #todo, room, ICE, TEAL, c.started and finished < #todo and shader.on() and now)))
    add()
    local max = math.max(rows // 2 - 4, 4)
    local at = 1
    for i, t in ipairs(todo) do
      at = t.state ~= "completed" and at == 1 and i or at
    end
    local from = math.clamp(at - 1, 1, math.max(#todo - max + 1, 1))
    for i = from, math.min(from + max - 1, #todo) do
      local t = todo[i]
      if t.state == "completed" then
        add({ "✓  ", { fg = C.green } }, { util.short(t.text, room - 3), "dim" })
      elseif t.state == "in_progress" then
        add({ "●  ", { fg = C.teal } }, { util.short(t.text, room - 3), { fg = C.bright, bold = true } })
      else
        add({ "○  ", { fg = C.faint } }, { util.short(t.text, room - 3), "dim" })
      end
    end
    if #todo > max then
      add({ ("   %d in all"):format(#todo), "dim" })
    end
    add()
    add()
  end
  if #c.files > 0 then
    head("Changes", #c.files == 1 and "1 file" or #c.files .. " files")
    add({ ("─"):rep(room), { fg = C.line } })
    add()
    local max = math.max(rows - #lines - 5, 2)
    local cwd = (maki.uv.cwd() or ""):gsub("\\", "/") .. "/"
    for i, full in ipairs(c.files) do
      if i > max then
        add({ ("and %d more"):format(#c.files - max), "dim" })
        break
      end
      -- A new one comes in teal and cools down
      local t = math.clamp((now - (c.seen[full] or 0)) / 900, 0, 1)
      local n = c.counts and c.counts[full]
      local plus, minus = n and n[1] > 0 and "+" .. n[1] or "", n and n[2] > 0 and "-" .. n[2] or ""
      local path = full:gsub("\\", "/")
      path = path:sub(1, #cwd):lower() == cwd:lower() and path:sub(#cwd + 1) or path
      local numbers = plus .. (minus ~= "" and " " .. minus or "")
      local left = room - #numbers - 2
      if maki.ui.display_width(path) > left then
        path = "…/" .. maki.fs.basename(path)
      end
      path = util.short(path, left)
      add({ path .. (" "):rep(math.max(room - maki.ui.display_width(path) - #numbers, 1)), { fg = motion.mix(C.teal, C.text, t) } },
        { plus, { fg = C.green } }, { minus ~= "" and " " .. minus or "", { fg = C.red } })
      clicks[#lines] = function(_, ctrl)
        open_change(full, ctrl)
      end
    end
  end
  local open = require("nominal.inside").shown(owner)
  local list = workers.recent(workers.list(owner), now, open)
  if #list > 0 and rows - #lines > 6 then
    if #c.files > 0 then
      add()
      add()
    end
    local n = workers.count(list)
    head("Workers", n.works > 0 and n.works .. " working" or ("%d done"):format(n.done))
    add({ ("─"):rep(room), { fg = C.line } })
    add()
    add({ open and "‹  " or "●  ", { fg = open and C.accent or C.bright } }, { "Main chat", { fg = open and C.dim or C.bright, bold = not open } })
    clicks[#lines] = function()
      require("nominal.inside").back()
    end
    -- The newest, as many as there is room for. One whose icon was clicked takes one line more
    local from, free = #list + 1, rows - #lines - 1
    while from > 1 and (free >= (list[from - 1].facts and 2 or 1) or from == #list + 1) do
      from -= 1
      free -= list[from].facts and 2 or 1
    end
    for i = from, #list do
      local w = list[i]
      local state, time = workers.STATES[w.state], workers.time(w, now)
      local seen = workers.in_sight(owner, w, open)
      local mark = seen and "●" or state[3] == "spin" and "○" or state[3]
      local name = util.short(w.name, room - 7 - #time)
      add({ mark .. "  ", { fg = seen and C.bright or state[2] } }, workers.icon(w), { name, { fg = w.id == open and C.bright or w.ended and C.dim or C.text, bold = w.id == open } },
        { (" "):rep(math.max(room - 6 - maki.ui.display_width(name) - #time, 1)) .. time, { fg = w.ended and C.faint or C.teal } })
      clicks[#lines] = function(col)
        if col >= 6 and col <= 9 then -- "│  ✓  ◆  "
          return workers.flip(owner, w.id)
        end
        require("nominal.inside").open(owner, w.id)
      end
      if w.facts then
        local text = workers.model(w) .. " · " .. (w.effort or "?")
        add({ "      " .. util.short(maki.ui.display_width(text) > room - 6 and workers.short(w) or text, room - 6), "dim" })
        clicks[#lines] = function()
          workers.flip(owner, w.id)
        end
      end
    end
  end
  for _ = #lines + 1, rows do
    add()
  end
  return lines
end

local function details(c, now)
  local room = width - #PAD - 3
  local m = meter.chat(owner)
  local model = m.now and m.now.model or c.model or ""
  local lines = { "" }
  local clicks = {} -- line -> what a click on it does
  c.clicks = clicks
  local function add(...)
    lines[#lines + 1] = { { PAD }, ... }
  end
  local function click(fn)
    clicks[#lines] = fn
  end
  -- Something on the left, its numbers on the right
  local function row(mark, style, text, text_style, numbers)
    local left = room - 2 - maki.ui.display_width(numbers)
    text = util.short(text, math.max(left - 2, 6))
    add({ mark, style }, { text, text_style }, { (" "):rep(math.max(left - maki.ui.display_width(text), 1)) .. numbers, "dim" })
  end
  local function both(name, value, note)
    local rest = room - maki.ui.display_width(name) - maki.ui.display_width(value) - 2
    if not note or maki.ui.display_width(note) + 2 > rest then
      note = "" -- no room for it here
    end
    add({ name .. "  ", "bold" }, { value, "foreground" }, { (" "):rep(math.max(rest - maki.ui.display_width(note), 0)) .. note, "dim" })
  end

  -- The pulse: what goes on right now
  local tall = rows >= 34 and 10 or 6
  local gpu = shader.gpu()
  if gpu then
    for _, line in ipairs(shader.area(shader.CARD, c.pulse.state, c.pulse.power, room, tall / 2, PAD)) do
      lines[#lines + 1] = line
    end
    lines[#lines + 1] = ""
  elseif not c.fb or c.fbw ~= room or c.fbh ~= tall then
    c.fb, c.fbw, c.fbh = buffer.create(room * tall * 3), room, tall
  end
  if not gpu then
    shader.pulse(c.fb, room, tall, c.pulse, now)
    for _, line in ipairs(shader.rows(c.fb, room, tall, PAD)) do
      lines[#lines + 1] = line
    end
  end
  if c.started then
    local t = m.now or {}
    local state = meter.phase(owner) or "waiting"
    local word = WORDS[state] or "Working"
    if state == "tool" then
      local _, r = next(t.running or {})
      word = r and "Running " .. r.name or word
    elseif state == "writing" and not t.subscription then
      word = "Working"
    end
    local color = shader.STATES[state] and shader.STATES[state][1] or shader.STATES.rest[1]
    add({ word .. " ", { fg = ("#%02x%02x%02x"):format(color[1], color[2], color[3]), bold = true } },
      { util.short(meter.sum({ s = (now - c.started) // 1000, up = t.up, down = t.down }), math.max(room - #word - 1, 4)), "dim" })
  elseif c.ended then
    add({ c.failed and "Stopped " or "Done ", { fg = c.failed and C.red or C.green, bold = true } }, { m.last and "in " .. meter.sum(m.last) or "", "dim" })
    for _, note in ipairs(honest.notes(owner)) do
      add({ "! ", { fg = C.accent, bold = true } }, { util.short(note, room - 2), "foreground" })
    end
  end

  -- How fast
  local turn = m.now or m.last
  local known = info.speed(model)
  local rate = turn and turn.rate or known and known.rate
  if rate then
    local first = turn and turn.first or not turn and known and known.first
    both("Speed", ("%d tok/s"):format(rate + 0.5), first and ("began after %.1fs"):format(first / 1000))
    if known and #known.last > 2 then
      add(table.unpack(shader.curve(known.last, math.min(room, 40), shader.light(model))))
    end
  end
  lines[#lines + 1] = ""

  -- What is to do. A long list shows the part around the task it is at.
  local todo, finished = meter.todo(owner)
  if #todo > 0 then
    both("Tasks", ("%d of %d"):format(finished, #todo), finished == #todo and "all done" or "")
    add(table.unpack(shader.bar(finished / #todo, room, ICE, TEAL, c.started and shader.on() and now)))
    local max = math.max((rows - 30) // 3, 4)
    local at = 1
    for i, t in ipairs(todo) do
      at = t.state ~= "completed" and at == 1 and i or at
    end
    local from = math.clamp(at - 1, 1, math.max(#todo - max + 1, 1))
    for i = from, math.min(from + max - 1, #todo) do
      local t = todo[i]
      if t.state == "completed" then
        add({ "✓ ", { fg = C.green } }, { util.short(t.text, room - 2), "dim" })
      elseif t.state == "in_progress" then
        add({ "● ", { fg = C.teal } }, { util.short(t.text, room - 2), { fg = C.bright, bold = true } })
      else
        add({ "○ ", "dim" }, { util.short(t.text, room - 2), "foreground" })
      end
    end
    if #todo > max then
      add({ ("  %d in all"):format(#todo), "dim" })
    end
    lines[#lines + 1] = ""
  end

  -- What the answer is made of
  if turn then
    local before = #lines
    local steps, max = turn.steps, math.max((rows - 34) // 3, 3)
    if #steps > max then
      local ms = 0
      for i = 1, #steps - max do
        ms += steps[i].ms
      end
      row("  ", "dim", ("%d more"):format(#steps - max), "dim", util.time(ms / 1000))
    end
    for i = math.max(#steps - max + 1, 1), #steps do
      local s = steps[i]
      local what = s.what:find("^%a:\\") and s.what:gsub("\\", "/") or s.what
      what = #what > 24 and what:match("([^/%s]+)$") and not what:find("%s") and what:match("([^/]+)$") or what
      local size = s.tokens >= 1 and "  ~" .. count(s.tokens) or ""
      row(s.failed and "✗ " or "✓ ", { fg = s.failed and C.red or C.green }, s.name .. " " .. what, "foreground", util.time(s.ms / 1000) .. size)
    end
    if #lines > before then
      lines[#lines + 1] = ""
    end
  end

  -- Who answers, how full the chat is, how much is left
  if model ~= "" then
    both("Model", info.name(model), c.effort or "")
  end
  if c.window and c.window > 0 then
    local share = c.shown.tokens / c.window
    both("Context", count(c.shown.tokens) .. " of " .. count(c.window), ("%d%%"):format(share * 100 + 0.5))
    local from, to = gradient(share)
    add(table.unpack(shader.bar(share, room, from, to, c.started and shader.on() and now)))
    local facts = {}
    if c.shown.cost > 0 then
      facts[1] = ("$%.3f"):format(c.shown.cost)
    end
    if c.sent > 0 and c.cached > 0 then
      facts[#facts + 1] = ("%d%% reused from cache"):format(math.floor(c.cached / c.sent * 100 + 0.5))
    end
    if #facts > 0 then
      add({ table.concat(facts, "  "), "dim" })
    end
    local all = meter.total(owner)
    if #m.turns > 1 then -- one answer is said above already
      add({ "Whole chat ", "bold" }, { meter.sum(all), "dim" })
    end
  end
  for _, l in ipairs(c.limits or {}) do
    both(l[1], ("%d%% used"):format(l[2] * 100 + 0.5), l.left and "new in " .. info.span(l.left) or l.note)
    local from, to = gradient(l[2])
    add(table.unpack(shader.bar(l[2], room, from, to)))
  end
  local g = info.git()
  if g then
    local what = g.files == 0 and "no changes" or g.files .. (g.files == 1 and " file" or " files")
    local size = g.plus + g.minus > 0
    local name = util.short(g.branch, math.max(room - 28, 8))
    add({ "Git  ", "bold" }, { name .. "  ", "foreground" }, { what, "dim" },
      { size and "  +" .. count(g.plus) or "", { fg = C.green } }, { size and " -" .. count(g.minus) or "", { fg = C.red } },
      { g.ahead and "  ↑" .. g.ahead .. " to push" or "", "dim" })
    click(function()
      changes.diff()
    end)
  end
  lines[#lines + 1] = ""

  if #c.asked > 0 then
    add({ "You asked", "bold" })
    local max = math.max((rows - #lines - 8) // 2, 2)
    for i = math.max(#c.asked - max + 1, 1), #c.asked do
      local newest = i == #c.asked
      local a = c.asked[i]
      row(newest and "▸ " or "  ", "accent", a.text, newest and "foreground" or "dim", a.turn and util.time(a.turn.s) or "")
      click(function()
        -- From the first question on, wherever the chat is now
        for _ = 1, #c.asked do
          maki.ui.action("prev_message")
        end
        for _ = 2, i do
          maki.ui.action("next_message")
        end
      end)
    end
    lines[#lines + 1] = ""
  end

  if #c.files > 0 then
    add({ "Changed files", "bold" })
    local max = math.max(rows - #lines - 5, 2)
    local cwd = (maki.uv.cwd() or ""):gsub("\\", "/") .. "/"
    for i, path in ipairs(c.files) do
      if i > max then
        add({ ("  and %d more"):format(#c.files - max), "dim" })
        break
      end
      -- A new one slides in and cools down from the accent colour
      local t = math.clamp((now - (c.seen[path] or 0)) / 400, 0, 1)
      local slide = math.floor((1 - motion.out(t)) * 6 + 0.5)
      local n, full = c.counts and c.counts[path], path
      local plus, minus = n and "+" .. n[1] or "", n and " -" .. n[2] or ""
      path = path:gsub("\\", "/")
      local name = maki.fs.basename(path)
      local folder = path:sub(1, #path - #name)
      folder = folder:sub(1, #cwd):lower() == cwd:lower() and folder:sub(#cwd + 1) or folder
      name = util.short(name, room - 2 - slide - #plus - #minus - 1)
      local left = room - maki.ui.display_width(name) - 4 - slide - #plus - #minus - 2
      folder = left > 6 and folder ~= "" and "  " .. util.short(folder, left) or ""
      local gap = room - 2 - slide - maki.ui.display_width(name .. folder) - #plus - #minus
      add(
        { (" "):rep(2 + slide) .. name, { fg = motion.mix(C.accent, "#e9e9ee", t * t) } },
        { folder .. (" "):rep(math.max(gap, 1)), "dim" },
        { plus, { fg = C.green } },
        { minus, { fg = C.red } }
      )
      click(function(_, ctrl)
        open_change(full, ctrl)
      end)
    end
    add({ "/diff ", "keybind_key" }, { room < 36 and "see  " or "see it   ", "dim" }, { "/undo ", "keybind_key" }, { room < 36 and "take back" or "take it back", "dim" })
  end
  add({ util.keys("Alt+B "), "keybind_key" }, { "hide this", "dim" })
  return lines
end

-- Moves the shown numbers a part of the way. Returns whether anything still moves.
local function settle(c, now)
  local state, rate = meter.phase(owner)
  state = c.started and (state or "waiting") or c.ended and (c.failed and "failed" or "done") or "rest"
  local moving = shader.step(c.pulse, now, state, rate) and mode == "all" or c.started ~= nil
  -- A tool that ended sends a spark through it, green or red
  local steps = meter.chat(owner).now and #meter.chat(owner).now.steps or 0
  if steps > (c.steps or 0) then
    shader.kick(c.pulse, now, meter.chat(owner).now.steps[steps].failed and RED or SPARK)
  end
  c.steps = steps
  local running = meter.chat(owner).now
  if c.started and running and running.context then
    c.tokens = running.context
  end
  for _, key in ipairs({ "tokens", "cost" }) do
    local gap = c[key] - c.shown[key]
    if math.abs(gap) <= math.max(math.abs(c[key]) * 0.002, 1e-6) then
      c.shown[key] = c[key]
    else
      c.shown[key] += gap * 0.35
      moving = true
    end
  end
  for _, path in ipairs(c.files) do
    moving = moving or now - (c.seen[path] or 0) < 900
  end
  return moving or workers.count(workers.list(owner)).works > 0
end

local function close()
  if win then
    win:close()
  end
  win, owner, clickable_key = nil, nil, nil
end

-- Opens, sizes or closes the column. Returns the chat it shows.
local function place()
  local session = maki.session.current()
  local size = maki.ui.terminal_size()
  local c = session and chats[session]
  local nothing = c and (mode == "calm" and #c.files == 0 and #meter.todo(session) == 0 and #workers.recent(workers.list(session), motion.clock(), require("nominal.inside").shown(session)) == 0 or #c.asked == 0 and not c.started)
  if mode == "off" or not c or not size or size.cols - LEAST < MIN or live.open(session) or nothing then
    close()
    return
  end
  local wide = math.clamp(size.cols - CHAT, MIN, mode == "calm" and CALM or MAX)
  rows = size.rows - (size.rows >= 34 and 2 or 1) -- the bottom bar, and the air above it
  if owner ~= session or not win or not win:is_open() then
    close()
    buf = maki.ui.buf()
    win = maki.ui.open_win(buf, { split = "right", width = wide, border = "none", focus = false, session = session })
    owner = session
    local this = win
    maki.async.spawn(function()
      while true do
        local ev = this:recv()
        if not ev or ev.type == "close" then
          return
        end
        local fn = ev.type == "click" and (c.clicks or {})[ev.row]
        if fn then
          maki.async.spawn(function()
            fn(ev.col, ev.ctrl)
          end)
        end
      end
    end)
  elseif wide ~= width then
    win:set_config({ width = wide })
  end
  width = wide
  return c
end

-- Draws until everything has come to rest
function wake()
  if ticking then
    return
  end
  ticking = true
  maki.async.spawn(function()
    local ok, err = pcall(function()
      while true do
        local c = place()
        if not c then
          break
        end
        local now = motion.clock()
        local moving = settle(c, now)
        buf:set_lines((mode == "calm" and calm or details)(c, now))
        -- What a click does something on lights up under the mouse
        local rows = {}
        for row in pairs(c.clicks or {}) do
          rows[#rows + 1] = row
        end
        table.sort(rows)
        local key = table.concat(rows, ",")
        if key ~= clickable_key then
          clickable_key = key
          win:set_config({ clickable = rows })
        end
        if not moving then
          break
        end
        maki.async.sleep(shader.on() and shader.rest(motion.clock() - now, shader.gpu() and 60 or FRAME) or 250)
      end
    end)
    ticking = false
    if not ok then
      maki.log.warn("side column: " .. tostring(err))
      mode = "off"
      close()
    end
  end)
end

function meter.changed(session)
  if session == owner or session == maki.session.current() then -- the first task or worker opens it
    read_files(session, chat(session))
    wake()
  end
end
function meter.column(session)
  return win ~= nil and owner == session and width or nil
end

-- ---- Events

local function on(events, fn)
  maki.api.create_autocmd(events, {
    callback = function(ev)
      maki.async.spawn(function()
        local session = ev.data and ev.data.session_id or maki.session.current()
        if session then
          fn(session, chat(session), ev.data or {})
          wake()
        end
      end)
    end,
  })
end

on("SessionFocusChanged", function(session, c)
  read_asked(session, c)
  read_numbers(session, c)
  read_files(session, c)
  info.ask_git(wake)
  c.shown = { tokens = c.tokens, cost = c.cost } -- an old chat is simply there, it doesn't count up
  for path in pairs(c.seen) do
    c.seen[path] = 0
  end
end)
on("TurnStart", function(session, c, data)
  c.started, c.ended, c.failed = motion.clock(), nil, nil
  if util.trim(data.text) ~= "" then
    c.asked[#c.asked + 1] = { text = util.short(data.text, 120) }
  end
end)
on("ToolDone", function(session, c)
  read_files(session, c)
  info.ask_git(wake)
end)
on("ModelChanged", function(session, c)
  read_numbers(session, c)
end)
on("TurnComplete", function(session, c, data)
  if not data.id then
    read_numbers(session, c)
  end
end)
on({ "TurnEnd", "TurnError" }, function(session, c, data)
  if c.started then
    c.started, c.ended = nil, motion.clock()
    local newest, turns = c.asked[#c.asked], meter.chat(session).turns
    if newest then
      newest.turn = turns[#turns]
    end
    c.failed = data.reason ~= "finished"
    shader.kick(c.pulse, motion.clock(), c.failed and RED or GREEN, true)
  end
  read_numbers(session, c)
  read_files(session, c)
  info.ask_git(wake)
  local found = honest.check(session)
  if #found > 0 and (not win or mode ~= "all") and session == maki.session.current() then
    maki.ui.flash("Check this: " .. table.concat(found, " · "))
  end
end)
maki.api.create_autocmd("SessionEnd", {
  callback = function(ev)
    chats[ev.data.session_id] = nil
  end,
})

-- The size of the window has no event. This is one cheap question a second.
maki.async.spawn(function()
  local last
  while true do
    maki.async.sleep(1000)
    local size = maki.ui.terminal_size()
    local session = maki.session.current()
    local now = (size and size.cols .. "x" .. size.rows or "") .. tostring(session) .. tostring(live.open(session))
      .. (session and #workers.recent(workers.list(session), motion.clock()) or 0) -- one that ended a while ago goes away
    require("nominal.stage").wake() -- plan mode comes without an event
    require("nominal.bar").tick()
    if now ~= last then
      last = now
      wake()
    end
  end
end)

local SAYS = { all = "All details. Alt+B again hides the right side", off = "The right side is hidden. Alt+B shows it again", calm = "Plan and changes. Alt+B shows all details" }
local function toggle(opts)
  local want = opts and util.trim(opts.args or "")
  mode = table.find(MODES, want) and want or MODES[table.find(MODES, mode) % #MODES + 1]
  close()
  wake()
  local size = maki.ui.terminal_size()
  if mode ~= "off" and size and size.cols - LEAST < MIN then
    maki.ui.flash(("The right side needs a window of %d columns, this one has %d"):format(LEAST + MIN, size.cols))
  else
    maki.ui.flash(util.keys(SAYS[mode]))
  end
end
util.alt("b", function()
  maki.async.spawn(toggle) -- keys wait for their handler
end, "Right side: plan and changes, all details, or nothing")
maki.api.register_command({ name = "/side", description = "The right side: calm (plan and changes), all (every detail) or off", nargs = "*", handler = toggle })
