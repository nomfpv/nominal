-- Alt+W or /workers: all workers of this chat in one window. Left who they are and how they do, right everything about the chosen
-- one: its task, what it does step by step as it happens, and its report. x stops one, X all of them.
local util = require("nominal.util")
local motion = require("nominal.motion")
local meter = require("nominal.meter")
local workers = require("nominal.workers")
local shader = require("nominal.shader")
local C = motion.COLORS

local CHOSEN = "#1e1e22"
local FILTERS = { "now", "all", "working", "failed", "done" }
local KEEPS = {
  now = function() return true end, -- without those that ended a while ago
  all = function() return true end,
  working = function(w) return not w.ended end,
  failed = function(w) return w.state == "failed" or w.state == "stopped" end,
  done = function(w) return w.state == "done" end,
}

local function wrap(text, width)
  local out = {}
  for _, line in ipairs(maki.split((tostring(text or ""):gsub("\r", ""):gsub("\t", "  ")), "\n")) do
    local rest = line
    repeat
      if (utf8.len(rest) or #rest) <= width then
        out[#out + 1] = rest
        break
      end
      local cut = (utf8.offset(rest, width + 1) or #rest + 1) - 1
      local space = rest:sub(1, cut):match("^.*() ")
      if space and space > cut // 2 then
        out[#out + 1], rest = rest:sub(1, space - 1), rest:sub(space + 1)
      else
        out[#out + 1], rest = rest:sub(1, cut), rest:sub(cut + 1)
      end
    until rest == ""
  end
  return out
end

-- Everything about one worker, in lines of that width
local function details(w, width, now)
  local state, out = workers.STATES[w.state], {}
  local function add(...)
    out[#out + 1] = { ... }
  end
  local function part(title)
    add({ "" })
    add({ title, { fg = C.accent, bold = true } })
  end
  local function body(text, style)
    for _, line in ipairs(wrap(text, width)) do
      local heading = line:match("^#+%s+(.*)")
      local plain = (heading or line):gsub("%*%*(.-)%*%*", "%1"):gsub("`", "")
      add({ plain, heading and { fg = C.bright, bold = true } or style })
    end
  end
  add({ workers.fit(w.name, width), { fg = C.bright, bold = true } })
  add({ workers.mark(w, now) .. " " .. state[1], { fg = state[2], bold = true } }, { "  " .. workers.time(w, now), { fg = C.text } }, { "  " .. util.short(workers.model(w) .. " · " .. workers.effort(w), math.max(width - 22, 8)), "dim" })
  local facts = {}
  if (w.tools or 0) > 0 then
    facts[#facts + 1] = w.tools .. (w.tools == 1 and " tool" or " tools")
  end
  if (w.tokens or 0) > 0 then
    facts[#facts + 1] = meter.count(w.tokens) .. " tokens"
  end
  if (w.cost or 0) > 0 then
    facts[#facts + 1] = ("$%.3f"):format(w.cost)
  end
  if w.read_only then
    facts[#facts + 1] = "only reads"
  end
  facts[#facts + 1] = w.source == "agent" and w.id or w.source == "claude" and "subagent of Claude" or "subagent"
  add({ workers.fit(table.concat(facts, "  ·  "), width), "dim" })
  if (w.error or "") ~= "" and w.state ~= "done" then
    part("What went wrong")
    body(w.error, { fg = C.red })
  end
  if w.state == "done" and (w.report or "") ~= "" then
    part("Report")
    body(w.report, "foreground")
  end
  part("Task")
  local task = wrap(w.task ~= "" and w.task or w.name, width)
  for i = 1, math.min(#task, w.ended and 200 or 6) do
    add({ task[i], "dim" })
  end
  if not w.ended and #task > 6 then
    add({ ("… %d more lines"):format(#task - 6), "dim" })
  end
  local steps = workers.steps(w)
  if #steps > 0 then
    part(("Steps  (%d)"):format(#steps))
    for i, line in ipairs(steps) do
      local time, does = line:match("^%s*(%d+)s (.*)$")
      does = does or line
      local last = i == #steps and not w.ended
      local tool = does:match("^▸")
      add({ time and ("%6s  "):format(util.time(tonumber(time))) or "  ", "dim" },
        { workers.fit(does, math.max(width - 8, 4)), { fg = last and C.bright or tool and C.text or C.dim } })
    end
  end
  if w.state ~= "done" and w.ended and (w.report or "") ~= "" then
    part("What it said last")
    body(w.report, "foreground")
  end
  return out
end

local opened = false
local function open(session)
  if opened then
    return
  end
  session = session or maki.session.current()
  if #workers.list(session) == 0 then
    return maki.ui.flash('No workers in this chat yet. Just ask: "let 3 workers review this"')
  end
  opened = true
  local buf = maki.ui.buf()
  local win = maki.ui.open_win(buf, {
    title = " Workers ", width = "100%", height = "100%", closable = true,
    footer = {
      { "↑↓", "choose" }, { "Space b", "scroll" }, { "Tab", "filter" }, { "Enter", "open it" }, { "x", "stop" }, { "X", "stop all" }, { "Esc", "close" },
    },
  })
  local filter, chosen, top, follow, from, only, sure = 1, nil, 0, true, 1, false, 0
  local reads = false -- the chosen one was chosen by hand: it stays as long as it is looked at
  local page = 10
  local wide, high = win.width, win.height

  local function shown()
    -- The newest group first, each in the order it was started
    local group, inside = workers.wave(session), {}
    local all = {}
    for _, w in ipairs(group) do
      inside[w.id] = true
      all[#all + 1] = w
    end
    local list = workers.list(session)
    for i = #list, 1, -1 do
      if not inside[list[i].id] then
        all[#all + 1] = list[i]
      end
    end
    if FILTERS[filter] == "now" then
      all = workers.recent(all, motion.clock(), reads and chosen or nil)
      list = all
    end
    local out = {}
    for _, w in ipairs(all) do
      if KEEPS[FILTERS[filter]](w) then
        out[#out + 1] = w
      end
    end
    return out, list
  end
  local function place(list)
    for i, w in ipairs(list) do
      if w.id == chosen then
        return i
      end
    end
    chosen = list[1] and list[1].id
    return 1
  end

  local function draw()
    local now = motion.clock()
    local width, height = math.max(wide, 30), math.max(high, 8)
    local list, all = shown()
    local at = place(list)
    local n = workers.count(all)
    local lines = {}
    local head = { { " " } }
    for _, s in ipairs(workers.sum(n)) do
      head[#head + 1] = s
    end
    local cost = n.cost > 0 and ("  ·  $%.3f"):format(n.cost) or ""
    head[#head + 1] = { ("     %d tools  ·  %s tokens%s"):format(n.tools, meter.count(n.tokens), cost), "dim" }
    if filter > 1 then
      head[#head + 1] = { "     only: " .. FILTERS[filter], { fg = C.accent } }
    end
    lines[1], lines[2] = head, { { ("─"):rep(width), { fg = C.line } } }
    local rows = height - 2
    page = math.max(rows - 2, 1)
    local both = width >= 96 and not only
    local left = only and 0 or both and math.clamp(width * 2 // 5, 40, 64) or width
    from = math.clamp(from, math.max(at - rows + 1, 1), at)
    from = math.clamp(from, 1, math.max(#list - rows + 1, 1))
    local right, room = {}, only and width - 2 or width - left - 4
    if (both or only) and list[at] then
      right = details(list[at], room, now)
      local most = math.max(#right - rows, 0)
      -- A working one shows its newest step until you scroll
      if follow then
        top = list[at].ended and 0 or most
      end
      top = math.clamp(top, 0, most)
    end
    for y = 1, rows do
      local line = {}
      local w = not only and list[from + y - 1]
      if w then
        local here = from + y - 1 == at
        local bg = here and CHOSEN or nil
        local state, time = workers.STATES[w.state], ("%7s "):format(workers.time(w, now))
        local name = both and left - #time - 7 or math.clamp(left // 3, 14, 30)
        line[1] = { here and "▌" or " ", { fg = C.accent, bg = bg } }
        line[2] = { workers.mark(w, now) .. " ", { fg = state[2], bg = bg, bold = true } }
        local who = both and left >= 48 and 21 or 0
        line[3] = workers.icon(w)
        line[3][2].bg = bg
        line[4] = { workers.fit(w.name, name - who), { fg = here and C.bright or w.ended and C.text or C.bright, bg = bg, bold = here } }
        if who > 0 then
          line[#line + 1] = { workers.fit(" " .. (w.who or ""), who), { fg = C.dim, bg = bg } }
        elseif not both then
          line[#line + 1] = { "  " .. workers.fit(workers.says(w), math.max(left - name - #time - 9, 1)), { fg = w.state == "failed" and C.red or C.dim, bg = bg } }
        end
        line[#line + 1] = { time .. " ", { fg = w.state == "running" and C.text or state[2], bg = bg } }
      elseif not only then
        line[1] = { (" "):rep(both and left or 1) }
      end
      if both then
        line[#line + 1] = { "│ ", { fg = C.line } }
      elseif only then
        line[1] = { " " }
      end
      table.move(right[top + y] or {}, 1, 9, #line + 1, line)
      lines[#lines + 1] = line
    end
    if #list == 0 then
      lines[3] = { { "  None right now. Tab shows the others.", "dim" } }
    end
    buf:set_lines(lines)
    return list, at, n
  end

  local ok, err = pcall(function()
    while true do
      local list, at, n = draw()
      local ev = win:recv(n.works > 0 and (shader.on() and 120 or 500) or 1000)
      if not ev or ev.type == "close" then
        return
      elseif ev.type == "resize" then
        wide, high = ev.width or wide, ev.height or high
      end
      local key = ev.key
      local step = key and ({ ["<Down>"] = 1, j = 1, ["<Up>"] = -1, k = -1 })[key]
      if key == "<Esc>" and only then
        only = false
      elseif key == "<Esc>" or key == "q" or key == "<M-w>" or key == "∑" then
        return
      elseif step and list[at] then
        chosen, top, follow = list[math.clamp(at + step, 1, #list)].id, 0, true
        reads = true
      elseif key == "<Home>" or key == "<End>" then
        top, follow = key == "<Home>" and 0 or math.huge, false
      elseif key == "<PageDown>" or key == "<Space>" then
        top, follow, reads = top + page, false, true
      elseif key == "<PageUp>" or key == "b" then
        top, follow, reads = math.max(top - page, 0), false, true
      elseif key == "<Tab>" then
        filter = filter % #FILTERS + 1
      elseif key == "<CR>" then
        if list[at] then
          local id = list[at].id
          maki.async.spawn(function()
            require("nominal.inside").open(session, id)
          end)
          return
        end
      elseif key == "x" and list[at] then
        local done, why = workers.stop(session, list[at])
        maki.ui.flash(done and "Stopping " .. list[at].name or tostring(why))
      elseif key == "X" and n.works > 0 then
        if motion.clock() - sure > 3000 then
          sure = motion.clock()
          maki.ui.flash(("Press X again to stop all %d"):format(n.works))
        else
          for _, w in ipairs(workers.list(session)) do
            workers.stop(session, w)
          end
          maki.ui.flash("Stopping all of them")
        end
      end
    end
  end)
  opened = false
  win:close()
  if not ok then
    maki.log.warn("workers: " .. tostring(err))
  end
end

maki.api.register_command({
  name = "/workers",
  description = util.keys("Look inside the workers: what each one does, its report, stop it (Alt+W)"),
  handler = function()
    open()
  end,
})
util.alt("w", function()
  maki.async.spawn(open)
end, "Look inside the workers")
