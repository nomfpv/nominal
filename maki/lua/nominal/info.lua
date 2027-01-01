-- Facts for the side column and the start screen: how fast each model really is here, what git says, how much of a limit is used.
local util = require("nominal.util")
local M = {}

local HOME = maki.fs.joinpath(maki.uv.os_homedir(), ".nominal")

-- ---- Speed. Measured with every answer, so it is this computer, this line and this account, not a number from a website.

local speeds -- model -> { rate, first, n, at, last = { rates } }
local function read()
  speeds = speeds or util.read_json(maki.fs.joinpath(HOME, "speed.json")) or {}
  return speeds
end

-- rate: tokens a second, first: ms until something came (nil if maki can't tell)
function M.measured(model, rate, first)
  local s = read()[model] or { n = 0, last = {} }
  -- The newest answers count more
  local k = 1 / math.min(s.n + 1, 6)
  s.rate = (s.rate or rate) + (rate - (s.rate or rate)) * k
  if first then
    s.first = (s.first or first) + (first - (s.first or first)) * k
  end
  s.n, s.at = s.n + 1, os.time()
  s.last[#s.last + 1] = math.floor(rate + 0.5)
  if #s.last > 40 then
    table.remove(s.last, 1)
  end
  speeds[model] = s
  util.write_json(maki.fs.joinpath(HOME, "speed.json"), speeds)
end
function M.speed(model)
  return read()[model]
end
function M.speeds()
  return read()
end

-- ---- git

local git = { at = -math.huge }
local asking = false
local waiting = {}
local function run(...)
  local out = {}
  local id = maki.fn.jobstart({ "git", "--no-optional-locks", "-c", "core.quotepath=off", ... }, {
    on_stdout = function(_, line)
      out[#out + 1] = line
    end,
  })
  local r = id and maki.fn.jobwait(id, 5000)
  return r and r.exit_code == 0 and out or nil
end

function M.git()
  return git.branch and git or nil
end
-- Asks in the background, at most every two seconds. done() is called when there is something new.
function M.ask_git(done)
  if done and not table.find(waiting, done) then
    waiting[#waiting + 1] = done -- the bar and the right side both want to know
  end
  if asking or os.clock() - git.at < 2 then
    return
  end
  asking = true
  maki.async.spawn(function()
    local ok, new = pcall(function()
      local status = run("status", "--porcelain=v1", "--branch")
      if not status then
        return {}
      end
      local head = (status[1] or ""):gsub("^## ", ""):gsub("^No commits yet on ", "")
      local g = { branch = head:match("^(.-)%.%.%.") or head:match("^(%S+)"), files = 0, plus = 0, minus = 0 }
      g.ahead = tonumber(head:match("ahead (%d+)"))
      g.behind = tonumber(head:match("behind (%d+)"))
      if M.want_age then -- only the bar asks, and only while it shows it
        g.committed = tonumber((run("log", "-1", "--format=%ct") or {})[1])
      end
      for i = 2, #status do
        g.files += status[i] ~= "" and 1 or 0
      end
      for _, line in ipairs(run("diff", "--numstat", "HEAD") or {}) do
        local plus, minus = line:match("^(%d+)%s+(%d+)")
        g.plus, g.minus = g.plus + (tonumber(plus) or 0), g.minus + (tonumber(minus) or 0)
      end
      return g
    end)
    new = ok and new or {}
    new.at = os.clock()
    local changed = false
    for _, k in ipairs({ "branch", "files", "plus", "minus", "ahead", "behind", "committed" }) do
      changed = changed or new[k] ~= git[k]
    end
    git, asking = new, false
    for _, tell in ipairs(changed and waiting or {}) do
      tell()
    end
  end)
end

-- ---- Limits: { { label, share (0..1), left = seconds until it starts again, at = when it starts again } }

function M.limits(model)
  local out = {}
  if model:find("^claude%-sub/") then
    local body = util.read_json(maki.fs.joinpath(HOME, "bridge", "limits.json")) or {}
    for _, w in ipairs({ { "five_hour", "5 hours", "5h limit" }, { "seven_day", "7 days", "7d limit" } }) do
      local b = body[w[1]]
      if type(b) == "table" and tonumber(b.utilization) then
        local left = tonumber(b.resetsAt) and b.resetsAt - os.time() or nil
        local over = left and left <= 0
        out[#out + 1] = { w[2], over and 0 or math.clamp(b.utilization, 0, 1), left = not over and left or nil, short = w[3], at = tonumber(b.resetsAt) }
      end
    end
  elseif model:find("^mistral%-") then
    local b = require("nominal.budget").of(model:match("^([^/]+)/") or "")
    if b then
      -- The windows inside the month first, the Vibe week among them: it runs out before the budget does
      for _, w in ipairs(b.windows or {}) do
        local label = w.name == "week" and "Week" or w.name:gsub("^%l", string.upper)
        local at = util.utc_time(w.reset)
        local left = at and at - os.time() or nil
        local over = left and left <= 0
        out[#out + 1] = {
          label,
          over and 0 or math.clamp(w.percent / 100, 0, 1),
          left = not over and left or nil,
          short = w.name,
          at = at,
          note = w.used and w.amount and ("%.2f of %.0f %s"):format(w.used, w.amount, b.currency) or nil,
        }
      end
      out[#out + 1] = { "Budget", math.clamp(b.percent / 100, 0, 1), note = ("%.2f of %.0f %s"):format(b.used, b.total, b.currency) }
    end
  end
  return out
end

-- 2d 4h, 3h 05m, 12m
function M.span(s)
  if s >= 86400 then
    return ("%dd %dh"):format(s // 86400, s % 86400 // 3600)
  elseif s >= 3600 then
    return ("%dh %02dm"):format(s // 3600, s % 3600 // 60)
  end
  return math.max(s // 60, 1) .. "m"
end

-- The name of a model without what everybody knows: "claude-sub/claude-opus-5-6" -> "Opus 5.6"
function M.name(spec)
  local id = (spec or ""):match("([^/]+)$") or ""
  id = id:gsub("^claude%-", ""):gsub("^zai%-", ""):gsub("%-(%d%d%d%d)$", "")
  id = id:gsub("(%d)%-(%d+)%f[^%w]", "%1.%2"):gsub("%-", " ") -- a version, but not the size in qwen3-8b
  return (id:gsub("%f[%a]%a", string.upper):gsub("Glm", "GLM"):gsub("Deepseek", "DeepSeek"))
end

return M
