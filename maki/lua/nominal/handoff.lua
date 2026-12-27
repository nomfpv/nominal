-- /handoff: go on with another model when a limit of the one in use is used up. A note at 90% says it in time, once
-- per limit and period; a failed turn says that it is over. nominal never switches by itself: the user decides.
local util = require("nominal.util")
local info = require("nominal.info")
local commands = require("nominal.commands")
local stage = require("nominal.stage")
local M = {}

local WARN, OVER = 0.9, 0.99 -- shares of a limit at which to say something
local NAMES = { ["claude-sub"] = "Claude", antigravity = "Antigravity", ["mistral-vibe"] = "Vibe", ["mistral-api"] = "API" }
local RANK = { antigravity = 0, ["claude-sub"] = 1, ["mistral-vibe"] = 2 } -- subscriptions before pay-per-use keys

local warned = {} -- provider|label|resetsAt -> true: once per provider, limit and period (a budget: once per start)
local ended = {} -- session -> how its last turn ended ("running" while one runs)

local function provider(spec)
  return (spec or ""):match("^([^/]+)/") or ""
end

local function used_up(spec)
  for _, l in ipairs(info.limits(spec)) do
    if l[2] >= OVER then
      return true
    end
  end
  return false
end

-- What the user has, each provider with its default model: subscriptions first, then in the order of OFFERS
function M.candidates()
  local avail = maki.model.available() or {}
  local have = {}
  for _, s in ipairs(avail) do
    have[s] = true
  end
  local out = {}
  for i, pattern in ipairs(util.offered.allowed or {}) do
    local p = pattern:gsub("/%*$", "") -- "provider/*" -> the provider
    local spec = (util.offered.defaults or {})[p]
    if spec and (#avail == 0 or have[spec]) then
      out[#out + 1] = { i = i, rank = RANK[p] or 3, spec = spec }
    elseif spec then -- the default is not listed (yet): the first model of that provider
      for _, s in ipairs(avail) do
        if provider(s) == p then
          out[#out + 1] = { i = i, rank = RANK[p] or 3, spec = s }
          break
        end
      end
    end
  end
  table.sort(out, function(a, b)
    if a.rank ~= b.rank then
      return a.rank < b.rank
    end
    return a.i < b.i
  end)
  local specs = {}
  for _, c in ipairs(out) do
    specs[#specs + 1] = c.spec
  end
  return specs
end

-- /handoff <text>: the first model whose spec has the text: the defaults first, then all that maki offers.
-- A model of the provider in use is fine when it is named, except when its limit is used up.
function M.named(want, current)
  local why
  local function fits(spec)
    if spec == current then
      return false
    end
    if used_up(spec) then
      why = info.name(spec) .. " has its limit used up too"
      return false
    end
    return true
  end
  for _, spec in ipairs(M.candidates()) do
    if spec:lower():find(want, 1, true) and fits(spec) then
      return spec
    end
  end
  for _, spec in ipairs(maki.model.available() or {}) do
    if spec:lower():find(want, 1, true) and fits(spec) then
      return spec
    end
  end
  return nil, why
end

-- The first model the chat can go on with: not the provider in use, and none whose own limit is used up
function M.next(current)
  current = current or util.model(maki.session.current())
  local mine = provider(current)
  for _, spec in ipairs(M.candidates()) do
    if provider(spec) ~= mine and not used_up(spec) then
      return spec
    end
  end
end

-- "Claude: 91% of the 5 hours used, new in 1h 05m" / "Claude: the 5 hours limit is used up, new in 1h 05m"
local function limit_line(spec, l, over)
  local name = NAMES[provider(spec)] or provider(spec)
  local what = over and ("the %s limit is used up"):format(l[1]:lower())
    or ("%d%% of the %s used"):format(math.floor(l[2] * 100 + 0.5), l[1]:lower())
  local when = l.left and (", new in " .. info.span(l.left)) or l.note and (" (" .. l.note .. ")") or ""
  return ("%s: %s%s"):format(name, what, when)
end

local function with_next(model, text)
  local next = M.next(model)
  if next then
    text ..= " /handoff goes on with " .. info.name(next)
  end
  return text .. "."
end

-- The note when a limit reaches 90%: once per limit and period, and it does not interrupt anything
local function warn(session)
  session = session or maki.session.current()
  if not session then
    return
  end
  local model = util.model(session)
  for _, l in ipairs(info.limits(model)) do
    if l[2] >= WARN then
      local key = table.concat({ provider(model), l[1], tostring(l.at or "") }, "|")
      if not warned[key] then
        warned[key] = true
        stage.tell(session, "limit", with_next(model, limit_line(model, l, false)), "limit")
      end
    end
  end
end

-- Only texts that mean a used-up plan or budget: not a short rate limit, and not a full context
local function text_used_up(message)
  local m = tostring(message or ""):lower()
  if m:find("rate limit", 1, true) or m:find("context", 1, true) or m:find("token", 1, true) then
    return false
  end
  return m:find("hit your", 1, true) ~= nil
    or m:find("usage limit", 1, true) ~= nil
    or m:find("limit reached", 1, true) ~= nil
    or m:find("limit is reached", 1, true) ~= nil
    or m:find("quota", 1, true) ~= nil
    or m:find("exhausted", 1, true) ~= nil
    or m:find("used up", 1, true) ~= nil
    or (m:find("budget", 1, true) ~= nil and m:find("limit", 1, true) ~= nil)
end

-- The note when a turn ends with an error and a limit of its model is used up: it stays long enough to be read
local function offer(session, message)
  local model = util.model(session)
  local limits = info.limits(model)
  local l
  for _, x in ipairs(limits) do
    if x[2] >= OVER then
      l = x
      break
    end
  end
  local text = tostring(message or "")
  local said = text_used_up(text)
  if not l and not said then
    return false
  end
  if not l and said then -- the text alone says it: name a limit only if the text names it (5 hour, weekly)
    local low = text:lower()
    for _, x in ipairs(limits) do
      local label = x[1]:lower()
      local n, unit = label:match("^(%d+)%s+(%a+)")
      local named = (n and low:find(n, 1, true) and low:find(unit:sub(1, 4), 1, true))
        or ((label == "week" or (unit and unit:sub(1, 3) == "day")) and low:find("week", 1, true))
      if named then
        l = x
        break
      end
    end
  end
  local line = l and limit_line(model, l, true) or (NAMES[provider(model)] or provider(model)) .. ": the limit is used up"
  stage.tell(session, "limit", with_next(model, line), "limit")
  return true
end

maki.api.create_autocmd("TurnStart", {
  callback = function(ev)
    ended[ev.data.session_id] = "running" -- Esc Esc can end a turn without TurnEnd
  end,
})
maki.api.create_autocmd({ "TurnEnd", "TurnError" }, {
  callback = function(ev)
    local session = ev.data.session_id
    ended[session] = ev.event == "TurnError" and "error" or ev.data.reason
    if ev.event == "TurnError" then
      if not offer(session, ev.data.message) then
        warn(session)
      end
    else
      warn(session)
    end
  end,
})
-- A cancelled turn may end without TurnEnd
maki.api.create_autocmd("SessionStatusChanged", {
  pattern = "*",
  callback = function(ev)
    if ev.data.status == "idle" and ended[ev.data.session_id] == "running" then
      ended[ev.data.session_id] = "cancelled"
    end
  end,
})
-- A turn may end in another tab: the note waits there, and the chat in front is looked at again when it changes
maki.api.create_autocmd({ "SessionFocusChanged", "ModelChanged" }, {
  callback = function(ev)
    warn(ev.data.session_id)
  end,
})
maki.api.create_autocmd("SessionEnd", {
  callback = function(ev)
    ended[ev.data.session_id] = nil
  end,
})

-- /handoff [model]: switch the focused chat to the next fitting model and say to which. After a failed or cut off
-- turn the new model goes on with it at once, the way /go does; after a finished one it only switches.
maki.api.register_command({
  name = "/handoff",
  description = "/handoff [model]: go on with another model, e.g. when a limit is used up",
  nargs = "*",
  handler = function(opts)
    local session = maki.session.current()
    if not session then
      return
    end
    if util.status(session) ~= "idle" then
      return maki.ui.flash("The model is still working. Press Esc twice to stop it first.")
    end
    local current = util.model(session)
    local arg = util.trim(opts.args)
    local want = arg:lower()
    local spec, why
    if want == "" then
      spec = M.next(current)
      if not spec then
        return maki.ui.flash("No other model to go on with. /model lists what you have")
      end
    else
      spec, why = M.named(want, current)
      if not spec then
        return maki.ui.flash(why or ('No model with "' .. arg .. '" among yours. /model lists them all'))
      end
    end
    local ok, err = maki.model.set({ spec = spec, thinking = require("nominal.think").with(spec) })
    if not ok then
      return maki.ui.flash(tostring(err))
    end
    maki.ui.flash("Goes on with " .. info.name(spec))
    if ended[session] and ended[session] ~= "finished" then
      commands.go("") -- the failed or cut off answer goes on at once
    end
  end,
})

return M
