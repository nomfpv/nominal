-- The live line above the input: what the answer does right now, with what, how long, how many steps and tokens, and how to
-- stop it. What goes on beside it (background, a waiting message, a goal, plan mode, the task it is at) has a line above that.
-- The line between it and the input carries the light: from blue to teal, moving while something works.
-- Above all that is the board of the workers (workers.lua) while there are any. Without anything going on there is no strip.
local util = require("nominal.util")
local motion = require("nominal.motion")
local meter = require("nominal.meter")
local shader = require("nominal.shader")
local workers = require("nominal.workers")
local C = motion.COLORS

local MAX = 6 -- lines
local FAST, SLOW = 40, 250 -- ms between frames: while something runs, and with only calm lines
local SHOW = 350 -- a tool that is done sooner is not named: the word would only flicker
local STAY = { done = 1400, failed = 5000, stopped = 2600, told = 2600, limit = 15000 } -- how long an ended line stays
local BLUE, YELLOW = C.accent, "#e8cfa0"

-- The word for it, its colour, and whether light runs through the word
local STATES = {
  working = { "Working", C.teal, sweep = true },
  asking = { "Waiting for the model", C.teal, sweep = true },
  thinking = { "Thinking", C.teal, sweep = true },
  writing = { "Writing", C.teal, sweep = true },
  preparing = { "Preparing", C.teal, sweep = true },
  running = { "Running", C.teal, sweep = true },
  checking = { "Checking", C.teal, sweep = true },
  stopping = { "Stopping", C.red, sweep = true },
  shortening = { "Summarizing", C.teal, sweep = true },
  background = { "In the background", BLUE },
  reading = { "Reading", C.teal, sweep = true },
  waiting = { "Waiting", YELLOW },
  queued = { "Queued", YELLOW },
  tasks = { "Now", BLUE },
  goal = { "Goal", BLUE },
  paused = { "Goal paused", YELLOW },
  plan = { "Plan mode", BLUE },
  done = { "Done", C.green, ended = true },
  failed = { "Failed", C.red, ended = true },
  stopped = { "Stopped", C.red, ended = true },
  told = { "Now", C.green, ended = true },
  limit = { "Limit", YELLOW, ended = true },
}
local LINGER = 9000 -- ms the board stays after the last worker has ended

local BOARD = { workers = true, Task = true, Agent = true, task = true } -- tools that the board shows

local M = {}
local still = not shader.on()
local win, buf, owner, height
local clicks = {} -- line of the board -> which worker
local clickable_key -- the rows maki lights up under the mouse, as last told
local behind_rows = {} -- row of the window -> id of a command in the background, a click shows its output
local stop_cols = {} -- row of the window -> first column of its ✕, a click there stops the command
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

