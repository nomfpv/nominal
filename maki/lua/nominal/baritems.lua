-- Everything the bottom bar can show: /bar picks from these. An item is one small table; to add one, write it here
-- and nothing else.
--   { "id", "Name", "what it says", value, rank = 50, ... }
-- value(x) returns what there is to say right now, or nil: then the item isn't there at all. x is nominal.bar's look
-- at this chat. It returns a text, or a table:
--   label (long name), tag (short one), text or n + fmt(n) (a number that counts), meter (0..1), more (long form only)
-- rank: in a narrow window the lowest goes first. group: neighbours of one group stand together without a line.
-- git = true: asks git. live = true: moves while the model works. minute = true: changes with the clock.
-- builtin = true: maki draws it, value is only the preview in /bar.
local util = require("nominal.util")
local info = require("nominal.info")

local function count(n)
  return require("nominal.meter").count(n)
end
local function share(tag, label, used, more)
  return { label = label, tag = tag, meter = used, n = used * 100, fmt = function(n)
    return ("%3d%%"):format(math.floor(n + 0.5))
  end, more = more }
end
local function number(label, n, fmt, tag)
  return n and n > 0 and { label = label, tag = tag or label, n = n, fmt = fmt } or nil
end

-- A limit of the subscription in use, "5 hours" or "7 days"
local function window(x, name, tag)
  for _, l in ipairs(x.limits()) do
    if l[1] == name then
      return share(tag, l.short, l[2], l.left and "new in " .. info.span(l.left) or nil)
    end
  end
end

local function pace(x)
  for _, l in ipairs(x.limits()) do
    if l[1] == "7 days" and l.left then
      local passed = math.clamp(1 - l.left / (7 * 86400), 0, 1)
      local ahead = math.floor((l[2] - passed) * 100 + 0.5)
      return { label = "week", tag = "week", text = ahead > 3 and ("ahead by %2d%%"):format(ahead) or "on track", warm = ahead > 15 }
    end
  end
end

local PROVIDERS = {
  ["claude-sub"] = "Claude subscription",
  antigravity = "Antigravity subscription",
  ["mistral-vibe"] = "Vibe plan",
  ["mistral-api"] = "API key",
  anthropic = "API key",
  google = "API key",
  freepi = "freepi",
  ["local"] = "this computer",
  ollama = "this computer",
}

local function speed(x)
  return x.spec ~= "" and info.speed(x.spec) or nil
