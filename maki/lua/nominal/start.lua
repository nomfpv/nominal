-- The start screen of an empty chat: the logo and the few keys to know. It never takes keys, and goes once the chat begins.
local motion = require("nominal.motion")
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

local win, size
local greeted = false

-- The lines: logo and keys share one left edge. t is how far the entrance is: a light runs over the letters from left to right
-- and the dot of the i lands last. The keys are there from the first frame.
local function draw(cols, height, t)
  local lines = {}
  local left = (" "):rep(math.max((cols - WIDTH) // 2, 0))
  local edge = motion.out(math.clamp(t / 0.75, 0, 1)) * (WIDTH + 14)
  local landed = t >= 0.8
  for n, line in ipairs(LOGO) do
    local spans, x = { { left } }, 0
    for _, code in utf8.codes(line) do
      local char, behind = utf8.char(code), edge - x
      local dot = n == 1 and (x == DOT or x == DOT + 1)
      if char == " " or behind <= 0 or (dot and not landed) then
        spans[#spans + 1] = { " " }
      elseif dot then
        spans[#spans + 1] = { char, { fg = motion.mix(motion.COLORS.bright, motion.COLORS.accent, (t - 0.8) / 0.2) } }
      else
        spans[#spans + 1] = { char, { fg = motion.mix(motion.COLORS.accent, motion.COLORS.bright, behind / 14) } }
      end
      x += 1
    end
    lines[n] = spans
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = ""
  for _, h in ipairs(HINTS) do
    lines[#lines + 1] = {
      { left .. ("%-9s"):format(h[1]), "keybind_key" },
      { ("%-8s"):format(h[2]), "bold" },
      { h[3], "dim" },
    }
  end
  local top = (height - #lines) // 2
  for _ = 1, top do
    table.insert(lines, 1, "")
  end
  while #lines < height do
    lines[#lines + 1] = ""
  end
  return lines
end

function M.hide()
  if win then
    win:close()
    win = nil
  end
end

local function empty()
  return #(maki.session.messages({ last = 1 }) or {}) == 0
end

local function show()
  M.hide()
  local term = maki.ui.terminal_size()
  if not term or term.cols < 64 or term.rows < 22 or not empty() then
    return
  end
  -- In place of maki's greeting. A split, not a float: maki's own windows (/model, /usage, /help) then open over it.
  local height = term.rows - 6
  local buf = maki.ui.buf()
  buf:set_lines(draw(term.cols, height, greeted and 1 or 0))
  size = term.cols .. "x" .. term.rows
  win = maki.ui.open_win(buf, { split = "above", height = height, border = "none", focus = false })
  local mine = win
  if not greeted then -- once per start, not after every /clear or resize
    greeted = true
    maki.async.spawn(function()
      motion.play(420, function(t)
        if win ~= mine or not mine:is_open() then
          return false
        end
        buf:set_lines(draw(term.cols, height, t))
      end)
    end)
  end
  local shrunk = 0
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
      -- A message of several lines needs the room
      local st = maki.ui.input()
      local extra = -1
      for line in ((st and st.text or "") .. "\n"):gmatch("([^\n]*)\n") do
        extra += 1 + maki.ui.display_width(line) // math.max(term.cols - 4, 1)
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

maki.api.create_autocmd("SessionFocusChanged", {
  callback = function()
    maki.async.spawn(show)
  end,
})
maki.api.create_autocmd("TurnStart", { callback = M.hide })

return M
