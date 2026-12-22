-- The column on the right of a wide window. It keeps the lines of the chat short enough to read, and shows what goes on right
-- now, how full the chat is, what it cost, what you asked and which files changed. Alt+B or /side hides it. The live output
-- takes its place while there is some. It learns everything from events: a long chat is never read again and again.
local util = require("nominal.util")
local changes = require("nominal.changes")
local live = require("nominal.live")
local motion = require("nominal.motion")
local honest = require("nominal.honest")
local C = motion.COLORS

local CHAT = 118 -- columns the chat keeps
local MIN, MAX = 32, 64
local FRAME = 40 -- ms between two frames while something moves
local PAD = "   "
local TRACK = 24 -- cells of the bars

local off = false
local win, buf, owner, width, rows
local ticking = false
local chats = {} -- session -> what is known about it

local function chat(session)
  local c = chats[session]
  if not c then
    c = { asked = {}, files = {}, seen = {}, tokens = 0, cost = 0, cached = 0, sent = 0, shown = { tokens = 0, cost = 0 } }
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
        c.asked[#c.asked + 1] = util.short(text, 120)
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
  c.sent = c.cached + (u.input_tokens or 0) + (u.cache_creation_input_tokens or 0)
end

local function read_files(session, c)
  c.files = changes.files(session)
  for _, path in ipairs(c.files) do
    c.seen[path] = c.seen[path] or motion.clock()
  end
end

-- ---- Drawing

local function count(n)
  if n >= 1e6 then
    return ("%.1fM"):format(n / 1e6)
  elseif n >= 1000 then
    return ("%.1fk"):format(n / 1000)
  end
  return tostring(math.floor(n + 0.5))
end

-- One light that runs along the line while the model works: quick through the middle, slow at the turns, a tail behind it
local function comet(now, cells)
  local phase = now / 1100
  local way = (1 - math.cos(phase * math.pi)) / 2 * (cells - 1)
  local right = math.sin(phase * math.pi) >= 0
  local spans = {}
  for i = 0, cells - 1 do
    local behind = right and way - i or i - way
    local glow = behind >= 0 and math.max(1 - behind / 7, 0) ^ 1.6 or math.max(1 + behind, 0)
    spans[#spans + 1] = { "━", { fg = motion.mix(C.line, C.accent, glow) } }
  end
  return spans
end

-- The last cell is as bright as it is full, so even a small step can be seen
local function bar(share, cells, color)
  local filled = math.clamp(share, 0, 1) * cells
  local full = math.floor(filled)
  local spans = { { ("━"):rep(full), { fg = color } } }
  if full < cells then
    spans[2] = { "━", { fg = motion.mix(C.line, color, share > 0 and math.max(filled - full, 0.3) or 0) } }
    spans[3] = { ("━"):rep(cells - full - 1), { fg = C.line } }
  end
  return spans
end

local function draw(c, now)
  local lines = { "" }
  local room = width - #PAD - 3
  local cells = math.min(room, TRACK)
  local function add(...)
    lines[#lines + 1] = { { PAD }, ... }
  end

  -- Now
  if c.started then
    local seconds = math.floor((now - c.started) / 1000)
    add({ "Working ", "bold" }, { util.age(seconds), "dim" }, { c.tool and "  " .. util.short(c.tool, room - 16) or "", "tool_path" })
    lines[#lines + 1] = { { PAD }, table.unpack(comet(now, cells)) }
  elseif c.ended then
    local t = math.clamp((now - c.ended) / 350, 0, 1)
    local color = c.failed and C.red or C.green
    add({ c.failed and "Stopped " or "Done ", { fg = color, bold = true } }, { c.took and "in " .. util.age(c.took) or "", "dim" })
    -- Light spreads from the middle, then the line calms down
    local spans, half = { { PAD } }, (cells - 1) / 2
    for i = 0, cells - 1 do
      local lit = math.clamp(motion.out(t) * (half + 3) - math.abs(i - half), 0, 1)
      spans[#spans + 1] = { "━", { fg = motion.mix(C.line, color, lit * (1 - 0.55 * t)) } }
    end
    lines[#lines + 1] = spans
    for _, note in ipairs(honest.notes(owner)) do
      add({ "! ", { fg = C.accent, bold = true } }, { util.short(note, room - 2), "foreground" })
    end
  end
  lines[#lines + 1] = ""

  -- How full, how much
  if c.window and c.window > 0 then
    local share = c.shown.tokens / c.window
    local color = share > 0.85 and C.red or share > 0.6 and C.accent or C.dim
    add({ "Context  ", "bold" }, { count(c.shown.tokens) .. " of " .. count(c.window), "dim" })
    lines[#lines + 1] = { { PAD }, table.unpack(bar(share, cells, color)) }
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
    lines[#lines + 1] = ""
  end

  if #c.asked > 0 then
    add({ "You asked", "bold" })
    local max = math.max((rows - 22) // 2, 3)
    for i = math.max(#c.asked - max + 1, 1), #c.asked do
      local newest = i == #c.asked
      add({ newest and "▸ " or "  ", "accent" }, { util.short(c.asked[i], room - 2), newest and "foreground" or "dim" })
    end
    lines[#lines + 1] = ""
  end

  if #c.files > 0 then
    add({ "Changed files", "bold" })
    local max = math.max(rows - #lines - 8, 3)
    local cwd = (maki.uv.cwd() or ""):gsub("\\", "/") .. "/"
    for i, path in ipairs(c.files) do
      if i > max then
        add({ ("  and %d more"):format(#c.files - max), "dim" })
        break
      end
      -- A new one slides in and cools down from the accent colour
      local t = math.clamp((now - (c.seen[path] or 0)) / 400, 0, 1)
      local slide = math.floor((1 - motion.out(t)) * 6 + 0.5)
      path = path:gsub("\\", "/")
      local name = maki.fs.basename(path)
      local folder = path:sub(1, #path - #name)
      folder = folder:sub(1, #cwd):lower() == cwd:lower() and folder:sub(#cwd + 1) or folder
      local left = room - maki.ui.display_width(name) - 4 - slide
      add(
        { (" "):rep(2 + slide) .. util.short(name, room - 2 - slide), { fg = motion.mix(C.accent, "#8cbcf5", t * t) } },
        { left > 6 and folder ~= "" and "  " .. util.short(folder, left) or "", "dim" }
      )
    end
    lines[#lines + 1] = ""
    add({ "/diff ", "keybind_key" }, { "see it   ", "dim" }, { "/undo ", "keybind_key" }, { "take it back", "dim" })
  end
  add({ "Alt+B ", "keybind_key" }, { "hide this", "dim" })
  return lines
end

-- Moves the shown numbers a part of the way. Returns whether anything still moves.
local function settle(c, now)
  local moving = c.started ~= nil or (c.ended and now - c.ended < 350) or false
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
    moving = moving or now - (c.seen[path] or 0) < 400
  end
  return moving
end

local function close()
  if win then
    win:close()
  end
  win, owner = nil, nil
end

-- Opens, sizes or closes the column. Returns the chat it shows.
local function place()
  local session = maki.session.current()
  local size = maki.ui.terminal_size()
  local c = session and chats[session]
  if off or not c or not size or size.cols - CHAT < MIN or live.open(session) or (#c.asked == 0 and not c.started) then
    close()
    return
  end
  local wide = math.min(size.cols - CHAT, MAX)
  rows = size.rows
  if owner ~= session or not win or not win:is_open() then
    close()
    buf = maki.ui.buf()
    win = maki.ui.open_win(buf, { split = "right", width = wide, border = "none", focus = false, session = session })
    owner = session
  elseif wide ~= width then
    win:set_config({ width = wide })
  end
  width = wide
  return c
end

-- Draws until everything has come to rest
local function wake()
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
        buf:set_lines(draw(c, now))
        if not moving then
          break
        end
        maki.async.sleep(FRAME)
      end
    end)
    ticking = false
    if not ok then
      maki.log.warn("side column: " .. tostring(err))
      off = true
      close()
    end
  end)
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
  c.shown = { tokens = c.tokens, cost = c.cost } -- an old chat is simply there, it doesn't count up
  for path in pairs(c.seen) do
    c.seen[path] = 0
  end
end)
on("TurnStart", function(session, c, data)
  c.started, c.ended, c.tool, c.failed = motion.clock(), nil, nil, nil
  if util.trim(data.text) ~= "" then
    c.asked[#c.asked + 1] = util.short(data.text, 120)
  end
end)
on("ToolStart", function(_, c, data)
  c.tool = data.tool
end)
on("ToolDone", function(session, c)
  c.tool = nil
  read_files(session, c)
end)
on("TurnComplete", function(session, c, data)
  if not data.id then
    read_numbers(session, c)
  end
end)
on({ "TurnEnd", "TurnError" }, function(session, c, data)
  if c.started then
    c.took = (motion.clock() - c.started) // 1000
    c.started, c.tool, c.ended = nil, nil, motion.clock()
    c.failed = data.reason ~= "finished"
  end
  read_numbers(session, c)
  read_files(session, c)
  local found = honest.check(session)
  if #found > 0 and not win and session == maki.session.current() then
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
    if now ~= last then
      last = now
      wake()
    end
  end
end)

local function toggle()
  off = not off
  wake()
  local size = maki.ui.terminal_size()
  if not off and size and size.cols - CHAT < MIN then
    maki.ui.flash(("The side column needs a window of %d columns, this one has %d"):format(CHAT + MIN, size.cols))
  end
end
maki.keymap.set({ "n", "i" }, "<M-b>", function()
  maki.async.spawn(toggle) -- keys wait for their handler
end, { desc = "Show or hide the side column" })
maki.api.register_command({ name = "/side", description = "Show or hide the column with progress, tokens, your questions and changed files", handler = toggle })