-- What the answer does right now, in words: the state, and with what
local PHASES = { waiting = "asking", thinking = "thinking", writing = "writing", preparing = "preparing" }
local function doing(session, turn, now)
  if turn.checking then
    return "checking", "the changes"
  end
  local running = {}
  for _, r in pairs(turn.running) do
    if now - r.at > SHOW and not BOARD[r.name] then
      running[#running + 1] = r
    end
  end
  if #running > 0 then
    table.sort(running, function(a, b)
      return a.at < b.at
    end)
    local r = running[1]
    local shell = meter.SHELLS[r.name]
    local text = shell and (r.what or "") or util.trim(r.name .. " " .. (r.what or ""))
    return "running", text .. (#running > 1 and ("  and %d more"):format(#running - 1) or ""),
      shell and turn.subscription ~= "antigravity" and { util.keys("Ctrl+B"), "background" } or nil
  end
  local phase = meter.phase(session)
  if not PHASES[phase] then
    return "working", ""
  end
  local text = turn.doing or ""
  if phase == "preparing" and (turn.lines or 0) > 1 then
    text ..= ("  %d lines"):format(turn.lines)
  end
  return PHASES[phase], text
end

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
  local todo, finished = meter.todo(session)
  if turn and #todo > 0 and not meter.column(session) and finished < #todo then
    local text = ""
    for _, t in ipairs(todo) do
      if t.state == "in_progress" then
        text = t.text
        break
      end
    end
    add({ key = "tasks", state = "tasks", text = text, info = ("%d of %d"):format(finished, #todo) })
  end
  if s.shortening then
    add({ key = "shortening", state = "shortening", text = "the older part of this chat, to make room", at = s.shortening })
  end
  for _, b in ipairs(meter.behind(session)) do
    local shown = b.worker or BOARD[b.tool or ""] or BOARD[b.name:match("^%S+") or ""] or b.name:find("agent run", 1, true)
    if b.id == "own" then -- no command: Claude reads what its workers or commands found, without a new message
      add({ key = "own", rank = 3, state = "reading", text = "what the workers and commands found", at = b.at })
    else
      _ = not shown and add({ key = b.id, rank = 3, state = "background", text = b.name, at = b.at, stop = not b.inside or b.task ~= nil })
    end
  end
  -- Each message handed to claude while it works, with its text, until claude has taken it into its answer
  local mine = m.steered or {}
  local waits = 0
  if #mine > 0 then
    -- Both from the disk, the bridge's count first: it takes a file and then counts it, so this never counts one twice
    -- and what is being written yet
    local dir, files = meter.bridge_file(session, "steer"), {}
    waits = meter.steer(session)
    for name in pairs(m.writing or {}) do
      files[name] = true
    end
    for _, e in ipairs(maki.fs.metadata(dir) and maki.fs.dir(dir) or {}) do
      if e[1]:match("%.txt$") then
        files[e[1]] = true
      end
    end
    for _ in pairs(files) do
      waits += 1
    end
    waits = math.min(#mine, waits)
  end
  for i = #mine - waits + 1, #mine do
    add({
      key = "steer-" .. i,
      rank = 4,
      state = "queued",
      text = "❯ " .. mine[i],
      info = "goes along with the next step",
      hint = turn and next(turn.running) and { util.keys("Alt+S"), "now" } or nil,
    })
  end
  -- Messages in maki's queue stand right above the input, with their text ("Queued › ...")
  for _, n in ipairs(s.notes) do
    add(n)
  end
  s.notes = {}
  -- What the answer does: below the plan, goal and the like, above the commands in the background and the queue
  if turn then
    local stopping = commands.stopping(session)
    local state, text, hint = doing(session, turn, now)
    local tokens = (turn.down or 0) > 0 and meter.count(turn.down) .. " tokens" or ""
    local n = #turn.steps
    add({
      key = "turn",
      rank = 2,
      state = stopping and "stopping" or state,
      text = stopping and "your message is sent then" or text,
      at = turn.at,
      steps = n > 0 and n .. (n == 1 and " step" or " steps") or "",
      tokens = tokens,
      hint = not stopping and { "Esc Esc", "stop" } or nil,
      also = not stopping and hint or nil,
    })
  end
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
      line = { nr = new.key == "turn" and math.huge or s.count, changed = now }
      s.lines[new.key] = line
    elseif line.state ~= new.state then
      line.changed = now
    end
    line.key, line.state, line.text, line.at, line.info, line.hint, line.stop = new.key, new.state, new.text, new.at, new.info, new.hint, new.stop
    line.rank = new.rank or 1
    line.steps, line.tokens, line.also = new.steps, new.tokens, new.also
    line.took = nil
  end
  for key, line in pairs(s.lines) do
    local ends = STATES[line.state].ended
    if not present[key] and not ends then
      -- The chat itself tells how the answer ended
      local result = key ~= "turn" and meter.result(session, key) or nil
      if result == "soon" then -- it may be on its way to the background
        present[key] = true
      elseif result then
        line.changed, line.hint, line.also, line.stop = now, nil, nil, nil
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
  -- Plan, goal and the like, then what the answer does, the commands in the background, and what waits to be sent
  table.sort(lines, function(a, b)
    if (a.rank or 1) ~= (b.rank or 1) then
      return (a.rank or 1) < (b.rank or 1)
    end
    return a.nr < b.nr
  end)
  return lines
end

-- ---- Drawing

-- Light runs through the word of what works right now
local function word(state, now)
  if still or not state.sweep then
    return { { state[1], { fg = state[2], bold = true } } }
  end
  local spans, edge, x = {}, (now % 2400) / 2400 * (#state[1] + 18) - 4, 0
  local last, run
  for char in state[1]:gmatch(".") do
    local color = motion.mix(C.bright, state[2], math.clamp(math.abs(edge - x) / 4, 0, 1))
    if color == last then
      run[1] ..= char
    else
      run = { char, { fg = color, bold = true } }
      spans[#spans + 1], last = run, color
    end
    x += 1
  end
  return spans
end

local ICE, TEAL, LINE = { 164, 188, 255 }, { 123, 224, 207 }, { 58, 58, 67 }
-- The line above the input: blue to teal to nothing, and light that runs along it while something works
local function beam(width, now, works)
  local line, last, run = {}, nil, nil
  local head = works and not still and (now % 2600) / 2600 * (width + 30) or nil
  for x = 0, width - 1 do
    local u = x / width
    local fade = math.max(0, u * 1.5 - 0.5)
    local lit = head and math.max(0, 1 - math.abs(head - x) / 14) or 0
    local rgb = {}
    for i = 1, 3 do
      local c = ICE[i] + (TEAL[i] - ICE[i]) * math.min(u * 1.8, 1)
      c = works and c + (LINE[i] - c) * fade * (1 - lit) or LINE[i]
      rgb[i] = math.floor((c + (255 - c) * lit * 0.55) / 4 + 0.5) * 4
    end
    local color = ("#%02x%02x%02x"):format(math.min(rgb[1], 255), math.min(rgb[2], 255), math.min(rgb[3], 255))
    if color == last then
      run[1] ..= "─"
    else
      run = { "─", { fg = color } }
      line[#line + 1], last = run, color
    end
  end
  return line
end

-- Where the chat and the input begin and end, in a window of this width. The same steps as in maki
local function margins(cols)
  if cols > 100 then
    return 3, 4
  elseif cols > 84 then
    return 1, 2
  end
  return 0, 0
end

local function draw(lines, cols, now, board, session)
  behind_rows, stop_cols = {}, {}
  local out = { "" }
  table.move(board, 1, #board, 2, out)
  local left, right = margins(cols)
  local width, pad = cols - left - right, (" "):rep(left)
  local shown = #lines > MAX and MAX - 1 or #lines
  if shown < #lines then
    out[#out + 1] = { { pad .. ("and %d more"):format(#lines - shown), "dim" } }
  end
  local works = false
  for i = #lines - shown + 1, #lines do
    local line = lines[i]
    local state = STATES[line.state]
    works = works or state.sweep
    local time = line.took and util.time(line.took) or line.at and util.time(math.max(now - line.at, 0) // 1000) or ""
    local ends = {}
    local function put(text, cells, style)
      if text and text ~= "" then
        ends[#ends + 1] = { ("   %" .. cells .. "s"):format(text), style }
      end
    end
    put(line.info, 0, "dim")
    put(time, 3, line.key == "turn" and "foreground" or "dim")
    if line.stop then
      ends[#ends + 1] = { "  ✕", "tool_error" }
    end
    if width > 70 then
      put(line.steps, 0, "dim")
      put(line.tokens, 0, "dim")
    end
    for _, h in ipairs({ line.also or false, line.hint or false }) do
      if h and (h == line.hint or width > 96) then
        ends[#ends + 1] = { "   " .. util.keys(h[1]), "foreground" }
        ends[#ends + 1] = { " " .. h[2], "dim" }
      end
    end
    local used = maki.ui.display_width(state[1]) + 2 + (line.state == "background" and 2 or 0)
    for _, r in ipairs(ends) do
      used += maki.ui.display_width(r[1])
    end
    local room = math.max(width - used, 0)
    local text = room > 3 and util.short(line.text, room) or ""
    local spans = { { pad } }
    if line.state == "background" then
      -- As on the board: filled when the live panel shows its output
      local seen = require("nominal.live").showing(session, line.key)
      spans[2] = { seen and "● " or "○ ", { fg = seen and C.bright or C.faint } }
    end
    for _, w in ipairs(word(state, now)) do
      spans[#spans + 1] = w
    end
    spans[#spans + 1] = { "  " .. text .. (" "):rep(room - maki.ui.display_width(text)), state.ended and "dim" or "foreground" }
    table.move(ends, 1, #ends, #spans + 1, spans)
    out[#out + 1] = spans
    if line.state == "background" then
      behind_rows[#out] = line.key
      if line.stop then
        stop_cols[#out] = left + width - 1 -- the ✕ ends the line
      end
    end
  end
  local last = { { pad } }
  local light = beam(width, now, works)
  table.move(light, 1, #light, 2, last)
  out[#out + 1] = last
  return out
end

-- ---- The window

local function close()
  if win then
    win:close()
  end
  win, owner, height, shrink_at, clickable_key = nil, nil, nil, nil, nil
end

-- Grows at once but shrinks late: the chat above must not jump with every short command
local function place(session, rows, now)
  if owner ~= session or not win or not win:is_open() then
    close()
    buf = maki.ui.buf()
    win = maki.ui.open_win(buf, { split = "panel", height = rows, border = "none", focus = false, session = session })
    owner, height = session, rows
    local this = win
    maki.async.spawn(function() -- a click on a worker opens it in the main window
      while true do
        local ev = this:recv()
        if not ev or ev.type == "close" then
          return
        end
        local id, part
        if ev.type == "click" and behind_rows[ev.row] and stop_cols[ev.row] and ev.col >= stop_cols[ev.row] - 2 then
          -- Right here, not in a task of its own: only a click of the user may stop it
          require("nominal.live").stop(session, behind_rows[ev.row])
        elseif ev.type == "click" and behind_rows[ev.row] then
          local key = behind_rows[ev.row]
          maki.async.spawn(function()
            require("nominal.live").show(session, key)
          end)
        elseif ev.type == "click" and clicks[ev.row - 1] then
          id, part = clicks[ev.row - 1](ev.col)
        end
        if id and part == "icon" then
          workers.flip(session, id)
        elseif id and part == "stop" then
          -- Right here, not in a task of its own: only a click of the user may stop it
          for _, w in ipairs(workers.list(session)) do
            if w.id == id then
              local _, why = workers.stop(session, w)
              _ = why and maki.ui.flash(tostring(why))
            end
          end
        elseif id then
          maki.async.spawn(function()
            require("nominal.inside").open(session, id)
          end)
        end
      end
    end)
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
        still = not shader.on()
        local session, size = maki.session.current(), maki.ui.terminal_size()
        if not session or not size or size.rows < 16 then
          return close()
        end
        local now = motion.clock()
        local lines = follow(session, strip(session), now)
        -- The windows on the right take their part of the width
        local side = require("nominal.live").width(session) or meter.column(session) or 0
        local group = workers.wave(session)
        local n = workers.count(group)
        local board, who, tiles = {}, {}, {}
        local open = require("nominal.inside").shown(session)
        if n.works > 0 or n.all > 0 and (open or now - n.to < LINGER) then
          board, who, tiles = workers.board(group, size.cols - side, now, math.clamp((size.rows - 12) // 2, 3, 14), margins(size.cols - side), open, session)
        end
        if #lines == 0 and #board == 0 then
          return close()
        end
        place(session, math.min(#lines, MAX) + 2 + #board, now)
        clicks = who
        buf:set_lines(draw(lines, size.cols - side, now, board, session))
        local rows, parts = {}, {}
        for row in pairs(who) do
          rows[#rows + 1] = row + 1
          parts[row + 1] = tiles[row]
        end
        for row in pairs(behind_rows) do
          rows[#rows + 1] = row
        end
        table.sort(rows)
        local key = table.concat(rows, ",")
        for _, row in ipairs(rows) do
          key ..= parts[row] and ";" .. row .. ":" .. table.concat(parts[row], ",") or ""
        end
        if key ~= clickable_key then
          clickable_key = key
          win:set_config({ clickable = rows, tiles = parts })
        end
        local fast = shrink_at ~= nil or n.works > 0 and not shader.gpu()
        for _, l in ipairs(lines) do
          local st = STATES[l.state]
          fast = fast or st.sweep
        end
        maki.async.sleep(still and 500 or fast and FAST or n.works > 0 and 90 or SLOW)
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
-- How many rows it takes
function M.height(session)
  return win and owner == session and height or 0
end

-- Something that has just happened, for a moment. state: one of STATES, "told" by default
function M.tell(session, key, text, state)
  local s = strip(session)
  s.lines[key] = nil
  s.notes[#s.notes + 1] = { key = key, state = state or "told", text = text }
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
