-- The start screen of an empty chat: the logo in its own light (nominal.shader), the few keys to know, and what you start with.
-- It never takes keys: you can type from the first frame, and every key sends a ring through the light. It goes once the chat
-- begins, and rests after a while without keys. A small window gets a small one without the light.
local util = require("nominal.util")
local motion = require("nominal.motion")
local shader = require("nominal.shader")
local info = require("nominal.info")
local M = {}

local LOGO = {
  "                                  ██                      ██",
  "                                                          ██",
  "██▄▀▀██▄  ▄██▀▀██▄  ██▄▀██▄▀██▄   ██  ██▄▀▀██▄   ▀▀▀▀▀█▄  ██",
  "██    ██  ██    ██  ██   ██   ██  ██  ██    ██   ▄▄▄▄▄██  ██",
  "██    ██  ██    ██  ██   ██   ██  ██  ██    ██  ██    ██  ██",
  "██    ██  ▀██▄▄██▀  ██   ██   ██  ██  ██    ██  ▀█▄▄▄▀██  ██",
}
local WIDTH, DOT = 60, 34 -- of the logo, and where the dot of its i starts
local HINTS = {
  { "F1", "menu", "everything nominal can do, with search" },
  { "Ctrl+L", "model", "switch between all your models" },
  { "Ctrl+P", "chats", "go on with an earlier one" },
  { "Alt+V", "files", "look at code and pictures" },
  { "Esc Esc", "stop", "interrupt the answer" },
}
local BELOW = #HINTS + 2 -- rows for them
local COLS, ROWS = 64, 22 -- below this the window is small
local ENTRANCE = 900 -- ms. Only the light takes that long: keys work before it
local AWAKE = 60 -- seconds without a key until the light stands still

-- The logo as pixels, two in each cell
local PIXELS = {}
for n, line in ipairs(LOGO) do
  local top, bottom, x = {}, {}, 0
  for _, code in utf8.codes(line) do
    local c = utf8.char(code)
    local kind = n == 1 and x < DOT + 2 and 2 or 1
    x += 1
    top[x] = (c == "█" or c == "▀") and kind or 0
    bottom[x] = (c == "█" or c == "▄") and kind or 0
  end
  PIXELS[n * 2 - 1], PIXELS[n * 2] = top, bottom
end

local win, size
local begun -- when this start screen came for the first time
local touched = 0
local waves = {}

