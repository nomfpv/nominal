-- Shaders for the terminal: every character cell is two pixels, one over the other, and each pixel gets its colour from a function
-- of its place and the time. maki compiles this to machine code, a frame takes a few milliseconds, and between two frames
-- everything else runs. Nothing ever waits for a picture: no key, no answer, no command.
-- Three pictures: hero (the start screen), pulse (the heartbeat of the answer in the side column), beam (the line above the input).
local util = require("nominal.util")
local M = {}

local noise, sin, cos, floor, abs, min, max, sqrt = math.noise, math.sin, math.cos, math.floor, math.abs, math.min, math.max, math.sqrt
local put, get = buffer.writeu8, buffer.readu8

local GROUND = 14 -- the background, #0e0e10
local STEP = 3 -- colours move in small steps, so that dark parts stay the same and need not be sent again
local TAU = math.pi * 2

-- ---- On and off

local file = maki.fs.joinpath(maki.uv.os_homedir(), ".nominal", "effects")
local on = util.env("NOMINAL_STILL") == nil and util.trim(maki.fs.read(file) or "") ~= "off"
function M.on()
  return on
end
function M.set(value)
  on = value
  maki.fs.mkdir(maki.fs.dirname(file), { parents = true })
  maki.fs.write(file, value and "on" or "off")
end

-- In the Nominal profile of Windows Terminal the graphics card draws all this at full resolution (desktop/glow.hlsl). An area
-- in one of these colors, that nothing else uses, is where it puts a picture: which one, in which color, how strong.
local PROFILE = "{d33b5eec-0de0-4c1a-9f1e-7a1b5e0c4d01}"
local glow = maki.fs.joinpath(maki.uv.os_homedir(), ".nominal", "glow")
local here = (util.env("WT_PROFILE_ID") or ""):lower() == PROFILE
local asked, lit = -math.huge, false
function M.gpu()
  if not here or not on then
    return false
  elseif os.clock() - asked > 1 then -- it can be turned off in between
    asked, lit = os.clock(), util.trim(maki.fs.read(glow) or "") ~= "off"
  end
  return lit
end
M.HERO, M.CARD, M.LINE = 1, 2, 3
M.BAR, M.LANE, M.LANE2 = 4, 5, 6 -- how far the workers are, and the light of each; two, so that lines below each other stay apart
local PLACE = { default = 0, claude = 1, google = 2, mistral = 3, deepseek = 4, glm = 5,
  waiting = 6, thinking = 7, preparing = 8, writing = 8, tool = 9, done = 10, failed = 11, rest = 12 }
-- power: 0..1. Rows of that color
function M.area(which, color, power, w, h, pad)
  local style = { bg = ("#%02x%02x%02x"):format(which, 4 + 4 * (PLACE[color] or 0), 8 + 4 * floor(math.clamp(power, 0, 1) * 31 + 0.5)) }
  local out = {}
  for i = 1, h do
    out[i] = pad and { { pad }, { (" "):rep(w), style } } or { { (" "):rep(w), style } }
  end
  return out
end

-- How long to rest after a frame that took this many ms: a slow computer gets fewer frames, and most of the time stays free
function M.rest(cost, least)
  return floor(math.clamp(cost * 4, least or 33, 200))
end

-- ---- Colours. Each provider has its own light: near, middle, far.

local LIGHTS = {
  default = { 164, 188, 255, 123, 224, 207, 124, 120, 240 },
  claude = { 164, 188, 255, 123, 224, 207, 124, 120, 240 },
  google = { 64, 156, 255, 126, 108, 255, 236, 92, 190 },
  mistral = { 255, 176, 48, 255, 98, 40, 226, 38, 92 },
  deepseek = { 78, 132, 255, 62, 208, 255, 124, 84, 255 },
  glm = { 52, 224, 178, 60, 160, 255, 132, 92, 255 },
}
function M.family(spec)
  spec = type(spec) == "string" and spec:lower() or ""
  return spec:find("deepseek") and "deepseek"
    or spec:find("glm") and "glm"
    or spec:find("claude") and "claude"
    or (spec:find("gemini") or spec:find("antigravity") or spec:find("google")) and "google"
    or spec:find("stral") and "mistral"
    or "default"
