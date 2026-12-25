-- A worker in the main window: a click on it (in the board above the input, on the right side or in the chat), or Enter in the
-- overview. Its work looks like the chat does: the task, what it says, its steps, and its report. The input stays where it is.
-- Esc or a click on "Main chat" goes back, Tab goes on to the next worker. A subagent of maki itself has a chat of its own,
-- so that one is opened.
local util = require("nominal.util")
local motion = require("nominal.motion")
local meter = require("nominal.meter")
local workers = require("nominal.workers")
local info = require("nominal.info")
local C = motion.COLORS
local M = {}

local UP = "#1e1e22" -- the ground of what a person wrote
local WORDS = {
  read = "Read", grep = "Search", glob = "Find", list = "List", bash = "Run", powershell = "Run", edit = "Edit", multiedit = "Edit",
  write = "Write", webfetch = "Fetch", websearch = "Search", index = "Outline", todo_write = "Plan",
}
local here -- { session, id, win, buf, top, follow }

-- Which worker is on the screen
function M.shown(session)
  return here and here.session == session and here.id or nil
end

local function margins(cols)
  if cols > 100 then
    return 3, 4
  elseif cols > 84 then
    return 1, 2
  end
  return 0, 1
end

local function wrap(text, width)
  local out = {}
  for _, line in ipairs(maki.split((tostring(text or ""):gsub("\r", ""):gsub("\t", "  ")), "\n")) do
    local rest = line
    repeat
      local cut = maki.ui.truncate_text(rest, width)
      local head, tail = cut.head, cut.tail or ""
      if head == "" then
        head, tail = rest, ""
      end
      local space = tail ~= "" and head:match("^.*() ")
      if space and space > #head // 2 then
        head, tail = head:sub(1, space - 1), head:sub(space + 1) .. tail
      end
      out[#out + 1], rest = head, tail
    until rest == ""
  end
  return out
end

-- Its name, how it does and what it needs, always on top
local function head(w, cols, now)
  local left, right = margins(cols)
  local state = workers.STATES[w.state]
  local facts = {}
  if (w.tools or 0) > 0 then
    facts[#facts + 1] = w.tools .. (w.tools == 1 and " step" or " steps")
  end
  if (w.tokens or 0) > 0 then
    facts[#facts + 1] = meter.count(w.tokens) .. " tokens"
  end
  local ends = cols > 84 and { { "Tab", "keybind_key" }, { " next   ", "dim" }, { "Esc", "keybind_key" }, { " back", "dim" } }
    or { { "Esc", "keybind_key" }, { " back", "dim" } }
  local used = left + right + 14
  for _, e in ipairs(ends) do
    used += #e[1]
  end
  local says = "  " .. state[1] .. "  " .. workers.time(w, now)
  local more = "   " .. workers.short(w) .. (#facts > 0 and "   " .. table.concat(facts, "   ") or "")
  local name = util.short(w.name, math.max(cols - used - maki.ui.display_width(says) - 3, 8))
  used += maki.ui.display_width(name .. says)
  more = maki.ui.truncate_text(more, math.max(cols - used - 2, 1)).head
  local line = {
    { (" "):rep(left) }, { "‹ Main chat", { fg = C.accent } }, { "   " },
    { name, { fg = C.bright, bold = true } }, { says, { fg = w.ended and state[2] or C.teal } }, { more, "dim" },
    { (" "):rep(math.max(cols - used - maki.ui.display_width(more), 1)) },
  }
  table.move(ends, 1, #ends, #line + 1, line)
  return { line, { { (" "):rep(left) .. ("─"):rep(cols - left - right), { fg = C.line } } } }
end

local reports = {} -- the last report as lines, drawn once
local function body(w, cols, now)
  local left, right = margins(cols)
  local pad, room = (" "):rep(left), cols - left - right - 2
  local out = { "" }
  local task = wrap(util.trim(w.task ~= "" and w.task or w.name), room)
  local most = w.long and #task or 8
  for i = 1, math.min(#task, most) do
    local text = task[i]
    out[#out + 1] = {
      { pad .. (i == 1 and "❯ " or "  "), { fg = C.accent, bg = UP, bold = true } },
      { text .. (" "):rep(math.max(cols - left - 2 - maki.ui.display_width(text), 0)), { fg = C.bright, bg = UP, bold = i == 1 } },
    }
  end
  if #task > most then
    out[#out + 1] = { { workers.fit(pad .. ("  %d more lines, click to see them"):format(#task - most), cols), { fg = C.dim, bg = UP } } }
    out.more = #out
  end
  out[#out + 1] = ""

  -- What it says is a headline, its steps hang below
  local steps = workers.steps(w)
  local hangs = false
  local report = util.trim(w.report or "")
  for i, line in ipairs(steps) do
    local at, does = line:match("^%s*(%d+)s (.*)$")
    does = does or line
    local name, arg = does:match("^▸%s*(%S+)%s*(.*)$")
    local last = i == #steps
    if name then
      if not hangs then
        out[#out + 1] = { { pad .. "│", { fg = C.line } } }
        hangs = true
      end
      local now_ = last and not w.ended
      local took = at and "at " .. util.time(tonumber(at)) or ""
      arg = util.short(util.inside(arg), math.max(room - 8 - #took - 2, 4))
      out[#out + 1] = {
        { pad .. "│ ", { fg = C.line } },
        { ("%-8s"):format(WORDS[name:lower()] or name), now_ and { fg = C.teal, bold = true } or "dim" },
        { arg .. (" "):rep(math.max(room - 8 - maki.ui.display_width(arg) - #took, 1)), "foreground" },
        { took, { fg = C.faint } },
      }
    elseif not (last and w.ended and report ~= "") then -- the report has it in full
      if hangs then
        out[#out + 1] = { { pad .. "│", { fg = C.line } } }
        out[#out + 1] = ""
      end
      local live = last and not w.ended
      for n, text in ipairs(wrap((does:gsub("%*%*", ""):gsub("`", "")), room)) do
        out[#out + 1] = { { pad .. (n == 1 and "● " or "│ "), { fg = n > 1 and C.line or live and C.teal or C.accent } }, { text, { fg = C.bright, bold = true } } }
      end
      hangs = false
    end
  end
  if hangs then
    out[#out + 1] = { { pad .. "│", { fg = C.line } } }
  end
  out[#out + 1] = ""
  if w.state == "failed" and (w.error or "") ~= "" then
    for n, text in ipairs(wrap(w.error, room)) do
      out[#out + 1] = { { pad .. (n == 1 and "✗ " or "  "), { fg = C.red } }, { text, { fg = C.red } } }
    end
    out[#out + 1] = ""
  end
  if w.ended and report ~= "" then
    local key = w.id .. room .. #report
    if reports.key ~= key then
      reports = { key = key }
      local drawn = maki.ui.markdown(report, room)
      table.move(drawn, 1, #drawn, 1, reports)
    end
    for _, spans in ipairs(reports) do
      local line = { { pad .. "  " } }
      table.move(spans, 1, #spans, 2, line)
      out[#out + 1] = line
    end
  elseif #steps == 0 and not w.ended then
    out[#out + 1] = { { pad .. "● ", { fg = C.teal } }, { "Starting", { fg = C.bright, bold = true } } }
  end
  return out
end

local function find(session, id)
  local list = workers.list(session)
  for i, w in ipairs(list) do
    if w.id == id then
      return w, i, list
    end
  end
end

function M.back()
  local h = here
  here = nil
  if h then
    h.win:close()
    require("nominal.stage").wake()
    meter.changed(h.session)
  end
end

-- Exactly over the chat: what is left between the right side and what is above the input
local function place(session)
  local size = maki.ui.terminal_size()
  local side = require("nominal.live").width(session) or meter.column(session) or 0
  local input = maki.ui.input()
  local width = size.cols - side
  local left, right = margins(width)
  local lines = 0
  for line in ((input and input.text or "") .. "\n"):gmatch("([^\n]*)\n") do
    lines += 1 + maki.ui.display_width(line) // math.max(width - left - right - 2, 1)
  end
  local below = math.min(lines, 10) + 2 + (size.rows >= 34 and 2 or 1) + math.max(require("nominal.stage").height(session) - 1, 0)
  return width, math.max(size.rows - below, 5)
end

function M.open(session, id)
  local w = find(session, id)
  if not w then
    return
  elseif w.who == "command" then -- a command in the background: its output, live in the panel on the right
    return require("nominal.live").show(session, id)
  elseif w.source == "task" then
    M.back()
    local ok, why = maki.task.focus(id)
    return not ok and maki.ui.flash(tostring(why))
  elseif here and here.session == session then
    if here.id == id then
      return M.back() -- a second click closes it
    end
    here.id, here.top, here.follow = id, 0, true
    here.wake()
    return
  end
  M.back()
  local buf = maki.ui.buf()
  local wide, high = place(session)
  local win = maki.ui.open_win(buf, {
    border = "none", focus = false, row = 0, col = 0, width = wide, height = high, zindex = 5, session = session,
    keys = { "<Esc>", "<Tab>", "<S-Tab>", "<PageUp>", "<PageDown>" },
  })
  local h = { session = session, id = id, win = win, top = 0, follow = true, long = {} }
  here = h
  local total, page = 0, 10
  local function draw()
    local worker = find(session, h.id)
    if not worker then
      return M.back()
    end
    local now = motion.clock()
    local w2, h2 = place(session)
    if w2 ~= wide or h2 ~= high then
      wide, high = w2, h2
      win:set_config({ width = wide, height = high })
    end
    worker.long = h.long[worker.id]
    local lines, all = head(worker, wide, now), body(worker, wide, now)
    page = math.max(high - 3, 1)
    total = math.max(#all - (high - 2), 0)
    h.top = h.follow and (worker.ended and 0 or total) or math.clamp(h.top, 0, total)
    h.more = all.more and all.more - h.top + 2
    table.move(all, h.top + 1, h.top + high - 2, 3, lines)
    for _ = #lines + 1, high do
      lines[#lines + 1] = ""
    end
    buf:set_lines(lines)
    return worker
  end
  h.wake = draw
  local function scroll(n)
    h.top, h.follow = math.clamp(h.top + n, 0, total), false
    local worker = find(session, h.id)
    if worker and not worker.ended and h.top >= total then
      h.follow = true
    end
  end
  require("nominal.stage").wake()
  meter.changed(session)
  local ok, err = pcall(function()
    while here == h do
      if maki.session.current() ~= session then
        return
      end
      local worker = draw()
      if not worker then
        return
      end
      local ev = win:recv(worker.ended and 1000 or 300)
      if ev and ev.type == "close" then
        return
      elseif ev and ev.type == "scroll" then
        scroll(-ev.delta)
      elseif ev and ev.type == "click" then
        if ev.row == 1 and ev.col < 18 then
          return
        elseif h.more and ev.row == h.more then
          h.long[h.id] = true
        end
      elseif ev and ev.key == "<Esc>" then
        return
      elseif ev and (ev.key == "<Tab>" or ev.key == "<S-Tab>") then
        local list = workers.recent(workers.list(session), motion.clock(), h.id)
        local i = 1
        for n, other in ipairs(list) do
          i = other.id == h.id and n or i
        end
        for n = 1, #list do -- those with a chat of their own are not drawn here
          local other = list[(i - 1 + (ev.key == "<Tab>" and n or -n)) % #list + 1]
          if other.source ~= "task" then
            h.id, h.top, h.follow = other.id, 0, true
            break
          end
        end
        require("nominal.stage").wake()
      elseif ev and ev.key then
        scroll(ev.key == "<PageUp>" and -page or page)
      end
    end
  end)
  if here == h then
    M.back()
  end
  if not ok then
    maki.log.warn("worker: " .. tostring(err))
  end
end

return M
