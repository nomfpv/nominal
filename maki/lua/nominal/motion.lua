-- Movement for the start screen and the side column. Rules: it only shows something that changed, it is over in less than half
-- a second, it never holds up a key or the first frame, and when nothing moves nothing runs.
local util = require("nominal.util")
local M = {}

local FRAME = 25 -- ms

local function clock()
  local sec, usec = maki.uv.gettimeofday()
  return sec * 1000 + usec / 1000
end
M.clock = clock

-- Fast at first, then settling
function M.out(t)
  return 1 - (1 - t) ^ 4
end
-- The same with a small step over the target and back
function M.spring(t)
  local c = 1.9
  return 1 + (c + 1) * (t - 1) ^ 3 + c * (t - 1) ^ 2
end

-- Calls frame(0..1) until ms have passed. A slow computer gets fewer frames, not a longer animation.
-- frame returning false ends it.
function M.play(ms, frame)
  if util.env("NOMINAL_STILL") then
    return frame(1)
  end
  local start = clock()
  while true do
    local t = math.min((clock() - start) / ms, 1)
    if frame(t) == false or t >= 1 then
      return
    end
    maki.async.sleep(FRAME)
  end
end

local function rgb(hex)
  return tonumber(hex:sub(2, 3), 16), tonumber(hex:sub(4, 5), 16), tonumber(hex:sub(6, 7), 16)
end
function M.mix(from, to, t)
  t = math.clamp(t, 0, 1)
  local a, b, c = rgb(from)
  local x, y, z = rgb(to)
  return ("#%02x%02x%02x"):format(
    math.floor(a + (x - a) * t + 0.5),
    math.floor(b + (y - b) * t + 0.5),
    math.floor(c + (z - c) * t + 0.5)
  )
end

-- Whether things may ease into their new state: effects are on and the terminal has all the colours
function M.smooth()
  local colors = util.env("COLORTERM") or ""
  local all = colors:find("truecolor") or colors:find("24bit") or util.env("WT_SESSION") or util.env("OS") == "Windows_NT"
  return all and require("nominal.shader").on() or false
end

-- Values on their way to a new one, for who draws frames. get() says where one is now; busy tells whether
-- any was still moving since the last start(). Ease-out only, and what was never seen is simply there.
function M.tweens()
  local all, set = {}, { busy = false, from = {} } -- from: where each one set out
  function set.start()
    set.busy = false
  end
  -- from: where one starts that was never seen
  function set.get(key, target, ms, delay, from)
    local t, now = all[key], clock()
    if not t then
      t = { from = from or target, to = from or target, at = now, ms = 0 }
      all[key] = t
    end
    if t.to ~= target then
      t.from, t.to, t.at, t.ms = t.cur or t.to, target, now + (delay or 0), M.smooth() and ms or 0
      set.from[key] = t.from
    end
    local k = t.ms > 0 and math.clamp((now - t.at) / t.ms, 0, 1) or 1
    t.cur = k < 1 and t.from + (t.to - t.from) * M.out(k) or t.to
    set.busy = set.busy or k < 1
    return t.cur, k
  end
  function set.drop(key)
    all[key] = nil
  end
  -- Everything at its end at once: a key is not held up
  function set.finish()
    for _, t in pairs(all) do
      t.ms, t.cur = 0, t.to
    end
    set.busy = false
  end
  return set
end

-- The theme's colours, for what is between two of them
M.COLORS = { ground = "#0e0e10", line = "#3a3a43", faint = "#8e8e9a", dim = "#b9b9c4", text = "#e9e9ee", bright = "#ffffff", accent = "#a4bcff", teal = "#7be0cf", green = "#86d6a5", red = "#f0909a" }

return M