end
-- The logo of whose model it is. In the Nominal profile of Windows Terminal and in Konsole it is the real one, from a small font
-- that the installer puts there (desktop/icons.py, the file tells that it did). Konsole finds it by itself, for the characters
-- its own font doesn't have. Elsewhere a sign in its color that every font has.
local LOGOS = { claude = 0, google = 1, deepseek = 2, mistral = 3, glm = 4 }
local mark = maki.fs.joinpath(maki.uv.os_homedir(), ".nominal", "icons")
local font = maki.fs.joinpath(util.env("XDG_DATA_HOME") or maki.fs.joinpath(maki.uv.os_homedir(), ".local", "share"), "fonts", "nominal-icons.ttf")
-- Konsole takes in the fonts when it starts: one that ran before the font came draws a box instead. Can't it be told, it knows.
local function konsole_knows()
  local stat = util.env("KONSOLE_VERSION") and maki.fs.metadata(font)
  local boot = stat and tonumber((maki.fs.read("/proc/stat") or ""):match("btime (%d+)"))
  local pid = "self"
  for _ = 1, 30 do
    local text = boot and maki.fs.read("/proc/" .. pid .. "/stat")
    local name, rest = (text or ""):match("^%d+ %((.*)%) (.*)$")
    if not rest then
      return true
    end
    local fields = {}
    for f in rest:gmatch("%S+") do
      fields[#fields + 1] = f
    end
    if name == "konsole" then -- when it started: field 22, in ticks of 1/100 s since the boot
      return boot + (tonumber(fields[20]) or 0) / 100 >= stat.mtime
    end
    pid = fields[2]
    if not pid or pid == "0" or pid == "1" then
      return true
    end
  end
  return true
end
local terminal = here or util.env("KONSOLE_VERSION") ~= nil
local logos = false
-- The first start after an update sets the font up while the chat may be starting already: looked at again for a while
if terminal then
  maki.async.spawn(function()
    for _ = 1, 30 do
      if maki.fs.metadata(mark) then
        logos = konsole_knows()
        return
      end
      maki.async.sleep(2000)
    end
  end)
end
local ICONS = {
  default = { "◇", "#a4bcff" },
  claude = { "✶", "#e0805f" },
  google = { "◆", "#4c9aff" },
  mistral = { "▲", "#ff8a1f" },
  deepseek = { "◉", "#5b7cff" },
  glm = { "◈", "#34e0b2" },
}
-- Three cells wide, a logo reaches over the second one
function M.icon(spec)
  local family = M.family(spec)
  local sign, color = table.unpack(ICONS[family])
  return (logos and LOGOS[family] and utf8.char(0x10E000 + LOGOS[family]) or sign) .. "  ", color
end
function M.light(spec)
  return LIGHTS[M.family(spec)]
end
-- Moves a set of colours a part of the way to another one
function M.blend(from, to, k)
  for i = 1, 9 do
    from[i] += (to[i] - from[i]) * k
  end
end

local names = {}
local known = 0
local function hex(r, g, b)
  local key = r * 65536 + g * 256 + b
  local s = names[key]
  if not s then
    if known > 20000 then
      names, known = {}, 0
    end
    s = ("#%06x"):format(key)
    names[key] = s
    known += 1
  end
  return s
end

local function quiet(v)
  v = GROUND + floor((v - GROUND) / STEP + 0.5) * STEP
  return v < 0 and 0 or v > 255 and 255 or v
end
local function set(fb, i, r, g, b)
  put(fb, i, quiet(r))
  put(fb, i + 1, quiet(g))
  put(fb, i + 2, quiet(b))
end
local function add(fb, w, h, x, y, r, g, b)
  if x >= 0 and y >= 0 and x < w and y < h then
    local i = (y * w + x) * 3
    set(fb, i, get(fb, i) + r, get(fb, i + 1) + g, get(fb, i + 2) + b)
  end
end

-- A frame as lines of text, to stand among others. pad comes in front.
function M.rows(fb, w, h, pad)
  local out = {}
  for y = 0, h - 2, 2 do
    local line, n = {}, 0
    if pad then
      line[1], n = { pad }, 1
    end
    local last, run
    for x = 0, w - 1 do
      local i, j = (y * w + x) * 3, ((y + 1) * w + x) * 3
      local a = hex(get(fb, i), get(fb, i + 1), get(fb, i + 2))
      local b = hex(get(fb, j), get(fb, j + 1), get(fb, j + 2))
      if last == a and run[2].bg == b then
        run[1] ..= "▀"
      else
        run = { "▀", { fg = a, bg = b } }
        n += 1
        line[n], last = run, a
      end
    end
    out[#out + 1] = line
  end
  return out
end

local function hash(a, b)
  local v = sin(a * 127.1 + b * 311.7) * 43758.5453
  return v - floor(v)
end

-- ---- The start screen: the logo in liquid metal, curtains of light behind it, sparks, and all of it again in the water below

local EMBERS, STARS = 34, 46
local hem, pow, high = { {}, {}, {} }, { {}, {}, {} }, {}

-- o: t (seconds), logo (rows of 0/1/2: nothing, letter, the dot), lx, ly, open (0..1, how far the entrance is), light, waves
function M.hero(fb, w, h, o)
  local t, light, open = o.t, o.light, o.open
  local r1, g1, b1, r2, g2, b2, r3, g3, b3 = table.unpack(light)
  local lh, lw = #o.logo, #o.logo[1]
  local lx, ly = o.lx, o.ly
  local lake = min(ly + lh + 2, h)
  local grow = 1 - (1 - min(open * 1.4, 1)) ^ 3

  -- Per column: where each curtain ends below and how strong it is
  for k = 1, 3 do
    local H, P = hem[k], pow[k]
    local base = lake * (k == 1 and 0.94 or k == 2 and 0.66 or 0.8)
    local wide = k == 3 and 0.34 or 0.27
    local middle = k == 1 and 0.36 or k == 2 and 0.68 or 0.52
    high[k] = lake * (k == 1 and 0.86 or k == 2 and 0.6 or 0.74) * grow
    for x = 0, w - 1 do
      local u = x / w
      local drift = t * (k == 2 and -0.11 or 0.09)
      H[x] = base + noise(u * 3.1 + drift, k * 9.7, t * 0.06) * lake * 0.34 + sin(x * 0.11 + t * 0.7 + k) * 1.1
      local d = (u - middle - 0.07 * sin(t * 0.13 + k * 2)) / wide
      local env = 1 / (1 + d * d * d * d * 2.2) * min(1, min(u, 1 - u) * 7)
      -- Rays inside the curtain
      local ray = 0.42 + 0.58 * (0.5 + noise(x * 0.23 + t * 0.35 * (k == 2 and -1 or 1), k * 3.3, t * 0.22))
      local swell = 0.62 + 0.5 * noise(u * 2.2 - t * 0.12, k * 5.1, t * 0.09)
      P[x] = max(0, env * ray * swell) * (k == 1 and 0.92 or k == 2 and 0.62 or 0.5) * grow
    end
  end

  local waves = o.waves
  local dotx, doty = lx + o.dot + 1, ly + 1
  local landed = math.clamp((open - 0.72) / 0.28, 0, 1)
  local beat = landed * (0.8 + 0.2 * sin(t * 1.9))
  local edge = (1 - (1 - min(open / 0.8, 1)) ^ 3) * (lw + 26) - 6
  local shine = (t * 26) % 210 - 30 -- a glint that comes by every eight seconds

  for y = 0, lake - 1 do
    local row = o.logo[y - ly + 1]
    for x = 0, w - 1 do
      local r, g, b = 0, 0, 0
      for k = 1, 3 do
        local above, tall = hem[k][x] - y, high[k]
        if above > -1.6 and above < tall then
          local up = max(above, 0) / tall
          local v = (above < 0 and 1 + above / 1.6 or (1 - up) * (1 - up)) * pow[k][x]
          if v > 0.004 then
            if up < 0.4 then
              local m = up * 2.5
              r += (r1 + (r2 - r1) * m) * v
              g += (g1 + (g2 - g1) * m) * v
              b += (b1 + (b2 - b1) * m) * v
            else
              local m = (up - 0.4) * 1.67
              r += (r2 + (r3 - r2) * m) * v
              g += (g2 + (g3 - g2) * m) * v
              b += (b2 + (b3 - b2) * m) * v
            end
          end
        end
      end
      -- Rings that every key sends up from the input
      for n = 1, #waves do
        local q = waves[n]
        local dx, dy = (x - q.x) * 0.5, h - y
        local off = abs(sqrt(dx * dx + dy * dy) - q.r)
        if off < 3 then
          local v = (1 - off / 3) * q.k
          r = r * (1 + v) + r1 * v * 0.22
          g = g * (1 + v) + g1 * v * 0.22
          b = b * (1 + v) + b1 * v * 0.22
        end
      end
      -- The dot of the i is a lamp
      if beat > 0 then
        local dx, dy = x - dotx + 0.5, (y - doty + 0.5) * 1.1
        local d = dx * dx + dy * dy
        if d < 260 then
          local v = beat * (0.62 / (1 + d * 0.11)) * (1 - d / 260)
          r += 164 * v
          g += 188 * v
          b += 255 * v
        end
      end
      local kind = row and row[x - lx + 1]
      if kind == 1 and x - lx < edge then
        local u, s = x - lx, y - ly
        -- Metal: bands of light that bend with a slow noise
        local bend = noise(u * 0.05 + t * 0.12, s * 0.11 - t * 0.07, t * 0.1)
        local band = 0.5 + 0.5 * sin(u * 0.12 + s * 0.42 + bend * 7 - t * 0.55)
        local lum = 176 + 79 * band * band
        local glint = max(0, 1 - abs(u + s * 0.9 - shine) / 5)
        local fresh = max(0, 1 - (edge - u) / 18) * (open < 1 and 1 or 0)
        local tint = min(1, 0.2 * (1 - band) + fresh)
        r = lum + (r1 - lum) * tint + r * 0.1 + glint * 90
        g = lum + (g1 - lum) * tint + g * 0.1 + glint * 80
        b = lum + (b1 - lum) * tint + b * 0.1 + glint * 70
      elseif kind == 2 and landed > 0 then
        local v = 0.86 + 0.14 * beat
        r, g, b = 164 * v + (1 - landed) * 91, 188 * v + (1 - landed) * 67, 255 * v
      else
        -- Calmer behind the letters, they have to be read
        local dx, dy = max(0, lx - x, x - lx - lw) / 16, max(0, ly + 3 - y, y - ly - lh) / 9
        local far = dx * dx + dy * dy
        if far < 1 then
          local calm = 0.36 + 0.64 * far * (2 - far)
          r *= calm
          g *= calm
          b *= calm
        end
        r, g, b = GROUND + r * 0.82, GROUND + g * 0.82, GROUND + b * 0.82
      end
      set(fb, (y * w + x) * 3, r, g, b)
    end
  end

  for i = 1, STARS do
    local x, y = floor(hash(i, 1) * w), floor(hash(i, 2) * lake * 0.8)
    local row = o.logo[y - ly + 1]
    if not (row and row[x - lx + 1]) then
      local v = (0.35 + 0.65 * (0.5 + 0.5 * sin(t * (0.5 + 1.7 * hash(i, 3)) + i))) * 70 * grow
      add(fb, w, lake, x, y, v, v, v * 1.15)
    end
  end
  for i = 1, EMBERS do
    local life = (t * (0.05 + 0.07 * hash(i, 5)) + hash(i, 6)) % 1
    local x = hash(i, 4) * w + 5 * sin(t * 0.6 + i * 2.1) * life + 3 * noise(i * 3.7, t * 0.3, 0)
    local y = lake - 1 - life * lake * (0.5 + 0.5 * hash(i, 7))
    local v = sin(life * math.pi) * (0.55 + 0.45 * sin(t * 5 + i * 1.7)) * grow
    local px, py = floor(x), floor(y)
    local row = o.logo[py - ly + 1]
    if not (row and row[px - lx + 1]) then
      add(fb, w, lake, px, py, r1 * v * 0.85, g1 * v * 0.85, b1 * v * 0.85)
      add(fb, w, lake, px, py + 1, r2 * v * 0.3, g2 * v * 0.3, b2 * v * 0.3)
    end
  end

  -- The water: what is above, broken by ripples, and gone toward the bottom
  local deep = max(h - lake, 1)
  for y = lake, h - 1 do
    local d = (y - lake) / deep
    local k = 0.52 * (1 - d) * (1 - d * 0.55)
    for x = 0, w - 1 do
      local wave = sin(x * 0.19 + y * 1.7 - t * 1.5) + 0.6 * noise(x * 0.07 + t * 0.4, y * 0.5, t * 0.3) * 2
      local mx = math.clamp(floor(x + wave * (0.5 + d * 2.6) + 0.5), 0, w - 1)
      local my = math.clamp(floor(2 * lake - y - 1 - d * 5 + wave * 0.5), 0, lake - 1)
      local i, j = (my * w + mx) * 3, (y * w + x) * 3
      local crest = max(0, wave - 1.05) * 0.5 * (1 - d)
      set(fb, j,
        GROUND + (get(fb, i) - GROUND) * k + r1 * crest * 0.2 * grow,
        GROUND + (get(fb, i + 1) - GROUND) * k + g1 * crest * 0.2 * grow,
        GROUND + (get(fb, i + 2) - GROUND) * k + b1 * crest * 0.2 * grow)
    end
  end
end

-- ---- The pulse: strands of light that show what the answer is doing. Colour is the state, height and pace are the speed.

local STATES = { -- colours, height, pace, how bright, packets of light
  rest = { { 96, 96, 96, 78, 78, 84, 66, 66, 78 }, 0.10, 0.2, 0.42, 0 },
  waiting = { { 128, 146, 210, 96, 110, 180, 78, 78, 150 }, 0.32, 0.55, 0.66, 0 },
  thinking = { { 164, 188, 255, 124, 120, 240, 123, 224, 207 }, 0.72, 1.1, 0.95, 0 },
  preparing = { { 164, 188, 255, 123, 224, 207, 124, 120, 240 }, 0.55, 2.2, 0.95, 1 },
  tool = { { 123, 224, 207, 110, 160, 255, 90, 210, 230 }, 0.42, 1.9, 1, 3 },
  writing = { { 190, 206, 255, 123, 224, 207, 164, 188, 255 }, 0.8, 2.4, 1.05, 1 },
  done = { { 150, 200, 130, 80, 170, 130, 90, 140, 170 }, 0.1, 0.4, 0.5, 0 },
  failed = { { 255, 96, 96, 255, 60, 90, 180, 60, 80 }, 0.2, 0.6, 0.85, 0 },
}

function M.new_pulse()
  local s = STATES.rest
  return { light = table.clone(s[1]), tall = s[2], pace = s[3], glow = s[4], power = 0, packets = 0, phase = 0, kicks = {}, state = "rest", at = 0 }
end

-- A tool ended, a file changed: a spark runs out from the middle. big: the end of an answer.
function M.kick(p, now, color, big)
  p.kicks[#p.kicks + 1] = { at = now, color = color, big = big }
end

-- Moves everything a part of the way to its new state. speed: tokens a second, if known. Returns whether it still moves.
function M.step(p, now, state, speed)
  local dt = math.clamp((now - p.at) / 1000, 0, 0.2)
  p.at = now
  if p.state ~= state then
    p.state, p.since = state, now
    p.power *= 0.35 -- the new color comes up out of the dark
  end
  p.power += ((state == "rest" and 0.1 or state == "done" and 0.3 or state == "waiting" and 0.7 or 1) - p.power) * (1 - 0.01 ^ dt)
  local s = STATES[state] or STATES.rest
  local k = 1 - 0.004 ^ dt -- the same pace with few frames as with many
  -- 20 tokens a second is calm, 200 is wild
  local rush = state == "writing" and speed and math.clamp(speed / 110, 0.35, 2.2) or 1
  M.blend(p.light, s[1], k)
  p.tall += (min(s[2] * (0.7 + 0.3 * rush), 1) - p.tall) * k
  p.pace += (s[3] * rush - p.pace) * k
  p.glow += (s[4] - p.glow) * k
  p.packets += (s[5] - p.packets) * k
  p.phase += dt * p.pace
  for i = #p.kicks, 1, -1 do
    if now - p.kicks[i].at > (p.kicks[i].big and 1100 or 650) then
      table.remove(p.kicks, i)
    end
  end
  local over = state == "rest" or state == "done" or state == "failed"
  return not over or #p.kicks > 0 or now - (p.since or 0) < 1200
end

function M.pulse(fb, w, h, p, now)
  local c, phase, tall, glow = p.light, p.phase, p.tall, p.glow
  local mid = (h - 1) / 2
  local ys = { 0, 0, 0 }
  local failing = p.state == "failed" and max(0, 1 - (now - (p.since or 0)) / 700) or 0
  for x = 0, w - 1 do
    local u = (x + 0.5) / w
    local env = sin(u * math.pi) ^ 1.1
    for k = 1, 3 do
      local n = noise(u * 3.4 - phase * (0.5 + 0.12 * k), k * 7.3, phase * 0.22) * 1.5
      local s = sin(u * (7 + k * 2.2) - phase * (2.1 + 0.3 * k) + k * 2.1) * 0.42
      ys[k] = mid + (n + s) * mid * tall * env + failing * (hash(x, floor(now / 45)) - 0.5) * h * 0.7
    end
    local packet = 0
    for n = 1, 3 do
      local weight = math.clamp(p.packets - n + 1, 0, 1)
      if weight > 0 then
        local d = abs(((phase * 0.42 + n / 3) % 1.2 - 0.1) - u) * w
        packet = max(packet, weight * max(0, 1 - d / 4))
      end
    end
    local kr, kg, kb, lift = 0, 0, 0, 0
    for _, q in p.kicks do
      local life = (now - q.at) / (q.big and 1100 or 650)
      local reach = (1 - (1 - life) ^ 3) * w * 0.62
      local d = abs(abs(x - w / 2) - reach)
      local v = max(0, 1 - d / (q.big and 6 or 3)) * (1 - life)
      if v > 0 then
        lift = max(lift, q.big and v or v * 0.5)
        kr, kg, kb = kr + q.color[1] * v, kg + q.color[2] * v, kb + q.color[3] * v
      end
    end
    for y = 0, h - 1 do
      local r, g, b, core = 0, 0, 0, 0
      for k = 1, 3 do
        local d = y - ys[k]
        local v = glow * env * (k == 1 and 1 or 0.62) * max(0, 1.12 / (1 + d * d * (1.5 - 0.5 * packet)) - 0.12)
        local j = k * 3
        r += c[j - 2] * v
        g += c[j - 1] * v
        b += c[j] * v
        if k == 1 then
          core = v
        end
      end
      local white = core * core * (0.22 + packet * 0.9) * 150
      local ring = 1 - abs(y - mid) / (mid + 1) * (1 - lift)
      set(fb, (y * w + x) * 3,
        GROUND + r * 0.72 + white + kr * ring * 0.75,
        GROUND + g * 0.72 + white + kg * ring * 0.75,
        GROUND + b * 0.72 + white + kb * ring * 0.75)
    end
  end
end

-- ---- The beam: one row of half pixels over the whole width, lights in the colours of the state chase each other through it

function M.beam(width, now, c, pace)
  local t = now / 1000 * (pace or 1)
  local line, n = {}, 0
  local last, run
  for x = 0, width - 1 do
    local u = x / width
    local v = 0.10
    for k = 0, 2 do
      local d = (t * (0.23 + k * 0.05) + k * 0.37 - u) % 1 -- how far behind the light
      v = max(v, d < 0.012 and d / 0.012 or max(0, 1 - (d - 0.012) / (0.2 + 0.07 * k)) ^ 2.2)
    end
    v *= min(1, min(u, 1 - u) * 14)
    local m = 1.5 + 1.5 * sin(u * 5.2 - t * 0.9)
    local i = min(floor(m), 2) * 3
    local f, j = m - i / 3, (i + 3) % 9
    local hot = max(0, v - 0.75) * 3
    local r = GROUND + (c[i + 1] + (c[j + 1] - c[i + 1]) * f) * v + hot * 90
    local g = GROUND + (c[i + 2] + (c[j + 2] - c[i + 2]) * f) * v + hot * 90
    local b = GROUND + (c[i + 3] + (c[j + 3] - c[i + 3]) * f) * v + hot * 90
    local color = hex(quiet(r), quiet(g), quiet(b))
    if color == last then
      run[1] ..= "▄"
    else
      run = { "▄", { fg = color } }
      n += 1
      line[n], last = run, color
    end
  end
  return line
end
M.STATES = STATES

-- ---- A bar that is a gradient, with light running through it while something works. share: 0..1

function M.bar(share, cells, from, to, now)
  share = math.clamp(share, 0, 1)
  local filled, line = share * cells, {}
  for x = 0, cells - 1 do
    local k = math.clamp(filled - x, 0, 1)
    if k > 0 and share > 0 and k < 0.3 then
      k = 0.3
    end
    local m = x / cells
    local v = now and 0.78 + 0.5 * max(0, 1 - abs((now / 1300 * cells) % (cells * 1.6) - x) / 4) or 0.86
    local function mix(i)
      local lit = min(255, (from[i] + (to[i] - from[i]) * m) * v)
      return quiet(64 + (lit - 64) * k)
    end
    line[x + 1] = { "━", { fg = hex(mix(1), mix(2), mix(3)) } }
  end
  return line
end

-- Numbers as a small curve
local STAIRS = { "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" }
function M.curve(values, cells, light)
  local top = 1
  for i = max(#values - cells + 1, 1), #values do
    top = max(top, values[i])
  end
  local line = {}
  for i = max(#values - cells + 1, 1), #values do
    local s = values[i] / top
    local r = quiet(light[4] + (light[1] - light[4]) * s)
    local g = quiet(light[5] + (light[2] - light[5]) * s)
    local b = quiet(light[6] + (light[3] - light[6]) * s)
    line[#line + 1] = { STAIRS[math.clamp(floor(s * 8 + 0.5), 1, 8)], { fg = hex(r, g, b) } }
  end
  return line
end

return M