end
local BLOCKS = { "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" }
local function spark(x)
  local last = (speed(x) or {}).last or {}
  if #last < 3 then
    return nil
  end
  local from, top = math.max(#last - 11, 1), 1
  for i = from, #last do
    top = math.max(top, last[i])
  end
  local out = (" "):rep(12 - (#last - from + 1))
  for i = from, #last do
    out ..= BLOCKS[math.clamp(math.ceil(last[i] / top * 8), 1, 8)]
  end
  return { label = "speed", tag = "", text = out, color = "accent" }
end

local function git(x, key, fn)
  local g = x.git()
  return g and (g[key] or 0) > 0 and fn(g) or nil
end

local GROUPS = {
  {
    "Limits",
    { "five_hour", "5 hour limit", "how much of the 5 hours is used", function(x)
      return window(x, "5 hours", "5h")
    end, rank = 82 },
    { "seven_day", "7 day limit", "how much of the week is used", function(x)
      return window(x, "7 days", "7d")
    end, rank = 80 },
    { "week", "Vibe week", "how much of the weekly limit is used", function(x)
      return window(x, "Week", "week")
    end, rank = 83 },
    { "budget", "Mistral budget", "how much of the budget is used", function(x)
      for _, l in ipairs(x.limits()) do
        if l[1] == "Budget" then
          return share("Budget", "Budget", l[2], l.note)
        end
      end
    end, rank = 81 },
    { "pace", "Pace of the week", "used so far against the time passed", pace, rank = 45 },
  },
  {
    "Model",
    { "mode", "Mode", "build or plan", function(x)
      return x.read().mode == "plan" and "Plan" or "Build"
    end, rank = 99, builtin = true },
    { "model", "Model", "name and how long it thinks", function(x)
      if x.spec == "" then
        return nil
      end
      local think = x.thinking()
      return { text = info.name(x.spec), more = think, tag = "" }
    end, rank = 70, builtin = true },
    { "thinking", "Thinking", "how long it thinks", function(x)
      local t = x.thinking()
      return t and { label = "thinking", tag = "think", text = t }
    end, rank = 30 },
    { "provider", "Provider", "who answers: subscription, key or this computer", function(x)
      local p = x.spec:match("^([^/]+)/")
      return p and { text = PROVIDERS[p] or p }
    end, rank = 28 },
  },
  {
    "Context",
    { "context", "Context", "how full the chat is", function(x)
      local s = x.read()
      local used, window = x.context(), s.context_window or 0
      if window <= 0 or used <= 0 then
        return window > 0 and { text = count(window):gsub("%.0", "") .. " context", dim = true, window = window } or nil
      end
      local v = share("ctx", "Context", used / window, "of " .. count(window):gsub("%.0", ""))
      v.tight, v.window = true, window -- "34% of 400k" reads as one
      return v
    end, rank = 85, builtin = true, live = true },
    { "context_tokens", "Context tokens", "tokens in the chat right now", function(x)
      return number("in chat", x.context(), function(n)
        return ("%5s"):format(count(n))
      end)
    end, rank = 33, live = true },
    { "window", "Window size", "how much fits into the chat", function(x)
      local w = x.read().context_window
      return w and w > 0 and { label = "window", tag = "window", text = count(w):gsub("%.0", "") } or nil
    end, rank = 12 },
  },
  {
    "This chat",
    { "tokens", "Tokens", "read and written in this chat", function(x)
      local all = x.total()
      return all.up + all.down > 0 and { label = "tokens", tag = "", text = ("%5s↑ %5s↓"):format(count(all.up), count(all.down)) } or nil
    end, rank = 40, live = true },
    { "cost", "Cost", "what this chat has cost", function(x)
      local c = x.read().cost
      return c and c > 0 and { text = ("$%.3f"):format(c) } or nil
    end, rank = 45, builtin = true },
    { "work_time", "Working time", "how long it has worked in this chat", function(x)
      local s = x.total().s
      return s > 0 and { label = "worked", tag = "", text = ("%6s"):format(util.time(math.floor(s))) } or nil
    end, rank = 26, live = true },
    { "answers", "Answers", "how many answers this chat has", function(x)
      return number("answers", #x.chat().turns, function(n)
        return ("%3d"):format(math.floor(n + 0.5))
      end)
    end, rank = 18 },
    { "last_answer", "Last answer", "how long the last answer is, in tokens", function(x)
      local turns = x.chat().turns
      return number("last answer", turns[#turns] and turns[#turns].down, function(n)
        return ("%6s↓"):format(count(n))
      end, "last")
    end, rank = 20 },
    { "title", "Title", "the name of this chat", function(x)
      local t = x.read().title
      return t and t ~= "" and { text = util.short(t, 32), dim = true } or nil
    end, rank = 14 },
  },
  {
    "Speed",
    { "rate", "Speed now", "tokens a second of the answer going on", function(x)
      local now = x.chat().now
      return number("now", now and now.rate, function(n)
        return ("%3d tok/s"):format(math.floor(n + 0.5))
      end)
    end, rank = 42, live = true },
    { "average", "Average speed", "tokens a second of this model, measured here", function(x)
      local s = speed(x)
      return number("average", s and s.rate, function(n)
        return ("%3d tok/s"):format(math.floor(n + 0.5))
      end, "avg")
    end, rank = 38 },
    { "first_word", "First word", "how long until the answer begins", function(x)
      local s = speed(x)
      return s and s.first and { label = "first word", tag = "first", text = ("%5.1fs"):format(s.first / 1000) } or nil
    end, rank = 22 },
    { "spark", "Speed graph", "the last answers as a small graph", spark, rank = 16 },
  },
  {
    "Git",
    { "branch", "Branch", "the branch you are on", function(x)
      local g = x.git()
      return g and { text = g.branch, dim = true }
    end, rank = 55, builtin = true, group = "project", git = true },
    { "changes", "Lines changed", "added and removed since the last commit", function(x)
      local g = x.git()
      if not g or g.plus + g.minus == 0 then
        return nil
      end
      local parts = { g.plus > 0 and { "+" .. g.plus, "tool_success" } or nil }
      parts[#parts + 1] = g.minus > 0 and { "-" .. g.minus, "tool_error" } or nil
      return { parts = parts }
    end, rank = 50, group = "project", git = true },
    { "files", "Files changed", "files that differ from the last commit", function(x)
      return git(x, "files", function(g)
        return { text = g.files .. (g.files == 1 and " file" or " files"), dim = true }
      end)
    end, rank = 25, group = "project", git = true },
    { "ahead", "Ahead and behind", "commits to push and to pull", function(x)
      local g = x.git()
      local up, down = g and g.ahead, g and g.behind
      return (up or down) and { text = util.trim((up and "↑" .. up or "") .. " " .. (down and "↓" .. down or "")) } or nil
    end, rank = 35, group = "project", git = true },
    { "commit_age", "Last commit", "how long ago the last commit was", function(x)
      local g = x.git()
      return g and g.committed and { label = "commit", tag = "commit", text = info.span(math.max(os.time() - g.committed, 0)) .. " ago" } or nil
    end, rank = 15, git = true, age = true, minute = true },
  },
  {
    "Work",
    { "workers", "Workers", "subagents at work", function(x)
      local w = require("nominal.workers")
      return number("workers", w.count(w.list(x.session)).works, function(n)
        return ("%2d"):format(math.floor(n + 0.5))
      end)
    end, rank = 65, live = true },
    { "background", "Background commands", "commands running behind the chat", function(x)
      local n = 0
      for _, b in ipairs(require("nominal.meter").behind(x.session)) do
        n += b.id == "own" and 0 or 1 -- Claude reading what was found is no command
      end
      return number("background", n, function(n)
        return ("%2d"):format(math.floor(n + 0.5))
      end, "bg")
    end, rank = 62, live = true },
    { "waiting", "Waiting messages", "sent, but not yet taken", function(x)
      local q = x.read().queue
      return number("waiting", (q and q.count or 0) + require("nominal.meter").steer(x.session), function(n)
        return ("%2d"):format(math.floor(n + 0.5))
      end)
    end, rank = 60, live = true },
    { "todo", "To-do", "how much of the plan is done", function(x)
      local list, done = require("nominal.meter").todo(x.session)
      return #list > 0 and { label = "to-do", tag = "to-do", text = ("%2d/%d"):format(done, #list) } or nil
    end, rank = 58, live = true },
    { "changed_files", "Files of this chat", "files this chat has changed", function(x)
      return number("edited", #require("nominal.changes").files(x.session), function(n)
        return ("%2d"):format(math.floor(n + 0.5))
      end)
    end, rank = 24, live = true },
  },
  {
    "Computer",
    { "folder", "Folder", "the folder you work in", function()
      local cwd = maki.uv.cwd()
      return cwd and { text = maki.fs.basename(cwd) }
    end, rank = 60, builtin = true, group = "project" },
    { "time", "Time", "the clock", function()
      return { text = os.date("%H:%M") }
    end, rank = 36, minute = true },
    { "date", "Date", "today", function()
      return { text = os.date("%a %d %b"), dim = true }
    end, rank = 17, minute = true },
    { "version", "Version", "nominal's version", function()
      local v = util.env("NOMINAL_VERSION")
      return v and { text = "nominal " .. v, dim = true }
    end, rank = 10 },
    { "hint", "F1 menu", "where everything else is", function()
      return { text = util.keys("F1") .. " menu", dim = true }
    end, rank = 8, builtin = true },
  },
}

local M = { groups = {}, by_id = {} }
for _, g in ipairs(GROUPS) do
  local group = { name = g[1] }
  M.groups[#M.groups + 1] = group
  for i = 2, #g do
    local e = g[i]
    e.id, e.name, e.desc, e.value = e[1], e[2], e[3], e[4]
    group[#group + 1], M.by_id[e.id] = e, e
  end
end

-- In the order of a sensible bar
local EVERYTHING = {
  "mode", "folder", "branch", "changes", "files", "ahead", "commit_age", "model", "thinking", "provider", "context",
  "context_tokens", "window", "tokens", "cost", "work_time", "answers", "last_answer", "title", "five_hour", "seven_day",
  "week", "budget", "pace", "rate", "average", "first_word", "spark", "workers", "background", "waiting", "todo", "changed_files",
  "time", "date", "version", "hint",
}

M.DEFAULT = { "mode", "folder", "branch", "changes", "model", "context", "cost", "five_hour", "seven_day", "week", "budget", "hint" }
M.SETS = {
  { "Minimal", "only what you can't do without", { "mode", "model", "context", "hint" } },
  { "Standard", "project, model, context, cost and the limits", M.DEFAULT },
  { "Limits", "how much is left, and how fast it goes", { "mode", "model", "context", "five_hour", "seven_day", "week", "budget", "pace", "hint" } },
  { "Developer", "git, speed and what is at work", {
    "mode", "folder", "branch", "changes", "files", "ahead", "commit_age", "model", "context", "tokens", "rate",
    "workers", "background", "todo", "hint",
  } },
  { "Everything", "all of it, as far as the window allows", EVERYTHING },
}

return M