-- What you start with, next to the keys
local function facts()
  local out = {}
  local model = maki.model.get() or {}
  local spec = model.spec or ""
  out[1] = { "model", info.name(spec) .. (model.thinking_shown and model.supports_thinking and " · " .. tostring(model.thinking_shown) or "") }
  local s = info.speed(spec)
  if s then
    out[#out + 1] = { "speed", ("%d tokens a second"):format(s.rate + 0.5) .. (s.first and (", starts after %.1fs"):format(s.first / 1000) or "") }
  end
  local folder = maki.fs.basename(maki.uv.cwd() or "")
  local g = info.git()
  out[#out + 1] = { "folder", folder .. (g and " · " .. g.branch .. (g.files > 0 and " · " .. g.files .. " changed" or "") or "") }
  for _, l in ipairs(info.limits(spec)) do
    out[#out + 1] = { l[1]:lower(), ("%d%% used"):format(l[2] * 100 + 0.5) .. (l.left and ", again in " .. info.span(l.left) or l.note and ", " .. l.note or "") }
  end
  return out
end

local function keys(cols)
  local lines, wide = {}, cols >= 130
  local known = wide and facts() or {}
  local left = (" "):rep(math.max((cols - (wide and 116 or WIDTH)) // 2, 0))
  for i, h in ipairs(HINTS) do
    local key = util.keys(h[1])
    local line = { { left .. key .. (" "):rep(9 - maki.ui.display_width(key)), "keybind_key" }, { ("%-8s"):format(h[2]), "bold" }, { ("%-46s"):format(h[3]), "dim" } }
    if known[i] then
      line[4] = { ("%-8s"):format(known[i][1]), "dim" }
      line[5] = { util.short(known[i][2], 44), "foreground" }
    end
    lines[i] = line
  end
  table.insert(lines, 1, "")
  return lines
end

function M.hide()
  if win then
    win:close()
    win = nil
  end
end

-- Row {n} of the logo in plain letters, the dot of its i in colour
local function letters(n, left)
  local l = LOGO[n]
  return n == 1 and { { left .. l:sub(1, DOT) }, { "██", "accent" }, { (l:sub(DOT + 7):gsub("%s+$", "")), "bold" } } or { { left .. l, "bold" } }
end

-- The logo without any light
local function plain(cols, rows)
  local lines = {}
  local top, left = math.max(math.floor(rows * 0.55) - #LOGO, 0), (" "):rep((cols - WIDTH) // 2)
  for i = 1, rows do
    lines[i] = LOGO[i - top] and letters(i - top, left) or ""
  end
  return lines
end

-- A small window: the name, as large as fits, and as many of the keys as fit
local function small(cols, rows)
  local lines = {}
  local function centre(width)
    return (" "):rep(math.max((cols - width) // 2, 0))
  end
  if cols >= WIDTH and rows >= #LOGO + 1 + #HINTS then
    for n = 1, #LOGO do
      lines[n] = letters(n, centre(WIDTH))
    end
  else
    lines[1] = { { centre(7) .. "nominal", "bold" } }
  end
  local n = cols >= 24 and math.min(#HINTS, rows - #lines - 1) or 0
  if n > 0 then
    lines[#lines + 1] = ""
    local room = math.min(cols - 19, 46) -- for what a key does, beside it and its name
    local left = centre(room >= 20 and 17 + room or 17)
    for i = 1, n do
      local key, name, what = util.keys(HINTS[i][1]), HINTS[i][2], HINTS[i][3]
      lines[#lines + 1] = {
        { left .. key .. (" "):rep(9 - maki.ui.display_width(key)), "keybind_key" },
        { ("%-8s"):format(name), "bold" },
        { room >= 20 and util.short(what, room) or "", "dim" },
      }
    end
  end
  for _ = 1, (rows - #lines) // 2 do
    table.insert(lines, 1, "")
  end
  return lines
end

local function empty()
  return #(maki.session.messages({ last = 1 }) or {}) == 0
end

local show

-- While the start screen {mine} is up: it goes once the chat begins, comes anew with another size and makes room for a long input
local function watch(mine, height, cols, every)
  local shrunk, looked = 0, 0
  maki.async.spawn(function()
    -- A command, a "!" line or a background job can fill the chat without a turn
    while win == mine and mine:is_open() do
      maki.async.sleep(100)
      local now = maki.ui.terminal_size()
      if win ~= mine then
        return
      elseif not empty() then
        return M.hide()
      elseif now and now.cols .. "x" .. now.rows ~= size then
        return show()
      end
      looked += 1
      if every and looked % 10 == 0 then
        every()
      end
      -- A message of several lines needs the room
      local st = maki.ui.input()
      local extra = -1
      for line in ((st and st.text or "") .. "\n"):gmatch("([^\n]*)\n") do
        extra += 1 + maki.ui.display_width(line) // math.max(cols - 12, 1)
      end
      -- The list of commands opens in what is left between this and the input: give it all of that
      if st and st.text:find("^/%S*$") then
        extra = height
      end
      if extra ~= shrunk then
        shrunk = extra
        mine:set_config({ height = math.max(height - extra, 1) })
      end
    end
  end)
end

show = function()
  M.hide()
  local term = maki.ui.terminal_size()
  if not term or not empty() then
    return
  end
  if term.cols < COLS or term.rows < ROWS then
    local height = math.max(term.rows - 6, 1)
    size = term.cols .. "x" .. term.rows
    local buf = maki.ui.buf()
    buf:set_lines(small(term.cols, height))
    win = maki.ui.open_win(buf, { split = "above", height = height, border = "none", focus = false })
    return watch(win, height, term.cols)
  end
  -- In place of maki's greeting. A split, not a float: maki's own windows (/model, /usage, /help) then open over it.
  local cols, height = term.cols, term.rows - (term.rows >= 34 and 7 or 6) -- a tall window has air above the bottom bar
  local rows = height - BELOW
  size = cols .. "x" .. term.rows
  local w, h = cols, rows * 2
  local fb = buffer.create(w * h * 3)
  local spec = (maki.model.get() or {}).spec
  local o = {
    logo = PIXELS, dot = DOT, waves = waves, light = table.clone(shader.light(spec)),
    lx = (cols - WIDTH) // 2, ly = math.max(math.floor(h * 0.62) - #PIXELS, 2),
  }
  begun = begun or motion.clock()
  touched = motion.clock()
  local buf, text = maki.ui.buf(), keys(cols)
  local shown, power, drawn = spec, 0, motion.clock()
  local function frame(now)
    o.t = now / 1000 % 10000
    o.open = shader.on() and math.clamp((now - begun) / ENTRANCE, 0, 1) or 1
    local lines
    if shader.gpu() then
      -- Comes up at the start and with another model, then the graphics card goes on alone: nothing more is sent
      power += ((shown == spec and 1 or 0) - power) * (1 - 0.02 ^ (math.min(now - drawn, 100) / 1000 * (shown == spec and 1 or 4)))
      if power < 0.08 and shown ~= spec then
        shown = spec
      end
      drawn = now
      lines = shader.area(shader.HERO, shader.family(shown), power, w, rows)
    elseif shader.on() then
      shader.hero(fb, w, h, o)
      lines = shader.rows(fb, w, h)
    else
      lines = plain(cols, rows)
    end
    table.move(text, 1, #text, #lines + 1, lines)
    buf:set_lines(lines)
  end
  frame(motion.clock())
  win = maki.ui.open_win(buf, { split = "above", height = height, border = "none", focus = false })
  local mine = win
  local function fresh()
    text = keys(cols)
    if win == mine and not shader.on() then
      frame(motion.clock())
    end
  end
  info.ask_git(fresh)

  maki.async.spawn(function() -- the light
    local last = motion.clock()
    while win == mine and mine:is_open() do
      local now = motion.clock()
      if shader.on() and mine:is_visible() and (now - touched < AWAKE * 1000 or #waves > 0) then
        for i = #waves, 1, -1 do
          local age = (now - waves[i].at) / 1000
          waves[i].r, waves[i].k = age * 62, waves[i].power * (1 - age / 1.3)
          if age > 1.3 then
            table.remove(waves, i)
          end
        end
        shader.blend(o.light, shader.light(spec), math.min((now - last) / 350, 1))
        frame(now)
        if util.env("NOMINAL_TIMING") then
          maki.log.info(("frame %.1f ms"):format(motion.clock() - now))
        end
      end
      last = now
      -- What the graphics card draws needs no frames from here, once it is there
      maki.async.sleep(shader.gpu() and shown == spec and power > 0.99 and 200 or shader.rest(motion.clock() - now, 33))
    end
  end)

  watch(mine, height, cols, function()
    local new = (maki.model.get() or {}).spec
    if new ~= spec then -- the light turns into that of the new model
      spec, touched = new, motion.clock()
      waves[#waves + 1] = { x = cols / 2, at = touched, power = 1.5, r = 0, k = 0 }
    end
    fresh()
  end)
end

maki.api.create_autocmd("InputChanged", {
  callback = function(ev)
    if win and not ev.data.cursor_only and shader.on() then
      touched = motion.clock()
      if #waves < 5 then
        local term = maki.ui.terminal_size()
        local x = math.min(4 + maki.ui.display_width(ev.data.text or ""), term and term.cols or 80)
        waves[#waves + 1] = { x = x, at = touched, power = 0.8, r = 0, k = 0 }
      end
    end
  end,
})
maki.api.create_autocmd("SessionFocusChanged", {
  callback = function()
    maki.async.spawn(show)
  end,
})
maki.api.create_autocmd("TurnStart", { callback = M.hide })

-- The launcher looks for new versions in the background (update.rs). What it found is said once.
maki.async.spawn(function()
  local file = maki.fs.joinpath(maki.uv.os_homedir(), ".nominal", "update.json")
  local new = util.read_json(file)
  if not new or not new.version or new.told then
    return
  end
  -- Only what is newer than the one that runs: it may have come another way in the meantime
  local function numbers(v)
    local a, b, c = tostring(v or ""):match("^(%d+)%.(%d+)%.(%d+)$")
    return a and { tonumber(a), tonumber(b), tonumber(c) }
  end
  local function above(x, y)
    x, y = numbers(x), numbers(y)
    if not x or not y then
      return false
    end
    for i = 1, 3 do
      if x[i] ~= y[i] then
        return x[i] > y[i]
      end
    end
    return false
  end
  local ours = maki.uv.os_getenv("NOMINAL_VERSION")
  maki.async.sleep(1500) -- after the entrance
  if new.state == "installed" and new.version == ours then
    maki.ui.flash(new.from and ("nominal is updated from " .. new.from .. " to " .. ours) or ("nominal " .. ours .. " is installed"))
  elseif new.state ~= "installed" and above(new.version, ours) then
    maki.ui.flash("nominal " .. new.version .. " is out (you have " .. ours .. "). Get it with: nominal update")
  elseif new.state == "installed" and above(new.version, ours) then
    return -- runs from the next start on: said then
  end
  new.told = true
  util.write_json(file, new)
end)

return M
