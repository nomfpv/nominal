-- The workers of a chat for the phone (`nominal remote`). workers.lua alone knows them: this hands them over, and only when maki's
-- side asks, which it does only while a phone is connected (docs/REMOTE.md).
local util = require("nominal.util")
local workers = require("nominal.workers")
local meter = require("nominal.meter")

local TASK, REPORT, STEPS, STEP = 8 * 1024, 60 * 1024, 200, 1000 -- the most of each that goes out: bytes, bytes, steps, bytes
local LISTED = 60 -- workers in a list, the newest

-- At most that many bytes, and no half letter. Also whether something was left out.
local function cut(s, most)
  s = tostring(s or "")
  if #s <= most then
    return s, false
  end
  while most > 0 and bit32.band(s:byte(most + 1), 0xC0) == 0x80 do
    most -= 1
  end
  return s:sub(1, most), true
end

local function entry(w)
  return {
    id = w.id,
    name = util.short(w.name or w.id, 100),
    who = w.who,
    model = w.model and w.model:match("([^/]+)$"),
    effort = w.effort,
    family = w.family,
    source = w.source,
    state = w.state,
    started = math.floor(w.at),
    ended = w.ended and math.floor(w.ended),
    tools = w.tools or 0,
    tokens = math.floor(w.tokens or 0),
    cost = (w.cost or 0) > 0 and w.cost or nil,
    says = util.short(workers.says(w), 299),
    stop = not w.ended and w.source ~= "claude",
    read_only = w.read_only or nil,
  }
end

local function details(session, w)
  local task = w.task
  if not task or task == "" then
    task = w.source == "task" and meter.asked(session, w.id).prompt or w.name
  end
  local all, steps, left = workers.steps(w), {}, false
  for i = math.max(#all - STEPS + 1, 1), #all do
    local text, short = cut(all[i], STEP)
    steps[#steps + 1], left = text, left or short
  end
  local out = { steps = steps, cwd = w.cwd ~= "" and w.cwd or nil }
  local a, b
  out.task, a = cut(task, TASK)
  out.report, b = cut(w.report, REPORT)
  out.error = w.error and w.error ~= "" and cut(w.error, TASK) or nil
  out.truncated = (a or b or left or #all > STEPS) or nil
  return out
end

local function find(session, id)
  for _, w in ipairs(workers.list(session)) do
    if w.id == id then
      return w
    end
  end
end

-- What maki's side asks: {"do": "workers", sessions, watched} or {"do": "worker" | "worker_stop", s, worker, re}
local function answer(q)
  if q["do"] == "workers" then
    local watched, out = {}, {}
    for _, s in ipairs(q.watched) do
      watched[s] = true
    end
    for _, s in ipairs(q.sessions) do
      local list = workers.list(s)
      local n, entries = workers.count(list), nil
      if watched[s] then
        entries = {}
        for i = math.max(#list - LISTED + 1, 1), #list do
          entries[#entries + 1] = entry(list[i])
        end
      end
      out[s] = { count = n.all > 0 and { works = n.works, all = n.all, failed = n.failed } or nil, list = entries }
    end
    return { sessions = out }
  end
  local w = find(q.s, q.worker)
  if not w then
    return { re = q.re, error = "there is no such worker" }
  elseif q["do"] == "worker" then
    return { re = q.re, data = details(q.s, w) }
  end
  local ok, why = workers.stop(q.s, w)
  return { re = q.re, error = not ok and tostring(why or "it could not be stopped") or nil }
end

maki.api.register_command({
  name = "/_remote", -- hidden, as /_ commands are
  description = "",
  nargs = "*",
  handler = function(opts)
    local q = maki.json.decode(opts.args)
    local ok, out = pcall(answer, q)
    if not ok then
      maki.log.warn("remote: " .. tostring(out))
      if not q.re then
        return
      end
      out = { re = q.re, error = "the workers could not be read" }
    end
    maki.ui.remote(maki.json.encode(out))
  end,
})
